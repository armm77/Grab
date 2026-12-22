/*
   Project: Grab
   Module:  GrabSession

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
 * GrabSession
 *
 * Singleton model object that owns the currently-captured image.
 *
 * Writing policy: only GrabCaptureManager should call -setCapturedImage:.
 * All other consumers should treat this as read-only.
 *
 * Thread-safety: -setCapturedImage: may be called from a background thread;
 * the image is always stored on the main thread.
 */
@interface GrabSession : NSObject

/// Returns the shared session instance.
+ (instancetype)sharedSession;

/// The most recently captured image, or nil if no capture has been made yet.
@property (nonatomic, strong, readonly, nullable) NSImage *capturedImage;

/**
 * Sets the captured image (on the main thread).
 * Pass nil to clear the session.
 */
- (void)setCapturedImage:(nullable NSImage *)image;

@end

NS_ASSUME_NONNULL_END
