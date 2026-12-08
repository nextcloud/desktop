//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

final class ShareUploadSession: Sendable {
    enum Failure: LocalizedError {
        case invalidOrigin
        case invalidResponse

        var errorDescription: String? {
            switch self {
            case .invalidOrigin:
                String(localized: "The upload destination does not match the selected account’s server.")
            case .invalidResponse:
                String(localized: "The server did not return a valid upload response.")
            }
        }
    }

    private let origin: URL
    private let session: URLSession

    init(origin: URL, configuration: URLSessionConfiguration = .ephemeral) {
        self.origin = origin
        session = URLSession(configuration: configuration)
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    func upload(
        _ request: URLRequest,
        from file: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> HTTPURLResponse {
        try await perform(request, progress: progress) { delegate in
            try await session.upload(for: request, fromFile: file, delegate: delegate)
        }
    }

    func request(_ request: URLRequest) async throws -> HTTPURLResponse {
        try await perform(request) { delegate in
            try await session.data(for: request, delegate: delegate)
        }
    }

    private func perform(
        _ request: URLRequest,
        progress: @escaping @Sendable (Double) -> Void = { _ in },
        operation: (TaskDelegate) async throws -> (Data, URLResponse)
    ) async throws -> HTTPURLResponse {
        try Task.checkCancellation()
        guard Self.matchesOrigin(request.url, origin) else {
            throw Failure.invalidOrigin
        }

        let delegate = TaskDelegate(origin: origin, method: request.httpMethod, progress: progress)
        let response: URLResponse
        do {
            (_, response) = try await operation(delegate)
        } catch {
            try Task.checkCancellation()
            throw error
        }
        try Task.checkCancellation()
        guard let httpResponse = response as? HTTPURLResponse,
              Self.matchesOrigin(httpResponse.url, origin) else {
            throw Failure.invalidResponse
        }
        return httpResponse
    }

    private static func matchesOrigin(_ url: URL?, _ origin: URL) -> Bool {
        guard let url,
              let scheme = origin.scheme?.lowercased(),
              let host = origin.host?.lowercased(),
              !host.isEmpty,
              url.scheme?.lowercased() == scheme,
              url.host?.lowercased() == host,
              url.user == nil,
              url.password == nil else {
            return false
        }

        let defaultPort: Int
        switch scheme {
        case "http": defaultPort = 80
        case "https": defaultPort = 443
        default: return false
        }
        return (url.port ?? defaultPort) == (origin.port ?? defaultPort)
    }

    final class TaskDelegate: NSObject, URLSessionTaskDelegate {
        private let origin: URL
        private let method: String?
        private let progress: @Sendable (Double) -> Void

        init(origin: URL, method: String?, progress: @escaping @Sendable (Double) -> Void = { _ in }) {
            self.origin = origin
            self.method = method
            self.progress = progress
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            guard request.httpMethod == method,
                  matchesOrigin(response.url, origin),
                  matchesOrigin(request.url, origin) else {
                return completionHandler(nil)
            }
            completionHandler(request)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didSendBodyData bytesSent: Int64,
            totalBytesSent: Int64,
            totalBytesExpectedToSend: Int64
        ) {
            guard totalBytesExpectedToSend > 0 else { return }
            progress(min(1, Double(totalBytesSent) / Double(totalBytesExpectedToSend)))
        }
    }
}
