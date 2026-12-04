//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@testable import ShareExtCore
import XCTest

@MainActor
final class UploadModelTests: XCTestCase {
    private let targets = [
        ShareTarget(id: "0", account: "alice@cloud.example.com", folder: "Nextcloud", remotePath: "/", canCreateLink: true),
        ShareTarget(id: "1", account: "alice@cloud.example.com", folder: "Work", remotePath: "/Projects", canCreateLink: true),
        ShareTarget(id: "2", account: "bob@files.example.org", folder: "Files", remotePath: "/", canCreateLink: false),
    ]

    func testSelectsTheFirstFolderOfTheFirstAccount() {
        let model = UploadModel(applicationName: "Nextcloud", targets: targets, fileCount: 2, isClientRunning: true)

        XCTAssertEqual(model.accounts, ["alice@cloud.example.com", "bob@files.example.org"])
        XCTAssertEqual(model.folders.map(\.id), ["0", "1"])
        XCTAssertEqual(model.selectedTarget?.id, "0")
        XCTAssertTrue(model.canCreateLink)
        XCTAssertTrue(model.canUpload)
    }

    func testSwitchingTheAccountSelectsOneOfItsFolders() {
        let model = UploadModel(applicationName: "Nextcloud", targets: targets, fileCount: 1, isClientRunning: true)
        model.targetID = "1"

        model.copyLink = true
        XCTAssertTrue(model.createsLink)

        model.account = "bob@files.example.org"
        XCTAssertEqual(model.selectedTarget?.id, "2")
        XCTAssertFalse(model.canCreateLink)
        XCTAssertFalse(model.createsLink)

        model.account = "alice@cloud.example.com"
        XCTAssertEqual(model.selectedTarget?.id, "0")
        XCTAssertTrue(model.createsLink)
    }

    func testCannotUploadWithoutTargetsOrFilesOrWhileUploading() {
        XCTAssertFalse(UploadModel(applicationName: "Nextcloud", targets: [], fileCount: 1, isClientRunning: true).canUpload)
        XCTAssertFalse(UploadModel(applicationName: "Nextcloud", targets: targets, fileCount: 0, isClientRunning: true).canUpload)

        let model = UploadModel(applicationName: "Nextcloud", targets: targets, fileCount: 1, isClientRunning: true)
        model.isUploading = true
        XCTAssertFalse(model.canUpload)
    }
}
