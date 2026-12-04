//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import AppKit
import OSLog
import SwiftUI
import UniformTypeIdentifiers

///
/// Principal class of the Share extension: lets the user pick a sync folder and hands the shared
/// files to the desktop client through the ``ShareExtensionInbox``.
///
final class ShareViewController: NSViewController {
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ShareExt", category: "ShareViewController")
    private var inbox: ShareExtensionInbox?
    private var model: UploadModel!

    private var attachments: [NSItemProvider] {
        (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
    }

    private var clientBundleIdentifier: String {
        Bundle.main.object(forInfoDictionaryKey: "NCApplicationBundleIdentifier") as? String ?? ""
    }

    override func loadView() {
        let info = Bundle.main.infoDictionary ?? [:]
        let applicationName = info["NCApplicationName"] as? String ?? ""
        inbox = (info["NCApplicationGroupIdentifier"] as? String).flatMap(ShareExtensionInbox.init(appGroupIdentifier:))

        var targets: [ShareTarget] = []
        do {
            targets = try inbox?.loadTargets() ?? []
        } catch {
            logger.error("Cannot read the sync folders published by the client: \(error.localizedDescription, privacy: .public)")
        }

        let isClientRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: clientBundleIdentifier).isEmpty
        model = UploadModel(applicationName: applicationName, targets: targets, fileCount: attachments.count, isClientRunning: isClientRunning)

        let hostingView = NSHostingView(rootView: UploadView(model: model, onCancel: { [weak self] in self?.cancel() },
                                                             onUpload: { [weak self] in self?.upload() }))
        hostingView.frame.size = hostingView.fittingSize
        view = hostingView
    }

    private func cancel() {
        extensionContext?.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
    }

    private func upload() {
        guard let inbox, let target = model.selectedTarget else {
            return
        }

        model.isUploading = true
        model.errorMessage = nil
        let copyLink = model.createsLink
        let attachments = attachments

        Task {
            var staged: StagedUpload?
            do {
                let upload = try inbox.beginUpload()
                staged = upload
                for attachment in attachments {
                    try await Self.copy(attachment, into: upload)
                }
                try upload.submit(targetID: target.id, copyLink: copyLink)

                if !model.isClientRunning {
                    openClient()
                }
                extensionContext?.completeRequest(returningItems: nil)
            } catch {
                logger.error("Cannot hand the shared files to the client: \(error.localizedDescription, privacy: .public)")
                staged?.discard()
                model.errorMessage = error.localizedDescription
                model.isUploading = false
            }
        }
    }

    ///
    /// The client processes queued requests when it starts.
    ///
    private func openClient() {
        // The extension lives in <client>.app/Contents/PlugIns/ShareExt.appex.
        let clientURL = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        NSWorkspace.shared.openApplication(at: clientURL, configuration: configuration) { [logger] _, error in
            if let error {
                logger.error("Cannot open the client: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    ///
    /// Copy a shared item into the request: a file URL from Finder and most apps, or a file
    /// representation from apps such as Photos that share data rather than files.
    ///
    private static func copy(_ attachment: NSItemProvider, into upload: StagedUpload) async throws {
        if attachment.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            let item = try await attachment.loadItem(forTypeIdentifier: UTType.fileURL.identifier)
            let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
            guard let url else {
                throw CocoaError(.fileReadUnknown)
            }
            try upload.addFile(at: url)
            return
        }

        // The file representation is deleted when the completion handler returns, so it is
        // moved to a directory of our own first.
        let keptDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: keptDirectory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: keptDirectory)
        }

        let keptURL = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            _ = attachment.loadFileRepresentation(forTypeIdentifier: UTType.data.identifier) { url, error in
                do {
                    guard let url else {
                        throw error ?? CocoaError(.fileReadUnknown)
                    }
                    let keptURL = keptDirectory.appendingPathComponent(url.lastPathComponent, isDirectory: false)
                    try FileManager.default.moveItem(at: url, to: keptURL)
                    continuation.resume(returning: keptURL)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        let suggestedName = attachment.suggestedName.map { name in
            keptURL.pathExtension.isEmpty || !(name as NSString).pathExtension.isEmpty ? name : "\(name).\(keptURL.pathExtension)"
        }
        try upload.addFile(at: keptURL, suggestedName: suggestedName)
    }
}
