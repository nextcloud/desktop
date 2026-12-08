// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

final class ShareTransferHTTPStub: URLProtocol, @unchecked Sendable {
    struct Handler: Sendable {
        let start: @Sendable (ShareTransferHTTPStub) -> Void
        let stop: @Sendable (URLRequest) -> Void
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var handlers: [String: Handler] = [:]

    static func install(_ handler: Handler, for host: String) {
        lock.withLock { handlers[host] = handler }
    }

    static func remove(for host: String) {
        _ = lock.withLock { handlers.removeValue(forKey: host) }
    }

    private var handler: Handler? {
        guard let host = request.url?.host else { return nil }
        return Self.lock.withLock { Self.handlers[host] }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".example.invalid") == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        handler.start(self)
    }

    override func stopLoading() { handler?.stop(request) }

    func respond(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
