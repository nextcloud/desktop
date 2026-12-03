//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Combine

///
/// State of the upload sheet: which account and sync folder the files go to.
///
@MainActor
final class UploadModel: ObservableObject {
    let applicationName: String
    let targets: [ShareTarget]
    let fileCount: Int
    let isClientRunning: Bool

    @Published var account: String {
        didSet {
            if selectedTarget?.account != account {
                targetID = folders.first?.id ?? ""
            }
        }
    }

    @Published var targetID: String
    @Published var copyLink = false
    @Published var isUploading = false
    @Published var errorMessage: String?

    init(applicationName: String, targets: [ShareTarget], fileCount: Int, isClientRunning: Bool) {
        self.applicationName = applicationName
        self.targets = targets
        self.fileCount = fileCount
        self.isClientRunning = isClientRunning
        account = targets.first?.account ?? ""
        targetID = targets.first?.id ?? ""
    }

    /// Accounts in the order the client lists their folders.
    var accounts: [String] {
        var seen = Set<String>()
        return targets.map(\.account).filter { seen.insert($0).inserted }
    }

    var folders: [ShareTarget] {
        targets.filter { $0.account == account }
    }

    var selectedTarget: ShareTarget? {
        targets.first { $0.id == targetID }
    }

    var canCreateLink: Bool {
        selectedTarget?.canCreateLink ?? false
    }

    /// Whether a share link is created for the uploaded files.
    var createsLink: Bool {
        copyLink && canCreateLink
    }

    var canUpload: Bool {
        selectedTarget != nil && fileCount > 0 && !isUploading
    }
}
