//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
@testable import NextcloudKit
import Testing
@testable import TestInterface

struct FileProviderRemoteActionsTests {
    @Test func aLocalConflictCopyCannotUseItsOriginalRemoteIdentity() async throws {
        let account = DatabaseTestSuites.account
        let manager = DatabaseTestSuites.makeManager(account: account)
        let domain = NSFileProviderDomain(identifier: .init(UUID().uuidString), displayName: "Remote actions test")
        let provider = FileProviderExtension(domain: domain, ncKit: NextcloudKit())
        defer { provider.invalidate() }
        let session = AccountSyncSession(account: account, dbManager: manager)
        provider.syncSession = session
        let service = FPUIExtensionServiceSource(fpExtension: provider)

        var original = DatabaseTestSuites.makeFile(ocId: "original", fileName: "report.txt", account: account)
        original.fileId = "123"
        original.path = "/report.txt"
        original.permissions = "RW"
        original.uploaded = true
        manager.addItemMetadata(original)
        let identifier = NSFileProviderItemIdentifier(original.ocId)
        let serverPath = await service.itemServerPath(identifier: identifier) as String?
        #expect(serverPath == original.path)

        var copy = original
        copy.fileName = "report (conflicted copy).txt"
        copy.status = Status.uploadConflictCopy.rawValue
        copy.uploaded = false
        manager.addItemMetadata(copy)
        let item = Item(
            metadata: copy,
            parentItemIdentifier: .rootContainer,
            account: account,
            remoteInterface: MockRemoteInterface(account: account),
            dbManager: manager,
            displayFileActions: true,
            remoteSupportsTrash: true,
            log: FileProviderLogMock()
        )
        #expect(item.userInfo?["allowsRemoteActions"] as? Bool == false)
        #expect(item.userInfo?["displayFileActions"] as? Bool == false)
        #expect(item.userInfo?["displayShare"] as? Bool != true)
        #expect(item.userInfo?["displayOpenInBrowser"] as? Bool == false)
        #expect(item.userInfo?["displayCopyInternalLink"] as? Bool == false)
        #expect(await service.itemServerPath(identifier: identifier) == nil)
        let presented = await service.presentUnifiedSharingDialog(identifier: identifier, localPath: "/report (conflicted copy).txt")
        #expect(!presented)

        let actions: [(NSFileProviderExtensionActionIdentifier, NSFileProviderError.Code)] = [
            (.fileActions, .cannotSynchronize),
            (.openInBrowser, .noSuchItem),
            (.copyInternalLink, .noSuchItem)
        ]
        for (action, expectedError) in actions {
            let (replies, reply) = AsyncStream<Int>.makeStream()
            _ = provider.performAction(identifier: action, onItemsWithIdentifiers: [identifier]) { error in
                reply.yield((error as NSError?)?.code ?? 0)
                reply.finish()
            }
            let result = try await nextTestValue(from: replies)
            #expect(result == expectedError.rawValue)
        }

        session.close()
        #expect(await service.itemServerPath(identifier: identifier) == nil)
        #expect(await service.credentials().count == 0)

        let (replies, reply) = AsyncStream<Int>.makeStream()
        _ = provider.performAction(identifier: .openInBrowser, onItemsWithIdentifiers: [identifier]) { error in
            reply.yield((error as NSError?)?.code ?? 0)
            reply.finish()
        }
        #expect(try await nextTestValue(from: replies) == NSFileProviderError.Code.serverUnreachable.rawValue)
    }
}
