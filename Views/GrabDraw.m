/*
   Project: Grab
   Module:  GrabDraw

   Copyright (C) 2020-2026 Andres Morales

   This program is free software; you can redistribute it and/or modify
   it under the terms of the GNU General Public License as published by
   the Free Software Foundation; either version 2 of the License, or
   (at your option) any later version.
*/

#import "GrabDraw.h"
#import "DraggableImageView.h"
#import "GrabImageWindow.h"
#import <DesktopKit/NXTSavePanel.h>
#import <math.h>

// Defaults key: main extension of the format last chosen in the save panel.
static NSString *const kGrabSaveFormatKey = @"GrabSaveFormat";

// Under ARC with setReleasedWhenClosed:NO, NSWindow has no implicit owner after
// -makeKeyAndOrderFront: returns. We keep every result window alive by holding
// a strong reference here; the window removes itself via GrabDraw_releaseWindow
// when the user closes it.
static NSMutableArray *_openWindows = nil;

static void _retainResultWindow(NSWindow *w) {
    NSCAssert([NSThread isMainThread],
              @"_retainResultWindow must be called on the main thread.");
    if (!_openWindows) _openWindows = [NSMutableArray array];
    [_openWindows addObject:w];
}

void GrabDraw_releaseWindow(NSWindow *w) {
    NSCAssert([NSThread isMainThread],
              @"GrabDraw_releaseWindow must be called on the main thread.");
    [_openWindows removeObjectIdenticalTo:w];
}

@interface GrabDraw ()
+ (NSData *)_imageDataFromImage:(NSImage *)image withExtension:(NSString *)ext;
+ (NSWindow *)_makeWindowWithContentSize:(NSSize)size;
+ (void)_cascadeWindow:(NSWindow *)window onScreen:(NSRect)screen;
+ (void)_installImage:(NSImage *)image
             inWindow:(NSWindow *)window
            imageSize:(NSSize)imageSize
         isFullScreen:(BOOL)isFullScreen;
@end

@implementation GrabDraw

#pragma mark - Public

+ (void)showImage:(NSImage *)image {
    if (!image) {
        NSLog(@"GrabDraw: showImage called with nil image.");
        return;
    }

    NSRect screenFrame = [[NSScreen mainScreen] frame];

    // Use a 1-point tolerance instead of exact equality to handle HiDPI
    // screens where backing-store scaling can introduce sub-point differences
    // between the captured image size and the reported screen size.
    BOOL isFullScreen = (fabs(image.size.width  - screenFrame.size.width)  < 1.0 &&
                         fabs(image.size.height - screenFrame.size.height) < 1.0);
    // The whole screen opens at half size; the rest, with room for the scrollers.
    NSSize contentSize = isFullScreen
        ? NSMakeSize(image.size.width / 2.0, image.size.height / 2.0)
        : NSMakeSize(image.size.width + 20.0, image.size.height + 20.0);

    NSWindow *window = [self _makeWindowWithContentSize:contentSize];
    [self _cascadeWindow:window onScreen:screenFrame];
    if ([window isKindOfClass:[GrabImageWindow class]]) {
        [(GrabImageWindow *)window setCapturedImage:image];
    }
    [self _installImage:image
               inWindow:window
              imageSize:image.size
           isFullScreen:isFullScreen];

    // Retain the window so ARC does not release it when this method returns.
    // GrabImageWindow calls GrabDraw_releaseWindow when the user closes it.
    _retainResultWindow(window);
}

+ (nullable NSURL *)saveImageToDisk:(NSImage *)image
                      suggestedName:(NSString *)name {
    if (!image) {
        NSLog(@"GrabDraw: saveImageToDisk called with nil image.");
        return nil;
    }

    NSSavePanel *panel = [NXTSavePanel savePanel];
    NSString *ext = [self _savedFormatExtension];
    NSPopUpButton *formatPopUp = nil;
    [panel setAccessoryView:[self _formatAccessoryViewSelecting:ext popUp:&formatPopUp]];
    [self _applyFormatExtension:ext toPanel:panel];
    [panel setMessage:NSLocalizedString(@"Choose a location to save the image.",
                                        @"Save panel message")];

    // GNUstep's -runModal proposes the last file saved, not the name field,
    // so pass the proposed name directly.
    NSString *file = [[name stringByDeletingPathExtension] stringByAppendingPathExtension:ext];
    NSModalResponse response = [panel runModalForDirectory:[panel directory] file:file];
    [panel setAccessoryView:nil]; // the panel is shared; leave it as found
    if (response != NSModalResponseOK) return nil;

    // The extension typed in the name wins over the pop-up: it decides the
    // format. Remember the pop-up choice for the next save.
    [[NSUserDefaults standardUserDefaults]
        setObject:[[formatPopUp selectedItem] representedObject]
           forKey:kGrabSaveFormatKey];

    NSURL *url = [panel URL];
    return [self writeImage:image toURL:url] ? url : nil;
}

+ (BOOL)writeImage:(NSImage *)image toURL:(NSURL *)url {
    NSString *ext = [[url pathExtension] lowercaseString];
    NSData *data  = [self _imageDataFromImage:image withExtension:ext];
    if (!data) return NO;

    NSError *error = nil;
    BOOL ok = [data writeToURL:url options:NSDataWritingAtomic error:&error];
    if (!ok) {
        NSLog(@"GrabDraw: failed to save — %@", error.localizedDescription);
    }
    return ok;
}

#pragma mark - Save format


// Title of each entry in the Format pop-up and its main extension.
+ (NSArray<NSArray<NSString *> *> *)_saveFormats {
    return @[ @[@"PNG",  @"png"],
              @[@"JPEG", @"jpg"],
              @[@"TIFF", @"tiff"] ];
}

+ (NSString *)_savedFormatExtension {
    NSString *ext = [[NSUserDefaults standardUserDefaults] stringForKey:kGrabSaveFormatKey];
    for (NSArray<NSString *> *format in [self _saveFormats]) {
        if ([format[1] isEqualToString:ext]) return ext;
    }
    return @"tiff"; // Grab's own format, as on NeXTSTEP
}

// Every accepted extension, with `ext` first: the save panel offers its first
// allowed type when the user types an extension it does not accept.
+ (void)_applyFormatExtension:(NSString *)ext toPanel:(NSSavePanel *)panel {
    NSMutableArray *types = [@[@"png", @"jpg", @"jpeg", @"tiff", @"tif"] mutableCopy];
    [types removeObject:ext];
    [types insertObject:ext atIndex:0];
    [panel setAllowedFileTypes:types];
}

+ (NSView *)_formatAccessoryViewSelecting:(NSString *)ext
                                    popUp:(NSPopUpButton **)popUpOut {
    NSView *view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 200, 26)];

    NSTextField *label = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 4, 70, 18)];
    [label setStringValue:NSLocalizedString(@"Format:", @"Save panel format label")];
    [label setAlignment:NSRightTextAlignment];
    [label setEditable:NO];
    [label setSelectable:NO];
    [label setBezeled:NO];
    [label setDrawsBackground:NO];
    [view addSubview:label];

    NSPopUpButton *popUp = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(76, 0, 110, 24)
                                                      pullsDown:NO];
    for (NSArray<NSString *> *format in [self _saveFormats]) {
        [popUp addItemWithTitle:format[0]];
        [[popUp lastItem] setRepresentedObject:format[1]];
    }
    [popUp selectItemAtIndex:[popUp indexOfItemWithRepresentedObject:ext]];
    [popUp setTarget:self];
    [popUp setAction:@selector(_formatPopUpChanged:)];
    [view addSubview:popUp];

    if (popUpOut) *popUpOut = popUp;
    return view;
}

// Puts the chosen format's extension on the name being typed.
+ (void)_formatPopUpChanged:(NSPopUpButton *)sender {
    NSSavePanel *panel = (NSSavePanel *)[sender window];
    if (![panel isKindOfClass:[NSSavePanel class]]) return;
    NSString *ext  = [[sender selectedItem] representedObject];
    NSString *name = [panel nameFieldStringValue];
    if ([name length] == 0) name = @"CapturedImage";
    [self _applyFormatExtension:ext toPanel:panel];
    [panel setNameFieldStringValue:
        [[name stringByDeletingPathExtension] stringByAppendingPathExtension:ext]];
}

#pragma mark - Private

// Returns the image's bitmap. Captured images already hold one, so it is
// used directly; any other image goes through a TIFF round trip.
+ (NSBitmapImageRep *)_bitmapRepForImage:(NSImage *)image {
    for (NSImageRep *rep in [image representations]) {
        if ([rep isKindOfClass:[NSBitmapImageRep class]]) {
            return (NSBitmapImageRep *)rep;
        }
    }
    NSData *tiffData = [image TIFFRepresentation];
    return tiffData ? [NSBitmapImageRep imageRepWithData:tiffData] : nil;
}

+ (NSData *)_imageDataFromImage:(NSImage *)image withExtension:(NSString *)ext {
    // GNUstep uses the legacy short enum names (NSPNGFileType, NSJPEGFileType).
    if ([ext isEqualToString:@"png"]) {
        return [[self _bitmapRepForImage:image] representationUsingType:NSPNGFileType
                                                             properties:@{}];
    }
    if ([ext isEqualToString:@"jpg"] || [ext isEqualToString:@"jpeg"]) {
        return [[self _bitmapRepForImage:image] representationUsingType:NSJPEGFileType
                                                             properties:@{NSImageCompressionFactor: @0.9}];
    }
    return [image TIFFRepresentation]; // Default: TIFF
}

// Places each new capture down and to the right of the previous one, from the
// same corner as the original Grab, and never exactly over another capture.
+ (void)_cascadeWindow:(NSWindow *)window onScreen:(NSRect)screen {
    static const CGFloat kLeft = 266.0, kStep = 24.0;
    static NSInteger position = 0;

    NSSize  size  = [window frame].size;
    CGFloat room  = MIN(screen.size.width - kLeft - size.width,
                        screen.size.height - size.height);
    NSInteger steps = MAX(1, (NSInteger)(room / kStep) + 1);

    NSPoint corner = NSZeroPoint;
    BOOL taken;
    do {
        // Once the bottom is reached, start again a little further right.
        corner = NSMakePoint(NSMinX(screen) + kLeft + kStep * (position % steps)
                                            + kStep * (position / steps),
                             NSMaxY(screen) - kStep * (position % steps));
        // No room left for more: go back to the first corner, taken or not.
        if (position > 0 && corner.x > NSMaxX(screen) - kLeft) {
            position = 0;
            corner = NSMakePoint(NSMinX(screen) + kLeft, NSMaxY(screen));
            taken = NO;
        } else {
            taken = NO;
            for (NSWindow *other in _openWindows) {
                NSRect frame = [other frame];
                if (fabs(NSMinX(frame) - corner.x) < 2.0 &&
                    fabs(NSMaxY(frame) - corner.y) < 2.0) taken = YES;
            }
        }
        position++;
    } while (taken);
    [window setFrameTopLeftPoint:corner];
}

+ (NSWindow *)_makeWindowWithContentSize:(NSSize)size {
    GrabImageWindow *window =
        [[GrabImageWindow alloc] initWithContentRect:NSMakeRect(0, 0, size.width, size.height)
                                           styleMask:(NSWindowStyleMaskTitled        |
                                                      NSWindowStyleMaskMiniaturizable |
                                                      NSWindowStyleMaskClosable      |
                                                      NSWindowStyleMaskResizable)
                                             backing:NSBackingStoreBuffered
                                               defer:NO];
    // Numbered like the original Grab: Untitled1.tiff, Untitled2.tiff...
    static NSInteger untitledCount = 0;
    untitledCount++;
    NSString *base = [NSString stringWithFormat:
        NSLocalizedString(@"Untitled%ld", @"Title of a new capture window; %ld is its number"),
        (long)untitledCount];
    [window setTitle:[base stringByAppendingPathExtension:[self _savedFormatExtension]]];
    // Must be NO under ARC: the default YES would send an extra -release on
    // close, causing a double-free. Lifetime is managed by _openWindows above.
    [window setReleasedWhenClosed:NO];
    [window setDelegate:window];
    // A new capture is not on disk yet: closing it asks whether to save.
    [window setDocumentEdited:YES];
    return window;
}

+ (void)_installImage:(NSImage *)image
             inWindow:(NSWindow *)window
            imageSize:(NSSize)imageSize
         isFullScreen:(BOOL)isFullScreen {

    NSRect contentBounds = NSMakeRect(0, 0, imageSize.width, imageSize.height);
    NSView *imageView;

    if (isFullScreen) {
        DraggableImageView *dragView = [[DraggableImageView alloc] initWithFrame:contentBounds];
        [dragView setImage:image];
        imageView = dragView;
    } else {
        NSImageView *iv = [[NSImageView alloc] initWithFrame:contentBounds];
        [iv setImage:image];
        imageView = iv;
    }

    NSScrollView *scroll = [[NSScrollView alloc]
        initWithFrame:[[window contentView] bounds]];
    [scroll setDocumentView:imageView];
    [scroll setHasVerticalScroller:YES];
    [scroll setHasHorizontalScroller:YES];

    [window setContentView:scroll];
    [window makeKeyAndOrderFront:nil];
}

@end
