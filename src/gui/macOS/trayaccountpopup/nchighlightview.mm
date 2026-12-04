/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#import "nchighlightview.h"

#import "trayaccountpopupviewutils.h"

static_assert(__has_feature(objc_arc), "The native tray highlight view requires ARC.");

@implementation NCHighlightView

- (instancetype)init
{
    self = [super init];
    if (!self) return nil;
    self.wantsLayer = YES;
    [self updateLayer];
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self
                                                       selector:@selector(accessibilityDisplayOptionsDidChange:)
                                                           name:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification
                                                         object:nil];
    return self;
}

- (BOOL)wantsUpdateLayer
{
    return YES;
}

- (void)updateLayer
{
    OCC::Mac::TrayPopupViewUtils::applyHoverColor(self.layer, self.effectiveAppearance,
                                                  NSWorkspace.sharedWorkspace.accessibilityDisplayShouldIncreaseContrast);
}

- (void)accessibilityDisplayOptionsDidChange:(NSNotification *)notification
{
    self.needsDisplay = YES;
}

@end
