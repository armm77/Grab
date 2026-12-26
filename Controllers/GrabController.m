/*
   Project: Grab
   Module:  GrabController

   Copyright (C) 2020-2026 Andres Morales

   This program is free software; you can redistribute it and/or modify
   it under the terms of the GNU General Public License as published by
   the Free Software Foundation; either version 2 of the License, or
   (at your option) any later version.
*/

#import "GrabController.h"
#import <stdlib.h>
#import <objc/runtime.h>
#import "GrabSession.h"
#import "GrabPreferencesManager.h"
#import "GrabResourceManager.h"
#import "GrabCaptureManager.h"
#import "GrabDraw.h"
#import "GrabImageWindow.h"

@interface GrabController ()
@property (nonatomic, strong) id helpPanel;
@property (nonatomic, strong) id infoPanel;
@property (nonatomic, strong) id inspectorPanel;
@property (nonatomic, strong) NSPanel  *cursorPanel;
@property (nonatomic, strong) NSMatrix *cursorMatrix;
@property (nonatomic, weak)   IBOutlet NSTextField *verField;
@property (nonatomic, weak)   IBOutlet NSTextField *copyrightField;
@property (nonatomic, weak)   IBOutlet NSTextView  *helpText;
@end

@implementation GrabController

// ── NSApplicationDelegate lifecycle ───────────────────────────────────────────

/// Called after the NIB is loaded and all outlets are connected.
/// This is the earliest safe point to update the audio menu title.
- (void)awakeFromNib {
    [self _updateAudioMenuTitle];

    // awakeFromNib runs again for every panel nib loaded with self as owner;
    // register for main-window changes only the first time.
    static BOOL observing = NO;
    if (!observing) {
        observing = YES;
        [[NSNotificationCenter defaultCenter]
            addObserver:self
               selector:@selector(_mainWindowDidChange:)
                   name:NSWindowDidBecomeMainNotification
                 object:nil];
    }
}

- (void)applicationWillFinishLaunching:(NSNotification *)notification {
    // Inject DISPLAY if not set (for Workspace double-click launch).
    NSString *display = [[NSUserDefaults standardUserDefaults]
                            stringForKey:@"GSDisplayName"];
    if (!display || display.length == 0) display = @":0";
    NSDictionary *env = [[NSProcessInfo processInfo] environment];
    if (!env[@"DISPLAY"]) {
        setenv("DISPLAY", [display UTF8String], 0);
        NSLog(@"GrabController: injected DISPLAY=%@", display);
    }
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    // Register Grab as a services provider. Grab's services are static (they
    // are declared in Info-gnustep.plist), so there is no need to call
    // NSUpdateDynamicServices() here: it runs make_services and blocks launch
    // for ~100 ms. The build runs make_services, and Workspace runs it at login.
    [NSApp setServicesProvider:self];
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    [[GrabCaptureManager sharedManager] cancelPendingCapture];
    [[GrabPreferencesManager sharedManager] synchronize];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    return NO;
}

// ── IBActions: Audio ──────────────────────────────────────────────────────────

- (IBAction)toggleAudio:(id)sender {
    GrabPreferencesManager *prefs = [GrabPreferencesManager sharedManager];
    prefs.audioEnabled = !prefs.audioEnabled;
    [prefs synchronize];
    [self _updateAudioMenuTitle];
}

// ── IBActions: Capture ────────────────────────────────────────────────────────

- (IBAction)captureWindow:(id)sender {
    [[GrabCaptureManager sharedManager] captureWindowFromMenuOrigin:[NSEvent mouseLocation]];
}

- (IBAction)captureFullScreen:(id)sender {
    [[GrabCaptureManager sharedManager] captureFullScreenFromMenuOrigin:[NSEvent mouseLocation]];
}

- (IBAction)captureScreenSection:(id)sender {
    [[GrabCaptureManager sharedManager] captureScreenSection];
}

- (IBAction)startTimedCapture:(id)sender {
    [[GrabCaptureManager sharedManager] startTimedCaptureFromMenuOrigin:[NSEvent mouseLocation]];
}
// ── IBActions: Image operations ───────────────────────────────────────────────

- (IBAction)printImage:(id)sender {
    NSImage *image = [self _activeImage];
    if (!image) return;
    NSImageView *view = [[NSImageView alloc]
        initWithFrame:NSMakeRect(0, 0, image.size.width, image.size.height)];
    [view setImage:image];
    [[NSPrintOperation printOperationWithView:view] runOperation];
}

- (IBAction)copyImage:(id)sender {
    [self _writeImage:[self _activeImage]
         toPasteboard:[NSPasteboard generalPasteboard]];
}

// Writes `image` as TIFF to `pb`, used by Copy and by the services.
// Returns NO, leaving `pb` untouched, when there is no image or it has no
// TIFF representation.
- (BOOL)_writeImage:(nullable NSImage *)image toPasteboard:(NSPasteboard *)pb {
    NSData *tiff = [image TIFFRepresentation];
    if (!tiff) return NO;
    [pb declareTypes:@[NSPasteboardTypeTIFF] owner:nil];
    [pb setData:tiff forType:NSPasteboardTypeTIFF];
    return YES;
}

- (IBAction)saveImage:(id)sender {
    // Saving through the window marks it as saved, so closing it won't ask.
    GrabImageWindow *window = [self _activeImageWindow];
    if (window) {
        [window saveImage];
    } else {
        [self saveImageAs:sender];
    }
}

- (IBAction)saveImageAs:(id)sender {
    GrabImageWindow *window = [self _activeImageWindow];
    if (window) {
        [window saveImageAs];
    } else {
        [GrabDraw saveImageToDisk:[self _activeImage]
                    suggestedName:NSLocalizedString(@"Untitled", @"Name proposed to save an image")];
    }
}

// Document > Close. The menu item sends -close: to the first responder and no
// window answers to it, so it arrives here, at the application delegate.
- (IBAction)close:(id)sender {
    [[self _activeImageWindow] performClose:sender];
}

// ── IBActions: Panels ─────────────────────────────────────────────────────────

- (IBAction)showHelpPanel:(id)sender {
    if (!_helpPanel) {
        if (![NSBundle loadNibNamed:@"HelpPanel" owner:self]) return;
        NSString *rtfPath = [[NSBundle mainBundle]
                                pathForResource:@"HelpPanel" ofType:@"rtf"];
        NSData *rtfData = [NSData dataWithContentsOfFile:rtfPath];
        if (rtfData && _helpText)
            [_helpText replaceCharactersInRange:NSMakeRange(0, 0) withRTF:rtfData];
        [self _showWindowFirstTime:_helpPanel autosaveName:@"GrabHelpPanel"];
        return;
    }
    [_helpPanel makeKeyAndOrderFront:nil];
}

- (IBAction)showInfoPanel:(id)sender {
    if (!_infoPanel) {
        //NSString *plist = [[NSBundle mainBundle]
        //                      pathForResource:@"GrabInfo" ofType:@"plist"];
        //NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:plist];
	NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
        if (!info) {
            NSLog(@"GrabController: bundle info dictionary unavailable.");
            info = @{};
        }
        if (![NSBundle loadNibNamed:@"InfoPanel" owner:self]) return;
        NSString *release = info[@"ApplicationRelease"] ?: @"—";
        [_verField       setStringValue:[NSString stringWithFormat:@"Release %@", release]];
        [_copyrightField setStringValue:info[@"Copyright"] ?: @""];
        [self _showWindowFirstTime:_infoPanel autosaveName:@"GrabInfoPanel"];
        return;
    }
    [_infoPanel makeKeyAndOrderFront:nil];
}

- (IBAction)showInspectorPanel:(id)sender {
    if (!_inspectorPanel) {
        if (![NSBundle loadNibNamed:@"InspectorPanel" owner:self]) return;
        [self _refreshInspectorFields];
        [self _showWindowFirstTime:_inspectorPanel autosaveName:@"GrabInspectorPanel"];
        return;
    }
    [self _refreshInspectorFields];
    [_inspectorPanel makeKeyAndOrderFront:nil];
}

- (IBAction)showCursorPanel:(id)sender {
    if (!_cursorPanel) {
        [self _createCursorPanel];
        [self _syncCursorMatrixSelection];
        [self _showWindowFirstTime:_cursorPanel autosaveName:@"GrabCursorPanel"];
        return;
    }
    [self _syncCursorMatrixSelection];
    [_cursorPanel makeKeyAndOrderFront:nil];
}

- (IBAction)changeCursor:(id)sender {
    NSMatrix *matrix = (NSMatrix *)sender;
    GrabCursorType selected = (GrabCursorType)[[matrix selectedCell] tag];
    [GrabPreferencesManager sharedManager].cursorType = selected;
    [[GrabPreferencesManager sharedManager] synchronize];
}

// ── Private cursor-panel helpers ─────────────────────────────────────────────
//
// Layout: 2 rows × 5 columns. Fixed panel size: 209 × 74 px.
// Row 0: [empty/default], Arrow, Ibeam, Wait, Help
// Row 1: Copy, Link, Generic, Place, Pointer
//
// The empty cell (tag=GrabCursorTypeCameraPointer=0) is top-left.
// Selecting it restores the default CameraPointer.tiff from the main bundle.
// Each cell's image comes from +[GrabPreferencesManager tiffNameForCursorType:].

static const GrabCursorType kCursorLayout[2][5] = {
    { GrabCursorTypeCameraPointer,  // empty = default
      GrabCursorTypeArrowCursor,
      GrabCursorTypeIbeamCursor,
      GrabCursorTypeWaitCursor,
      GrabCursorTypeHelpCursor },
    { GrabCursorTypeCopyCursor,
      GrabCursorTypeLinkCursor,
      GrabCursorTypeGenericCursor,
      GrabCursorTypePlaceCursor,
      GrabCursorTypePointerCursor },
};

/// Builds the Choose Cursor panel entirely in code.
/// Fixed size 209×74, 2 rows × 5 columns of compact flat radio cells (33×24).
- (void)_createCursorPanel {
    const NSInteger rows = 2, cols = 5;
    const CGFloat cellW = 33.0, cellH = 24.0;
    // Panel content area derived from fixed total size 209×74.
    // Title bar in GNUstep is ~22px, so content height = 74 - 22 = 52.
    // We center the matrix (2×24=48) with 2px padding top/bottom.
    const CGFloat panelW = 209.0, panelH = 74.0;
    const CGFloat matW   = cols * cellW;  // 165
    const CGFloat matH   = rows * cellH; // 48

    // ── Panel ────────────────────────────────────────────────────────────────
    NSPanel *panel = [[NSPanel alloc]
        initWithContentRect:NSMakeRect(0, 0, panelW, panelH)
                  styleMask:NSTitledWindowMask | NSClosableWindowMask
                    backing:NSBackingStoreBuffered
                      defer:NO];
    [panel setTitle:NSLocalizedString(@"Choose Cursor", @"Panel title")];
    [panel setFloatingPanel:YES];
    [panel setBecomesKeyOnlyIfNeeded:YES];

    // ── Prototype cell — flat, no bezel, border visible only when selected ───
    NSButtonCell *proto = [[NSButtonCell alloc] init];
    [proto setButtonType:NSPushOnPushOffButton];
    [proto setImagePosition:NSImageOnly];
    [proto setTitle:@""];
    [proto setBordered:YES];
    [proto setBezelStyle:NSNeXTBezelStyle];
    [proto setShowsStateBy:NSContentsCellMask | NSChangeBackgroundCellMask];
    [proto setHighlightsBy:NSContentsCellMask | NSChangeBackgroundCellMask];
    [proto setFocusRingType:NSFocusRingTypeNone];

    // ── NSMatrix in radio mode ────────────────────────────────────────────────
    NSMatrix *matrix = [[NSMatrix alloc]
        initWithFrame:NSMakeRect(23.0, 13.0, matW, matH)
                 mode:NSRadioModeMatrix
            prototype:proto
         numberOfRows:rows
      numberOfColumns:cols];
    [matrix setCellSize:NSMakeSize(cellW, cellH)];
    [matrix setIntercellSpacing:NSMakeSize(0, 0)];
    [matrix setTarget:self];
    [matrix setAction:@selector(changeCursor:)];
    [matrix setFocusRingType:NSFocusRingTypeNone];

    // ── Populate cells ────────────────────────────────────────────────────────
    for (NSInteger r = 0; r < rows; r++) {
        for (NSInteger c = 0; c < cols; c++) {
            NSButtonCell *cell  = [matrix cellAtRow:r column:c];
            GrabCursorType type = kCursorLayout[r][c];

            // Style comes from the prototype cell; only tag and image vary.
            [cell setTag:(NSInteger)type];

            // CameraPointer has no TIFF name: it stays an empty button.
            NSImage *img = [[GrabResourceManager sharedManager]
                cursorImageNamed:[GrabPreferencesManager tiffNameForCursorType:type]];
            if (img) {
                [cell setImage:img];
                [cell setAlternateImage:img];
            }
        }
    }

    [[panel contentView] addSubview:matrix];
    _cursorPanel = panel;
    _cursorMatrix = matrix;
}

/// Selects the matrix cell whose tag matches the saved cursorType.
- (void)_syncCursorMatrixSelection {
    if (!_cursorMatrix) return;
    NSInteger current = (NSInteger)[GrabPreferencesManager sharedManager].cursorType;
    NSInteger rows = [_cursorMatrix numberOfRows];
    NSInteger cols = [_cursorMatrix numberOfColumns];
    for (NSInteger r = 0; r < rows; r++) {
        for (NSInteger c = 0; c < cols; c++) {
            if ([[_cursorMatrix cellAtRow:r column:c] tag] == current) {
                [_cursorMatrix selectCellAtRow:r column:c];
                return;
            }
        }
    }
    // Fallback: select the empty/default cell.
    [_cursorMatrix selectCellAtRow:0 column:0];
}




// ── Menu validation ───────────────────────────────────────────────────────────

- (BOOL)validateMenuItem:(NSMenuItem *)menuItem {
    SEL action = [menuItem action];
    // Not ==: the selector of an item from the nib and the one compiled here can
    // be different pointers with the same name.

    // While the camera waits, only Choose Cursor... stays available.
    if (sel_isEqual(action, @selector(captureScreenSection:)) ||
        sel_isEqual(action, @selector(captureWindow:)) ||
        sel_isEqual(action, @selector(captureFullScreen:)) ||
        sel_isEqual(action, @selector(startTimedCapture:))) {
        return ![[GrabCaptureManager sharedManager] isCapturePending];
    }
    if (sel_isEqual(action, @selector(close:))) return [self _activeImageWindow] != nil;
    BOOL hasImage = ([self _activeImage] != nil);
    if (sel_isEqual(action, @selector(printImage:)) ||
        sel_isEqual(action, @selector(copyImage:)) ||
        sel_isEqual(action, @selector(saveImage:)) ||
        sel_isEqual(action, @selector(saveImageAs:)) ||
        sel_isEqual(action, @selector(showInspectorPanel:))) {
        return hasImage;
    }
    return YES;
}

// ── Private helpers ───────────────────────────────────────────────────────────

/// Shows `window` for the first time, centered on screen.
/// Assigns `autosaveName` so AppKit/GNUstep persists the position in
/// NSUserDefaults automatically — subsequent opens restore the last position.
/// Centers before assigning the autosave name so GNUstep cannot override the
/// centered position with a previously saved frame.
- (void)_showWindowFirstTime:(NSWindow *)window autosaveName:(NSString *)name {
    // Check for a saved position BEFORE setting autosaveName.
    // Once setFrameAutosaveName: is called, GNUstep may immediately apply
    // the saved frame (including 0,0 from a previous bad save).
    NSString *key = [NSString stringWithFormat:@"NSWindow Frame %@", name];
    NSString *saved = [[NSUserDefaults standardUserDefaults] stringForKey:key];

    // Center first, then assign the autosave name so GNUstep does not
    // override our centered position with a stale/zero saved frame.
    NSRect screenFrame = [[NSScreen mainScreen] visibleFrame];
    NSRect windowFrame = [window frame];
    CGFloat cx = screenFrame.origin.x +
                 (screenFrame.size.width  - windowFrame.size.width)  / 2.0;
    CGFloat cy = screenFrame.origin.y +
                 (screenFrame.size.height - windowFrame.size.height) / 2.0;

    if (!saved || saved.length == 0) {
        // No saved position — center the window.
        [window setFrameOrigin:NSMakePoint(cx, cy)];
    }

    // Assign autosave name after positioning so future moves are tracked.
    [window setFrameAutosaveName:name];

    // If the restored position is off-screen, re-center.
    NSRect restored = [window frame];
    if (!NSContainsRect(screenFrame, restored)) {
        [window setFrameOrigin:NSMakePoint(cx, cy)];
    }

    [window makeKeyAndOrderFront:nil];
}

- (void)_updateAudioMenuTitle {
    BOOL enabled = [GrabPreferencesManager sharedManager].audioEnabled;
    NSString *title = enabled
        ? NSLocalizedString(@"Turn Sound Off", @"")
        : NSLocalizedString(@"Turn Sound On",  @"");
    [self.audioMenuItem setTitle:title];
}

// Image the user is working with: the one in the frontmost capture window,
// or the most recent capture when no capture window is main (e.g. all closed
// or another panel is in front).
- (nullable NSImage *)_activeImage {
    NSImage *image = [[self _activeImageWindow] capturedImage];
    return image ?: [GrabSession sharedSession].capturedImage;
}

// The frontmost capture window holding an image, if any.
- (nullable GrabImageWindow *)_activeImageWindow {
    for (NSWindow *window in @[[NSApp mainWindow] ?: [NSNull null],
                               [NSApp keyWindow]  ?: [NSNull null]]) {
        if ([window isKindOfClass:[GrabImageWindow class]] &&
            [(GrabImageWindow *)window capturedImage]) {
            return (GrabImageWindow *)window;
        }
    }
    return nil;
}

// Keeps the Inspector in step with the capture window the user brings forward.
// Use the notification's window: NSApp learns about the new main window from
// this same notification, so -[NSApp mainWindow] may still be the old one.
- (void)_mainWindowDidChange:(NSNotification *)note {
    if (_inspectorPanel && [note.object isKindOfClass:[GrabImageWindow class]]) {
        [self _refreshInspectorFieldsWithImage:[(GrabImageWindow *)note.object capturedImage]];
    }
}

- (void)_refreshInspectorFields {
    [self _refreshInspectorFieldsWithImage:[self _activeImage]];
}

- (void)_refreshInspectorFieldsWithImage:(nullable NSImage *)image {
    if (!image) {
        [_widthField    setStringValue:@""];
        [_heightField   setStringValue:@""];
        [_depthField    setStringValue:@""];
        [_alphaCheckbox setState:NSControlStateValueOff];
        return;
    }
    // Read everything from the image's representation: no encoding needed.
    // Prefer the bitmap (captures always have one) for bits per pixel.
    NSImageRep *rep = [[image representations] firstObject];
    for (NSImageRep *r in [image representations]) {
        if ([r isKindOfClass:[NSBitmapImageRep class]]) { rep = r; break; }
    }
    if (!rep) {
        NSLog(@"GrabController: captured image has no representation.");
        return;
    }
    NSInteger depth = [rep isKindOfClass:[NSBitmapImageRep class]]
                    ? [(NSBitmapImageRep *)rep bitsPerPixel]
                    : rep.bitsPerSample;
    [_widthField  setStringValue:
        [NSString stringWithFormat:@"%ld", (long)rep.pixelsWide]];
    [_heightField setStringValue:
        [NSString stringWithFormat:@"%ld", (long)rep.pixelsHigh]];
    [_depthField  setStringValue:
        [NSString stringWithFormat:@"%ld", (long)depth]];
    [_alphaCheckbox setState:rep.hasAlpha
                            ? NSControlStateValueOn
                            : NSControlStateValueOff];
}

// ── Services provider ─────────────────────────────────────────────────────────

// The requesting application reads `pb` as soon as these methods return, so
// each one captures synchronously and writes the TIFF before returning.

- (void)_returnImage:(nullable NSImage *)image
        onPasteboard:(NSPasteboard *)pb
               error:(NSString * _Nullable __autoreleasing * _Nullable)err {
    if (![self _writeImage:image toPasteboard:pb] && err) {
        *err = NSLocalizedString(@"Grab: no image was captured.", @"Service error");
    }
}

- (void)grabScreen:(NSPasteboard * _Nonnull)pb
          userData:(NSString * _Nullable)ud
             error:(NSString * _Nullable __autoreleasing * _Nullable)err {
    [self _returnImage:[[GrabCaptureManager sharedManager] captureFullScreenNow]
          onPasteboard:pb
                 error:err];
}

- (void)grabSelection:(NSPasteboard * _Nonnull)pb
             userData:(NSString * _Nullable)ud
                error:(NSString * _Nullable __autoreleasing * _Nullable)err {
    [self _returnImage:[[GrabCaptureManager sharedManager] captureScreenSectionNow]
          onPasteboard:pb
                 error:err];
}

- (void)grabWindow:(NSPasteboard * _Nonnull)pb
          userData:(NSString * _Nullable)ud
             error:(NSString * _Nullable __autoreleasing * _Nullable)err {
    [self _returnImage:[[GrabCaptureManager sharedManager] captureWindowNow]
          onPasteboard:pb
                 error:err];
}

@end
