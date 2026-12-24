/*
   Project: Grab
   Module:  GrabAnimationController

   Copyright (C) 2020-2026 Andres Morales

   This program is free software; you can redistribute it and/or modify
   it under the terms of the GNU General Public License as published by
   the Free Software Foundation; either version 2 of the License, or
   (at your option) any later version.
*/


#import "GrabAnimationController.h"
#import "GrabResourceManager.h"

static const CGFloat kPanelSize = 64.0;

// PiePieces.tiff: 10 pie pieces of 17×17 px side by side (170×17).
static const NSInteger kPieFrameCount = 10;
static const CGFloat   kPiePieceSize  = 17.0;

// Travel animation constants
static const NSTimeInterval kTravelDuration     = 0.2;    // seconds — linear slide
static const NSTimeInterval kTravelTickInterval = 0.016;  // ~60 fps

@interface GrabAnimationController ()
@property (nonatomic, strong) NSPanel  *iconPanel;
@property (nonatomic, strong) NSButton *iconButton;
@property (nonatomic, strong) NSTimer  *motionTimer;
@property (nonatomic, strong) NSTimer  *flashTimer;
@property (nonatomic, strong) NSTimer  *travelTimer;
@property (nonatomic, assign) NSInteger currentEyeFrame;
@property (nonatomic, assign) NSPoint   lastMousePosition;
// Travel animation state
@property (nonatomic, assign) NSPoint   travelOrigin;
@property (nonatomic, assign) NSPoint   travelDestination;
@property (nonatomic, assign) NSTimeInterval travelStartTime;
@property (nonatomic, weak)   id        pendingTarget;
@property (nonatomic, assign) SEL       pendingAction;
@end

@implementation GrabAnimationController

/// Returns the destination point (bottom-left of the panel at its final position).
- (NSPoint)finalPanelOrigin {
    NSRect screenFrame = [[NSScreen mainScreen] visibleFrame];
    return NSMakePoint(
        screenFrame.origin.x + screenFrame.size.width  - kPanelSize - 3,
        screenFrame.origin.y + screenFrame.size.height - kPanelSize);
}

- (void)createPanelWithImage:(NSImage *)image
                      target:(id)target
                      action:(SEL)action
                 originPoint:(NSPoint)origin {
    [self closePanel];

    // Create panel at origin point.
    NSRect startFrame = NSMakeRect(origin.x - kPanelSize / 2.0,
                                   origin.y - kPanelSize / 2.0,
                                   kPanelSize, kPanelSize);

    NSPanel *panel = [[NSPanel alloc] initWithContentRect:startFrame
                                                styleMask:NSWindowStyleMaskBorderless
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
    // The camera stays on screen while the user works in other applications,
    // until it is clicked, as in the original Grab (panels hide by default).
    [panel setHidesOnDeactivate:NO];
    [panel makeKeyAndOrderFront:nil];
    [panel setLevel:NSStatusWindowLevel];
    // The capture commands are disabled while the camera waits.
    [[NSApp mainMenu] update];

    NSButton *button = [[NSButton alloc]
        initWithFrame:NSMakeRect(0, 0, kPanelSize, kPanelSize)];
    [button setBordered:NO];
    [button setImage:image];
    // Target/action assigned after travel completes.
    [[panel contentView] addSubview:button];

    _iconPanel         = panel;
    _iconButton        = button;
    _pendingTarget     = target;
    _pendingAction     = action;
    _travelOrigin      = startFrame.origin;
    _travelDestination = [self finalPanelOrigin];
    _travelStartTime   = [NSDate timeIntervalSinceReferenceDate];

    // Start travel timer on main thread.
    [_travelTimer invalidate];
    _travelTimer = [NSTimer scheduledTimerWithTimeInterval:kTravelTickInterval
                                                    target:self
                                                  selector:@selector(_travelTick)
                                                  userInfo:nil
                                                   repeats:YES];
}

/// Linear interpolation — constant speed, no easing.
static CGFloat linearstep(CGFloat t) {
    if (t <= 0.0) return 0.0;
    if (t >= 1.0) return 1.0;
    return t;
}

- (void)_travelTick {
    if (!_iconPanel) { [_travelTimer invalidate]; _travelTimer = nil; return; }

    NSTimeInterval elapsed = [NSDate timeIntervalSinceReferenceDate] - _travelStartTime;
    CGFloat t = linearstep((CGFloat)(elapsed / kTravelDuration));

    CGFloat x = _travelOrigin.x + (_travelDestination.x - _travelOrigin.x) * t;
    CGFloat y = _travelOrigin.y + (_travelDestination.y - _travelOrigin.y) * t;
    [_iconPanel setFrameOrigin:NSMakePoint(x, y)];

    if (t >= 1.0) {
        // Travel complete — snap to exact destination and activate button.
        [_iconPanel setFrameOrigin:_travelDestination];
        [_travelTimer invalidate];
        _travelTimer = nil;
        [_iconButton setTarget:_pendingTarget];
        [_iconButton setAction:_pendingAction];
        _pendingTarget = nil;
        _pendingAction = NULL;
    }
}

- (BOOL)isPanelShown {
    return _iconPanel != nil;
}

- (void)closePanel {
    [_travelTimer invalidate];
    _travelTimer = nil;

    [_motionTimer invalidate];
    _motionTimer = nil;

    [_flashTimer invalidate];
    _flashTimer = nil;

    [_iconPanel close];
    _iconPanel       = nil;
    _iconButton      = nil;
    _currentEyeFrame = 0;
    _pendingTarget   = nil;
    _pendingAction   = NULL;
    [[NSApp mainMenu] update];
}

// ── Motion-driven eye animation ───────────────────────────────────────────────

- (void)startMotionDrivenEyeAnimation {
    GrabResourceManager *res = [GrabResourceManager sharedManager];
    if (res.cameraEyeImages.count == 0) return;

    _currentEyeFrame   = 0;
    _lastMousePosition = [NSEvent mouseLocation];
    [_iconButton setImage:res.cameraEyeImages[0]];

    [_motionTimer invalidate];
    // 231 ms per frame (~4.3 fps); a frame only advances if the mouse moved.
    _motionTimer = [NSTimer scheduledTimerWithTimeInterval:0.231
                                                    target:self
                                                  selector:@selector(_motionTick)
                                                  userInfo:nil
                                                   repeats:YES];
}

- (void)stopMotionDrivenEyeAnimation:(BOOL)showFlash {
    [_motionTimer invalidate];
    _motionTimer = nil;
    if (showFlash) {
        NSImage *flash = [GrabResourceManager sharedManager].cameraEyeFlashImage;
        if (flash) [_iconButton setImage:flash];
    }
}

// Called via -performSelectorOnMainThread: from GrabCaptureManager threads.
- (void)_stopMotionAndShowFlash {
    [self stopMotionDrivenEyeAnimation:YES];
}

- (void)_motionTick {
    if (!_iconPanel) return;

    NSPoint mouse = [NSEvent mouseLocation];
    CGFloat dx = mouse.x - _lastMousePosition.x;
    CGFloat dy = mouse.y - _lastMousePosition.y;
    if ((dx * dx + dy * dy) >= 0.25) {
        NSArray *frames = [GrabResourceManager sharedManager].cameraEyeImages;
        if (frames.count > 0) {
            _currentEyeFrame = (_currentEyeFrame + 1) % (NSInteger)frames.count;
            [_iconButton setImage:frames[_currentEyeFrame]];
        }
        _lastMousePosition = mouse;
    }
}

// ── Countdown pie animation ───────────────────────────────────────────────────

- (void)showWatchIcon {
    [self _drawWatchWithPieFrameIndex:-1];
}

- (void)updatePieForTick:(NSInteger)tick ofTicks:(NSInteger)ticks {
    if (ticks <= 0) return;
    // Spread the pie pieces over the whole countdown: the last tick always
    // shows the full pie. With 10 ticks, tick n shows piece n.
    NSInteger frame = (tick + 1) * kPieFrameCount / ticks - 1;
    frame = MAX(-1, MIN(frame, kPieFrameCount - 1));
    [self _drawWatchWithPieFrameIndex:frame];
}

- (void)showWatchFlashThenClose {
    // Already composited on the background tile by GrabResourceManager.
    NSImage *flash = [GrabResourceManager sharedManager].cameraWatchFlashImage;
    if (flash) [_iconButton setImage:flash];

    // Keep a strong reference to the timer so closePanel can invalidate it
    // if the capture is aborted before the 1 s delay expires.
    [_flashTimer invalidate];
    _flashTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                   target:self
                                                 selector:@selector(closePanel)
                                                 userInfo:nil
                                                  repeats:NO];
}

// Shows the watch icon with pie piece `frameIndex` (0–9) drawn on its dial,
// or the bare watch when frameIndex is negative.
- (void)_drawWatchWithPieFrameIndex:(NSInteger)frameIndex {
    GrabResourceManager *res = [GrabResourceManager sharedManager];
    // Already composited on the background tile by GrabResourceManager.
    NSImage *watch = res.cameraWatchImage;
    if (!watch) return;

    NSImage *pieces = res.piePiecesImage;
    if (frameIndex < 0 || frameIndex >= kPieFrameCount || !pieces) {
        [_iconButton setImage:watch];
        return;
    }

    NSImage *composite = [[NSImage alloc]
        initWithSize:NSMakeSize(kPanelSize, kPanelSize)];
    [composite lockFocus];
    [watch drawInRect:NSMakeRect(0, 0, kPanelSize, kPanelSize)
             fromRect:NSZeroRect
            operation:NSCompositeSourceOver
             fraction:1.0];
    [pieces drawInRect:NSMakeRect(41, 40, kPiePieceSize, kPiePieceSize)
              fromRect:NSMakeRect(frameIndex * kPiePieceSize, 0,
                                  kPiePieceSize, kPiePieceSize)
             operation:NSCompositeSourceOver
              fraction:1.0];
    [composite unlockFocus];
    [_iconButton setImage:composite];
}

@end
