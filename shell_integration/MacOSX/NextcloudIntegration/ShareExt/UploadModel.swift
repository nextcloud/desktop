//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Combine

@MainActor
final class UploadModel: ObservableObject {
    let applicationName: String
    let fileCount: Int

    @Published private(set) var accounts: [ShareTarget] = []
    @Published private(set) var accountID = ""
    @Published private(set) var folder = ShareRemoteFolder.root
    @Published private(set) var subfolders: [ShareRemoteFolder] = []
    @Published private(set) var canCreateLink = false
    @Published private(set) var hasDestination = false

    @Published var copyLink = false
    @Published var isLoading = true
    @Published var isUploading = false
    @Published var isFinished = false
    @Published var progress = 0.0
    @Published var errorMessage: String?

    init(applicationName: String, fileCount: Int) {
        self.applicationName = applicationName
        self.fileCount = fileCount
    }

    func setAccounts(_ accounts: [ShareTarget]) {
        self.accounts = accounts
        selectAccount(accounts.first?.id ?? "")
    }

    func selectAccount(_ id: ShareTarget.ID) {
        accountID = id
        folder = .root
        subfolders = []
        hasDestination = false
        canCreateLink = false
        copyLink = false
    }

    func setFolder(_ folder: ShareRemoteFolder, subfolders: [ShareRemoteFolder], canCreateLink: Bool) {
        self.folder = folder
        self.subfolders = subfolders
        self.canCreateLink = canCreateLink
        hasDestination = true
    }

    var createsLink: Bool { copyLink && canCreateLink }

    var canUpload: Bool {
        hasDestination && fileCount > 0 && !isLoading && !isUploading && !isFinished
    }
}
