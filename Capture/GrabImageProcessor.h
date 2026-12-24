/*
   Project: Grab
   Module:  GrabImageProcessor

   Copyright (C) 2020-2026 Andres Morales

   Low-level X11 → NSImage conversion utilities.
   This class has no knowledge of GrabSession, preferences, or the UI.

   This program is free software; you can redistribute it and/or modify
   it under the terms of the GNU General Public License as published by
   the Free Software Foundation; either version 2 of the License, or
   (at your option) any later version.
*/

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <X11/Xlib.h>
#import <X11/Xutil.h>

NS_ASSUME_NONNULL_BEGIN

/**
 * X11 error trap.
 *
 * Xlib's default error handler terminates the process, so a BadWindow or
 * BadMatch on a capture connection (window closed or moved off-screen at the
 * wrong moment) would kill Grab. Between Begin and End, errors on `display`
 * are recorded instead; errors on other connections (GNUstep's own) are
 * passed to the previously installed handler.
 *
 * GrabXErrorTrapEnd() syncs `display` and returns the first error code seen
 * since GrabXErrorTrapBegin(), or 0 (Success) if there was none.
 */
void GrabXErrorTrapBegin(Display *display);
int  GrabXErrorTrapEnd(Display *display);

/**
 * GrabImageProcessor
 *
 * Stateless utility class (all methods are class methods).
 * Responsible for capturing screen regions and windows via X11 and
 * converting the raw pixel data to NSImage.
 *
 * Callers must pass valid (non-NULL) Display* pointers.
 */
@interface GrabImageProcessor : NSObject

/**
 * Captures a rectangular region of the root window.
 *
 * @param rect        Origin and size in X11 coordinates.
 * @param display     An open X11 Display connection. Must not be NULL.
 * @param rootWindow  The root Window handle.
 * @return            A new NSImage, or nil on failure.
 */
+ (nullable NSImage *)captureRect:(NSRect)rect
                          display:(Display *)display
                       rootWindow:(Window)rootWindow;

/**
 * Captures a single window by its X11 Window ID.
 *
 * @param window   The Window to capture.
 * @param display  An open X11 Display connection. Must not be NULL.
 * @param origin   On return, where the top-left pixel of the image is on the
 *                 screen, in root coordinates.
 * @return         A new NSImage, or nil on failure.
 */
+ (nullable NSImage *)captureWindow:(Window)window
                            display:(Display *)display
                             origin:(NSPoint *)origin;

/**
 * Draws a small ARGB picture, such as a cursor, into a captured image. The
 * parts that fall outside the image are left out.
 *
 * @param pixels  width × height values 0xAARRGGBB, top row first.
 * @param x       Column of the image for the left column of the picture.
 * @param y       Row of the image, from the top, for its top row.
 * @param image   An image returned by the methods above.
 */
+ (void)drawARGBPixels:(const unsigned int *)pixels
                 width:(NSInteger)width
                height:(NSInteger)height
                   atX:(NSInteger)x
                     y:(NSInteger)y
               inImage:(NSImage *)image;

@end

NS_ASSUME_NONNULL_END
