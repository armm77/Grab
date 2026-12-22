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
                                           samplesPerPixel:4
                                                  hasAlpha:YES
                                                  isPlanar:NO
                                            colorSpaceName:NSDeviceRGBColorSpace
                                               bytesPerRow:(NSInteger)(4 * width)
                                              bitsPerPixel:32];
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
    //   - 32 bits per pixel (the universal X11 visual depth on modern hardware)
    //   - 8 bits per channel in the red/green/blue masks (0xFF each)
    //
    // On little-endian hosts (x86, aarch64) X11 stores each pixel as BGRA in
    // memory, so byte offsets are: [0]=B [1]=G [2]=R [3]=pad.
    // On big-endian hosts the byte order is ARGB, so offsets flip to:
    // [1]=R [2]=G [3]=B.
    //
    // If any condition is not met we fall back to XGetPixel(), which handles
    // all depths and formats correctly at the cost of ~10–20× more overhead.

    BOOL usedFastPath = NO;

    if (xImage->format == ZPixmap &&
        xImage->bits_per_pixel == 32 &&
        (xImage->red_mask   & 0xFF) == 0 &&
        (xImage->green_mask & 0xFF) == 0 &&
        (xImage->blue_mask  & 0xFF) == 0)
    {
        // Determine per-channel byte offsets from the masks, which are
        // guaranteed to be 0x00FF0000 / 0x0000FF00 / 0x000000FF in some order.
        int rShift = 0, gShift = 0, bShift = 0;
        unsigned long rm = xImage->red_mask;
        unsigned long gm = xImage->green_mask;
        unsigned long bm = xImage->blue_mask;
        while (rm > 0xFF) { rm >>= 8; rShift++; }
        while (gm > 0xFF) { gm >>= 8; gShift++; }
        while (bm > 0xFF) { bm >>= 8; bShift++; }

        // Adjust for host byte order: on big-endian hosts the bytes inside
        // each 32-bit word are reversed relative to the mask offsets.
        if (xImage->byte_order == MSBFirst) {
            rShift = 3 - rShift;
            gShift = 3 - gShift;
            bShift = 3 - bShift;
        }

        const unsigned char *src = (const unsigned char *)xImage->data;
        NSUInteger bpl = (NSUInteger)xImage->bytes_per_line;

        for (NSUInteger y = 0; y < height; y++) {
            const unsigned char *row = src + y * bpl;
            unsigned char       *dst = data + y * width * 4;
            for (NSUInteger x = 0; x < width; x++) {
                const unsigned char *px = row + x * 4;
                dst[0] = px[rShift]; // R
                dst[1] = px[gShift]; // G
                dst[2] = px[bShift]; // B
                dst[3] = 0xFF;       // A
                dst += 4;
            }
        }
        usedFastPath = YES;
    }

    if (!usedFastPath) {
        // Fallback: XGetPixel() handles any depth, format, and byte order.
        NSLog(@"GrabImageProcessor: using XGetPixel fallback "
              @"(format=%d bpp=%d byte_order=%d).",
              xImage->format, xImage->bits_per_pixel, xImage->byte_order);
        for (NSUInteger y = 0; y < height; y++) {
            for (NSUInteger x = 0; x < width; x++) {
                unsigned long pixel = XGetPixel(xImage, (int)x, (int)y);
                NSUInteger idx = (y * width + x) * 4;
                data[idx + 0] = (unsigned char)((pixel & xImage->red_mask)   >> 16);
                data[idx + 1] = (unsigned char)((pixel & xImage->green_mask) >>  8);
                data[idx + 2] = (unsigned char)( pixel & xImage->blue_mask);
                data[idx + 3] = 0xFF;
            }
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

+ (NSImage *)captureWindow:(Window)window display:(Display *)display {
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

@end
