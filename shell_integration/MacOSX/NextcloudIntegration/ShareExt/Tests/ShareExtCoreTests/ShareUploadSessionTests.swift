//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import ShareExtCore

struct ShareUploadSessionTests {
    @Test(arguments: [
        ("https", "https://cloud.example.invalid/dav/new", "PUT", true),
        ("https", "https://CLOUD.example.invalid:443/dav/new", "PUT", true),
        ("https", "https://other.example.invalid/dav/new", "PUT", false),
        ("https", "https://cloud.example.invalid:8443/dav/new", "PUT", false),
        ("https", "http://cloud.example.invalid:443/dav/new", "PUT", false),
        ("https", "https://user@cloud.example.invalid/dav/new", "PUT", false),
        ("https", "https://cloud.example.invalid/dav/new", "GET", false),
        ("http", "https://cloud.example.invalid/dav/new", "PUT", false),
    ])
    func redirectPreservesTheSelectedOriginAndMethod(
        responseScheme: String,
        target: String,
        method: String,
        allowed: Bool
    ) async throws {
        let origin = try #require(URL(string: "https://cloud.example.invalid/nextcloud"))
        let destination = try #require(URL(string: target))
        let responseURL = try #require(URL(string: "\(responseScheme)://cloud.example.invalid:443/nextcloud"))
        let response = try #require(HTTPURLResponse(
            url: responseURL,
            statusCode: method == "GET" ? 303 : 307,
            httpVersion: nil,
            headerFields: nil
        ))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: origin)
        let delegate = ShareUploadSession.TaskDelegate(origin: origin, method: "PUT")
        var request = URLRequest(url: destination)
        request.httpMethod = method

        let result = await withCheckedContinuation { continuation in
            delegate.urlSession(
                session,
                task: task,
                willPerformHTTPRedirection: response,
                newRequest: request,
                completionHandler: { continuation.resume(returning: $0) }
            )
        }

        #expect(result == (allowed ? request : nil))
    }
}
