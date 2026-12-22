//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudCapabilitiesKit
import NextcloudFileProviderXPC
import NextcloudKit

extension FileProviderExtension {
    func presentSharing(for selection: NSFileProviderItemIdentifier, cancellation: NetworkOperationCancellation) async throws {
        try cancellation.checkCancellation()
        guard app != nil else {
            throw NSFileProviderError(.cannotSynchronize)
        }
        let account = try await awaitAccount()
        try cancellation.checkCancellation()
        guard let manager, let dbManager else {
            throw NSFileProviderError(.cannotSynchronize)
        }
        let (url, identifier) = try await selection.resolveForSharing(
            in: domain.identifier,
            visibleURL: { try await manager.getUserVisibleURL(for: $0) },
            identifierForURL: { try await NSFileProviderManager.identifierForUserVisibleFile(at: $0) }
        )
        try cancellation.checkCancellation()
        guard dbManager.itemMetadataForRemoteAction(identifier) != nil else {
            throw NSFileProviderError(.noSuchItem)
        }
        let (responseAccount, capabilities, _, error) = await ncKit.fetchCapabilities(account: account) { task in
            cancellation.register(task: task)
        }
        guard error == .success, responseAccount == account.ncKitAccount, let app, ncAccount == account else {
            throw NSFileProviderError(.cannotSynchronize)
        }
        guard let metadata = dbManager.itemMetadata(identifier) else {
            throw NSFileProviderError(.noSuchItem)
        }
        try cancellation.checkCancellation()
        try Self.routeSharing(
            metadata, account: account, localPath: url.path, domainIdentifier: domain.identifier.rawValue,
            unified: capabilities?.sharing != nil, legacyEnabled: capabilities?.filesSharing?.apiEnabled == true, app: app
        )
    }

    static func routeSharing(
        _ metadata: SendableItemMetadata, account: Account, localPath: String,
        domainIdentifier: String, unified: Bool, legacyEnabled: Bool, app: any AppProtocol
    ) throws {
        guard metadata.account == account.ncKitAccount, metadata.allowsRemoteActions, !localPath.isEmpty,
              let id = Int64(metadata.fileId), id > 0
        else {
            throw NSFileProviderError(.noSuchItem)
        }
        guard metadata.permissions.uppercased().contains("R") else {
            throw CocoaError(.fileReadNoPermission)
        }
        if unified {
            app.presentUnifiedSharing(
                forItem: metadata.fileId, localPath: localPath, remoteItemPath: metadata.path,
                forDomainIdentifier: domainIdentifier
            )
            return
        }
        guard legacyEnabled, let item = legacySharingItem(metadata, account: account, localPath: localPath),
              app.presentLegacySharing?(item, forDomainIdentifier: domainIdentifier) != nil
        else {
            throw CocoaError(.featureUnsupported)
        }
    }

    private static func legacySharingItem(_ metadata: SendableItemMetadata, account: Account, localPath: String) -> [String: String]? {
        guard !metadata.e2eEncrypted,
              let path = account.filesRootRelativePath(for: metadata.remotePath(), sourceMetadata: metadata),
              !path.isEmpty
        else { return nil }

        var item = [
            "localPath": localPath,
            "remotePath": "/" + path,
            "fileId": metadata.fileId,
            "directory": String(metadata.directory),
            "size": String(metadata.size),
            "modified": String(Int64(metadata.date.timeIntervalSince1970))
        ]
        if metadata.lock, let expiry = metadata.lockTimeOut {
            item["lockOwner"] = metadata.lockOwnerDisplayName ?? metadata.lockOwner
            item["lockExpiry"] = String(Int64(expiry.timeIntervalSince1970))
        }
        if metadata.status == Status.downloadError.rawValue || metadata.hasUploadError {
            item["status"] = "error"
        } else if metadata.isDownloadUpload {
            item["status"] = "syncing"
        } else if metadata.uploaded {
            item["status"] = "synced"
        }
        return item
    }
}
