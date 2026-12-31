//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import XCTest

final class AccountTests: NextcloudFileProviderKitTestCase {
    func testInitializationDirect() {
        let user = "user"
        let userId = "userId"
        let password = "password"
        let serverUrl = "https://example.com"
        let account = Account(user: user, id: userId, serverUrl: serverUrl, password: password)

        XCTAssertEqual(account.username, user)
        XCTAssertEqual(account.id, userId)
        XCTAssertEqual(account.password, password)
        XCTAssertEqual(account.ncKitAccount, "\(user) \(serverUrl)")
        XCTAssertEqual(account.serverUrl, serverUrl)
        XCTAssertEqual(account.davFilesUrl, serverUrl + Account.webDavFilesUrlSuffix + userId)
        XCTAssertEqual(account.trashUrl, serverUrl + Account.webDavTrashUrlSuffix + "\(userId)/trash")
        XCTAssertEqual(
            account.trashRestoreUrl, serverUrl + Account.webDavTrashUrlSuffix + "\(userId)/restore"
        )
        XCTAssertEqual(account.fileName, "\(userId)_example_com")
    }

    func testInitializationFromDictionary() {
        let dictionary: [String: String] = [
            AccountDictUsernameKey: "user",
            AccountDictIdKey: "userId",
            AccountDictPasswordKey: "password",
            AccountDictClientCertificateKey: "certificate",
            AccountDictClientKeyKey: "key",
            AccountDictNcKitAccountKey: "user https://example.com",
            AccountDictServerUrlKey: "https://example.com",
            AccountDictDavFilesUrlKey: "https://example.com/remote.php/dav/files/user",
            AccountDictTrashUrlKey: "https://example.com/remote.php/dav/trashbin/user/trash",
            AccountDictTrashRestoreUrlKey: "https://example.com/remote.php/dav/trashbin/user/restore",
            AccountDictFileNameKey: "userId_example_com"
        ]

        let account = Account(dictionary: dictionary)

        XCTAssertNotNil(account)
        XCTAssertEqual(account?.username, "user")
        XCTAssertEqual(account?.id, "userId")
        XCTAssertEqual(account?.password, "password")
        XCTAssertEqual(account?.clientCertificate, "certificate")
        XCTAssertEqual(account?.clientKey, "key")
        XCTAssertEqual(account?.ncKitAccount, "user https://example.com")
        XCTAssertEqual(account?.serverUrl, "https://example.com")
        XCTAssertEqual(account?.davFilesUrl, "https://example.com/remote.php/dav/files/user")
        XCTAssertEqual(account?.trashUrl, "https://example.com/remote.php/dav/trashbin/user/trash")
        XCTAssertEqual(
            account?.trashRestoreUrl, "https://example.com/remote.php/dav/trashbin/user/restore"
        )
        XCTAssertEqual(account?.fileName, "userId_example_com")
    }

    func testInitializationFromIncompleteDictionary() {
        let incompleteDictionary: [String: String] = [
            AccountDictUsernameKey: "user"
            // missing other keys
        ]

        let account = Account(dictionary: incompleteDictionary)
        XCTAssertNil(account)
    }

    func testDictionaryRepresentation() {
        let account = Account(
            user: "user", id: "userId", serverUrl: "https://example.com", password: "password"
        )
        let dictionary = account.dictionary()

        XCTAssertEqual(dictionary[AccountDictUsernameKey], "user")
        XCTAssertEqual(dictionary[AccountDictPasswordKey], "password")
        XCTAssertEqual(dictionary[AccountDictIdKey], "userId")
        XCTAssertEqual(dictionary[AccountDictNcKitAccountKey], "user https://example.com")
        XCTAssertEqual(dictionary[AccountDictServerUrlKey], "https://example.com")
        XCTAssertEqual(dictionary[AccountDictDavFilesUrlKey], "https://example.com/remote.php/dav/files/userId")
        XCTAssertEqual(dictionary[AccountDictTrashUrlKey], "https://example.com/remote.php/dav/trashbin/userId/trash")
        XCTAssertEqual(dictionary[AccountDictTrashRestoreUrlKey], "https://example.com/remote.php/dav/trashbin/userId/restore")
        XCTAssertEqual(dictionary[AccountDictFileNameKey], "userId_example_com")
    }

    func testEquatability() {
        let account1 = Account(
            user: "user", id: "userId", serverUrl: "https://example.com", password: "password"
        )
        let account2 = Account(
            user: "user", id: "userId", serverUrl: "https://example.com", password: "password"
        )

        XCTAssertEqual(account1, account2)

        let account3 = Account(
            user: "user", id: "userId", serverUrl: "https://example.net", password: "password"
        )
        XCTAssertNotEqual(account1, account3)
    }

    func testLoginAliasKeepsTheOriginalKeyOnlyForTheSameServerAndDAVUser() {
        let domain = NSFileProviderDomainIdentifier(UUID().uuidString)
        let defaults = DatabaseTestSuites.defaults
        var config = FileProviderDomainDefaults(identifier: domain, log: FileProviderLogMock(), defaults: defaults)
        let original = Account(user: "login", id: "us\u{00E9}r", serverUrl: "https://example.com/caf\u{00E9}", password: "old")
        config.user = original.username
        config.userId = original.id
        config.serverUrl = original.serverUrl

        let alias = Account(user: "alias", id: original.id, serverUrl: original.serverUrl, password: "new")
        let bound = alias.preservingAccountKey(from: config)
        XCTAssertEqual(bound.ncKitAccount, original.ncKitAccount)
        XCTAssertEqual(bound.username, alias.username)
        XCTAssertEqual(Account(dictionary: bound.dictionary()), bound)
        config.saveAccount(bound)

        let restored = FileProviderDomainDefaults(identifier: domain, log: FileProviderLogMock(), defaults: defaults)
        XCTAssertEqual(alias.preservingAccountKey(from: restored), bound)
        let otherUser = Account(user: "alias", id: "use\u{0301}r", serverUrl: alias.serverUrl, password: "new")
        let otherServer = Account(user: "alias", id: alias.id, serverUrl: "https://example.com/cafe\u{0301}", password: "new")
        XCTAssertEqual(otherUser.preservingAccountKey(from: restored), otherUser)
        XCTAssertEqual(otherServer.preservingAccountKey(from: restored), otherServer)
    }

    func testFilenameValid() {
        let account = Account(
            user: "user", id: "/u/s/e.r/", serverUrl: "https://example.com", password: "password"
        )
        XCTAssertEqual(account.fileName, "u_s_e_r_example_com")
    }

    func testDAVReadURLsAcceptTheConfiguredAndDAVResponseRoots() {
        let account = Account(user: "user", id: "userId", serverUrl: "https://bücher.de/instance/", password: "password")
        let responseBase = "https://xn--bcher-kva.de/instance"
        let filesRoot = responseBase + Account.webDavFilesUrlSuffix + account.id
        let trashRoot = responseBase + Account.webDavTrashUrlSuffix + account.id + "/trash"
        var file = SendableItemMetadata(ocId: "file", fileName: "File", account: account)
        file.serverUrl = filesRoot
        var trashedFile = file
        trashedFile.serverUrl = trashRoot

        XCTAssertTrue(account.ownsDAVReadURL(account.davFilesUrl))
        XCTAssertTrue(account.ownsDAVReadURL(account.trashUrl + "/Folder"))
        XCTAssertTrue(account.ownsDAVReadURL(file.remotePath(), sourceMetadata: file))
        XCTAssertTrue(account.ownsDAVReadURL(trashedFile.remotePath(), sourceMetadata: trashedFile))
        XCTAssertFalse(account.ownsDAVReadURL(file.remotePath()))
        XCTAssertFalse(account.ownsDAVReadURL(trashedFile.remotePath()))
        XCTAssertFalse(account.ownsDAVReadURL(filesRoot + "-old/Folder", sourceMetadata: file))
        XCTAssertFalse(account.ownsDAVReadURL(trashRoot + "-old/Folder", sourceMetadata: trashedFile))
        XCTAssertEqual(account.filesRootRelativePath(for: account.davFilesUrl + "/Folder"), "Folder")
        XCTAssertEqual(account.filesRootRelativePath(for: file.remotePath(), sourceMetadata: file), "File")
        XCTAssertNil(account.filesRootRelativePath(for: file.remotePath()))
        XCTAssertNil(account.filesRootRelativePath(for: trashedFile.remotePath(), sourceMetadata: trashedFile))
        XCTAssertNil(account.filesRootRelativePath(for: filesRoot + "-old/Folder", sourceMetadata: file))
    }

    func testDAVResponseRootRequiresByteExactBaseAndUserProvenance() {
        let account = Account(user: "login", id: "us\u{00E9}r", serverUrl: "https://example.com/caf\u{00E9}/", password: "password")
        var file = SendableItemMetadata(ocId: "file", fileName: "File", account: account)
        file.serverUrl = "https://example.com/caf\u{00E9}" + Account.webDavFilesUrlSuffix + account.id
        let url = file.remotePath()

        XCTAssertTrue(account.ownsDAVReadURL(url, sourceMetadata: file))

        var differentBase = file
        differentBase.urlBase = "https://example.com/cafe\u{0301}/"
        XCTAssertEqual(differentBase.urlBase, account.serverUrl)
        XCTAssertFalse(account.ownsDAVReadURL(url, sourceMetadata: differentBase))
        XCTAssertNil(account.filesRootRelativePath(for: url, sourceMetadata: differentBase))

        var differentUser = file
        differentUser.userId = "use\u{0301}r"
        XCTAssertEqual(differentUser.userId, account.id)
        XCTAssertFalse(account.ownsDAVReadURL(url, sourceMetadata: differentUser))
    }
}
