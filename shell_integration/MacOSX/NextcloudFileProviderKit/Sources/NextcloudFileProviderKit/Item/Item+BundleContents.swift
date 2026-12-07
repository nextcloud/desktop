//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import CryptoKit
@preconcurrency import FileProvider
import Foundation
import NextcloudCapabilitiesKit
import NextcloudFileProviderXPC
import NextcloudKit

extension Item {
    /// A file or folder inside a local bundle, with its path relative to the bundle.
    typealias BundleEntry = (relativePath: String, isDirectory: Bool, size: Int64, creationDate: Date?, modificationDate: Date?)

    /// The outcome of a bundle transfer: the bundle afterwards, whether a conflict stopped the transfer, or an error.
    typealias BundleTransferResult = (item: Item?, conflict: Bool, error: Error?)

    ///
    /// Lists the contents of the local bundle at `url`, each folder before its contents, together with the first entry which keeps the bundle from being synchronized: a symbolic link, an executable, or a name the server refuses.
    ///
    /// The server stores neither symbolic links nor file modes, and a bundle synchronized without them is corrupt. A name the server refuses would leave the bundle half transferred.
    ///
    static func bundleEntries(at url: URL, account: Account, remoteInterface: RemoteInterface) async throws -> (entries: [BundleEntry], unsupportedEntry: String?) {
        let fileManager = FileManager.default

        var fetchedCapabilities = await remoteInterface.currentCapabilities(account: account).capabilities

        if fetchedCapabilities == nil {
            fetchedCapabilities = await RetrievedCapabilitiesActor.shared.getCapabilities(for: account.ncKitAccount)?.capabilities
        }

        // Without the server's rules, a refused name would only show partway through the transfer.
        guard let capabilities = fetchedCapabilities else {
            throw NSFileProviderError(.serverUnreachable)
        }

        var entries: [BundleEntry] = []

        for relativePath in try fileManager.subpathsOfDirectory(atPath: url.path).sorted() {
            let entryUrl = url.appendingPathComponent(relativePath)
            let attributes = try fileManager.attributesOfItem(atPath: entryUrl.path)
            let type = attributes[.type] as? FileAttributeType

            guard type != .typeSymbolicLink, !serverRefuses((relativePath as NSString).lastPathComponent, capabilities: capabilities) else {
                return ([], relativePath)
            }

            if type == .typeRegular, let permissions = attributes[.posixPermissions] as? NSNumber, permissions.intValue & 0o111 != 0, holdsCode(at: entryUrl) {
                return ([], relativePath)
            }

            entries.append((
                relativePath: relativePath,
                isDirectory: type == .typeDirectory,
                size: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
                creationDate: attributes[.creationDate] as? Date,
                modificationDate: attributes[.modificationDate] as? Date
            ))
        }

        return (entries, nil)
    }

    ///
    /// Whether the server refuses an entry `name`, by its fixed rules and by those it announces in its capabilities.
    ///
    /// A control character, as in the `Icon\r` file of a custom Finder icon, is refused too.
    ///
    private static func serverRefuses(_ name: String, capabilities: Capabilities) -> Bool {
        let lowercased = name.lowercased()
        let basename = name.dropFirst().firstIndex(of: ".").map { String(name[..<$0]) } ?? name
        let files = capabilities.files
        let names = Set(([".htaccess"] + (files?.blackListedFiles ?? []) + (files?.forbiddenFilenames ?? [])).map { $0.lowercased() })
        let extensions = [".part", ".filepart"] + (files?.forbiddenFilenameExtensions ?? [])

        return name.utf8.count > maximumNameBytes
            || name.contains("\\")
            || name.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
            || names.contains(lowercased)
            || (files?.forbiddenFilenameBasenames ?? []).contains { $0.lowercased() == basename.lowercased() }
            || (files?.forbiddenFilenameCharacters ?? []).contains { !$0.isEmpty && name.contains($0) }
            || extensions.contains { !$0.isEmpty && lowercased.hasSuffix($0.lowercased()) }
    }

    ///
    /// Whether a file with an execute bit holds code, so that a document copied from a volume which marks every file executable still counts as a document.
    ///
    private static func holdsCode(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return true
        }

        defer { try? handle.close() }

        let head = [UInt8]((try? handle.read(upToCount: 4)) ?? Data())

        if head.count >= 2, head[0] == 0x23, head[1] == 0x21 {
            return true
        }

        guard head.count == 4 else {
            return false
        }

        let magic = UInt32(head[0]) << 24 | UInt32(head[1]) << 16 | UInt32(head[2]) << 8 | UInt32(head[3])
        // Mach-O and universal binaries, in either byte order.
        return [0xFEED_FACE, 0xFEED_FACF, 0xCEFA_EDFE, 0xCFFA_EDFE, 0xCAFE_BABE, 0xBEBA_FECA, 0xCAFE_BABF, 0xBFBA_FECA].contains(magic)
    }

    ///
    /// Reports that a bundle does not fit into the available server quota.
    ///
    private static func reportInsufficientQuota(remotePath: String, fileName: String, fileBytes: Int64?, availableBytes: Int64?, account: Account, domain: NSFileProviderDomain?, appProxy: (any AppProtocol)?, log: any FileProviderLogging) async {
        InsufficientQuotaReporter.reportItem(relativePath: remotePath.replacingOccurrences(of: account.davFilesUrl, with: ""), fileName: fileName, fileBytes: fileBytes, availableBytes: availableBytes, domainIdentifier: domain?.identifier, appProxy: appProxy, log: log)
        await InsufficientQuotaReporter.reportSummary(domainIdentifier: domain?.identifier, appProxy: appProxy, log: log)
    }

    ///
    /// Whether the files of a bundle to be created at `remotePath` exceed the quota available in its parent folder, which is then reported, so that a refusal leaves nothing on the server.
    ///
    private static func exceedsQuota(_ entries: [BundleEntry], at remotePath: String, fileName: String, account: Account, remoteInterface: RemoteInterface, domain: NSFileProviderDomain?, appProxy: (any AppProtocol)?, log: any FileProviderLogging) async -> Bool {
        guard let lastSlash = remotePath.lastIndex(of: "/") else {
            return false
        }

        let totalBytes = entries.reduce(Int64(0)) { $0 + ($1.isDirectory ? 0 : $1.size) }
        let (_, files, _, readError) = await remoteInterface.enumerate(remotePath: String(remotePath[..<lastSlash]), depth: .target, showHiddenFiles: true, includeHiddenFiles: [], requestBody: nil, account: account, options: .init(), taskHandler: { _ in })

        guard readError == .success, let available = files.first?.quotaAvailableBytes, available >= 0, totalBytes > available else {
            return false
        }

        FileProviderLogger(category: "Item", log: log).info("Refusing to create a bundle larger than the available server quota.", [.name: fileName])
        await reportInsufficientQuota(remotePath: remotePath, fileName: fileName, fileBytes: totalBytes, availableBytes: available, account: account, domain: domain, appProxy: appProxy, log: log)
        return true
    }

    /// The longest entry name in bytes the server accepts.
    private static let maximumNameBytes = 250

    /// How far the server's date of a file may be from the local one for the file to count as this client's own write, since the server keeps whole seconds.
    private static let ownWriteDateTolerance: TimeInterval = 1

    /// The key of a bundle entry: its relative path in NFC, so that local and server spellings of the same name match.
    private static func bundleKey(_ relativePath: String) -> String {
        relativePath.precomposedStringWithCanonicalMapping
    }

    ///
    /// The name of the copy that keeps the local version of a bundle in a conflict, in the format of the desktop client's conflict files.
    ///
    static func bundleConflictCopyName(for filename: String, date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmmss"
        let marker = " (conflicted copy \(formatter.string(from: date)))"
        let fileExtension = (filename as NSString).pathExtension

        guard !fileExtension.isEmpty else {
            return filename + marker
        }

        return (filename as NSString).deletingPathExtension + marker + "." + fileExtension
    }

    ///
    /// Creates a bundle on the server and uploads its contents.
    ///
    /// When the folder already exists because an earlier create of this client was interrupted, the upload resumes in it. Any other existing folder is never merged into: the collision is returned, and the system renames the local bundle.
    ///
    static func createBundle(
        _ entries: [BundleEntry],
        from localUrl: URL,
        itemTemplate: NSFileProviderItem,
        remotePath: String,
        parentItemIdentifier: NSFileProviderItemIdentifier,
        parentKeepDownloaded: Bool,
        domain: NSFileProviderDomain?,
        account: Account,
        remoteInterface: RemoteInterface,
        forcedChunkSize: Int?,
        progress: Progress,
        dbManager: FilesDatabaseManager,
        appProxy: (any AppProtocol)?,
        log: any FileProviderLogging
    ) async -> (Item?, Error?) {
        let logger = FileProviderLogger(category: "Item", log: log)

        // Only an unfinished create of this client leaves a bundle base which never recorded a version. Its folder may have been deleted on the server since.
        var resumable = dbManager.itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: remotePath).flatMap { existing in
            !existing.deleted && dbManager.bundleSyncBase(ocId: existing.ocId)?[""]?.etag.isEmpty == true ? existing : nil
        }

        if resumable != nil {
            let (_, _, _, readError) = await remoteInterface.enumerate(remotePath: remotePath, depth: .target, showHiddenFiles: true, includeHiddenFiles: [], requestBody: nil, account: account, options: .init(), taskHandler: { _ in })

            // The row of a partial folder deleted on the server is retired, so a later retry cannot pick it instead of the new folder.
            if readError.isNotFoundError, let stale = resumable {
                dbManager.deleteItemMetadata(ocId: stale.ocId)
                resumable = nil
            }
        }

        // A resumed create already holds part of the bundle on the server, so its remaining files are checked by the transfer instead.
        if resumable == nil, await exceedsQuota(entries, at: remotePath, fileName: itemTemplate.filename, account: account, remoteInterface: remoteInterface, domain: domain, appProxy: appProxy, log: log) {
            return (nil, NSFileProviderError(.insufficientQuota))
        }

        let (createdItem, error) = await createNewFolder(
            itemTemplate: itemTemplate,
            remotePath: remotePath,
            parentItemIdentifier: parentItemIdentifier,
            parentKeepDownloaded: parentKeepDownloaded,
            domain: domain,
            account: account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: dbManager,
            adoptsExistingFolder: false,
            log: log
        )
        var rootItem = createdItem

        if let error {
            let nsError = error as NSError

            guard nsError.domain == NSFileProviderErrorDomain, nsError.code == NSFileProviderError.filenameCollision.rawValue, let resumable else {
                return (nil, error)
            }

            logger.info("Resuming the upload of a bundle this client started creating.", [.item: resumable.ocId, .name: itemTemplate.filename])

            rootItem = await Item(
                metadata: resumable,
                parentItemIdentifier: parentItemIdentifier,
                account: account,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                displayFileActions: false,
                remoteSupportsTrash: remoteInterface.supportsTrash(account: account),
                log: log
            )
        } else if let createdItem {
            guard dbManager.setBundleSyncBaseEntry(ocId: createdItem.metadata.ocId, path: "", entry: ("", true, 0, 0), durability: .full) else {
                return (nil, NSFileProviderError(.cannotSynchronize))
            }
        }

        guard let rootItem else {
            return (nil, NSFileProviderError(.cannotSynchronize))
        }

        let (item, conflict, uploadError) = await rootItem.uploadBundleContents(
            entries,
            from: localUrl,
            remotePath: remotePath,
            replacesServerCopy: false,
            baseContentVersion: nil,
            domain: domain,
            forcedChunkSize: forcedChunkSize,
            progress: progress,
            dbManager: dbManager,
            appProxy: appProxy
        )

        guard !conflict else {
            logger.info("Not completing a new bundle whose server folder was changed by someone else.", [.item: rootItem.itemIdentifier, .name: itemTemplate.filename])
            return (nil, NSFileProviderError(.filenameCollision))
        }

        return (item, uploadError)
    }

    ///
    /// Uploads a changed local bundle. When the server copy changed too, keeps both versions without writing to the server copy.
    ///
    /// - Parameters:
    ///   - parentRemotePath: The server folder containing the bundle, where a conflict copy is created.
    ///   - baseVersion: The version of the bundle the local change is based on, as the system reports it.
    ///   - serverVersionKept: Called when the server version was kept and the local bundle must be replaced by it.
    ///
    func modifyBundleContents(
        _ entries: [BundleEntry],
        from localUrl: URL,
        remotePath: String,
        parentRemotePath: String,
        baseVersion: NSFileProviderItemVersion,
        options: NSFileProviderModifyItemOptions,
        domain: NSFileProviderDomain?,
        forcedChunkSize: Int?,
        progress: Progress,
        dbManager: FilesDatabaseManager,
        appProxy: (any AppProtocol)?,
        serverVersionKept: (@Sendable () -> Void)?
    ) async -> (Item?, Error?) {
        let wasUnconfirmed = dbManager.bundleSyncBase(ocId: metadata.ocId)?[""]?.size == FilesDatabaseManager.bundleBaseUnconfirmedDownload
        let (item, conflict, error) = await uploadBundleContents(
            entries,
            from: localUrl,
            remotePath: remotePath,
            replacesServerCopy: true,
            baseContentVersion: String(data: baseVersion.contentVersion, encoding: .utf8),
            domain: domain,
            forcedChunkSize: forcedChunkSize,
            progress: progress,
            dbManager: dbManager,
            appProxy: appProxy
        )

        guard conflict else {
            return (item, error)
        }

        if #available(macOS 26.0, *), options.contains(.failOnConflict) {
            logger.info("Bundle changed on both sides, letting the system keep both versions.", [.item: itemIdentifier, .name: filename])
            return (nil, NSFileProviderError(.localVersionConflictingWithServer))
        }

        func updateOwnBaseRow(_ change: (inout FilesDatabaseManager.BundleSyncBaseEntry) -> Void) {
            guard var row = dbManager.bundleSyncBase(ocId: metadata.ocId)?[""], !row.etag.isEmpty else {
                return
            }

            change(&row)
            dbManager.setBundleSyncBaseEntry(ocId: metadata.ocId, path: "", entry: row, durability: .full)
        }

        // The copy's name is kept with the bundle's base, so that a retry resumes an unfinished copy even when the bundle changed meanwhile. A finished copy is never written to again: someone may already work on it.
        var copyDate = dbManager.bundleSyncBase(ocId: metadata.ocId)?[""].flatMap { $0.modificationDate > 0 ? Date(timeIntervalSince1970: $0.modificationDate) : nil } ?? entries.compactMap(\.modificationDate).max() ?? Date()
        var copyName = Self.bundleConflictCopyName(for: filename, date: copyDate)
        var copyRead = await Self.readBundleServerUrl(parentRemotePath + "/" + copyName, account: account, remoteInterface: remoteInterface, dbManager: dbManager, depth: .target, log: logger.log)

        while let existing = copyRead.metadatas?.first, dbManager.bundleSyncBase(ocId: existing.ocId)?[""]?.etag.isEmpty == false {
            copyDate = copyDate.addingTimeInterval(1)
            copyName = Self.bundleConflictCopyName(for: filename, date: copyDate)
            copyRead = await Self.readBundleServerUrl(parentRemotePath + "/" + copyName, account: account, remoteInterface: remoteInterface, dbManager: dbManager, depth: .target, log: logger.log)
        }

        updateOwnBaseRow { $0.modificationDate = copyDate.timeIntervalSince1970 }

        let copyPath = parentRemotePath + "/" + copyName
        logger.info("Bundle changed on both sides, uploading the local version as a conflict copy.", [.item: itemIdentifier, .name: copyName])

        if copyRead.error?.isNotFoundError == true {
            // The row of an own partial copy deleted on the server is retired, so it cannot hold back the listing of the new copy folder.
            if let stale = dbManager.itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: copyPath), stale.retainsLocalUpload {
                dbManager.deleteItemMetadata(ocId: stale.ocId)
            }

            if await Self.exceedsQuota(entries, at: copyPath, fileName: copyName, account: account, remoteInterface: remoteInterface, domain: domain, appProxy: appProxy, log: logger.log) {
                return (nil, NSFileProviderError(.insufficientQuota))
            }

            let (_, _, _, createError) = await remoteInterface.createFolder(remotePath: copyPath, account: account, options: .init(), taskHandler: { _ in })

            guard createError == .success || createError.matchesCollisionError else {
                return (nil, createError.isTransientRefusalError ? createError.transientRefusalFileProviderError : createError.fileProviderError ?? NSFileProviderError(.cannotSynchronize))
            }

            copyRead = await Self.readBundleServerUrl(copyPath, account: account, remoteInterface: remoteInterface, dbManager: dbManager, depth: .target, log: logger.log)
        }

        guard copyRead.error == nil || copyRead.error == .success, let copyMetadata = copyRead.metadatas?.first else {
            return (nil, NSFileProviderError(.cannotSynchronize))
        }

        let copyItem = await Item(
            metadata: copyMetadata,
            parentItemIdentifier: parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: false,
            remoteSupportsTrash: remoteInterface.supportsTrash(account: account),
            log: logger.log
        )

        let (_, copyConflict, copyError) = await copyItem.uploadBundleContents(
            entries,
            from: localUrl,
            remotePath: copyPath,
            replacesServerCopy: false,
            baseContentVersion: nil,
            domain: domain,
            forcedChunkSize: forcedChunkSize,
            progress: progress,
            dbManager: dbManager,
            appProxy: appProxy
        )

        guard !copyConflict, copyError == nil else {
            logger.error("Could not complete the conflict copy of a bundle. The bundle stays as it is on both sides.", [.item: itemIdentifier, .name: copyName, .error: copyError])
            return (nil, copyError ?? NSFileProviderError(.cannotSynchronize))
        }

        // The download which replaces the local bundle is the one base that may not reach the disk, as when the bundle changes again meanwhile.
        updateOwnBaseRow {
            $0.modificationDate = 0
            $0.size = wasUnconfirmed ? FilesDatabaseManager.bundleBaseAwaitingDownloadAfterRepeatedConflict : FilesDatabaseManager.bundleBaseAwaitingDownloadAfterConflict
        }

        let serverRead = await Self.readBundleServerUrl(remotePath, account: account, remoteInterface: remoteInterface, dbManager: dbManager, depth: .target, log: logger.log)

        guard serverRead.error == nil || serverRead.error == .success, let serverMetadata = dbManager.itemMetadata(ocId: metadata.ocId) else {
            return (nil, NSFileProviderError(.cannotSynchronize))
        }

        if let domain, let manager = NSFileProviderManager(for: domain) {
            Task {
                try? await manager.signalEnumerator(for: .workingSet)
            }
        }

        serverVersionKept?()

        return await (Item(
            metadata: serverMetadata,
            parentItemIdentifier: parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: serverMetadata.contentType),
            remoteSupportsTrash: remoteInterface.supportsTrash(account: account),
            log: logger.log
        ), nil)
    }

    ///
    /// Records a bundle this client downloaded completely as the base of its next modification, unless the bundle changed on the server during the download.
    ///
    /// - Parameters:
    ///   - metadatas: The listings the download used, including the bundle itself.
    ///   - localUrl: Where the download wrote the bundle.
    ///   - contentVersion: The content version of the bundle reported to the system with the download.
    ///
    func recordDownloadedBundle(_ metadatas: some Collection<SendableItemMetadata>, at localUrl: URL, contentVersion: Data, dbManager: FilesDatabaseManager) async {
        guard let root = metadatas.first(where: { $0.ocId == metadata.ocId }) else {
            return
        }

        let reportedVersion = String(data: contentVersion, encoding: .utf8) ?? ""

        // A bundle changed during its download may hold a mix of versions, so it gets no entries and its next modification keeps both versions. Its own row keeps it counting as one unit, as the system knows it.
        let check = await Self.readBundleServerUrl(root.remotePath(), account: account, remoteInterface: remoteInterface, dbManager: dbManager, depth: .target, log: logger.log)

        guard check.error == nil || check.error == .success, check.metadatas?.first?.etag == root.etag else {
            logger.info("The bundle changed during its download. Recording no entries for it.", [.item: metadata.ocId, .name: filename])
            dbManager.replaceBundleSyncBase(ocId: metadata.ocId, entries: ["": (reportedVersion, true, FilesDatabaseManager.bundleBaseTrusted, 0)])
            return
        }

        let rootPath = root.remotePath() + "/"
        let afterConflict = dbManager.bundleSyncBase(ocId: metadata.ocId)?[""]?.size == FilesDatabaseManager.bundleBaseAwaitingDownloadAfterConflict
        var entries: [String: FilesDatabaseManager.BundleSyncBaseEntry] = ["": (reportedVersion, true, afterConflict ? FilesDatabaseManager.bundleBaseUnconfirmedDownload : FilesDatabaseManager.bundleBaseTrusted, 0)]

        for entry in metadatas where entry.remotePath().hasPrefix(rootPath) {
            let relativePath = String(entry.remotePath().dropFirst(rootPath.count))
            let attributes = try? FileManager.default.attributesOfItem(atPath: localUrl.appendingPathComponent(relativePath).path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? FilesDatabaseManager.bundleBaseUnknownLocalValue
            let modificationDate = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? Double(FilesDatabaseManager.bundleBaseUnknownLocalValue)
            entries[Self.bundleKey(relativePath)] = (entry.directory ? "" : entry.etag, entry.directory, size, modificationDate)
        }

        dbManager.replaceBundleSyncBase(ocId: metadata.ocId, entries: entries)
    }

    ///
    /// Brings the server copy of this bundle in line with a local bundle.
    ///
    /// The bundle counts as one unit. When the server copy differs anywhere from what this client last wrote or downloaded, or the local bundle does not hold a download requested after a conflict, nothing is written and the result reports a conflict.
    /// Every file write also carries a precondition, so a change another client makes during the transfer is never overwritten: the server refuses the write and the result reports a conflict.
    /// New and changed files go first, and removals only follow when the server copy still matches, so another client's change found on the way never loses files its version needs.
    /// When the transfer replaces an existing server copy, the files first go to the server's upload area. Only when all of them are there and the server copy is unchanged are they placed, so a refusal, an interruption or another client's change while the bytes travel leaves the server copy as it was.
    /// Each completed write is recorded at once, so an interrupted transfer resumes on the next attempt.
    ///
    /// - Parameters:
    ///   - entries: The contents of the local bundle, as listed by ``bundleEntries(at:account:remoteInterface:)``.
    ///   - localUrl: The local bundle.
    ///   - remotePath: The bundle's existing folder on the server.
    ///   - replacesServerCopy: `true` for a bundle this client transferred before, which must then match its recorded base. `false` for a bundle this client creates, whose folder may still hold an interrupted earlier attempt.
    ///   - baseContentVersion: The content version the local change is based on, as the system reports it, or `nil`.
    ///
    func uploadBundleContents(
        _ entries: [BundleEntry],
        from localUrl: URL,
        remotePath: String,
        replacesServerCopy: Bool,
        baseContentVersion: String?,
        domain: NSFileProviderDomain?,
        forcedChunkSize: Int?,
        progress: Progress,
        dbManager: FilesDatabaseManager,
        appProxy: (any AppProtocol)?
    ) async -> BundleTransferResult {
        let ocId = metadata.ocId
        let isCancelled: @Sendable () -> Bool = { [progress] in progress.isCancelled || Task.isCancelled }
        let taskHandler: @Sendable (URLSessionTask) -> Void = { [itemIdentifier] task in
            if let domain {
                NSFileProviderManager(for: domain)?.register(task, forItemWithIdentifier: itemIdentifier, completionHandler: { _ in })
            }
        }

        guard var base = dbManager.bundleSyncBase(ocId: ocId) else {
            return (nil, false, NSFileProviderError(.cannotSynchronize))
        }

        if replacesServerCopy, let baseContentVersion, !baseContentVersion.isEmpty, let recorded = base[""]?.etag, !recorded.isEmpty, recorded != baseContentVersion {
            logger.info("The local bundle is based on another version than the one this client last transferred.", [.item: itemIdentifier, .name: filename])
            return (nil, true, nil)
        }

        // Listings leave a folder in upload state alone, so the system does not see a half transferred bundle as a change of the server copy.
        guard dbManager.setStatusForItemMetadata(metadata, status: .uploading) != nil else {
            return (nil, false, NSFileProviderError(.cannotSynchronize))
        }

        var finished = false

        func setStatus(_ status: Status, uploaded: Bool) {
            if var current = dbManager.itemMetadata(ocId: ocId) {
                current.status = status.rawValue
                current.uploaded = uploaded
                dbManager.addItemMetadata(current)
            }
        }

        // A failed transfer stays in upload state, so listings keep leaving it alone and a create can resume.
        defer {
            if !finished {
                setStatus(.uploadError, uploaded: false)
            }
        }

        func conflict(_ message: String) -> BundleTransferResult {
            logger.info(message, [.item: itemIdentifier, .name: filename])
            setStatus(.normal, uploaded: true)
            finished = true
            return (nil, true, nil)
        }

        func failure(_ error: NKError) async -> BundleTransferResult {
            if error.isCancelledError || isCancelled() {
                return (nil, false, CocoaError(.userCancelled))
            }

            if error.isPreconditionFailedError {
                return conflict("The server copy of the bundle changed during the transfer.")
            }

            logger.error("Could not transfer the bundle.", [.item: itemIdentifier, .name: filename, .error: error])

            if error.isGoingOverQuotaError {
                await Self.reportInsufficientQuota(remotePath: remotePath, fileName: filename, fileBytes: nil, availableBytes: nil, account: account, domain: domain, appProxy: appProxy, log: logger.log)
            }

            // A missing path must not reach the system as a missing item, which would remove the local bundle.
            if error.isNotFoundError {
                return (nil, false, NSFileProviderError(.cannotSynchronize))
            }

            if error.isTransientRefusalError {
                return (nil, false, error.transientRefusalFileProviderError)
            }

            return (nil, false, error.fileProviderError ?? NSFileProviderError(.cannotSynchronize))
        }

        func differs(_ serverEntries: [String: SendableItemMetadata], from recorded: [String: FilesDatabaseManager.BundleSyncBaseEntry], requiringRecorded: Bool) -> Bool {
            serverEntries.contains { key, entry in
                guard let known = recorded[key], known.directory == entry.directory else {
                    return true
                }

                return !entry.directory && known.etag != entry.etag
            } || (requiringRecorded && recorded.keys.contains { !$0.isEmpty && serverEntries[$0] == nil })
        }

        var verifiedRootEtag: String?

        func verifyServerCopy() async -> BundleTransferResult? {
            let after = await readBundleTree(at: remotePath, dbManager: dbManager, taskHandler: taskHandler, isCancelled: isCancelled)

            guard let afterRoot = after.root, let recorded = dbManager.bundleSyncBase(ocId: ocId) else {
                return await failure(after.error ?? .invalidData)
            }

            verifiedRootEtag = afterRoot.etag
            return differs(after.entries, from: recorded, requiringRecorded: true) ? conflict("Someone else changed the bundle during the transfer.") : nil
        }

        // The server answers a precondition on a path removed meanwhile with a missing path, not a failed precondition, so a missing path means a conflict when the server copy changed.
        func changedOrFailure(_ error: NKError) async -> BundleTransferResult {
            if error.isNotFoundError, let changed = await verifyServerCopy() {
                return changed
            }

            return await failure(error)
        }

        let server = await readBundleTree(at: remotePath, dbManager: dbManager, taskHandler: taskHandler, isCancelled: isCancelled)

        // The database refuses a listing which puts another item where a bundle in transfer is, so only the server's answer tells whether the folder was replaced.
        if server.error == .staleRemoteRead {
            let (_, files, _, readError) = await remoteInterface.enumerate(remotePath: remotePath, depth: .target, showHiddenFiles: true, includeHiddenFiles: [], requestBody: nil, account: account, options: .init(), taskHandler: taskHandler)

            if readError == .success, let listed = files.first, !listed.ocId.isEmpty, listed.ocId != ocId {
                return conflict("The server folder of the bundle was replaced.")
            }
        }

        guard let root = server.root else {
            // Back out of upload state, so the next listing reports the deletion and the system can decide about the local bundle.
            if server.error?.isNotFoundError == true {
                setStatus(.normal, uploaded: true)
                finished = true

                if let domain, let manager = NSFileProviderManager(for: domain) {
                    Task {
                        try? await manager.signalEnumerator(for: .workingSet)
                    }
                }
            }

            return await failure(server.error ?? .invalidData)
        }

        guard root.ocId == ocId else {
            return conflict("The server folder of the bundle was replaced.")
        }

        var localEntries: [String: BundleEntry] = [:]

        for entry in entries {
            localEntries[Self.bundleKey(entry.relativePath)] = entry
        }

        // A write of this client whose response was lost is recognized by matching the local entry, rather than taken for someone else's.
        // A file is recorded without a local size and date, so it is uploaded again over the adopted version.
        for (key, entry) in server.entries where base[key].map({ $0.directory != entry.directory || (!entry.directory && $0.etag != entry.etag) }) ?? true {
            guard let local = localEntries[key], local.isDirectory == entry.directory else {
                continue
            }

            guard entry.directory || (local.size == entry.size && local.modificationDate.map { abs(entry.date.timeIntervalSince($0)) < Self.ownWriteDateTolerance } == true) else {
                continue
            }

            let unknown = FilesDatabaseManager.bundleBaseUnknownLocalValue
            let adopted = (etag: entry.directory ? "" : entry.etag, directory: entry.directory, size: entry.directory ? 0 : unknown, modificationDate: entry.directory ? 0 : Double(unknown))
            base[key] = adopted
            dbManager.setBundleSyncBaseEntry(ocId: ocId, path: key, entry: adopted)
        }

        // An entry gone from the server and from the local bundle was removed on both sides, as by a removal of this client whose response was lost.
        for key in base.keys where !key.isEmpty && server.entries[key] == nil && localEntries[key] == nil {
            base[key] = nil
            dbManager.removeBundleSyncBaseEntries(ocId: ocId, path: key)
        }

        let caseSensitiveVolume = (try? localUrl.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? false

        // Names which differ only in case cannot both exist in the local bundle, so every conflict copy would lose one of them again. The user has to rename one on the server.
        if !caseSensitiveVolume {
            var seen = Set<String>()

            if let duplicate = server.entries.keys.sorted().first(where: { !seen.insert($0.folding(options: .caseInsensitive, locale: nil)).inserted }) {
                logger.info("The server copy of the bundle has names which differ only in case.", [.item: itemIdentifier, .name: filename, .url: duplicate])

                if let domain {
                    ItemExclusionReporter.report(relativePath: remotePath.replacingOccurrences(of: account.davFilesUrl, with: ""), fileName: filename, reason: .bundleWithCaseOnlyNames(duplicate), domainIdentifier: domain.identifier, appProxy: appProxy, log: logger.log)
                }

                setStatus(.normal, uploaded: true)
                finished = true
                return (nil, false, NSFileProviderError(.cannotSynchronize))
            }
        }

        guard !differs(server.entries, from: base, requiringRecorded: replacesServerCopy), !replacesServerCopy || base[""] != nil else {
            return conflict("The server copy of the bundle differs from the version this client last transferred.")
        }

        // After a download, the local bundle shows that the system applied it by holding at least one file exactly as downloaded. Without that, the local bundle may be an older version, which must not replace the downloaded one.
        if replacesServerCopy, base[""]?.size == FilesDatabaseManager.bundleBaseUnconfirmedDownload {
            let downloadedFiles = base.filter { !$0.key.isEmpty && !$0.value.directory }
            let applied = downloadedFiles.isEmpty || entries.contains { local in
                guard !local.isDirectory, let known = downloadedFiles[Self.bundleKey(local.relativePath)] else {
                    return false
                }

                return known.size == local.size && known.modificationDate == local.modificationDate?.timeIntervalSince1970
            }

            guard applied else {
                return conflict("The local bundle does not hold the version this client last downloaded.")
            }
        }

        // Every server entry is now one this client wrote or downloaded, so those gone locally, or changed between file and folder, are this client's to remove.
        let replaced = server.entries.filter { key, entry in
            localEntries[key].map { $0.isDirectory != entry.directory } ?? true
        }

        let kindChangedKeys = replaced.keys.filter { localEntries[$0] != nil }

        func waitsForRemoval(_ key: String) -> Bool {
            kindChangedKeys.contains { key == $0 || key.hasPrefix($0 + "/") }
        }

        let pendingKeys = Set(entries.filter { local in
            guard !local.isDirectory else {
                return false
            }

            let key = Self.bundleKey(local.relativePath)

            guard let known = base[key], replaced[key] == nil, server.entries[key] != nil else {
                return true
            }

            return known.size != local.size || known.modificationDate != (local.modificationDate?.timeIntervalSince1970 ?? Double(FilesDatabaseManager.bundleBaseUnknownLocalValue))
        }.map { Self.bundleKey($0.relativePath) })

        let pendingBytes = entries.filter { pendingKeys.contains(Self.bundleKey($0.relativePath)) }.reduce(Int64(0)) { $0 + $1.size }

        if root.quotaAvailableBytes >= 0, pendingBytes > root.quotaAvailableBytes {
            logger.info("Refusing to transfer a bundle larger than the available server quota.", [.item: itemIdentifier, .name: filename])
            await Self.reportInsufficientQuota(remotePath: remotePath, fileName: filename, fileBytes: pendingBytes, availableBytes: root.quotaAvailableBytes, account: account, domain: domain, appProxy: appProxy, log: logger.log)
            return (nil, false, NSFileProviderError(.insufficientQuota))
        }

        // An empty file has nothing to stage, so it is written in place.
        let stagedKeys = replacesServerCopy ? Set(entries.filter { !$0.isDirectory && $0.size > 0 }.map { Self.bundleKey($0.relativePath) }).intersection(pendingKeys) : []

        // Bytes for files, one unit for each folder, each placement of a staged file, each removal and the final listing.
        progress.totalUnitCount = pendingBytes + Int64(entries.filter(\.isDirectory).count + stagedKeys.count + replaced.count) + 1
        progress.completedUnitCount = 0

        func existingEntry(_ key: String) -> SendableItemMetadata? {
            replaced[key] == nil ? server.entries[key] : nil
        }

        // Where each entry goes on the server: the path of the server entry it replaces, otherwise a new name in its parent.
        var targetPaths = ["": root.remotePath()]

        for entry in entries {
            let key = Self.bundleKey(entry.relativePath)
            targetPaths[key] = existingEntry(key)?.remotePath() ?? targetPaths[(key as NSString).deletingLastPathComponent].map { $0 + "/" + (entry.relativePath as NSString).lastPathComponent }
        }

        func writeOptions(_ key: String) -> NKRequestOptions {
            NKRequestOptions(customHeader: existingEntry(key).map { ["If-Match": "\"\($0.etag)\""] } ?? ["If-None-Match": "*"], queue: .global(qos: .utility))
        }

        func uploadIdentifier(_ key: String) -> String {
            existingEntry(key)?.ocId ?? ocId + "/" + SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        }

        var stagingFolders: [String: String] = [:]

        for entry in entries where stagedKeys.contains(Self.bundleKey(entry.relativePath)) {
            guard !isCancelled() else {
                return (nil, false, CocoaError(.userCancelled))
            }

            let key = Self.bundleKey(entry.relativePath)

            guard let targetPath = targetPaths[key] else {
                return (nil, false, NSFileProviderError(.cannotSynchronize))
            }

            let fileProgress = Progress(totalUnitCount: entry.size, parent: progress, pendingUnitCount: entry.size)

            let (folder, error) = await stageUpload(
                fileLocatedAt: localUrl.appendingPathComponent(entry.relativePath).path,
                toRemotePath: targetPath,
                usingRemoteInterface: remoteInterface,
                withAccount: account,
                inChunksSized: forcedChunkSize,
                forItemWithIdentifier: uploadIdentifier(key),
                dbManager: dbManager,
                progress: fileProgress,
                modificationDate: entry.modificationDate,
                options: writeOptions(key),
                log: logger.log,
                taskHandler: taskHandler,
                progressHandler: { $0.copyCurrentStateToProgress(fileProgress) }
            )

            fileProgress.completedUnitCount = fileProgress.totalUnitCount

            guard error == .success else {
                return await changedOrFailure(error)
            }

            guard let folder else {
                return (nil, false, NSFileProviderError(.cannotSynchronize))
            }

            stagingFolders[key] = folder
        }

        // A change someone else made while the files travelled is found before anything is placed.
        if !stagedKeys.isEmpty, let failed = await verifyServerCopy() {
            return failed
        }

        func transfer(_ entry: BundleEntry) async -> BundleTransferResult? {
            guard !isCancelled() else {
                return (nil, false, CocoaError(.userCancelled))
            }

            let key = Self.bundleKey(entry.relativePath)
            let existing = existingEntry(key)

            guard let targetPath = targetPaths[key] else {
                return (nil, false, NSFileProviderError(.cannotSynchronize))
            }

            if entry.isDirectory {
                if existing == nil {
                    let (_, _, _, error) = await remoteInterface.createFolder(remotePath: targetPath, account: account, options: .init(), taskHandler: taskHandler)

                    // Filling a folder created meanwhile is safe: every file write below has its own precondition, and the listing afterwards finds anything else.
                    guard error == .success || error.matchesCollisionError else {
                        return await failure(error)
                    }

                    dbManager.setBundleSyncBaseEntry(ocId: ocId, path: key, entry: ("", true, 0, 0))
                }

                progress.completedUnitCount += 1
            } else if pendingKeys.contains(key) {
                var etag: String?
                var placed = false

                if let folder = stagingFolders[key] {
                    let (_, assembledEtag, error) = await remoteInterface.assembleChunkedUpload(remoteChunkStoreFolderName: folder, remotePath: targetPath, size: entry.size, creationDate: entry.creationDate, modificationDate: entry.modificationDate, account: account, options: writeOptions(key), taskHandler: taskHandler)

                    if error == .success {
                        etag = assembledEtag
                        placed = true
                    } else if error.isNotFoundError {
                        if let changed = await verifyServerCopy() {
                            return changed
                        }

                        // With the server copy unchanged, the server removed the staging folder, as it does with upload folders older than a day. The file is then written in place.
                        logger.info("The staged file is no longer on the server and is uploaded again.", [.item: itemIdentifier, .name: filename, .url: targetPath])
                    } else {
                        return await failure(error)
                    }

                    progress.completedUnitCount += 1
                }

                if !placed {
                    // The bytes of a file staged before already count towards the transfer.
                    let fileProgress = stagingFolders[key] == nil ? Progress(totalUnitCount: max(entry.size, 1), parent: progress, pendingUnitCount: entry.size) : Progress(totalUnitCount: max(entry.size, 1))

                    let uploaded = await upload(
                        fileLocatedAt: localUrl.appendingPathComponent(entry.relativePath).path,
                        toRemotePath: targetPath,
                        usingRemoteInterface: remoteInterface,
                        withAccount: account,
                        inChunksSized: forcedChunkSize,
                        forItemWithIdentifier: uploadIdentifier(key),
                        dbManager: dbManager,
                        progress: fileProgress,
                        creationDate: entry.creationDate,
                        modificationDate: entry.modificationDate,
                        options: writeOptions(key),
                        log: logger.log,
                        taskHandler: taskHandler,
                        progressHandler: { $0.copyCurrentStateToProgress(fileProgress) }
                    )

                    fileProgress.completedUnitCount = fileProgress.totalUnitCount

                    if let failure = uploaded.failure {
                        return await changedOrFailure(failure.underlyingError)
                    }

                    etag = uploaded.etag
                }

                // Without an etag the entry stays unrecorded, so the check at the end of the transfer reports a conflict rather than guessing whose version the server holds.
                if let etag {
                    dbManager.setBundleSyncBaseEntry(ocId: ocId, path: key, entry: (etag, false, entry.size, entry.modificationDate?.timeIntervalSince1970 ?? Double(FilesDatabaseManager.bundleBaseUnknownLocalValue)))
                }
            }

            return nil
        }

        for entry in entries where !waitsForRemoval(Self.bundleKey(entry.relativePath)) {
            if let failed = await transfer(entry) {
                return failed
            }
        }

        if !replaced.isEmpty {
            if let failed = await verifyServerCopy() {
                return failed
            }

            // Sorted descending, the contents of a folder come before the folder.
            for key in replaced.keys.sorted(by: >) {
                guard !isCancelled(), let entry = replaced[key] else {
                    return (nil, false, CocoaError(.userCancelled))
                }

                var options = NKRequestOptions(customHeader: ["If-Match": "\"\(entry.etag)\""])

                if entry.directory {
                    // The server checks no etag for folders, so a folder is removed only when its listing shows that everything in it was removed before.
                    let listing = await Self.readBundleServerUrl(entry.remotePath(), account: account, remoteInterface: remoteInterface, dbManager: dbManager, taskHandler: taskHandler, isCancelled: isCancelled, log: logger.log)

                    if let error = listing.error, error != .success, !error.isNotFoundError {
                        return await failure(error)
                    }

                    guard (listing.metadatas?.count ?? 0) <= 1 else {
                        return conflict("Someone else added to a folder of the bundle which was removed locally.")
                    }

                    // shortcut: an entry added between this listing and the removal goes to the server's trash, upgrade when the server checks preconditions on folders.
                    options = NKRequestOptions()
                }

                let (_, _, error) = await remoteInterface.delete(remotePath: entry.remotePath(), account: account, options: options, taskHandler: taskHandler)

                guard error == .success || (entry.directory && error.isNotFoundError) else {
                    return await failure(error)
                }

                dbManager.removeBundleSyncBaseEntries(ocId: ocId, path: key)
                progress.completedUnitCount += 1
            }

            for entry in entries where waitsForRemoval(Self.bundleKey(entry.relativePath)) {
                if let failed = await transfer(entry) {
                    return failed
                }
            }
        }

        if let failed = await verifyServerCopy() {
            return failed
        }

        // Out of upload state, a listing of the bundle refreshes its own row. Should it fail, the bundle goes back into upload state.
        setStatus(.normal, uploaded: true)
        let rootRead = await Self.readBundleServerUrl(root.remotePath(), account: account, remoteInterface: remoteInterface, dbManager: dbManager, depth: .target, taskHandler: taskHandler, isCancelled: isCancelled, log: logger.log)

        if let error = rootRead.error, error != .success {
            return await failure(error)
        }

        // A change made by someone else while the tree was checked must not become the version recorded for this transfer.
        guard rootRead.metadatas?.first?.etag == verifiedRootEtag else {
            return conflict("Someone else changed the bundle during the final check.")
        }

        guard let rootMetadata = dbManager.itemMetadata(ocId: ocId) else {
            return (nil, false, NSFileProviderError(.cannotSynchronize))
        }

        progress.completedUnitCount += 1

        let item = await Item(
            metadata: rootMetadata,
            parentItemIdentifier: parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: rootMetadata.contentType),
            remoteSupportsTrash: remoteInterface.supportsTrash(account: account),
            log: logger.log
        )

        dbManager.setBundleSyncBaseEntry(ocId: ocId, path: "", entry: (String(data: item.itemVersion.contentVersion, encoding: .utf8) ?? "", true, FilesDatabaseManager.bundleBaseTrusted, 0), durability: .full)
        finished = true
        return (item, false, nil)
    }

    /// Reads the server copy of this bundle, keyed like the local entries, and stores what it finds in the database.
    private func readBundleTree(
        at remotePath: String,
        dbManager: FilesDatabaseManager,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void,
        isCancelled: @Sendable @escaping () -> Bool
    ) async -> (root: SendableItemMetadata?, entries: [String: SendableItemMetadata], error: NKError?) {
        var root: SendableItemMetadata?
        var entries: [String: SendableItemMetadata] = [:]
        var directories = [remotePath]

        while !directories.isEmpty {
            let result = await Self.readBundleServerUrl(directories.removeFirst(), account: account, remoteInterface: remoteInterface, dbManager: dbManager, taskHandler: taskHandler, isCancelled: isCancelled, log: logger.log)

            if let error = result.error, error != .success {
                return (nil, [:], error)
            }

            guard var metadatas = result.metadatas, !metadatas.isEmpty else {
                return (nil, [:], .invalidData)
            }

            let directory = metadatas.removeFirst()
            root = root ?? directory

            guard let rootPath = root.map({ $0.remotePath() + "/" }) else {
                return (nil, [:], .invalidData)
            }

            for metadata in metadatas {
                let path = metadata.remotePath()

                guard path.hasPrefix(rootPath) else {
                    return (nil, [:], .invalidData)
                }

                entries[Self.bundleKey(String(path.dropFirst(rootPath.count)))] = metadata

                if metadata.directory {
                    directories.append(path)
                }
            }
        }

        return (root, entries, nil)
    }
}

extension Item {
    ///
    /// Reads `serverUrl` like ``Enumerator/readServerUrl(_:pageSettings:cachedSince:listingStart:account:sourceMetadata:remoteInterface:dbManager:domain:enumeratedItemIdentifier:expectedDirectoryOcId:depth:taskHandler:isCancelled:recordVisit:storedParentChecks:log:)``, and once more when newer metadata of the same item was stored meanwhile, which says nothing about the bundle.
    ///
    static func readBundleServerUrl(
        _ serverUrl: String,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        depth: EnumerateDepth = .targetAndDirectChildren,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void = { _ in },
        isCancelled: @Sendable @escaping () -> Bool = { Task.isCancelled },
        log: any FileProviderLogging
    ) async -> RemoteReadResult {
        func read() async -> RemoteReadResult {
            await Enumerator.readServerUrl(serverUrl, account: account, remoteInterface: remoteInterface, dbManager: dbManager, depth: depth, taskHandler: taskHandler, isCancelled: isCancelled, log: log)
        }

        let result = await read()
        return result.error == .staleRemoteRead ? await read() : result
    }
}
