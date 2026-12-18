/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#import <Cocoa/Cocoa.h>

namespace OCC::Mac::TrayPopupViewTestUtils
{

void addOwnedView(NSStackView *stack, NSHashTable<NSView *> *views);
NSEvent *mouseEvent(NSEventType type);
// The layer's background in sRGB, or nil when it has none.
NSColor *layerBackgroundColor(CALayer *layer);
// Brightness of a colour's RGB components, from 0 (black) to 1 (white).
CGFloat brightness(NSColor *color);
}
