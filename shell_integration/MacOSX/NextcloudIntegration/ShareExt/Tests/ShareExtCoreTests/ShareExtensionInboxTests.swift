//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@testable import ShareExtCore
import XCTest

final class ShareExtensionInboxTests: XCTestCase {
    private var location: URL!
    private var inbox: ShareExtensionInbox!

    override func setUpWithError() throws {
        location = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: location, withIntermediateDirectories: true)
        inbox = ShareExtensionInbox(location: location)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: location)
    }

    private func writeSourceFile(named name: String, contents: String) throws -> URL {
        let directory = location.appendingPathComponent("source-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }

    func testLoadsTargetsInTheClientFormat() throws {
        // Same shape as ShareExtensionInbox::writeTargets() in the client writes.
        let json = """
        {"version":1,"targets":[
            {"id":"0","account":"alice@cloud.example.com","folder":"Nextcloud","remotePath":"/","canCreateLink":true},
            {"id":"1","account":"alice@cloud.example.com","folder":"Work","remotePath":"/Projects","canCreateLink":false}
        ]}
        """
        try Data(json.utf8).write(to: inbox.targetsURL)

        let targets = try inbox.loadTargets()
        XCTAssertEqual(targets.map(\.id), ["0", "1"])
        XCTAssertEqual(targets[0].displayName, "Nextcloud")
        XCTAssertEqual(targets[1].displayName, "Work (/Projects)")
        XCTAssertTrue(targets[0].canCreateLink)
        XCTAssertFalse(targets[1].canCreateLink)
    }

    func testNoTargetsBeforeTheClientPublishesAny() throws {
        XCTAssertEqual(try inbox.loadTargets(), [])
    }

    func testIgnoresTargetsOfAnotherFormatVersion() throws {
        try Data(#"{"version":2,"targets":[]}"#.utf8).write(to: inbox.targetsURL)
        XCTAssertEqual(try inbox.loadTargets(), [])
    }

    func testMalformedTargetsThrow() throws {
        try Data(#"{"version":1"#.utf8).write(to: inbox.targetsURL)
        XCTAssertThrowsError(try inbox.loadTargets())
    }

    func testSubmittedRequestMatchesTheClientFormat() throws {
        let upload = try inbox.beginUpload()
        try upload.addFile(at: writeSourceFile(named: "report.pdf", contents: "first"))
        try upload.addFile(at: writeSourceFile(named: "report.pdf", contents: "second"))
        try upload.addFile(at: writeSourceFile(named: "tmp1234", contents: "photo"), suggestedName: "photo.jpg")

        // Nothing is visible to the client before the request is complete.
        XCTAssertFalse(FileManager.default.fileExists(atPath: inbox.requestsURL.path))

        try upload.submit(targetID: "0", copyLink: true)

        let request = inbox.requestsURL.appendingPathComponent(upload.directory.lastPathComponent)
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: request.appendingPathComponent("request.json"))) as? [String: Any])
        XCTAssertEqual(manifest["version"] as? Int, 1)
        XCTAssertEqual(manifest["target"] as? String, "0")
        XCTAssertEqual(manifest["copyLink"] as? Bool, true)
        XCTAssertEqual(manifest["files"] as? [String], ["report.pdf", "report (2).pdf", "photo.jpg"])

        let files = request.appendingPathComponent("files")
        XCTAssertEqual(try String(contentsOf: files.appendingPathComponent("report.pdf"), encoding: .utf8), "first")
        XCTAssertEqual(try String(contentsOf: files.appendingPathComponent("report (2).pdf"), encoding: .utf8), "second")
        XCTAssertEqual(try String(contentsOf: files.appendingPathComponent("photo.jpg"), encoding: .utf8), "photo")
        XCTAssertFalse(FileManager.default.fileExists(atPath: upload.directory.path))
    }

    func testFoldersAreRejected() throws {
        let upload = try inbox.beginUpload()
        let folder = location.appendingPathComponent("Holiday", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        XCTAssertThrowsError(try upload.addFile(at: folder)) { error in
            guard case StagedUpload.StagingError.notAFile("Holiday") = error else {
                return XCTFail("Unexpected error \(error)")
            }
        }
        XCTAssertEqual(upload.fileNames, [])
    }

    func testDiscardRemovesTheStagedFiles() throws {
        let upload = try inbox.beginUpload()
        try upload.addFile(at: writeSourceFile(named: "report.pdf", contents: "first"))
        upload.discard()

        XCTAssertFalse(FileManager.default.fileExists(atPath: upload.directory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: inbox.requestsURL.path))
    }

    func testAvailableName() {
        XCTAssertEqual(StagedUpload.availableName(for: "notes", existing: []), "notes")
        XCTAssertEqual(StagedUpload.availableName(for: "notes", existing: ["notes"]), "notes (2)")
        XCTAssertEqual(StagedUpload.availableName(for: "a.tar.gz", existing: ["a.tar.gz", "a.tar (2).gz"]), "a.tar (3).gz")
    }
}
