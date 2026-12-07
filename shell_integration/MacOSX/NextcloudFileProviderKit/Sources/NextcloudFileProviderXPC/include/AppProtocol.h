/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef AppProtocol_h
#define AppProtocol_h

#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN

/**
 * @brief The main app APIs exposed through XPC.
 */
@protocol AppProtocol

/**
 * @brief The file provider extension can tell the main app to offer the user server-features for the given item.
 * @param fileId The ocId as provided by the server for item identification independent from path.
 * @param path The local and absolute path for the item to offer actions for.
 * @param remoteItemPath The server-side path of the item, used as a fallback when no sync folder is configured.
 * @param domainIdentifier The file provider domain identifier for the account that manages this file.
 */
- (void)presentFileActions:(NSString *)fileId path:(NSString *)path remoteItemPath:(NSString *)remoteItemPath withDomainIdentifier:(NSString *)domainIdentifier;

/**
 * @brief The file provider extension asks the main app to present the unified sharing dialog for an item.
 * @param fileId The numeric server file id, equal to the WebDAV `fileid` property.
 * @param localPath The local and absolute path of the item.
 * @param remoteItemPath The server-side path of the item.
 * @param domainIdentifier The file provider domain identifier for the account that owns the item.
 */
- (void)presentUnifiedSharingForItem:(NSString *)fileId
                          localPath:(NSString *)localPath
                     remoteItemPath:(NSString *)remoteItemPath
                forDomainIdentifier:(NSString *)domainIdentifier
    NS_SWIFT_NAME(presentUnifiedSharing(forItem:localPath:remoteItemPath:forDomainIdentifier:));

/**
 * @brief The file provider extension asks the main app to open the item's page in the user's web browser.
 *
 * The main app builds the internal link from the numeric file ID and account
 * capabilities and hands it to the platform browser.
 * This mirrors the classic-sync "Open in browser" entry exposed via
 * `SocketApi::command_OPEN_PRIVATE_LINK`. See nextcloud/desktop#10025.
 *
 * @param fileId The **numeric** server file id, equal to the WebDAV `fileid` property.
 *               This is NOT the ocId — naming differs from `presentFileActions:...`
 *               because internal links use the numeric ID.
 * @param remoteItemPath The server-side path of the item, retained for XPC compatibility.
 * @param domainIdentifier The file provider domain identifier for the account that owns the item.
 */
- (void)openItemInBrowser:(NSString *)fileId
           remoteItemPath:(NSString *)remoteItemPath
      forDomainIdentifier:(NSString *)domainIdentifier
    NS_SWIFT_NAME(openItemInBrowser(_:remoteItemPath:forDomainIdentifier:));

/**
 * @brief The file provider extension asks the main app to build the internal link for the given item and write it to the user's pasteboard.
 *
 * The extension itself cannot write to NSPasteboard because of its sandbox profile
 * (see FileProviderExt.entitlements). The main app builds the internal link from
 * the numeric file ID and account capabilities and writes it to
 * `QGuiApplication::clipboard()`. On success it also
 * surfaces a system notification through the existing systray. Mirrors the
 * classic-sync "Copy internal link" entry exposed via
 * `SocketApi::command_COPY_PRIVATE_LINK`. See nextcloud/desktop#10024.
 *
 * @param fileId The **numeric** server file id, equal to the WebDAV `fileid` property.
 *               This is NOT the ocId — naming differs from `presentFileActions:...`
 *               because internal links use the numeric ID.
 * @param remoteItemPath The server-side path of the item, retained for XPC compatibility.
 * @param domainIdentifier The file provider domain identifier for the account that owns the item.
 */
- (void)copyInternalLinkForItem:(NSString *)fileId
                 remoteItemPath:(NSString *)remoteItemPath
            forDomainIdentifier:(NSString *)domainIdentifier
    NS_SWIFT_NAME(copyInternalLink(forItem:remoteItemPath:forDomainIdentifier:));

/**
 * @brief The file provider extension can report its synchronization status as a string constant value to the main app through this method.
 * @param status The synchronization status string.
 * @param domainIdentifier The file provider domain identifier for which the status is reported.
 */
- (void)reportSyncStatus:(NSString *)status forDomainIdentifier:(NSString *)domainIdentifier;

/**
 * @brief The file provider extension reports an item it excluded from synchronization.
 *
 * The main app surfaces the message in its activity view in the systray's tray window — the same place the classic sync engine reports excluded items.
 *
 * @param relativePath The path of the item relative to the file provider domain root.
 * @param fileName The display name of the item.
 * @param reason A localized, human-readable explanation of why the item was excluded. Already translated extension-side.
 * @param domainIdentifier The file provider domain identifier for the account that owns the item.
 */
- (void)reportItemExcludedFromSync:(NSString *)relativePath
                          fileName:(NSString *)fileName
                            reason:(NSString *)reason
               forDomainIdentifier:(NSString *)domainIdentifier;

/**
 * @brief The file provider extension reports a single item that the server refused with HTTP 507 (or that the pre-flight quota check refused).
 *
 * The main app surfaces an entry per item in its activity view, identical in shape to the per-item error entries the classic sync engine produces (e.g. "“X” was not synchronized — Insufficient storage on the server."). See nextcloud/desktop#9598.
 *
 * @param relativePath The item's path relative to the file provider domain root.
 * @param fileName The display name of the item.
 * @param fileBytes Size of the local file the user tried to upload, in bytes. May be `nil` if not known at report time.
 * @param availableBytes Available quota the server reported via PROPFIND, in bytes. May be `nil` (e.g. when the refusal came from the server's 507 response rather than a pre-flight PROPFIND).
 * @param domainIdentifier The file provider domain identifier for the affected account.
 */
- (void)reportInsufficientQuotaForItem:(NSString *)relativePath
                              fileName:(NSString *)fileName
                             fileBytes:(NSNumber * _Nullable)fileBytes
                        availableBytes:(NSNumber * _Nullable)availableBytes
                   forDomainIdentifier:(NSString *)domainIdentifier;

/**
 * @brief The file provider extension reports that one or more uploads were refused by the server's quota for the given domain.
 *
 * The main app surfaces a single per-folder summary entry in its activity view with a "Retry all uploads" button — analogous to the entry the classic sync engine produces via `SyncEngine::slotInsufficientRemoteStorage`. The main app dedupes this report per domain.
 *
 * @param domainIdentifier The file provider domain identifier for the affected account.
 */
- (void)reportInsufficientQuotaSummaryForDomainIdentifier:(NSString *)domainIdentifier;

/**
 * @brief The file provider extension reports that creating, changing or deleting an item failed.
 *
 * The main app lists the item in its activity view until the extension reports it resolved or reports `SYNC_FINISHED`. A later report for the same item
 * replaces the entry.
 *
 * @param itemIdentifier The file provider item identifier that keys the entry.
 * @param relativePath The item's path relative to the file provider domain root.
 * @param fileName The display name of the item.
 * @param reason A localized, human-readable explanation of the failure. Already translated extension-side.
 * @param domainIdentifier The file provider domain identifier for the account that owns the item.
 */
- (void)reportItemSyncFailed:(NSString *)itemIdentifier
                relativePath:(NSString *)relativePath
                    fileName:(NSString *)fileName
                      reason:(NSString *)reason
         forDomainIdentifier:(NSString *)domainIdentifier NS_SWIFT_NAME(reportItemSyncFailed(_:relativePath:fileName:reason:forDomainIdentifier:));

/**
 * @brief The file provider extension reports that an item it reported with `reportItemSyncFailed` no longer fails, because it synchronized, was excluded or was
 * deleted.
 * @param itemIdentifier The file provider item identifier of the earlier report.
 * @param domainIdentifier The file provider domain identifier for the account that owns the item.
 */
- (void)reportItemSyncFailureResolved:(NSString *)itemIdentifier
                  forDomainIdentifier:(NSString *)domainIdentifier NS_SWIFT_NAME(reportItemSyncFailureResolved(_:forDomainIdentifier:));

@end

NS_ASSUME_NONNULL_END
#endif /* AppProtocol_h */
