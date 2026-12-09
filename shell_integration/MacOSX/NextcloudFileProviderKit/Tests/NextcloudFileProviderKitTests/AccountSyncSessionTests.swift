//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing

struct AccountSyncSessionTests {
    @Test func stopCancelsReadsAndKeepsOwnershipUntilTheLastOperationFinishes() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AccountSyncSessionTests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lockFile = directory.appendingPathComponent("session.lock")
        let session = try makeSession(directory: directory, lockFile: lockFile)

        let progress = Progress()
        let pendingRead = session.begin(cancellation: { progress.cancel() })
        let read = try #require(pendingRead)
        let write = try #require(session.begin())

        #expect(await !(session.stop(timeout: .zero)))
        #expect(progress.isCancelled)
        #expect(session.begin() == nil)
        #expect(AccountSyncSession.Lease(at: lockFile) == nil)

        read.finish()
        read.finish()
        #expect(AccountSyncSession.Lease(at: lockFile) == nil)

        write.finish()
        #expect(await session.stop())
        #expect(AccountSyncSession.Lease(at: lockFile) != nil)
        #expect(session.begin() == nil)
    }

    private func makeSession(directory: URL, lockFile: URL) throws -> AccountSyncSession {
        let account = Account(user: "user", id: "user", serverUrl: "https://example.invalid", password: "test")
        let dbManager = try FilesDatabaseManager(
            account: account,
            databaseDirectory: directory,
            fileProviderDomainIdentifier: .init(directory.lastPathComponent),
            log: FileProviderLogMock(),
            defaults: DatabaseTestSuites.defaults
        )
        let lease = try #require(AccountSyncSession.Lease(at: lockFile))
        return AccountSyncSession(account: account, dbManager: dbManager, lease: lease)
    }
}
