//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing

///
/// Coverage for requests which arrive after setup published the account but before it opened the database.
///
/// They must be refused with `notAuthenticated`, the error which setup releases once it has finished. Any other error leaves the request throttled until the domain is reset.
///
@Suite("Requests before the database is open")
final class DatabaseNotReadyTests {
    private static let account = Account(
        user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd"
    )

    private let suiteName = "com.nextcloud.DatabaseNotReadyTests.\(UUID().uuidString)"
    private let globalDefaults: UserDefaults
    private let fileProviderExtension: FileProviderExtension

    init() throws {
        globalDefaults = try #require(UserDefaults(suiteName: suiteName))
        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(UUID().uuidString), displayName: "Test")
        fileProviderExtension = FileProviderExtension(domain: domain, ncKit: .shared, globalDefaults: globalDefaults)
        fileProviderExtension.ncAccount = Self.account
        // Without the ignore list, the mutations stop at an earlier guard.
        fileProviderExtension.ignoredFiles = IgnoredFilesMatcher(ignoreList: [], log: FileProviderLogMock())
    }

    deinit {
        fileProviderExtension.invalidate()
        globalDefaults.removePersistentDomain(forName: suiteName)
    }

    private var item: NSFileProviderItem {
        MockFileProviderItem(identifier: NSFileProviderItemIdentifier("item"), filename: "item.txt", isUploaded: true)
    }

    @Test("Providing an enumerator is refused as not authenticated.")
    func enumerator() {
        #expect(throws: NSFileProviderError(.notAuthenticated)) {
            _ = try fileProviderExtension.enumerator(for: .workingSet, request: NSFileProviderRequest())
        }
    }

    @Test("Fetching contents is refused as not authenticated.")
    func fetchContents() async {
        let error = await withCheckedContinuation { continuation in
            _ = fileProviderExtension.fetchContents(for: item.itemIdentifier, version: nil, request: NSFileProviderRequest()) { _, _, error in
                continuation.resume(returning: error)
            }
        }

        #expect((error as? NSFileProviderError)?.code == .notAuthenticated)
    }

    @Test("Creating an item is refused as not authenticated.")
    func createItem() async {
        let error = await withCheckedContinuation { continuation in
            _ = fileProviderExtension.createItem(basedOn: item, fields: [], contents: nil, request: NSFileProviderRequest()) { _, _, _, error in
                continuation.resume(returning: error)
            }
        }

        #expect((error as? NSFileProviderError)?.code == .notAuthenticated)
    }

    @Test("Modifying an item is refused as not authenticated.")
    func modifyItem() async {
        let error = await withCheckedContinuation { continuation in
            _ = fileProviderExtension.modifyItem(item, baseVersion: NSFileProviderItemVersion(), changedFields: [], contents: nil, request: NSFileProviderRequest()) { _, _, _, error in
                continuation.resume(returning: error)
            }
        }

        #expect((error as? NSFileProviderError)?.code == .notAuthenticated)
    }

    @Test("Deleting an item is refused as not authenticated.")
    func deleteItem() async {
        let error = await withCheckedContinuation { continuation in
            _ = fileProviderExtension.deleteItem(identifier: item.itemIdentifier, baseVersion: NSFileProviderItemVersion(), request: NSFileProviderRequest()) { error in
                continuation.resume(returning: error)
            }
        }

        #expect((error as? NSFileProviderError)?.code == .notAuthenticated)
    }
}
