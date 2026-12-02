//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
@testable import NextcloudFileProviderKit
import Testing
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
        XCTAssertEqual(account?.ncKitAccount, "user https://example.com")
        XCTAssertEqual(account?.serverUrl, "https://example.com")
        XCTAssertEqual(account?.davFilesUrl, "https://example.com/remote.php/dav/files/user")
        XCTAssertEqual(account?.trashUrl, "https://example.com/remote.php/dav/trashbin/user/trash")
        XCTAssertEqual(
            account?.trashRestoreUrl, "https://example.com/remote.php/dav/trashbin/user/restore"
        )
        XCTAssertEqual(account?.fileName, "userId_example_com")
        XCTAssertEqual(account?.dictionary(), dictionary)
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

        XCTAssertEqual(account.davReadPath(for: account.davFilesUrl), DAVPath(root: .files, path: ""))
        XCTAssertEqual(account.davReadPath(for: account.trashUrl + "/Folder"), DAVPath(root: .trash, path: "/Folder"))
        XCTAssertEqual(account.davReadPath(for: file.remotePath(), sourceMetadata: file), DAVPath(root: .files, path: "/File"))
        XCTAssertEqual(account.davReadPath(for: trashedFile.remotePath(), sourceMetadata: trashedFile), DAVPath(root: .trash, path: "/File"))
        XCTAssertNil(account.davReadPath(for: file.remotePath()))
        XCTAssertNil(account.davReadPath(for: trashedFile.remotePath()))
        XCTAssertNil(account.davReadPath(for: filesRoot + "-old/Folder", sourceMetadata: file))
        XCTAssertNil(account.davReadPath(for: trashRoot + "-old/Folder", sourceMetadata: trashedFile))
    }

    func testDAVResponseRootRequiresByteExactBaseAndUserProvenance() {
        let account = Account(user: "login", id: "us\u{00E9}r", serverUrl: "https://example.com/caf\u{00E9}/", password: "password")
        var file = SendableItemMetadata(ocId: "file", fileName: "File", account: account)
        file.serverUrl = "https://example.com/caf\u{00E9}" + Account.webDavFilesUrlSuffix + account.id
        let url = file.remotePath()

        XCTAssertEqual(account.davReadPath(for: url, sourceMetadata: file), DAVPath(root: .files, path: "/File"))

        var differentBase = file
        differentBase.urlBase = "https://example.com/cafe\u{0301}/"
        XCTAssertEqual(differentBase.urlBase, account.serverUrl)
        XCTAssertNil(account.davReadPath(for: url, sourceMetadata: differentBase))

        var differentUser = file
        differentUser.userId = "use\u{0301}r"
        XCTAssertEqual(differentUser.userId, account.id)
        XCTAssertNil(account.davReadPath(for: url, sourceMetadata: differentUser))
    }
}

@Test func accountEqualityAndDatabaseMatchingUseDifferentUnicodeRules() {
    let precomposed = Account(user: "caf\u{00E9}", id: "backend-id", serverUrl: "https://example.com", password: "password")
    let decomposed = Account(user: "cafe\u{0301}", id: "backend-id", serverUrl: "https://example.com", password: "password")

    #expect(precomposed == decomposed)
    #expect(!precomposed.davAccountIdentity.matchesByteForByte(decomposed.davAccountIdentity))
}

@Test func recognizesDecodedDAVResponseRoots() {
    let account = Account(
        user: "login",
        id: "backend-id",
        serverUrl: "https://example.com:8443//web%20root/staging/../",
        password: "password"
    )
    let filesRoot = "https://example.com:8443/web root/remote.php/dav/files/backend-id"
    let trashRoot = "https://example.com:8443/web root/remote.php/dav/trashbin/backend-id/trash"

    let metadata = SendableItemMetadata(ocId: "item", fileName: "File", account: account)

    #expect(account.davReadPath(for: filesRoot, sourceMetadata: metadata) == DAVPath(root: .files, path: ""))
    #expect(account.davReadPath(for: trashRoot + "/folder", sourceMetadata: metadata) == DAVPath(root: .trash, path: "/folder"))
    #expect(account.davReadPath(for: filesRoot) == nil)
    #expect(account.davReadPath(for: filesRoot + "-old/folder", sourceMetadata: metadata) == nil)
    #expect(account.davReadPath(for: filesRoot + "/../old/folder", sourceMetadata: metadata) == nil)
    #expect(account.davReadPath(for: account.davFilesUrl + "/../old/folder") == nil)
    #expect(account.davReadPath(for: filesRoot.replacingOccurrences(of: ":8443", with: ""), sourceMetadata: metadata) == nil)
    #expect(account.davReadPath(for: "files:/folder", sourceMetadata: metadata) == nil)
    #expect(account.filesRootRelativePath(for: filesRoot + "/100% #1?") == "100% #1?")
    #expect(account.filesRootRelativePath(for: trashRoot + "/folder") == nil)
}

@Test func sameDAVPathAcceptsEquivalentWebrootsWithinTheAccount() {
    let account = Account(
        user: "login",
        id: "backend-id",
        serverUrl: "https://example.com:8443/N%C3%A9xt",
        password: "password"
    )
    let request = account.davFilesUrl + "/Docs"
    let response = "https://example.com:8443/Ne\u{0301}xt/remote.php/dav/files/backend-id/Docs"

    #expect(account.hasSameDAVPath(request, response))
    #expect(!account.hasSameDAVPath(request, response.replacingOccurrences(of: "https:", with: "http:")))
    #expect(!account.hasSameDAVPath(request, response.replacingOccurrences(of: "example.com", with: "other.example.com")))
    #expect(!account.hasSameDAVPath(request, response.replacingOccurrences(of: ":8443", with: ":8444")))
    #expect(!account.hasSameDAVPath(request, response.replacingOccurrences(of: "backend-id", with: "backend-id2")))
    #expect(!account.hasSameDAVPath(request, response + "/Sub"))
    #expect(!account.hasSameDAVPath(request, account.trashUrl + "/Docs"))
}
