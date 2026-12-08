//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI

struct UploadView: View {
    static let width: CGFloat = 420
    private static let spacing: CGFloat = 12

    @ObservedObject var model: UploadModel
    let onSelectAccount: @MainActor @Sendable (ShareTarget.ID) -> Void
    let onBrowse: @MainActor @Sendable (ShareRemoteFolder) -> Void
    let onReload: @MainActor @Sendable () -> Void
    let onClose: @MainActor @Sendable () -> Void
    let onUpload: @MainActor @Sendable () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Self.spacing) {
            //: The placeholders are the number of attachments and the desktop application's name.
            Text("Upload \(model.fileCount) file(s) to \(model.applicationName)")
                .font(.headline)

            if !model.accounts.isEmpty && !model.isFinished {
                destinationForm
                    .disabled(model.isLoading || model.isUploading)
            } else if !model.isLoading && !model.isFinished && model.errorMessage == nil {
                //: The placeholder is the desktop application's name.
                Text("Sign in to a Nextcloud account over HTTPS in \(model.applicationName) to upload files.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if model.isLoading {
                ProgressView("Loading upload destinations…")
            } else if model.isUploading {
                ProgressView("Uploading…", value: model.progress)
            }

            if let errorMessage = model.errorMessage {
                Label(errorMessage, systemImage: "xmark.octagon")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                let canReload = model.accounts.isEmpty || model.errorMessage != nil
                if canReload && !model.isLoading && !model.isUploading && !model.isFinished {
                    Button("Reload Accounts", action: onReload)
                }
                Spacer()
                if model.isFinished {
                    Button("Done", action: onClose)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel", role: .cancel, action: onClose)
                        .keyboardShortcut(.cancelAction)
                    Button("Upload", action: onUpload)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!model.canUpload)
                }
            }
        }
        .padding()
        .frame(width: Self.width)
    }

    private var destinationForm: some View {
        Form {
            Picker("Account:", selection: Binding(get: { model.accountID }, set: onSelectAccount)) {
                ForEach(model.accounts) { account in
                    Text(account.displayName).tag(account.id)
                }
            }
            .disabled(model.accounts.count < 2)

            LabeledContent("Folder:", value: "/" + model.folder.pathComponents.joined(separator: "/"))
            HStack {
                if !model.folder.pathComponents.isEmpty {
                    Button {
                        onBrowse(ShareRemoteFolder(pathComponents: Array(model.folder.pathComponents.dropLast())))
                    } label: {
                        Label("Parent Folder", systemImage: "arrow.up")
                    }
                }
                if !model.subfolders.isEmpty {
                    Menu("Open Subfolder") {
                        ForEach(model.subfolders, id: \.self) { folder in
                            Button(folder.name) { onBrowse(folder) }
                        }
                    }
                }
            }

            Toggle("Copy share link after upload", isOn: $model.copyLink)
                .disabled(!model.canCreateLink)
        }
    }
}
