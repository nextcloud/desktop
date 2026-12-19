//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing

///
/// Umbrella for the Swift Testing suites which exercise ``FilesDatabaseManager`` directly, with the fixtures they share.
///
/// Every test gets its own database in its own directory.
///
@Suite("Database")
enum DatabaseTestSuites {
    static let account = Account(
        user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd"
    )

    ///
    /// Reopened databases need their version markers until the test process exits.
    ///
    private static let defaultsSuiteName: String = {
        let name = "com.nextcloud.NextcloudFileProviderKitTests.DatabaseTestSuites.\(UUID().uuidString)"
        let result = atexit_b {
            UserDefaults.standard.removePersistentDomain(forName: name)
        }
        precondition(result == 0, "Could not register database test preferences cleanup.")
        return name
    }()

    static var defaults: UserDefaults {
        UserDefaults(suiteName: defaultsSuiteName)!
    }

    ///
    /// An account of its own, for a suite which changes what the server can do.
    ///
    /// Capabilities are cached per account for the whole process, so a suite which patches them while it
    /// shares an account decides for every other suite on that account which server they are all talking
    /// to, depending on which one ran first.
    ///
    static func isolatedAccount() -> Account {
        Account(user: "testUser-\(UUID().uuidString)", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd")
    }

    ///
    /// A database manager on a fresh temporary directory, so one test cannot see another's rows.
    ///
    /// - Parameter notificationCenter: Where the test announces that the system clock was set.
    ///
    static func makeManager(account: Account = account, notificationCenter: NotificationCenter = .default) -> FilesDatabaseManager {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DatabaseTestSuites-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        return try! FilesDatabaseManager(
            account: account,
            databaseDirectory: directory,
            fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test-\(UUID().uuidString)"),
            log: FileProviderLogMock(),
            defaults: defaults,
            notificationCenter: notificationCenter
        )
    }

    ///
    /// A file row below the account's files root.
    ///
    static func makeFile(ocId: String, fileName: String, serverUrl: String? = nil, account: Account = account) -> SendableItemMetadata {
        var metadata = SendableItemMetadata(ocId: ocId, fileName: fileName, account: account)
        metadata.serverUrl = serverUrl ?? account.davFilesUrl
        return metadata
    }
}
