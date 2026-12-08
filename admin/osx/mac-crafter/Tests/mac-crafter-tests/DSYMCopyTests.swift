// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import mac_crafter

struct DSYMCopyTests {
    private func makeBundle(_ name: String, contents: String, in directory: URL) throws -> URL {
        let bundle = directory.appendingPathComponent(name)
        let binary = bundle.appendingPathComponent("Contents/Resources/DWARF/\(name)")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: binary, atomically: true, encoding: .utf8)
        return bundle
    }

    @Test
    func copiesWhenDestinationIsMissing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = try makeBundle("Foo.app.dSYM", contents: "dwarf", in: root)

        let copied = try Build.copyDSYMIfChanged(from: source, to: root.appendingPathComponent("dest.app.dSYM"))

        #expect(copied == true)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("dest.app.dSYM/Contents/Resources/DWARF/Foo.app.dSYM").path))
    }

    @Test
    func skipsWhenSourceContentIsUnchanged() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = try makeBundle("Foo.app.dSYM", contents: "dwarf", in: root)
        let destination = root.appendingPathComponent("dest.app.dSYM")

        #expect(try Build.copyDSYMIfChanged(from: source, to: destination) == true)

        // Craft hands the source a fresh modification date on every build; the copy must
        // still be skipped because the content digest matches the stamp.
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 3600)],
            ofItemAtPath: source.path
        )

        #expect(try Build.copyDSYMIfChanged(from: source, to: destination) == false)
    }

    @Test
    func copiesWhenSourceContentChanged() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = try makeBundle("Foo.app.dSYM", contents: "dwarf", in: root)
        let destination = root.appendingPathComponent("dest.app.dSYM")

        #expect(try Build.copyDSYMIfChanged(from: source, to: destination) == true)

        let binary = source.appendingPathComponent("Contents/Resources/DWARF/Foo.app.dSYM")
        try "relinked-dwarf".write(to: binary, atomically: true, encoding: .utf8)

        #expect(try Build.copyDSYMIfChanged(from: source, to: destination) == true)
        #expect(try String(contentsOf: destination.appendingPathComponent("Contents/Resources/DWARF/Foo.app.dSYM"), encoding: .utf8) == "relinked-dwarf")
    }

    @Test
    func stampIsWrittenOnlyAfterPostCopySucceeds() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = try makeBundle("Foo.app.dSYM", contents: "dwarf", in: root)
        let destination = root.appendingPathComponent("dest.app.dSYM")
        let stamp = root.appendingPathComponent("dest.app.dSYM.sha256")

        struct FlattenError: Error {}

        #expect(throws: FlattenError.self) {
            try Build.copyDSYMIfChanged(from: source, to: destination, afterCopy: { _ in throw FlattenError() })
        }

        // No stamp after a failed post-copy: the next build retries the copy instead of
        // skipping it and leaving the destination unflattened.
        #expect(FileManager.default.fileExists(atPath: stamp.path) == false)
        #expect(try Build.copyDSYMIfChanged(from: source, to: destination) == true)
        #expect(FileManager.default.fileExists(atPath: stamp.path))
        #expect(try Build.copyDSYMIfChanged(from: source, to: destination) == false)
    }
}
