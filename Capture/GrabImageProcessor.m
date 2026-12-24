/*
   Project: Grab
   Module:  GrabImageProcessor

   Copyright (C) 2020-2026 Andres Morales

   This program is free software; you can redistribute it and/or modify
   it under the terms of the GNU General Public License as published by
   the Free Software Foundation; either version 2 of the License, or
   (at your option) any later version.
*/

#import "GrabImageProcessor.h"
#import <stdatomic.h>

#pragma mark - X11 error trap

static XErrorHandler       _previousXErrorHandler = NULL;
static _Atomic(Display *)  _trappedDisplay        = NULL;
static _Atomic(int)        _trappedErrorCode      = Success;
static dispatch_once_t     _xErrorHandlerToken    = 0;

static int _grabXErrorHandler(Display *display, XErrorEvent *event) {
    if (display == atomic_load(&_trappedDisplay)) {
        int expected = Success;
        atomic_compare_exchange_strong(&_trappedErrorCode, &expected,
                                       (int)event->error_code);
        return 0;
    }
    return _previousXErrorHandler ? _previousXErrorHandler(display, event) : 0;
}

void GrabXErrorTrapBegin(Display *display) {
    dispatch_once(&_xErrorHandlerToken, ^{
        _previousXErrorHandler = XSetErrorHandler(_grabXErrorHandler);
    });
    XSync(display, False); // don't attribute earlier requests to this trap
    atomic_store(&_trappedErrorCode, Success);
    atomic_store(&_trappedDisplay, display);
}

int GrabXErrorTrapEnd(Display *display) {
    XSync(display, False); // deliver errors for every request made so far
    atomic_store(&_trappedDisplay, NULL);
    return atomic_exchange(&_trappedErrorCode, Success);
}

@interface GrabImageProcessor ()
+ (nullable NSBitmapImageRep *)_bitmapRepFromXImage:(XImage *)xImage
                                              width:(NSUInteger)width
                                             height:(NSUInteger)height;
@end

@implementation GrabImageProcessor

#pragma mark - Private: pixel channel helpers

// Returns k (0–3) when `mask` is exactly 0xFF << (8 * k), i.e. the channel is
// one whole byte of a 32-bit pixel value; returns -1 otherwise.
static int _byteIndexOfMask(unsigned long mask) {
    for (int k = 0; k < 4; k++) {
        if (mask == (0xFFUL << (8 * k))) return k;
    }
    return -1;
}

// Position and width of one colour channel inside a pixel value.
typedef struct {
    unsigned long mask;
    int           shift; // index of the mask's lowest set bit
    int           bits;  // number of set bits in the mask
} GrabChannel;

static GrabChannel _channelForMask(unsigned long mask) {
    GrabChannel c = { mask, 0, 0 };
    if (mask == 0) return c;
    while (((mask >> c.shift) & 1UL) == 0) c.shift++;
    while (((mask >> (c.shift + c.bits)) & 1UL) != 0) c.bits++;
    return c;
}

// Extracts a channel from `pixel` and scales it to the 0–255 range.
static inline unsigned char _channelValue(unsigned long pixel, GrabChannel c) {
    if (c.bits == 0) return 0;
    unsigned long v = (pixel & c.mask) >> c.shift;
    if (c.bits >= 8) return (unsigned char)(v >> (c.bits - 8));
    unsigned long max = (1UL << c.bits) - 1;
    return (unsigned char)((v * 255 + max / 2) / max);
}

#pragma mark - Private: XImage → NSBitmapImageRep

+ (NSBitmapImageRep *)_bitmapRepFromXImage:(XImage *)xImage
                                     width:(NSUInteger)width
                                    height:(NSUInteger)height {
    if (!xImage) {
        NSLog(@"GrabImageProcessor: XImage is NULL.");
        return nil;
    }

    NSBitmapImageRep *rep =
        [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nil
                                                pixelsWide:(NSInteger)width
                                                pixelsHigh:(NSInteger)height
                                             bitsPerSample:8
                                           samplesPerPixel:3
                                                  hasAlpha:NO
                                                  isPlanar:NO
                                            colorSpaceName:NSDeviceRGBColorSpace
                                               bytesPerRow:(NSInteger)(3 * width)
                                              bitsPerPixel:24];
    if (!rep) {
        NSLog(@"GrabImageProcessor: failed to allocate NSBitmapImageRep (%lu×%lu).",
              (unsigned long)width, (unsigned long)height);
        return nil;
    }

    unsigned char *data = [rep bitmapData];

    // Fast path: direct pointer walk over xImage->data.
    //
    // Conditions required for safe direct access:
    //   - ZPixmap format (pixels packed in scanline order, no XY bit-planes)
    //   - 32 bits per pixel (the usual layout for 24/32-bit TrueColor visuals)
    //   - each of the red/green/blue masks is one whole, byte-aligned byte
    //     (0xFF, 0xFF00, 0xFF0000 or 0xFF000000), so every channel can be read
    //     as a single byte of the pixel.
    //
    // For the common masks R=0xFF0000 G=0xFF00 B=0xFF, an LSBFirst image
    // stores each pixel as B,G,R,pad in memory and an MSBFirst image as
    // pad,R,G,B; the byte offsets below account for either order.
    //
    // Anything else (16-bit visuals, odd masks) goes through XGetPixel(),
    // which handles every depth and format at ~10–20× the cost.

    int rByte = _byteIndexOfMask(xImage->red_mask);
    int gByte = _byteIndexOfMask(xImage->green_mask);
    int bByte = _byteIndexOfMask(xImage->blue_mask);

    if (xImage->format == ZPixmap &&
        xImage->bits_per_pixel == 32 &&
        rByte >= 0 && gByte >= 0 && bByte >= 0)
    {
        // Mask byte k is the k-th least significant byte of the pixel value;
        // in memory it is at offset k (LSBFirst) or 3 - k (MSBFirst).
        if (xImage->byte_order == MSBFirst) {
            rByte = 3 - rByte;
            gByte = 3 - gByte;
            bByte = 3 - bByte;
        }

        const unsigned char *src = (const unsigned char *)xImage->data;
        NSUInteger bpl = (NSUInteger)xImage->bytes_per_line;

        for (NSUInteger y = 0; y < height; y++) {
            const unsigned char *row = src + y * bpl;
            unsigned char       *dst = data + y * width * 3;
            for (NSUInteger x = 0; x < width; x++) {
                const unsigned char *px = row + x * 4;
                dst[0] = px[rByte]; // R
                dst[1] = px[gByte]; // G
                dst[2] = px[bByte]; // B
                dst += 3;
            }
        }
        return rep;
    }

    // Fallback: XGetPixel() handles any depth, format and byte order. Each
    // channel is extracted with its own mask and scaled to 8 bits, so 16-bit
    // (5-6-5) and other non-8-bit layouts come out with correct colours.
    NSLog(@"GrabImageProcessor: using XGetPixel fallback "
          @"(format=%d bpp=%d byte_order=%d masks=%#lx/%#lx/%#lx).",
          xImage->format, xImage->bits_per_pixel, xImage->byte_order,
          xImage->red_mask, xImage->green_mask, xImage->blue_mask);
    GrabChannel r = _channelForMask(xImage->red_mask);
    GrabChannel g = _channelForMask(xImage->green_mask);
    GrabChannel b = _channelForMask(xImage->blue_mask);
    for (NSUInteger y = 0; y < height; y++) {
        unsigned char *dst = data + y * width * 3;
        for (NSUInteger x = 0; x < width; x++) {
            unsigned long pixel = XGetPixel(xImage, (int)x, (int)y);
            dst[0] = _channelValue(pixel, r);
            dst[1] = _channelValue(pixel, g);
            dst[2] = _channelValue(pixel, b);
            dst += 3;
        }
    }

    return rep;
}

#pragma mark - Public: Screen rect capture

+ (NSImage *)captureRect:(NSRect)rect
                 display:(Display *)display
              rootWindow:(Window)rootWindow {

    if (rect.size.width <= 0 || rect.size.height <= 0) {
        NSLog(@"GrabImageProcessor: captureRect called with zero/negative size.");
        return nil;
    }

    XImage *xImage = XGetImage(display,
                                rootWindow,
                                (int)rect.origin.x,
                                (int)rect.origin.y,
                                (unsigned int)rect.size.width,
                                (unsigned int)rect.size.height,
                                AllPlanes,
                                ZPixmap);
    if (!xImage) {
        NSLog(@"GrabImageProcessor: XGetImage failed for rect (%g,%g %g×%g).",
              rect.origin.x, rect.origin.y, rect.size.width, rect.size.height);
        return nil;
    }

    NSBitmapImageRep *rep = [self _bitmapRepFromXImage:xImage
                                                 width:(NSUInteger)rect.size.width
                                                height:(NSUInteger)rect.size.height];
    XDestroyImage(xImage);
    if (!rep) return nil;

    NSImage *image = [[NSImage alloc] initWithSize:rect.size];
    [image addRepresentation:rep];
    return image;
}

#pragma mark - Public: Window capture

+ (NSImage *)captureWindow:(Window)window
                   display:(Display *)display
                    origin:(NSPoint *)origin {
    // Every request below can fail if the window is destroyed or moved while
    // we work; trap X errors so they abort this capture instead of the app.
    GrabXErrorTrapBegin(display);

    Window root = DefaultRootWindow(display);
    XWindowAttributes gwa;
    if (!XGetWindowAttributes(display, window, &gwa) ||
        gwa.map_state != IsViewable || gwa.width <= 0 || gwa.height <= 0) {
        GrabXErrorTrapEnd(display);
        NSLog(@"GrabImageProcessor: window 0x%lx is gone, unmapped or empty.", window);
        return nil;
    }

    // ── Clip the window to the screen ────────────────────────────────────────
    //
    // XGetImage on a window fails with BadMatch when any part of the requested
    // rectangle lies outside the screen. Translate the window to root
    // coordinates, intersect it with the screen and read that rectangle from
    // the root window instead, which is always valid.
    int absX = 0, absY = 0;
    Window unusedChild;
    XWindowAttributes rootAttrs;
    if (!XTranslateCoordinates(display, window, root, 0, 0, &absX, &absY, &unusedChild) ||
        !XGetWindowAttributes(display, root, &rootAttrs)) {
        GrabXErrorTrapEnd(display);
        NSLog(@"GrabImageProcessor: could not locate window 0x%lx on screen.", window);
        return nil;
    }
    NSRect windowRect  = NSMakeRect(absX, absY, gwa.width, gwa.height);
    NSRect screenRect  = NSMakeRect(0, 0, rootAttrs.width, rootAttrs.height);
    NSRect visibleRect = NSIntersectionRect(windowRect, screenRect);
    if (NSIsEmptyRect(visibleRect)) {
        GrabXErrorTrapEnd(display);
        NSLog(@"GrabImageProcessor: window 0x%lx is entirely off-screen.", window);
        return nil;
    }

    // ── Raise window to top, capture, restore Z-order ────────────────────────
    //
    // Without an active compositor there is no off-screen backing store to
    // read, so the window is temporarily raised to the top of the stacking
    // order to expose it fully, captured, and then restacked exactly where it
    // was. The user sees a brief flash; xwd(1) and import(1) do the same.

    // Find the sibling immediately above `window` (bottom-to-top order).
    Window aboveSibling = None;
    {
        Window root_ret, parent_ret;
        Window *children  = NULL;
        unsigned int nchildren = 0;
        if (XQueryTree(display, root, &root_ret, &parent_ret, &children, &nchildren) &&
            children) {
            for (unsigned int i = 0; i < nchildren; i++) {
                if (children[i] == window && i + 1 < nchildren) {
                    aboveSibling = children[i + 1];
                    break;
                }
            }
            XFree(children);
        }
    }

    *origin = visibleRect.origin;

    XRaiseWindow(display, window);
    XSync(display, False);
    usleep(50000); // 50 ms — enough for one repaint cycle on any hardware

    NSImage *image = [self captureRect:visibleRect display:display rootWindow:root];

    if (aboveSibling != None) {
        XWindowChanges wc;
        memset(&wc, 0, sizeof(wc));
        wc.sibling    = aboveSibling;
        wc.stack_mode = Below;
        XConfigureWindow(display, window, CWSibling | CWStackMode, &wc);
    }

    int error = GrabXErrorTrapEnd(display);
    if (error != Success) {
        // An error mid-capture (e.g. the window closed while raised) means
        // the pixels may not be the window's; discard them.
        NSLog(@"GrabImageProcessor: X error %d while capturing window 0x%lx.",
              error, window);
        return nil;
    }
    return image;
}

#pragma mark - Public: Cursor

+ (void)drawARGBPixels:(const unsigned int *)pixels
                 width:(NSInteger)width
                height:(NSInteger)height
                   atX:(NSInteger)x
                     y:(NSInteger)y
               inImage:(NSImage *)image {
    // Captured images hold one 24-bit RGB bitmap, see _bitmapRepFromXImage:.
    NSBitmapImageRep *rep = (NSBitmapImageRep *)[[image representations] firstObject];
    if (![rep isKindOfClass:[NSBitmapImageRep class]] || [rep bitsPerPixel] != 24) return;

    unsigned char *data   = [rep bitmapData];
    NSInteger rowBytes    = [rep bytesPerRow];
    NSInteger imageWidth  = [rep pixelsWide];
    NSInteger imageHeight = [rep pixelsHigh];

    for (NSInteger row = 0; row < height; row++) {
        if (y + row < 0 || y + row >= imageHeight) continue;
        for (NSInteger col = 0; col < width; col++) {
            if (x + col < 0 || x + col >= imageWidth) continue;
            unsigned int   src = pixels[row * width + col];
            unsigned int   a   = src >> 24;
            unsigned char *dst = data + (y + row) * rowBytes + (x + col) * 3;
            for (int c = 0; c < 3; c++) {
                unsigned int value = (src >> (16 - 8 * c)) & 0xFF;
                dst[c] = (unsigned char)((value * a + dst[c] * (255 - a) + 127) / 255);
            }
        }
    }
}

@end
