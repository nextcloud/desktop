//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import AppKit
import SwiftUI

final class ShareViewController: NSViewController {
    private var accountClient: ShareAccountClient?
    private var browseTask: Task<Void, Never>?
    private var uploadTask: Task<Void, Never>?
    private var model: UploadModel!

    private var attachments: [NSItemProvider] {
        (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
    }

    override func loadView() {
        let applicationName = Bundle.main.object(forInfoDictionaryKey: "NCApplicationName") as? String ?? ""
        model = UploadModel(applicationName: applicationName, fileCount: attachments.count)

        let hostingView = NSHostingView(rootView: UploadView(
            model: model,
            onSelectAccount: { [weak self] in self?.selectAccount($0) },
            onBrowse: { [weak self] in self?.browse($0) },
            onReload: { [weak self] in self?.browse(.root, reloadAccounts: true) },
            onClose: { [weak self] in self?.close() },
            onUpload: { [weak self] in self?.upload() }
        ))
        hostingView.frame.size = hostingView.fittingSize
        view = hostingView
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if browseTask == nil {
            browse(.root, reloadAccounts: true)
        }
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        stopTasks()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let size = view.fittingSize
        if preferredContentSize != size {
            preferredContentSize = size
        }
    }

    private func selectAccount(_ accountID: ShareTarget.ID) {
        model.selectAccount(accountID)
        browse(.root)
    }

    private func browse(_ folder: ShareRemoteFolder, reloadAccounts: Bool = false) {
        browseTask?.cancel()
        model.isLoading = true
        model.errorMessage = nil

        browseTask = Task {
            do {
                if reloadAccounts {
                    let client = try await openAccountClient()
                    let accounts = try await client.connect()
                    try Task.checkCancellation()
                    accountClient = client
                    model.setAccounts(accounts)
                }

                if let accountClient, !model.accountID.isEmpty {
                    let credentials = try await accountClient.credentials(for: model.accountID)
                    let transfer = try ShareTransfer(credentials: credentials)
                    let subfolders = try await transfer.listFolders(in: folder)
                    try Task.checkCancellation()
                    model.setFolder(folder, subfolders: subfolders, canCreateLink: credentials.canCreateLink)
                }
            } catch {
                guard !Task.isCancelled else { return }
                model.errorMessage = error.localizedDescription
            }
            model.isLoading = false
        }
    }

    private func openAccountClient() async throws -> ShareAccountClient {
        let info = Bundle.main.infoDictionary ?? [:]
        guard let appIdentifier = info["NCApplicationBundleIdentifier"] as? String,
              let appGroupIdentifier = info["NCApplicationGroupIdentifier"] as? String else {
            throw ShareAccountClient.Failure.unavailable
        }
        let client = try ShareAccountClient(appIdentifier: appIdentifier, appGroupIdentifier: appGroupIdentifier)

        // The extension is inside <client>.app/Contents/PlugIns/ShareExt.appex.
        let appURL = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let isRunning = NSRunningApplication.runningApplications(withBundleIdentifier: appIdentifier).contains {
            $0.bundleURL?.resolvingSymlinksInPath() == appURL.resolvingSymlinksInPath()
        }
        if !isRunning {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: configuration)
        }
        return client
    }

    private func upload() {
        guard let model, model.canUpload, let accountClient else { return }
        let accountID = model.accountID
        let folder = model.folder
        let copyLink = model.createsLink
        let providers = attachments
        model.isUploading = true
        model.progress = 0
        model.errorMessage = nil

        uploadTask = Task {
            var uploaded: [ShareUploadedFile] = []
            do {
                let credentials = try await accountClient.credentials(for: accountID)
                let transfer = try ShareTransfer(credentials: credentials)
                for (index, provider) in providers.enumerated() {
                    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                    defer { try? FileManager.default.removeItem(at: directory) }

                    let attachment = try await ShareAttachment.stage(provider, in: directory)
                    try Task.checkCancellation()
                    let file = try await transfer.upload(
                        file: attachment.fileURL,
                        named: attachment.fileName,
                        to: folder,
                        progress: { [weak model, total = providers.count] fraction in
                            Task { @MainActor in
                                guard let model, model.isUploading else { return }
                                model.progress = max(model.progress, (Double(index) + fraction) / Double(total))
                            }
                        }
                    )
                    uploaded.append(file)
                    model.progress = Double(uploaded.count) / Double(providers.count)
                }

                if copyLink {
                    try await copyLinks(for: uploaded, using: transfer)
                }
                try Task.checkCancellation()
                extensionContext?.completeRequest(returningItems: nil)
            } catch {
                guard !Task.isCancelled else { return }
                if uploaded.isEmpty {
                    model.errorMessage = error.localizedDescription
                } else {
                    //: The placeholders are uploaded file count, total file count, and the upload or link error.
                    model.errorMessage = String(localized: "Uploaded \(uploaded.count) of \(providers.count) files. \(error.localizedDescription)")
                    model.isFinished = true
                }
            }
            model.isUploading = false
        }
    }

    private func copyLinks(for files: [ShareUploadedFile], using transfer: ShareTransfer) async throws {
        var links: [String] = []
        var linkError: (any Error)?
        for file in files {
            try Task.checkCancellation()
            do {
                links.append(try await transfer.createLink(for: file).absoluteString)
            } catch {
                try Task.checkCancellation()
                linkError = linkError ?? error
            }
        }

        try Task.checkCancellation()
        if !links.isEmpty {
            NSPasteboard.general.clearContents()
            if !NSPasteboard.general.setString(links.joined(separator: "\n"), forType: .string) {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        if let linkError { throw linkError }
    }

    private func close() {
        stopTasks()
        if model.isFinished {
            extensionContext?.completeRequest(returningItems: nil)
        } else {
            extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
        }
    }

    private func stopTasks() {
        browseTask?.cancel()
        uploadTask?.cancel()
        accountClient?.disconnect()
    }
}
