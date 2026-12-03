/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#import <Cocoa/Cocoa.h>

/**
 * @brief Row highlight filled with the system hover colour.
 *
 * The colour is resolved on every redraw, and the view redraws when its appearance
 * or the "Increase contrast" setting changes, so an open popup keeps matching them.
 */
@interface NCHighlightView : NSView
@end
