//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

///
/// An upload request being assembled outside of the client's view.
///
/// Files are copied into a staging directory first. ``submit(targetID:copyLink:)`` then writes
/// the manifest and moves the whole directory into the requests directory in one rename, so the
/// client never sees a partial request. The manifest format must agree with
/// `ShareExtensionRequest` in src/gui/macOS/shareextensionrequest.h.
///
final class StagedUpload {
    enum StagingError: LocalizedError {
        case notAFile(String)

        var errorDescription: String? {
            switch self {
            case let .notAFile(name):
                String(localized: "“\(name)” is a folder. Only files can be uploaded.")
            }
        }
    }

    static let formatVersion = 1

    let directory: URL
    private let requestsDirectory: URL
    private(set) var fileNames: [String] = []

    private var filesDirectory: URL { directory.appendingPathComponent("files", isDirectory: true) }

    init(stagingDirectory: URL, requestsDirectory: URL) throws {
        directory = stagingDirectory
        self.requestsDirectory = requestsDirectory
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("files", isDirectory: true),
                                                withIntermediateDirectories: true)
    }

    ///
    /// Copy the file at `url` into the request, renaming it if the request already has a file
    /// of that name.
    ///
    func addFile(at url: URL, suggestedName: String? = nil) throws {
        let name = suggestedName ?? url.lastPathComponent
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw StagingError.notAFile(name)
        }

        let uniqueName = Self.availableName(for: name, existing: Set(fileNames))
        try FileManager.default.copyItem(at: url, to: filesDirectory.appendingPathComponent(uniqueName, isDirectory: false))
        fileNames.append(uniqueName)
    }

    ///
    /// Hand the request to the client.
    ///
    func submit(targetID: String, copyLink: Bool) throws {
        let manifest: [String: Any] = [
            "version": Self.formatVersion,
            "target": targetID,
            "copyLink": copyLink,
            "files": fileNames,
        ]
        try JSONSerialization.data(withJSONObject: manifest)
            .write(to: directory.appendingPathComponent("request.json", isDirectory: false))

        try FileManager.default.createDirectory(at: requestsDirectory, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: directory,
                                         to: requestsDirectory.appendingPathComponent(directory.lastPathComponent, isDirectory: true))
    }

    func discard() {
        try? FileManager.default.removeItem(at: directory)
    }

    ///
    /// `name`, or "name (2).ext", "name (3).ext"… if `existing` already contains it.
    ///
    static func availableName(for name: String, existing: Set<String>) -> String {
        let base = (name as NSString).deletingPathExtension
        let pathExtension = (name as NSString).pathExtension

        var candidate = name
        var number = 2
        while existing.contains(candidate) {
            candidate = pathExtension.isEmpty ? "\(base) (\(number))" : "\(base) (\(number)).\(pathExtension)"
            number += 1
        }
        return candidate
    }
}
