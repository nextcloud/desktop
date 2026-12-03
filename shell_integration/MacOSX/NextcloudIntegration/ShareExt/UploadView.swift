//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI

///
/// The sheet shown for "Share → Nextcloud".
///
struct UploadView: View {
    static let width: CGFloat = 420

    @ObservedObject var model: UploadModel
    let onCancel: () -> Void
    let onUpload: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Upload \(model.fileCount) file(s) to \(model.applicationName)")
                .font(.headline)

            if model.targets.isEmpty {
                Text("There is no sync folder yet. Set up an account in \(model.applicationName) first.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Form {
                    Picker("Account:", selection: $model.account) {
                        ForEach(model.accounts, id: \.self) { account in
                            Text(account).tag(account)
                        }
                    }
                    .disabled(model.accounts.count < 2)

                    Picker("Folder:", selection: $model.targetID) {
                        ForEach(model.folders) { target in
                            Text(target.displayName).tag(target.id)
                        }
                    }

                    Toggle("Copy share link after upload", isOn: Binding(get: { model.createsLink }, set: { model.copyLink = $0 }))
                        .disabled(!model.canCreateLink)
                }
            }

            if !model.isClientRunning {
                Label("\(model.applicationName) is not running. It will be opened to upload the files.",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let errorMessage = model.errorMessage {
                Label(errorMessage, systemImage: "xmark.octagon")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Upload", action: onUpload)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canUpload)
            }
        }
        .padding()
        .frame(width: Self.width)
    }
}
