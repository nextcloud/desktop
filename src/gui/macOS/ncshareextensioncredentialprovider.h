/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "accountstate.h"

#include "../../../shell_integration/MacOSX/NextcloudIntegration/ShareExt/ShareExtensionCredentialProtocol.h"

#include <functional>

NS_ASSUME_NONNULL_BEGIN

@interface NCShareExtensionCredentialProvider : NSObject <ShareExtensionCredentialProtocol, NSXPCListenerDelegate>

- (instancetype)initWithAccountsProvider:(std::function<QList<OCC::AccountStatePtr>()>)accountsProvider
                     systemProxySettings:(NSDictionary *_Nullable (^_Nullable)(void))systemProxySettings;
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
