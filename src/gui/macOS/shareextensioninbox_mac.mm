/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "shareextensioninbox.h"

#include "findersyncbrokeridentity.h"

#import <Foundation/Foundation.h>

namespace OCC::Mac {

QString ShareExtensionInbox::defaultLocation()
{
    NSURL *const container = [NSFileManager.defaultManager
        containerURLForSecurityApplicationGroupIdentifier:FinderSyncBrokerIdentity::appGroupIdentifier().toNSString()];
    if (container == nil) {
        return {};
    }

    // Must agree with shell_integration/MacOSX/NextcloudIntegration/ShareExt/ShareExtensionInbox.swift.
    return QString::fromNSString([container URLByAppendingPathComponent:@"ShareExtension" isDirectory:YES].path);
}

}
