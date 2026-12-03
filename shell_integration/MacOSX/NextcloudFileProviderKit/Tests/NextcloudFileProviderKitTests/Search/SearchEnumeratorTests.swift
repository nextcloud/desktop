//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import Testing
import TestInterface
import UniformTypeIdentifiers

@Suite("Search enumerator")
struct SearchEnumeratorTests {
    static let account = Account(user: "alice", id: "alice", serverUrl: "https://cloud.example.com", password: "password")

    let rootItem = MockRemoteItem.rootItem(account: Self.account)
    let remoteInterface: MockRemoteInterface
    let dbManager: FilesDatabaseManager
    let draft: MockRemoteItem
    let projects: MockRemoteItem
    let report: MockRemoteItem

    init() throws {
        remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        dbManager = try FilesDatabaseManager(
            account: Self.account,
            databaseDirectory: NextcloudFileProviderKitTestCase.makeDatabaseDirectory(),
            fileProviderDomainIdentifier: NSFileProviderDomainIdentifier(UUID().uuidString),
            log: FileProviderLogMock()
        )

        draft = Self.makeItem(name: "report-draft.txt", in: rootItem, data: Data("Draft".utf8))
        projects = Self.makeItem(name: "Projects", in: rootItem, directory: true)
        report = Self.makeItem(name: "Quarterly Report.pdf", in: projects, data: Data("Report".utf8))
        _ = Self.makeItem(name: "notes.txt", in: rootItem, data: Data("Notes".utf8))
    }

    static func makeItem(name: String, in parent: MockRemoteItem, directory: Bool = false, data: Data? = nil) -> MockRemoteItem {
        let item = MockRemoteItem(
            identifier: UUID().uuidString,
            name: name,
            remotePath: parent.remotePath + "/" + name,
            directory: directory,
            data: data,
            account: account.ncKitAccount,
            username: account.username,
            userId: account.id,
            serverUrl: account.serverUrl
        )
        item.parent = parent
        parent.children.append(item)
        return item
    }

    @available(macOS 26.0, *)
    func makeEnumerator(query: String, desiredNumberOfResults: Int = 20, debounceInterval: Duration = .zero) -> SearchEnumerator {
        SearchEnumerator(
            query: query,
            desiredNumberOfResults: desiredNumberOfResults,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            debounceInterval: debounceInterval,
            log: FileProviderLogMock()
        )
    }

    @available(macOS 26.0, *)
    @Test("The trimmed query is sent once with the result limit.")
    func sendsTrimmedQuery() async throws {
        let results = try await MockSearchEnumerationObserver().results(of: makeEnumerator(query: "  report \n"))

        #expect(remoteInterface.searchRequests.map(\.term) == ["report"])
        #expect(remoteInterface.searchRequests.map(\.limit) == [SearchEnumerator.maximumResultCount])
        #expect(Set(results.map(\.filename)) == ["report-draft.txt", "Quarterly Report.pdf"])
    }

    @available(macOS 26.0, *)
    @Test(
        "The limit is the smallest of the system's wish, its page size and the maximum.",
        arguments: [(20, 100, 10), (3, 100, 3), (20, 2, 2), (0, 0, 10), (-1, 5, 5)]
    )
    func resultLimit(desired: Int, maximumPerPage: Int, expected: Int) {
        let enumerator = makeEnumerator(query: "report", desiredNumberOfResults: desired)

        #expect(enumerator.resultLimit(maximumNumberOfResultsPerPage: maximumPerPage) == expected)
    }

    @available(macOS 26.0, *)
    @Test("The system's page size limits the request.")
    func pageSizeLimitsRequest() async throws {
        let results = try await MockSearchEnumerationObserver(maximumNumberOfResultsPerPage: 1).results(of: makeEnumerator(query: "report"))

        #expect(remoteInterface.searchRequests.map(\.limit) == [1])
        #expect(results.count == 1)
    }

    @available(macOS 26.0, *)
    @Test("A query shorter than the minimum never reaches the server.", arguments: ["", "re", "  re  "])
    func shortQueryIsNotSent(query: String) async throws {
        let observer = MockSearchEnumerationObserver()
        let results = try await observer.results(of: makeEnumerator(query: query))

        #expect(results.isEmpty)
        #expect(observer.nextPage == nil)
        #expect(remoteInterface.searchRequests.isEmpty)
    }

    @available(macOS 26.0, *)
    @Test("A match the database knows is reported from it without another read.")
    func knownMatchComesFromDatabase() async throws {
        var metadata = draft.toItemMetadata(account: Self.account)
        metadata.size = 5
        dbManager.addItemMetadata(metadata)

        let results = try await MockSearchEnumerationObserver().results(of: makeEnumerator(query: "draft"))

        let result = try #require(results.first)
        #expect(results.count == 1)
        #expect(result.itemIdentifier.rawValue == draft.identifier)
        #expect(result.filename == "report-draft.txt")
        #expect(result.contentType == .plainText)
        #expect(result.documentSize == 5)
        #expect(result.contentModificationDate == metadata.date)
        #expect(result.creationDate == metadata.creationDate)
        #expect(remoteInterface.readOperationCount == 0)
    }

    @available(macOS 26.0, *)
    @Test("A match the database does not know is stored, so that the system can look it up and its parent.")
    func unknownMatchIsStored() async throws {
        #expect(dbManager.itemMetadata(ocId: report.identifier) == nil)

        let results = try await MockSearchEnumerationObserver().results(of: makeEnumerator(query: "quarterly"))

        #expect(results.map(\.itemIdentifier.rawValue) == [report.identifier])
        #expect(results.first?.contentType == .pdf)
        let stored = try #require(dbManager.itemMetadata(ocId: report.identifier))
        #expect(stored.remotePath() == report.remotePath)
        #expect(!stored.downloaded)

        let item = try await Item.resolveStoredItem(
            identifier: NSFileProviderItemIdentifier(report.identifier),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            log: FileProviderLogMock()
        )
        #expect(item.parentItemIdentifier.rawValue == projects.identifier)
    }

    @available(macOS 26.0, *)
    @Test("A match deleted or trashed on this device is left out.", arguments: [false, true])
    func removedMatchIsLeftOut(trashed: Bool) async throws {
        var metadata = draft.toItemMetadata(account: Self.account)
        if trashed {
            metadata.serverUrl = Self.account.trashUrl
        } else {
            metadata.deleted = true
        }
        dbManager.addItemMetadata(metadata)

        let results = try await MockSearchEnumerationObserver().results(of: makeEnumerator(query: "report"))

        #expect(results.map(\.itemIdentifier.rawValue) == [report.identifier])
    }

    @available(macOS 26.0, *)
    @Test("A match which cannot be read is left out and the others are reported.")
    func unreadableMatchIsLeftOut() async throws {
        remoteInterface.enumerateErrorBySuffix = ["/Quarterly Report.pdf": NKError(statusCode: 404, fallbackDescription: "Not found")]

        let results = try await MockSearchEnumerationObserver().results(of: makeEnumerator(query: "report"))

        #expect(results.map(\.itemIdentifier.rawValue) == [draft.identifier])
        #expect(dbManager.itemMetadata(ocId: report.identifier) == nil)
    }

    @available(macOS 26.0, *)
    @Test(
        "A failed search ends the enumeration with the matching error.",
        arguments: [(401, NSFileProviderError.Code.notAuthenticated), (503, .serverUnreachable), (404, .noSuchItem)]
    )
    func failedSearch(statusCode: Int, expected: NSFileProviderError.Code) async throws {
        remoteInterface.searchError = NKError(statusCode: statusCode, fallbackDescription: "Failure")

        await #expect(throws: NSFileProviderError(expected)) {
            _ = try await MockSearchEnumerationObserver().results(of: makeEnumerator(query: "report"))
        }
        #expect(dbManager.itemMetadata(ocId: report.identifier) == nil)
    }

    @available(macOS 26.0, *)
    @Test("A query reaches the server only once typing pauses.")
    func queryWaitsForTypingToPause() async throws {
        let enumerator = makeEnumerator(query: "report", debounceInterval: SearchEnumerator.defaultDebounceInterval)
        let search = Task { try await MockSearchEnumerationObserver().results(of: enumerator) }

        try await Task.sleep(for: SearchEnumerator.defaultDebounceInterval / 6)
        #expect(remoteInterface.searchRequests.isEmpty)

        let results = try await search.value
        #expect(remoteInterface.searchRequests.count == 1)
        #expect(results.count == 2)
    }

    @available(macOS 26.0, *)
    @Test("Invalidating while waiting for typing to pause sends nothing.")
    func invalidateBeforeDebounce() async throws {
        let enumerator = makeEnumerator(query: "report", debounceInterval: .seconds(60))
        let search = Task { try await MockSearchEnumerationObserver().results(of: enumerator) }

        enumerator.invalidate()

        await #expect(throws: CocoaError(.userCancelled)) {
            _ = try await search.value
        }
        #expect(remoteInterface.searchRequests.isEmpty)
    }

    @available(macOS 26.0, *)
    @Test("Invalidating while the server answers reports no results and stores nothing.")
    func invalidateDuringSearch() async throws {
        let enumerator = makeEnumerator(query: "report")
        remoteInterface.searchHandler = { enumerator.invalidate() }

        await #expect(throws: CocoaError(.userCancelled)) {
            _ = try await MockSearchEnumerationObserver().results(of: enumerator)
        }
        #expect(remoteInterface.searchRequests.count == 1)
        #expect(dbManager.itemMetadata(ocId: report.identifier) == nil)
    }

    @available(macOS 26.0, *)
    @Test("The extension answers search requests on macOS 26 and later.")
    func extensionSearches() {
        #expect(FileProviderExtension.conforms(to: NSFileProviderSearching.self))
    }

    @available(macOS 26.0, *)
    @Test("The request selects what a listing reads and escapes the term and the user.")
    func requestBody() {
        let body = fileNameSearchRequestBody(term: "Q&A <draft>", limit: 7, userId: "alice smith", options: NKRequestOptions())

        #expect(body.contains("<d:literal>%Q&amp;A &lt;draft&gt;%</d:literal>"))
        #expect(body.contains("<d:href>/files/alice%20smith</d:href>"))
        #expect(body.contains("<d:nresults>7</d:nresults>"))
        #expect(body.contains("<d:prop><d:getlastmodified/></d:prop>"))
        #expect(body.contains(NKProperties.properties(createProperties: nil)))
        #expect(XMLParser(data: Data(body.utf8)).parse())
    }
}

///
/// A request as the system would send it for the query `report`.
///
@available(macOS 26.0, *)
final class StubSearchRequest: NSFileProviderStringSearchRequest {
    override var query: String {
        " report "
    }

    override var desiredNumberOfResults: Int {
        7
    }
}
