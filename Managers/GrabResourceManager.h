/*
   Project: Grab
   Module:  GrabResourceManager

   Copyright (C) 2020-2026 Andres Morales

   This program is free software; you can redistribute it and/or modify
   it under the terms of the GNU General Public License as published by
   the Free Software Foundation; either version 2 of the License, or
   (at your option) any later version.
*/

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

/**
 * GrabResourceManager
 *
 * Loads all .tiff image resources from the main bundle and composites
 * them onto the tiled background. Results are cached after the first
 * successful call to -loadResources.
 *
 * All images are read-only; consumers must not mutate them.
 * Properties are nullable until -loadResources is called.
 */
@interface GrabResourceManager : NSObject

/// Returns the shared instance.
+ (instancetype)sharedManager;

// ── Loaded images (nil until -loadResources succeeds) ─────────────────────────

@property (nonatomic, strong, readonly, nullable) NSImage *backgroundImage;
@property (nonatomic, strong, readonly, nullable) NSImage *cameraNormalImage;
@property (nonatomic, strong, readonly, nullable) NSImage *cameraEyeFlashImage;
@property (nonatomic, strong, readonly, nullable) NSArray<NSImage *> *cameraEyeImages;
@property (nonatomic, strong, readonly, nullable) NSImage *piePiecesImage;
@property (nonatomic, strong, readonly, nullable) NSImage *cameraWatchImage;
@property (nonatomic, strong, readonly, nullable) NSImage *cameraWatchFlashImage;
/// Raw CameraPointer.tiff — used to build the X11 window-capture cursor.
@property (nonatomic, strong, readonly, nullable) NSImage *cameraPointerImage;

// ── Loading ───────────────────────────────────────────────────────────────────

/**
 * Loads all image resources from the main bundle.
 * Safe to call multiple times — subsequent calls are no-ops if already loaded.
 * Returns YES when the core assets (used by every capture mode) are loaded.
 * Timed-capture and CameraPointer images are optional: check their
 * properties before use.
 */
- (BOOL)loadResources;

// ── Cursor images ─────────────────────────────────────────────────────────────

/**
 * Loads the TIFF named `name` (without extension) from CursorTypes.gorm,
 * where the cursor images shared by the Cursor panel, the capture cursor
 * and the image window live. Returns nil when name is nil or the image
 * cannot be loaded. Not cached: each call reads the file.
 */
- (nullable NSImage *)cursorImageNamed:(nullable NSString *)name;

@end

NS_ASSUME_NONNULL_END
