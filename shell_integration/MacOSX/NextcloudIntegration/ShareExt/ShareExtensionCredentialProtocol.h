/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@protocol ShareExtensionCredentialProtocol

/// The available accounts as a JSON array of account identifiers and display names.
- (void)listAccountsWithReply:(void (^)(NSData *_Nullable data))reply NS_SWIFT_NAME(listAccounts(reply:));

/// Credentials as JSON, a JSON refusal reason for unsupported transport settings, or nil for an unavailable account.
- (void)credentialsForAccountIdentifier:(NSString *)identifier
                                  reply:(void (^)(NSData *_Nullable data))reply NS_SWIFT_NAME(credentials(accountIdentifier:reply:));

@end

NS_ASSUME_NONNULL_END
