//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@testable import ShareExtCore
import XCTest

@MainActor
final class UploadModelTests: XCTestCase {
    private let accounts = [
        ShareTarget(id: "one", displayName: "alice@cloud.example.com"),
        ShareTarget(id: "two", displayName: "alice@cloud.example.com"),
    ]

    func testUploadBecomesAvailableAfterLoadingTheRemoteRoot() {
        let model = UploadModel(applicationName: "Nextcloud", fileCount: 2)
        XCTAssertFalse(model.canUpload)

        model.setAccounts(accounts)
        XCTAssertEqual(model.accounts.map(\.id), ["one", "two"])
        XCTAssertEqual(model.accountID, "one")
        XCTAssertFalse(model.canUpload)

        model.setFolder(.root, subfolders: [], canCreateLink: true)
        XCTAssertFalse(model.canUpload)
        model.isLoading = false
        XCTAssertTrue(model.canUpload)
    }

    func testSwitchingAccountsDiscardsThePreviousDestinationAndLinkSelection() {
        let model = UploadModel(applicationName: "Nextcloud", fileCount: 1)
        let work = ShareRemoteFolder(pathComponents: ["Work"])
        model.setAccounts(accounts)
        model.setFolder(work, subfolders: [], canCreateLink: true)
        model.isLoading = false
        model.copyLink = true
        XCTAssertTrue(model.createsLink)

        model.selectAccount("two")
        XCTAssertEqual(model.accountID, "two")
        XCTAssertEqual(model.folder, .root)
        XCTAssertFalse(model.createsLink)
        XCTAssertFalse(model.canUpload)
        model.setFolder(.root, subfolders: [work], canCreateLink: false)
        XCTAssertTrue(model.canUpload)
        XCTAssertFalse(model.createsLink)
    }

    func testUploadIsDisabledDuringAnOperationAndAfterCompletion() {
        let model = UploadModel(applicationName: "Nextcloud", fileCount: 1)
        model.setAccounts(accounts)
        model.setFolder(.root, subfolders: [], canCreateLink: false)
        model.isLoading = false
        model.isUploading = true
        XCTAssertFalse(model.canUpload)

        model.isUploading = false
        model.isFinished = true
        XCTAssertFalse(model.canUpload)
    }
}
