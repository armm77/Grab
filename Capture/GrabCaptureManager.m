/*
   Project: Grab
   Module:  GrabCaptureManager

   Copyright (C) 2020-2026 Andres Morales

   This program is free software; you can redistribute it and/or modify
   it under the terms of the GNU General Public License as published by
   the Free Software Foundation; either version 2 of the License, or
   (at your option) any later version.
*/

#import "GrabCaptureManager.h"
#import "GrabCaptureManager+Private.h"
#import "GrabSession.h"
#import "GrabAudioManager.h"
#import "GrabPreferencesManager.h"
#import "GrabResourceManager.h"
#import "GrabAnimationController.h"
#import "GrabImageProcessor.h"
#import "GrabDraw.h"

#import <X11/Xlib.h>
#import <X11/Xutil.h>
#import <X11/extensions/shape.h>
#import <X11/cursorfont.h>
#import <X11/Xcursor/Xcursor.h>
#include <unistd.h>

// Timeout for XGrabPointer event loops: 30 seconds.
// If no ButtonPress arrives within this window, the capture is aborted
// and all X11 resources are released — prevents permanent freeze.
static const NSTimeInterval kGrabPointerTimeoutSeconds = 30.0;

static GrabCaptureManager *_sharedInstance      = nil;
static dispatch_once_t     _sharedInstanceToken = 0;

@interface GrabCaptureManager ()
@property (nonatomic, strong) GrabAnimationController *animationController;
@property (nonatomic, strong) NSTimer   *countdownTimer;
// One-shot timer that fires _doFullScreenCapture after the flash delay.
// Stored so it can be invalidated if the capture is aborted or the app quits.
@property (nonatomic, strong) NSTimer   *pendingCaptureTimer;
@property (nonatomic, assign) NSInteger  currentCountdownFrame;
@property (nonatomic, assign) BOOL       countdownRunning;
@end

#pragma mark - Capture cursor

// Pixels of the capture cursor, converted on the main thread so the capture
// threads never touch AppKit (NSImage/NSBitmapImageRep are not thread-safe in
// GNUstep). Immutable once created; safe to hand to a background thread.
@interface GrabCaptureCursor : NSObject
@property (nonatomic, readonly, nullable) NSData *pixels; // ARGB XcursorPixels
@property (nonatomic, readonly) unsigned int width;
@property (nonatomic, readonly) unsigned int height;
@property (nonatomic, readonly) unsigned int fallbackShape; // XC_* font cursor
@end

@implementation GrabCaptureCursor

- (instancetype)initWithImage:(nullable NSImage *)image
                fallbackShape:(unsigned int)fallbackShape {
    self = [super init];
    if (!self) return nil;
    _fallbackShape = fallbackShape;

    NSBitmapImageRep *rep = nil;
    for (NSImageRep *r in [image representations]) {
        if ([r isKindOfClass:[NSBitmapImageRep class]]) {
            rep = (NSBitmapImageRep *)r;
            break;
        }
    }
    if (!rep && image) {
        NSData *tiff = [image TIFFRepresentation];
        if (tiff) rep = [NSBitmapImageRep imageRepWithData:tiff];
    }
    unsigned int w = (unsigned int)[rep pixelsWide];
    unsigned int h = (unsigned int)[rep pixelsHigh];
    if (!rep || w == 0 || h == 0) return self; // pixels stay nil → fallback

    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)w * h * sizeof(XcursorPixel)];
    XcursorPixel *dst = data.mutableBytes;
    for (unsigned int py = 0; py < h; py++) {
        for (unsigned int px = 0; px < w; px++) {
            NSColor *c = [[rep colorAtX:px y:py]
                            colorUsingColorSpaceName:NSCalibratedRGBColorSpace];
            if (!c) { dst[py * w + px] = 0; continue; }
            unsigned char r = (unsigned char)([c redComponent]   * 255.0 + 0.5);
            unsigned char g = (unsigned char)([c greenComponent] * 255.0 + 0.5);
            unsigned char b = (unsigned char)([c blueComponent]  * 255.0 + 0.5);
            unsigned char a = (unsigned char)([c alphaComponent] * 255.0 + 0.5);
            dst[py * w + px] = ((XcursorPixel)a << 24) | ((XcursorPixel)r << 16) |
                               ((XcursorPixel)g <<  8) |  (XcursorPixel)b;
        }
    }
    _pixels = [data copy];
    _width  = w;
    _height = h;
    return self;
}

// Creates the X cursor on `display`. Pure X11: safe on any thread. Falls back
// to the font cursor when there are no pixels or Xcursor refuses them.
- (Cursor)createOnDisplay:(Display *)display {
    if (_pixels) {
        XcursorImage *ximg = XcursorImageCreate((int)_width, (int)_height);
        if (ximg) {
            ximg->xhot = _width  / 2;
            ximg->yhot = _height / 2;
            memcpy(ximg->pixels, _pixels.bytes, _pixels.length);
            Cursor cursor = XcursorImageLoadCursor(display, ximg);
            XcursorImageDestroy(ximg);
            if (cursor != None) return cursor;
        }
    }
    return XCreateFontCursor(display, _fallbackShape);
}

@end


@implementation GrabCaptureManager

#pragma mark - Singleton

+ (instancetype)sharedManager {
    dispatch_once(&_sharedInstanceToken, ^{
        _sharedInstance = [[self alloc] initPrivate];
    });
    return _sharedInstance;
}

- (instancetype)initPrivate {
    self = [super init];
    if (self) {
        _animationController = [[GrabAnimationController alloc] init];
    }
    return self;
}

- (instancetype)init {
    NSAssert(NO, @"Use +[GrabCaptureManager sharedManager].");
    return nil;
}

#pragma mark - Display helper

- (Display *)_openDisplay {
    const char *displayName = [[[NSProcessInfo processInfo]
                                  environment][@"DISPLAY"] UTF8String];
    Display *display = XOpenDisplay(displayName);
    if (!display) {
        NSLog(@"GrabCaptureManager: could not open X11 display '%s'.",
              displayName ? displayName : "(null)");
    }
    return display;
}

#pragma mark - XGrabPointer with timeout

// Waits for a ButtonPress event on display, blocking at most
// kGrabPointerTimeoutSeconds. Uses select(2) on the X11 file descriptor
// so the thread sleeps in the kernel with 0% CPU while waiting.
//
// Returns YES and fills *eventOut on ButtonPress.
// Returns NO (and logs) on timeout or X11 error — callers must release
// all grabbed resources and abort the capture.
- (BOOL)_waitForButtonPressOnDisplay:(Display *)display
                               event:(XEvent *)eventOut {
    int xfd = ConnectionNumber(display);
    NSTimeInterval deadline = [NSDate timeIntervalSinceReferenceDate]
                              + kGrabPointerTimeoutSeconds;

    while (YES) {
        while (XPending(display)) {
            XNextEvent(display, eventOut);
            if (eventOut->type == ButtonPress) return YES;
        }

        NSTimeInterval remaining = deadline - [NSDate timeIntervalSinceReferenceDate];
        if (remaining <= 0) {
            NSLog(@"GrabCaptureManager: XGrabPointer timed out after %.0f s — aborting.",
                  kGrabPointerTimeoutSeconds);
            return NO;
        }

        fd_set fds;
        FD_ZERO(&fds);
        FD_SET(xfd, &fds);
        struct timeval tv;
        tv.tv_sec  = (long)remaining;
        tv.tv_usec = (long)((remaining - tv.tv_sec) * 1e6);
        // Guard: floating-point precision can produce a slightly negative
        // tv_usec when remaining is very small. select() with a negative
        // tv_usec has undefined behaviour on some kernels.
        if (tv.tv_usec < 0) { tv.tv_sec = 0; tv.tv_usec = 0; }
        int ret = select(xfd + 1, &fds, NULL, NULL, &tv);
        if (ret < 0) {
            NSLog(@"GrabCaptureManager: select() error %d — aborting capture.", errno);
            return NO;
        }
    }
}

#pragma mark - Capture cursor

// Builds the capture cursor chosen in preferences. Main thread only.
// CameraPointer (default) comes from the main bundle and falls back to
// XC_hand2; the other types come from CursorTypes.gorm and fall back to
// XC_left_ptr, so the capture cursor matches the Cursor panel button.
- (GrabCaptureCursor *)_prepareCaptureCursor {
    NSAssert([NSThread isMainThread], @"Build the capture cursor on the main thread.");
    GrabCursorType type = [GrabPreferencesManager sharedManager].cursorType;
    NSString *tiffName  = (type == GrabCursorTypeCameraPointer)
                          ? nil : [GrabPreferencesManager tiffNameForCursorType:type];
    if (!tiffName) {
        NSImage *pointer = [GrabResourceManager sharedManager].cameraPointerImage;
        if (!pointer) NSLog(@"GrabCaptureManager: CameraPointer cursor unavailable, using XC_hand2.");
        return [[GrabCaptureCursor alloc] initWithImage:pointer fallbackShape:XC_hand2];
    }

    NSString *gormPath = [[NSBundle mainBundle] pathForResource:@"CursorTypes" ofType:@"gorm"];
    NSString *tiffPath = [[gormPath stringByAppendingPathComponent:tiffName]
                          stringByAppendingPathExtension:@"tiff"];
    NSImage *image = tiffPath ? [[NSImage alloc] initWithContentsOfFile:tiffPath] : nil;
    if (!image) NSLog(@"GrabCaptureManager: could not load cursor %@, using XC_left_ptr.", tiffName);
    return [[GrabCaptureCursor alloc] initWithImage:image fallbackShape:XC_left_ptr];
}


// Aborts the current capture: releases X11 resources and closes the panel
// on the main thread. Called from background threads on timeout or error.
- (void)_abortCaptureWithDisplay:(Display *)display cursor:(Cursor)cursor {
    XUngrabPointer(display, CurrentTime);
    XFreeCursor(display, cursor);
    XCloseDisplay(display);
    [_animationController performSelectorOnMainThread:@selector(closePanel)
                                          withObject:nil
                                       waitUntilDone:NO];
}

#pragma mark - Capture result

// Stores the captured image, shows it in a result window and plays the
// closing shutter sound. Must run on the main thread: capture threads call it
// via -performSelectorOnMainThread: rather than the libdispatch main queue.
- (void)_presentCapturedImage:(NSImage *)image {
    [[GrabSession sharedSession] setCapturedImage:image];
    [GrabDraw showImage:image];
    [[GrabAudioManager sharedManager] playCloseShutterAsync];
}

#pragma mark - Core resource guard (shared by Screen and Window capture)

// Returns YES if all core assets required by Screen and Window capture are
// loaded. Logs a diagnostic and returns NO otherwise.
- (BOOL)_verifyCoreResourcesForCapture:(NSString *)captureModeName {
    GrabResourceManager *res = [GrabResourceManager sharedManager];
    if ([res loadResources] &&
        res.cameraNormalImage &&
        res.cameraEyeFlashImage &&
        res.cameraEyeImages.count > 0) {
        return YES;
    }
    NSLog(@"GrabCaptureManager: resources not ready for %@ capture.", captureModeName);
    return NO;
}

#pragma mark - Full-screen capture

- (void)captureWindowFromMenuOrigin:(NSPoint)menuOrigin {
    if (![self _verifyCoreResourcesForCapture:@"window"]) return;
    GrabResourceManager *res = [GrabResourceManager sharedManager];
    NSPoint origin = NSEqualPoints(menuOrigin, NSZeroPoint)
                     ? [_animationController _finalPanelOrigin]
                     : menuOrigin;
    [_animationController createPanelWithImage:res.cameraNormalImage
                                        target:self
                                        action:@selector(_activateWindowCursor)
                                   originPoint:origin];
}

- (void)captureFullScreenFromMenuOrigin:(NSPoint)menuOrigin {
    if (![self _verifyCoreResourcesForCapture:@"full-screen"]) return;
    GrabResourceManager *res = [GrabResourceManager sharedManager];
    NSPoint origin = NSEqualPoints(menuOrigin, NSZeroPoint)
                     ? [_animationController _finalPanelOrigin]
                     : menuOrigin;
    [_animationController createPanelWithImage:res.cameraNormalImage
                                        target:self
                                        action:@selector(_activateFullScreenCursor)
                                   originPoint:origin];
}

- (void)_activateFullScreenCursor {
    [_animationController startMotionDrivenEyeAnimation];
    [NSThread detachNewThreadSelector:@selector(_fullScreenCaptureThreadWithCursor:)
                             toTarget:self
                           withObject:[self _prepareCaptureCursor]];
}

- (void)_fullScreenCaptureThreadWithCursor:(GrabCaptureCursor *)captureCursor {
    @autoreleasepool {
        Display *display = [self _openDisplay];
        if (!display) return;

        Window root   = DefaultRootWindow(display);
        Cursor cursor = [captureCursor createOnDisplay:display];

        int grabResult = XGrabPointer(display, root, False,
                                      ButtonPressMask | PointerMotionMask,
                                      GrabModeAsync, GrabModeAsync,
                                      None, cursor, CurrentTime);
        if (grabResult != GrabSuccess) {
            NSLog(@"GrabCaptureManager: XGrabPointer failed (%d) for full-screen.", grabResult);
            [self _abortCaptureWithDisplay:display cursor:cursor];
            return;
        }

        XEvent event;
        if (![self _waitForButtonPressOnDisplay:display event:&event]) {
            [self _abortCaptureWithDisplay:display cursor:cursor];
            return;
        }

        XUngrabPointer(display, CurrentTime);
        XFreeCursor(display, cursor);

        [_animationController performSelectorOnMainThread:@selector(_stopMotionAndShowFlash)
                                              withObject:nil
                                           waitUntilDone:NO];

        [[GrabAudioManager sharedManager] playSound:GrabSoundOpenShutter];
        [NSThread sleepForTimeInterval:0.8];

        [_animationController performSelectorOnMainThread:@selector(closePanel)
                                              withObject:nil
                                           waitUntilDone:YES];

        NSImage *image = [self _captureFullScreenOnDisplay:display];
        XCloseDisplay(display);

        if (!image) {
            NSLog(@"GrabCaptureManager: full-screen capture returned nil image.");
            return;
        }

        [self performSelectorOnMainThread:@selector(_presentCapturedImage:)
                               withObject:image
                            waitUntilDone:YES];
    }
}

// Used by timed-capture flow — bypasses the animation sequence entirely.
- (void)_doFullScreenCapture {
    _pendingCaptureTimer = nil; // fired — clear the reference
    [_animationController closePanel];
    [NSThread detachNewThreadSelector:@selector(_doFullScreenCaptureThread)
                             toTarget:self
                           withObject:nil];
}

- (void)_doFullScreenCaptureThread {
    @autoreleasepool {
        Display *display = [self _openDisplay];
        if (!display) return;

        NSImage *image = [self _captureFullScreenOnDisplay:display];
        XCloseDisplay(display);

        if (!image) {
            NSLog(@"GrabCaptureManager: full-screen capture (timed) returned nil image.");
            return;
        }

        // Wait for OpenShutter to finish before showing the image window.
        [[GrabAudioManager sharedManager] playSound:GrabSoundOpenShutter];

        [self performSelectorOnMainThread:@selector(_presentCapturedImage:)
                               withObject:image
                            waitUntilDone:YES];
    }
}

#pragma mark - Window capture

- (void)_activateWindowCursor {
    [_animationController startMotionDrivenEyeAnimation];
    [NSThread detachNewThreadSelector:@selector(_windowCaptureThreadWithCursor:)
                             toTarget:self
                           withObject:[self _prepareCaptureCursor]];
}

// Shows the capture cursor and waits (up to kGrabPointerTimeoutSeconds) for
// the user to click. On a click, stores in *windowOut the top-level window
// under the pointer (a direct child of root), or None for the root/desktop or
// a window that vanished meanwhile, and returns YES. Returns NO when the
// pointer could not be grabbed or no click arrived; the capture should abort.
// Releases the pointer grab and the cursor in every case.
- (BOOL)_waitForClickedWindow:(Window *)windowOut
                     onDisplay:(Display *)display
                        cursor:(GrabCaptureCursor *)captureCursor {
    Window root   = DefaultRootWindow(display);
    Cursor cursor = [captureCursor createOnDisplay:display];

    int grabResult = XGrabPointer(display, root, False,
                                  ButtonPressMask | PointerMotionMask,
                                  GrabModeAsync, GrabModeAsync,
                                  None, cursor, CurrentTime);
    if (grabResult != GrabSuccess) {
        NSLog(@"GrabCaptureManager: XGrabPointer failed (%d) for window.", grabResult);
        XFreeCursor(display, cursor);
        return NO;
    }

    XEvent event;
    BOOL clicked = [self _waitForButtonPressOnDisplay:display event:&event];
    XUngrabPointer(display, CurrentTime);
    XFreeCursor(display, cursor);
    if (!clicked) return NO;

    // Walk up the window tree until we reach a direct child of root.
    // The clicked window may vanish meanwhile; trap the resulting X error
    // so it falls back to a full-screen capture instead of killing Grab.
    Window targetWindow = event.xbutton.subwindow;
    GrabXErrorTrapBegin(display);
    if (targetWindow != None) {
        Window parent = targetWindow;
        Window rootCheck, parentCheck;
        Window *children  = NULL;
        unsigned int nchildren = 0;
        while (parent != None && parent != root) {
            targetWindow = parent;
            if (!XQueryTree(display, targetWindow,
                            &rootCheck, &parentCheck,
                            &children, &nchildren)) break;
            if (children) XFree(children);
            children = NULL;
            if (parentCheck == root) break;
            parent = parentCheck;
        }
    }
    if (GrabXErrorTrapEnd(display) != Success) {
        NSLog(@"GrabCaptureManager: clicked window vanished; capturing full screen.");
        targetWindow = None;
    }

    *windowOut = targetWindow;
    return YES;
}

// Captures the whole screen.
- (nullable NSImage *)_captureFullScreenOnDisplay:(Display *)display {
    Window root = DefaultRootWindow(display);
    XWindowAttributes gwa;
    XGetWindowAttributes(display, root, &gwa);
    return [GrabImageProcessor captureRect:NSMakeRect(0, 0, gwa.width, gwa.height)
                                   display:display
                                rootWindow:root];
}

// Captures `window`, or the whole screen when it is None.
- (nullable NSImage *)_captureWindow:(Window)window onDisplay:(Display *)display {
    if (window == None) return [self _captureFullScreenOnDisplay:display];
    return [GrabImageProcessor captureWindow:window display:display];
}

- (void)_windowCaptureThreadWithCursor:(GrabCaptureCursor *)captureCursor {
    @autoreleasepool {
        Display *display = [self _openDisplay];
        if (!display) return;

        Window targetWindow = None;
        if (![self _waitForClickedWindow:&targetWindow onDisplay:display cursor:captureCursor]) {
            XCloseDisplay(display);
            [_animationController performSelectorOnMainThread:@selector(closePanel)
                                                  withObject:nil
                                               waitUntilDone:NO];
            return;
        }

        [_animationController performSelectorOnMainThread:@selector(_stopMotionAndShowFlash)
                                              withObject:nil
                                           waitUntilDone:NO];

        [[GrabAudioManager sharedManager] playSound:GrabSoundOpenShutter];
        [NSThread sleepForTimeInterval:0.8];

        [_animationController performSelectorOnMainThread:@selector(closePanel)
                                              withObject:nil
                                           waitUntilDone:YES];

        NSImage *image = [self _captureWindow:targetWindow onDisplay:display];
        XCloseDisplay(display);

        if (!image) {
            NSLog(@"GrabCaptureManager: window capture returned nil image.");
            return;
        }

        [self performSelectorOnMainThread:@selector(_presentCapturedImage:)
                               withObject:image
                            waitUntilDone:YES];
    }
}

#pragma mark - Section capture

- (void)captureScreenSection {
    [NSThread detachNewThreadSelector:@selector(_sectionCaptureThread)
                             toTarget:self
                           withObject:nil];
}

// Lets the user drag a rectangle and captures it. Returns nil when the
// selection is empty (a click without dragging).
- (nullable NSImage *)_captureSectionOnDisplay:(Display *)display {
    Window root = DefaultRootWindow(display);
    NSRect selectedRect = [self _runRubberBandSelectionOnDisplay:display root:root];
    if (selectedRect.size.width <= 0 || selectedRect.size.height <= 0) {
        NSLog(@"GrabCaptureManager: empty selection, nothing captured.");
        return nil;
    }
    return [GrabImageProcessor captureRect:selectedRect display:display rootWindow:root];
}

- (void)_sectionCaptureThread {
    @autoreleasepool {
        Display *display = [self _openDisplay];
        if (!display) return;

        NSImage *image = [self _captureSectionOnDisplay:display];
        XCloseDisplay(display);

        if (!image) {
            NSLog(@"GrabCaptureManager: section capture returned nil image.");
            return;
        }

        // Wait for OpenShutter to finish before showing the image window.
        [[GrabAudioManager sharedManager] playSound:GrabSoundOpenShutter];

        [self performSelectorOnMainThread:@selector(_presentCapturedImage:)
                               withObject:image
                            waitUntilDone:YES];
    }
}

#pragma mark - Synchronous capture (services)

// The services requester reads the pasteboard as soon as the provider method
// returns, so service captures must finish before returning. These run on the
// calling (main) thread, without the icon panel animation, image window or
// sounds, and return the image directly.

- (NSImage *)captureFullScreenNow {
    Display *display = [self _openDisplay];
    if (!display) return nil;
    NSImage *image = [self _captureFullScreenOnDisplay:display];
    XCloseDisplay(display);
    return image;
}

- (NSImage *)captureScreenSectionNow {
    Display *display = [self _openDisplay];
    if (!display) return nil;
    NSImage *image = [self _captureSectionOnDisplay:display];
    XCloseDisplay(display);
    return image;
}

- (NSImage *)captureWindowNow {
    if (![[GrabResourceManager sharedManager] loadResources]) {
        NSLog(@"GrabCaptureManager: resources not ready for window capture.");
    }
    Display *display = [self _openDisplay];
    if (!display) return nil;
    NSImage *image = nil;
    Window targetWindow = None;
    GrabCaptureCursor *captureCursor = [self _prepareCaptureCursor];
    if ([self _waitForClickedWindow:&targetWindow onDisplay:display cursor:captureCursor]) {
        image = [self _captureWindow:targetWindow onDisplay:display];
    }
    XCloseDisplay(display);
    return image;
}

// ── SelectCursor bitmap (16×16, inverted-L shape) ────────────────────────────
// Matches SelectCursor.tiff of the original NeXT/OpenStep Grab; the cursor is
// built from these bits, so the TIFF itself is not shipped.
// Format: LSB-first (X11 standard), 2 bytes per row, 16 pixels wide.
// Hotspot at (0, 0) — the top-left corner of the L.
static char _selectCursorBits[] = {
    0xff, 0xff,  // row  0: full horizontal arm
    0x01, 0x00,  // row  1: vertical arm (col 0 only)
    0x01, 0x00,  // row  2
    0x01, 0x00,  // row  3
    0x01, 0x00,  // row  4
    0x01, 0x00,  // row  5
    0x01, 0x00,  // row  6
    0x01, 0x00,  // row  7
    0x01, 0x00,  // row  8
    0x01, 0x00,  // row  9
    0x01, 0x00,  // row 10
    0x01, 0x00,  // row 11
    0x01, 0x00,  // row 12
    0x01, 0x00,  // row 13
    0x01, 0x00,  // row 14
    0x01, 0x00   // row 15
};

// The rubber band and the coordinate label are small override-redirect
// windows, not drawings on the root window. The X server keeps whatever is
// under them intact and up to date (windows that redraw constantly, such as
// TimeMon, stay correct), and there is nothing to erase afterwards. The frame
// sits just outside the selected area, so it never ends up in the capture.

typedef struct {
    Window edges[4];       // top, bottom, left, right
    Window label;
    GC     gcPixmap;       // for the label image (screen depth)
    GC     gcMask;         // for the label shape (depth 1)
    BOOL   shaped;         // SHAPE extension available
    int    labelX, labelY, labelW, labelH;
    BOOL   labelMapped;
} GrabSelectionOverlay;

static Window _overlayWindow(Display *dpy, Window root, unsigned long pixel)
{
    XSetWindowAttributes a;
    memset(&a, 0, sizeof(a));
    a.override_redirect = True;
    a.background_pixel  = pixel;
    a.save_under        = True;
    return XCreateWindow(dpy, root, 0, 0, 1, 1, 0, CopyFromParent,
                         InputOutput, CopyFromParent,
                         CWOverrideRedirect | CWBackPixel | CWSaveUnder, &a);
}

static void _overlayCreate(Display *dpy, Window root, GrabSelectionOverlay *o)
{
    int screen = DefaultScreen(dpy);
    memset(o, 0, sizeof(*o));
    for (int i = 0; i < 4; i++)
        o->edges[i] = _overlayWindow(dpy, root, BlackPixel(dpy, screen));
    o->label = _overlayWindow(dpy, root, WhitePixel(dpy, screen));

    int eventBase, errorBase;
    o->shaped = XShapeQueryExtension(dpy, &eventBase, &errorBase);

    o->gcPixmap = XCreateGC(dpy, root, 0, NULL);
    Pixmap one = XCreatePixmap(dpy, root, 1, 1, 1);
    o->gcMask = XCreateGC(dpy, one, 0, NULL);
    XFreePixmap(dpy, one);
}

static void _overlayDestroy(Display *dpy, GrabSelectionOverlay *o)
{
    for (int i = 0; i < 4; i++) XDestroyWindow(dpy, o->edges[i]);
    XDestroyWindow(dpy, o->label);
    XFreeGC(dpy, o->gcPixmap);
    XFreeGC(dpy, o->gcMask);
}

// Shows a 1-pixel frame around (x, y, w, h), outside it.
static void _overlayShowFrame(Display *dpy, GrabSelectionOverlay *o,
                              int x, int y, int w, int h)
{
    if (w <= 0 || h <= 0) {
        for (int i = 0; i < 4; i++) XUnmapWindow(dpy, o->edges[i]);
        return;
    }
    XMoveResizeWindow(dpy, o->edges[0], x - 1, y - 1, (unsigned)w + 2, 1);
    XMoveResizeWindow(dpy, o->edges[1], x - 1, y + h, (unsigned)w + 2, 1);
    XMoveResizeWindow(dpy, o->edges[2], x - 1, y,     1, (unsigned)h);
    XMoveResizeWindow(dpy, o->edges[3], x + w, y,     1, (unsigned)h);
    for (int i = 0; i < 4; i++) XMapRaised(dpy, o->edges[i]);
}

// Shows `text` to the lower left of (mx, my): black text with a white
// shadow, the window shaped to the glyphs so nothing else is covered.
static void _overlayShowLabel(Display *dpy, Window root, XFontStruct *font,
                              GrabSelectionOverlay *o, int mx, int my,
                              const char *text)
{
    if (!font) return;
    int screen = DefaultScreen(dpy);
    int len    = (int)strlen(text);
    int textW  = XTextWidth(font, text, len);
    int ascent = font->ascent;
    int w = textW + 1, h = ascent + font->descent + 1;  // +1 for the shadow

    Pixmap image = XCreatePixmap(dpy, root, (unsigned)w, (unsigned)h,
                                 (unsigned)DefaultDepth(dpy, screen));
    XSetFont(dpy, o->gcPixmap, font->fid);
    XSetForeground(dpy, o->gcPixmap, WhitePixel(dpy, screen));
    XFillRectangle(dpy, image, o->gcPixmap, 0, 0, (unsigned)w, (unsigned)h);
    XSetForeground(dpy, o->gcPixmap, BlackPixel(dpy, screen));
    XDrawString(dpy, image, o->gcPixmap, 0, ascent, text, len);

    if (o->shaped) {
        Pixmap mask = XCreatePixmap(dpy, root, (unsigned)w, (unsigned)h, 1);
        XSetFont(dpy, o->gcMask, font->fid);
        XSetForeground(dpy, o->gcMask, 0);
        XFillRectangle(dpy, mask, o->gcMask, 0, 0, (unsigned)w, (unsigned)h);
        XSetForeground(dpy, o->gcMask, 1);
        XDrawString(dpy, mask, o->gcMask, 0, ascent, text, len);
        XDrawString(dpy, mask, o->gcMask, 1, ascent + 1, text, len);
        XShapeCombineMask(dpy, o->label, ShapeBounding, 0, 0, mask, ShapeSet);
        XFreePixmap(dpy, mask);
    }

    o->labelX = mx - textW - 4;
    o->labelY = my + 2;
    o->labelW = w;
    o->labelH = h;
    XSetWindowBackgroundPixmap(dpy, o->label, image);
    XFreePixmap(dpy, image);   // the window keeps its own reference
    XMoveResizeWindow(dpy, o->label, o->labelX, o->labelY,
                      (unsigned)w, (unsigned)h);
    XClearWindow(dpy, o->label);
    XMapRaised(dpy, o->label);
    o->labelMapped = YES;
}

- (NSRect)_runRubberBandSelectionOnDisplay:(Display *)display root:(Window)root {
    // Let the GNUstep menu close before the selection starts.
    usleep(150000);
    XSync(display, False);

    Pixmap srcPm  = XCreateBitmapFromData(display, root, _selectCursorBits, 16, 16);
    Pixmap maskPm = XCreateBitmapFromData(display, root, _selectCursorBits, 16, 16);
    XColor black = {0};
    Cursor selectCursor = XCreatePixmapCursor(display, srcPm, maskPm,
                                               &black, &black, 0, 0);
    XFreePixmap(display, srcPm);
    XFreePixmap(display, maskPm);

    XFontStruct *font = XLoadQueryFont(display, "fixed");
    if (!font) font = XLoadQueryFont(display, "*");

    int grabmask = ButtonMotionMask | ButtonPressMask | ButtonReleaseMask
                 | PointerMotionMask;

    // XGrabPointer failure is checked to avoid blocking on XNextEvent with no
    // active grab.
    int grabResult = XGrabPointer(display, root, False, grabmask,
                                  GrabModeAsync, GrabModeAsync,
                                  root, selectCursor, CurrentTime);
    if (grabResult != GrabSuccess) {
        NSLog(@"GrabCaptureManager: XGrabPointer failed (%d) for selection.", grabResult);
        if (font) XFreeFont(display, font);
        XFreeCursor(display, selectCursor);
        return NSZeroRect;
    }

    // As in the original OpenStep Grab, the selection cannot be cancelled:
    // pressing a button starts it and releasing the button captures it.
    GrabSelectionOverlay overlay;
    _overlayCreate(display, root, &overlay);

    int rx = 0, ry = 0;
    int rect_x = 0, rect_y = 0, rect_w = 0, rect_h = 0;
    int btnPressed = 0, done = 0;
    char text[32];

    XEvent ev;
    while (!done) {
        XNextEvent(display, &ev);

        if (ev.type == MotionNotify) {
            while (XPending(display)) {
                XEvent next;
                XPeekEvent(display, &next);
                if (next.type != MotionNotify) break;
                XNextEvent(display, &ev);
            }
        }

        switch (ev.type) {

            case ButtonPress:
                if (btnPressed) break; // another button while dragging
                btnPressed = 1;
                rx = ev.xbutton.x_root;
                ry = ev.xbutton.y_root;
                rect_x = rx; rect_y = ry;
                rect_w = 0;  rect_h = 0;
                XChangeActivePointerGrab(display, grabmask, None, CurrentTime);
                break;

            case MotionNotify: {
                int mx = ev.xmotion.x_root;
                int my = ev.xmotion.y_root;

                if (btnPressed) {
                    rect_x = (rx < mx) ? rx : mx;
                    rect_y = (ry < my) ? ry : my;
                    rect_w = abs(mx - rx);
                    rect_h = abs(my - ry);
                    _overlayShowFrame(display, &overlay, rect_x, rect_y, rect_w, rect_h);
                    snprintf(text, sizeof(text), "%d, %d", rect_w, rect_h);
                } else {
                    snprintf(text, sizeof(text), "%d, %d", mx, my);
                }
                _overlayShowLabel(display, root, font, &overlay, mx, my, text);
                XFlush(display);
                break;
            }

            case ButtonRelease:
                if (btnPressed) done = 1;
                break;

            default:
                break;
        }
    }

    // The label can lie inside the selection (dragging up or left). Once it
    // is gone, give the windows under it a moment to repaint before capture.
    BOOL labelInside = overlay.labelMapped &&
        NSIntersectsRect(NSMakeRect(overlay.labelX, overlay.labelY,
                                    overlay.labelW, overlay.labelH),
                         NSMakeRect(rect_x, rect_y, rect_w, rect_h));
    _overlayDestroy(display, &overlay);
    XUngrabPointer(display,  CurrentTime);
    XSync(display, False);
    if (labelInside) usleep(100000);

    if (font) XFreeFont(display, font);
    XFreeCursor(display, selectCursor);

    if (rect_w <= 0 || rect_h <= 0) return NSZeroRect;
    return NSMakeRect(rect_x, rect_y, rect_w, rect_h);
}

#pragma mark - Timed capture

- (void)cancelPendingCapture {
    [_countdownTimer invalidate];
    _countdownTimer = nil;
    [_pendingCaptureTimer invalidate];
    _pendingCaptureTimer = nil;
    _countdownRunning = NO;
    [_animationController closePanel];
}

- (void)startTimedCaptureFromMenuOrigin:(NSPoint)menuOrigin {
    GrabResourceManager *res = [GrabResourceManager sharedManager];
    if (![res loadResources] || !res.piePiecesImage || !res.cameraWatchImage) {
        NSLog(@"GrabCaptureManager: resources not ready for timed capture.");
        return;
    }
    [_countdownTimer invalidate];
    _countdownTimer = nil;
    [_pendingCaptureTimer invalidate];
    _pendingCaptureTimer = nil;
    _countdownRunning = NO;
    _currentCountdownFrame = 0;

    // NSZeroPoint means the call came from services (no menu click origin).
    // In that case skip the fly-in animation and show the panel at its
    // final corner position directly.
    BOOL animated = !NSEqualPoints(menuOrigin, NSZeroPoint);
    if (animated) {
        [_animationController createPanelWithImage:res.cameraWatchImage
                                            target:self
                                            action:@selector(_userStartedCountdown)
                                       originPoint:menuOrigin];
    } else {
        [_animationController createPanelWithImage:res.cameraWatchImage
                                            target:self
                                            action:@selector(_userStartedCountdown)
                                       originPoint:[_animationController _finalPanelOrigin]];
    }
    [_animationController showWatchIcon];
}

- (void)_userStartedCountdown {
    if (_countdownRunning) return;
    _countdownRunning = YES;
    _currentCountdownFrame = 0;
    _countdownTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                       target:self
                                                     selector:@selector(_countdownTick)
                                                     userInfo:nil
                                                      repeats:YES];
}

- (void)_countdownTick {
    NSInteger totalFrames = [GrabPreferencesManager sharedManager].timerDuration;
    if (_currentCountdownFrame >= totalFrames) {
        [_countdownTimer invalidate];
        _countdownTimer = nil;
        _countdownRunning = NO;

        // Play TimerDone on a background thread — playSound: blocks for the
        // sound duration and would freeze the UI if called from this timer.
        // OpenShutter is played by _doFullScreenCaptureThread at the moment
        // of capture, not here.
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            [[GrabAudioManager sharedManager] playSound:GrabSoundTimerDone];
        });

        [_animationController showWatchFlashThenClose];

        [_pendingCaptureTimer invalidate];
        _pendingCaptureTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                                target:self
                                                              selector:@selector(_doFullScreenCapture)
                                                              userInfo:nil
                                                               repeats:NO];
        return;
    }
    [_animationController updatePieFrame:_currentCountdownFrame];
    _currentCountdownFrame++;
}

@end
