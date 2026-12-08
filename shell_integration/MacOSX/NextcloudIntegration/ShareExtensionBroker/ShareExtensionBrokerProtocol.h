/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@protocol ShareExtensionBrokerProtocol

/// Publish the endpoint of the desktop app's dedicated Share credential listener.
- (void)publishShareExtensionEndpoint:(NSXPCListenerEndpoint *)endpoint reply:(void (^)(BOOL published))reply;

/// Get the dedicated Share credential endpoint, if its publisher is still connected.
- (void)fetchShareExtensionEndpointWithReply:(void (^)(NSXPCListenerEndpoint *_Nullable endpoint))reply;

@end

NS_ASSUME_NONNULL_END
