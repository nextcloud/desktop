/*
 * SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "fileprovidereditlocallyjob.h"

#include <QLoggingCategory>
#include <QPointer>
#include <QTimer>

#include "account.h"
#include "accountstate.h"
#include "editlocallymanager.h"

#include "macOS/fileprovider.h"
#include "macOS/fileproviderdomainmanager.h"

#import <Cocoa/Cocoa.h>
#import <FileProvider/FileProvider.h>

static_assert(__has_feature(objc_arc), "fileprovidereditlocallyjob_mac requires ARC.");

namespace OCC::Mac {

Q_LOGGING_CATEGORY(lcFileProviderEditLocallyMacJob, 
                   "nextcloud.gui.fileprovidereditlocallymac",
                   QtInfoMsg)

void FileProviderEditLocallyJob::openFileProviderFile(const QString &ocId)
{
    qCDebug(lcFileProviderEditLocallyMacJob) << "Opening file provider file with OC ID" << ocId;

    const auto userId = _accountState->account()->userIdAtHostWithPort();
    const auto ncDomainManager = FileProvider::instance()->domainManager();
    const auto account = _accountState ? _accountState->account() : AccountPtr{};
    const auto voidDomain = ncDomainManager->domainForAccount(account.data());
    
    NSFileProviderDomain *const domain = (NSFileProviderDomain *)voidDomain;
    
    if (domain == nil) {
        qCWarning(lcFileProviderEditLocallyMacJob) << "Could not get domain for account:" << userId;
        Q_EMIT notAvailable();
        return;
    }

    NSFileProviderManager *const manager = [NSFileProviderManager managerForDomain:domain];

    if (manager == nil) {
        qCWarning(lcFileProviderEditLocallyMacJob) << "Could not get file provider manager"
                                                      "for domain of account:" << userId;;
        Q_EMIT notAvailable();
        return;
    }

    const auto job = QPointer<FileProviderEditLocallyJob>(this);
    const auto domainIdentifier = QString::fromNSString(domain.identifier);

    FileProvider::instance()->xpc()->itemIdentifierForOcId(domainIdentifier, ocId, _relPath, [job, manager, ocId](const QString &itemIdentifier) {
        if (!job) {
            return;
        }

        // Without an answer the ocId is used, which is the item identifier in domains identifying items by ocId.
        const auto resolvedItemIdentifier = itemIdentifier.isEmpty() ? ocId : itemIdentifier;
        qCDebug(lcFileProviderEditLocallyMacJob) << "Opening file provider item" << resolvedItemIdentifier << "for OC ID" << ocId;

        [manager getUserVisibleURLForItemIdentifier:resolvedItemIdentifier.toNSString()
                                  completionHandler:^(NSURL *const url, NSError *const error) {
                                      if (error != nil) {
                                          const auto errorMessage = QString::fromNSString(error.localizedDescription);
                                          qCWarning(lcFileProviderEditLocallyMacJob) << "Error getting user visible URL for item:" << errorMessage;
                                          dispatch_async(dispatch_get_main_queue(), ^{
                                              if (job) {
                                                  Q_EMIT job->notAvailable();
                                              }
                                          });
                                      } else if (url != nil) {
                                          const auto itemLocalPath = QString::fromNSString(url.path);
                                          qCDebug(lcFileProviderEditLocallyMacJob) << "Revealing file provider item in Finder:" << itemLocalPath;

                                          dispatch_async(dispatch_get_main_queue(), ^{
                                              if (!job) {
                                                  return;
                                              }

                                              QTimer::singleShot(0, [itemLocalPath] {
                                                  qCDebug(lcFileProviderEditLocallyMacJob) << "Activating Finder for file provider item:" << itemLocalPath;
                                                  const auto urlToReveal = [NSURL fileURLWithPath:itemLocalPath.toNSString()];
                                                  [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[ urlToReveal ]];
                                              });
                                              Q_EMIT job->finished();
                                          });
                                      } else {
                                          qCWarning(lcFileProviderEditLocallyMacJob) << "Got nil user visible URL for item" << resolvedItemIdentifier;
                                          dispatch_async(dispatch_get_main_queue(), ^{
                                              if (job) {
                                                  Q_EMIT job->notAvailable();
                                              }
                                          });
                                      }
                                  }];
    });
}

} // namespace OCC::Mac
