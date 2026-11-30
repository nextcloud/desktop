/*
 * SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import Foundation

func archToCraftTarget(_ arch: String) -> String {
    return arch == "arm64" ? "macos-clang-arm64" : "macos-64-clang"
}

func craftGitRepository(_ url: String) -> String? {
    let gitURL = url.replacingOccurrences(of: "[git]", with: "")
    guard let components = URLComponents(string: gitURL),
          let defaultPort = ["http": 80, "https": 443][components.scheme?.lowercased() ?? ""],
          components.host?.lowercased() == "github.com",
          components.port == nil || components.port == defaultPort,
          components.query == nil,
          components.fragment == nil else {
        return nil
    }

    let path = components.percentEncodedPath.lowercased().split(separator: "/")
    guard path.count == 2 else { return nil }
    let repository = path[1].hasSuffix(".git") ? path[1].dropLast(4) : path[1]
    guard !repository.isEmpty else { return nil }
    return "\(path[0])/\(repository)"
}

func craftBlueprintRepository(_ url: String, branch: String?, revision: String?) -> String {
    if let branch {
        return "\(url)|\(branch)|"
    }
    guard let revision else {
        return "\(url)|master|"
    }

    let branchPrefix = "refs/heads/"
    if revision.hasPrefix(branchPrefix) {
        return "\(url)|\(revision.dropFirst(branchPrefix.count))|"
    }
    let isObjectID = revision.wholeMatch(of: #/[0-9a-fA-F]{40}|[0-9a-fA-F]{64}/#) != nil
    if revision.hasPrefix("refs/tags/") || isObjectID {
        return "\(url)||\(revision)"
    }
    return "\(url)|\(revision)|"
}

func craftBlueprintCheckout(_ arguments: [String]) async throws -> URL {
    let task = Process()
    let output = Pipe()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    task.arguments = arguments
    task.standardOutput = output
    task.standardError = FileHandle.standardError
    await State.shared.register(task)
    try task.run()

    let data = output.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    let report = String(decoding: data, as: UTF8.self)
    guard task.terminationStatus == 0, let path = report.split(whereSeparator: \.isNewline).last else {
        throw MacCrafterError.craftError("Unable to determine the KDE blueprint checkout. \(report)")
    }
    return URL(fileURLWithPath: String(path))
}

func withPreservedBlueprintSettings<T>(
    at url: URL,
    isolation: isolated (any Actor)? = #isolation,
    _ operation: () async throws -> T
) async throws -> T {
    func read(_ file: URL) throws -> Data? {
        do {
            return try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }

    let settingsFile = url.resolvingSymlinksInPath()
    let original = try read(settingsFile)
    func restore() throws {
        // A dangling symlink can resolve once CraftMaster creates its settings.
        let file = original == nil ? settingsFile.resolvingSymlinksInPath() : settingsFile
        guard try read(file) != original else { return }
        if let original {
            try original.write(to: file, options: .atomic)
        } else {
            do {
                try FileManager.default.removeItem(at: file)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {}
        }
    }

    await State.shared.beginDeferredTermination()
    let result: Result<T, Error>
    do {
        result = .success(try await operation())
    } catch {
        result = .failure(error)
    }
    let restoration = Result { try restore() }
    let interrupted = await State.shared.endDeferredTermination()
    try restoration.get()
    if interrupted {
        throw CancellationError()
    }
    return try result.get()
}
