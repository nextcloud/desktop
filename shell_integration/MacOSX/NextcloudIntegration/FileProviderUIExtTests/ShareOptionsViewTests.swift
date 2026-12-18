// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import AppKit
import NextcloudCapabilitiesKit
import NextcloudFileProviderKit
import NextcloudKit
import Testing

@MainActor
struct ShareOptionsViewTests {
    private let account = Account(user: "alice", id: "alice", serverUrl: "https://example.invalid", password: "")

    private func capabilities(publicLinks: Bool?, email: Bool = false, api: Bool = true) throws -> Capabilities {
        var sharing: [String: Any] = [
            "api_enabled": api,
            "sharebymail": ["enabled": email]
        ]
        if let publicLinks {
            sharing["public"] = ["enabled": publicLinks]
        }
        let data: [String: Any] = [
            "version": ["major": 33, "minor": 0, "micro": 0],
            "capabilities": ["files_sharing": sharing]
        ]
        let response = try JSONSerialization.data(withJSONObject: ["ocs": ["data": data]])
        return try #require(Capabilities(data: response))
    }

    private func makeController() -> ShareViewController {
        let log = FileProviderLogMock()
        let controller = ShareViewController(serviceResolver: ServiceResolver(log: log), log: log)
        _ = controller.view
        return controller
    }

    private func createForm(_ capabilities: Capabilities?) throws -> ShareOptionsView {
        let controller = makeController()
        let view = try #require(controller.optionsView)
        controller.shareDataSource.capabilities = capabilities
        view.account = account
        view.createMode = true
        return view
    }

    @Test(arguments: [false, nil] as [Bool?])
    func unavailablePublicLinksSelectUserShare(publicLinks: Bool?) throws {
        let view = try createForm(capabilities(publicLinks: publicLinks))
        #expect(view.publicLinkShareMenuItem.isHidden)
        #expect(view.emailShareMenuItem.isHidden)
        #expect(view.shareTypePicker.selectedItem === view.userShareMenuItem)
        #expect(!view.shareRecipientTextField.isHidden)
        #expect(view.saveButton.isEnabled)
    }

    @Test func allowedLinksKeepTheDefaultSelection() throws {
        let view = try createForm(capabilities(publicLinks: true))
        #expect(!view.publicLinkShareMenuItem.isHidden)
        #expect(view.shareTypePicker.selectedItem === view.publicLinkShareMenuItem)
        #expect(view.shareRecipientTextField.isHidden)
        #expect(view.emailShareMenuItem.isHidden)
        #expect(view.saveButton.isEnabled)
    }

    @Test func reopeningRechecksTheSelectedShareType() throws {
        let allowed = try capabilities(publicLinks: true, email: true)
        let view = try createForm(allowed)
        #expect(!view.emailShareMenuItem.isHidden)
        view.shareTypePicker.select(view.emailShareMenuItem)
        view.shareTypePickerAction(view)
        #expect(!view.shareRecipientTextField.isHidden)

        view.dataSource?.capabilities = try capabilities(publicLinks: false, email: true)
        view.createMode = true
        #expect(view.publicLinkShareMenuItem.isHidden)
        #expect(view.emailShareMenuItem.isHidden)
        #expect(view.shareTypePicker.selectedItem === view.userShareMenuItem)

        view.dataSource?.capabilities = allowed
        view.createMode = true
        #expect(!view.publicLinkShareMenuItem.isHidden)
        #expect(!view.emailShareMenuItem.isHidden)
        #expect(view.shareTypePicker.selectedItem === view.userShareMenuItem)
    }

    @Test func unavailableSharingDisablesCreation() throws {
        let controller = makeController()
        #expect(!controller.createButton.isEnabled)
        controller.shareDataSource.capabilities = try capabilities(publicLinks: true, api: false)
        controller.fetchFinished()
        #expect(!controller.createButton.isEnabled)
        controller.shareDataSource.capabilities = try capabilities(publicLinks: false)
        controller.fetchFinished()
        #expect(controller.createButton.isEnabled)

        let view = try createForm(nil)
        #expect(view.shareTypePicker.selectedItem == nil)
        #expect(!view.saveButton.isEnabled)
    }

    @Test func failedReloadClearsPreviousPermissions() async throws {
        let controller = makeController()
        let dataSource = controller.shareDataSource
        dataSource.capabilities = try capabilities(publicLinks: true)
        controller.fetchFinished()
        #expect(controller.createButton.isEnabled)

        dataSource.uiDelegate = controller
        defer { dataSource.uiDelegate = nil }
        await dataSource.reload()
        #expect(dataSource.capabilities == nil)
        #expect(!controller.createButton.isEnabled)
        #expect(controller.loadingEffectView.isHidden)
    }

    @Test func emptySelectionDoesNotBecomeAPublicLink() throws {
        let view = try createForm(capabilities(publicLinks: true))
        view.shareTypePicker.select(nil)
        view.shareTypePickerAction(view)
        #expect(view.shareTypePicker.selectedItem === view.userShareMenuItem)
        #expect(!view.shareRecipientTextField.isHidden)
    }

    @Test func creationRejectsDisallowedLinks() async throws {
        let denied = try capabilities(publicLinks: false, email: true)
        for type in [NKShare.ShareType.publicLink, .email] {
            let error = await ShareController.create(
                account: account,
                kit: .shared,
                shareType: type,
                capabilities: denied.filesSharing,
                itemServerRelativePath: "/file.txt",
                shareWith: "bob@example.invalid",
                permissions: .read,
                publicUpload: false,
                hideDownload: false
            )
            #expect(error == .forbiddenError)
        }
    }
}
