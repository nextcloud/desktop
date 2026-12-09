//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GRDB

///
/// Row of the `itemMetadata` table.
///
/// Carries the fields of ``SendableItemMetadata`` plus the two normalized location keys the location queries run on. The keys follow `serverUrl` and `fileName` whenever those change through this type.
///
/// Rows are read and written by the explicit conversion in `ItemMetadataRecord+Row.swift`: dates as seconds since the reference date, arrays as JSON text.
///
/// The Swift `serverUrl` property contains the full URL of the folder that holds
/// the item. The SQLite column `itemMetadata.serverUrl` instead stores a string
/// relative to the account's Files or Trash root when the folder matches one.
/// For example, with a Files root of
/// `https://cloud.example.com/remote.php/dav/files/alice`, the folder URL
/// `https://cloud.example.com/remote.php/dav/files/alice/Docs` is written as
/// `files:/Docs`. The row decoder adds the root back before returning `serverUrl`.
/// The `itemMetadata.path` column uses the same prefixes, but the decoder returns
/// a NextcloudKit parent path such as `/remote.php/dav/files/alice/Docs/`.
///
/// The table's `revision`, `reportedRevision` and `scannedRemoteState` columns are deliberately absent here. The upsert assigns every column of this type on conflict, and all three must survive every rewrite of a row: a trigger raises `revision` on every write of a column of this type, `reportedRevision` is written only by `FilesDatabaseManager.markReported(_:unless:)` and the carry of the mark across an unchanged rewrite, and `scannedRemoteState` only by the working-set scan.
///
struct ItemMetadataRecord: ItemMetadata, Equatable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "itemMetadata"

    var ocId: String
    var account: String
    var checksums: String
    var chunkUploadId: String?
    var classFile: String
    var commentsUnread: Bool
    var contentType: String
    var creationDate: Date
    var dataFingerprint: String
    var date: Date
    var syncTime: Date
    var deleted: Bool
    var directory: Bool
    var downloadURL: String
    var e2eEncrypted: Bool
    var etag: String
    var fileProviderContentVersion: String?
    var favorite: Bool
    var fileId: String
    var fileName: String
    var fileNameView: String
    var hasPreview: Bool
    var hidden: Bool
    var iconName: String
    var iconUrl: String
    var isLockFileOfLocalOrigin: Bool
    var mountType: String
    var name: String
    var note: String
    var ownerId: String
    var ownerDisplayName: String
    var livePhotoFile: String?
    var lock: Bool
    var lockOwner: String?
    var lockOwnerEditor: String?
    var lockOwnerType: Int?
    var lockOwnerDisplayName: String?
    var lockTime: Date?
    var lockTimeOut: Date?
    var lockToken: String?
    var path: String
    var permissions: String
    var quotaUsedBytes: Int64
    var quotaAvailableBytes: Int64
    var resourceType: String
    var richWorkspace: String?
    /// The full folder URL used by callers. SQLite writes `storedServerUrl` instead.
    var serverUrl: String
    var session: String?
    var sessionError: String?
    var sessionTaskIdentifier: Int?
    var sharePermissionsCollaborationServices: Int
    var sharePermissionsCloudMesh: [String]
    var shareType: [Int]
    var size: Int64
    var status: Int
    var tags: [String]
    var downloaded: Bool
    var uploaded: Bool
    var keepDownloaded: Bool
    var visitedDirectory: Bool
    var trashbinFileName: String
    var trashbinOriginalLocation: String
    var trashbinDeletionTime: Date
    var uploadDate: Date
    var urlBase: String
    var user: String
    var userId: String

    /// The SQLite lookup key for `storedServerUrl`, normalized to Unicode NFC.
    /// For example, `files:/Cafe\u{0301}` becomes `files:/Café`. If the stored location
    /// is a full URL, the key is the normalized form of that URL.
    var normalizedServerUrl: String

    /// NFC form of `fileName`, maintained by this type.
    var normalizedFileName: String

    /// Columns whose stored value could not be decoded and were replaced by their empty value. Not stored; filled when a row is read.
    var unreadableColumns: [String] = []
    enum CodingKeys: String, CodingKey, ColumnExpression, CaseIterable {
        case ocId
        case account
        case checksums
        case chunkUploadId
        case classFile
        case commentsUnread
        case contentType
        case creationDate
        case dataFingerprint
        case date
        case deleted
        case directory
        case downloaded
        case downloadURL
        case e2eEncrypted
        case etag
        case favorite
        case fileId
        case fileName
        case fileNameView
        case fileProviderContentVersion
        case hasPreview
        case hidden
        case iconName
        case iconUrl
        case isLockFileOfLocalOrigin
        case keepDownloaded
        case livePhotoFile
        case lock
        case lockOwner
        case lockOwnerDisplayName
        case lockOwnerEditor
        case lockOwnerType
        case lockTime
        case lockTimeOut
        case lockToken
        case mountType
        case name
        case normalizedFileName
        case normalizedServerUrl
        case note
        case ownerDisplayName
        case ownerId
        case path
        case permissions
        case quotaAvailableBytes
        case quotaUsedBytes
        case resourceType
        case richWorkspace
        case serverUrl
        case session
        case sessionError
        case sessionTaskIdentifier
        case sharePermissionsCloudMesh
        case sharePermissionsCollaborationServices
        case shareType
        case size
        case status
        case syncTime
        case tags
        case trashbinDeletionTime
        case trashbinFileName
        case trashbinOriginalLocation
        case uploadDate
        case uploaded
        case urlBase
        case user
        case userId
        case visitedDirectory
    }

    init(_ value: any ItemMetadata) {
        let paths = PersistedItemPaths.forMetadata(value)
        ocId = value.ocId
        account = value.account
        checksums = value.checksums
        chunkUploadId = value.chunkUploadId
        classFile = value.classFile
        commentsUnread = value.commentsUnread
        contentType = value.contentType
        creationDate = value.creationDate
        dataFingerprint = value.dataFingerprint
        date = value.date
        syncTime = value.syncTime
        deleted = value.deleted
        directory = value.directory
        downloadURL = value.downloadURL
        e2eEncrypted = value.e2eEncrypted
        etag = value.etag
        fileProviderContentVersion = value.fileProviderContentVersion
        favorite = value.favorite
        fileId = value.fileId
        fileName = value.fileName
        fileNameView = value.fileNameView
        hasPreview = value.hasPreview
        hidden = value.hidden
        iconName = value.iconName
        iconUrl = value.iconUrl
        isLockFileOfLocalOrigin = value.isLockFileOfLocalOrigin
        mountType = value.mountType
        name = value.name
        note = value.note
        ownerId = value.ownerId
        ownerDisplayName = value.ownerDisplayName
        livePhotoFile = value.livePhotoFile
        lock = value.lock
        lockOwner = value.lockOwner
        lockOwnerEditor = value.lockOwnerEditor
        lockOwnerType = value.lockOwnerType
        lockOwnerDisplayName = value.lockOwnerDisplayName
        lockTime = value.lockTime
        lockTimeOut = value.lockTimeOut
        lockToken = value.lockToken
        path = value.path
        permissions = value.permissions
        quotaUsedBytes = value.quotaUsedBytes
        quotaAvailableBytes = value.quotaAvailableBytes
        resourceType = value.resourceType
        richWorkspace = value.richWorkspace
        serverUrl = value.serverUrl
        session = value.session
        sessionError = value.sessionError
        sessionTaskIdentifier = value.sessionTaskIdentifier
        sharePermissionsCollaborationServices = value.sharePermissionsCollaborationServices
        sharePermissionsCloudMesh = value.sharePermissionsCloudMesh
        shareType = value.shareType
        size = value.size
        status = value.status
        tags = value.tags
        downloaded = value.downloaded
        uploaded = value.uploaded
        keepDownloaded = value.keepDownloaded
        visitedDirectory = value.visitedDirectory
        trashbinFileName = value.trashbinFileName
        trashbinOriginalLocation = value.trashbinOriginalLocation
        trashbinDeletionTime = value.trashbinDeletionTime
        uploadDate = value.uploadDate
        urlBase = paths.serverUrl
        userId = paths.userId
        user = value.user
        if user.isEmpty,
           value.urlBase != urlBase || value.userId != userId,
           account.hasSuffix(" " + urlBase)
        {
            user = String(account.dropLast(paths.serverUrl.count + 1))
        }
        let storedServerUrl = paths.storedParent(for: value.serverUrl, fileName: value.fileName)
        normalizedServerUrl = storedServerUrl.precomposedStringWithCanonicalMapping
        normalizedFileName = value.fileName.precomposedStringWithCanonicalMapping
    }

    var persistedPaths: PersistedItemPaths {
        PersistedItemPaths(serverUrl: urlBase, userId: userId)
    }

    var storedServerUrl: String {
        persistedPaths.storedParent(for: serverUrl, fileName: fileName)
    }

    var storedPath: String {
        persistedPaths.storedPath(for: path)
    }

    /// The row as the value type handed to the rest of the extension.
    var metadata: SendableItemMetadata {
        SendableItemMetadata(value: self)
    }

    /// Set the raw location and its normalized keys together.
    mutating func updateLocation(serverUrl: String, fileName: String) {
        self.serverUrl = serverUrl
        self.fileName = fileName
        normalizedServerUrl = storedServerUrl.precomposedStringWithCanonicalMapping
        normalizedFileName = fileName.precomposedStringWithCanonicalMapping
    }
}
