//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

@MainActor
final class ShareAccountClient {
    enum Failure: LocalizedError {
        case unavailable
        case accountUnavailable

        var errorDescription: String? {
            switch self {
            case .unavailable:
                String(localized: "Could not connect to the desktop client. Make sure it is running and its background item is enabled.")
            case .accountUnavailable:
                String(localized: "The selected account is unavailable. Sign in again in the desktop client.")
            }
        }
    }

    private struct RefusedCredentials: Decodable, LocalizedError {
        enum Reason: String, Decodable {
            case proxy
            case clientCertificate
            case certificateTrust
        }

        let unavailableReason: Reason

        var errorDescription: String? {
            switch unavailableReason {
            case .proxy:
                String(localized: "The Share extension cannot use this account’s proxy settings. Upload from the desktop client.")
            case .clientCertificate:
                String(localized: "This account requires a client certificate. Upload from the desktop client.")
            case .certificateTrust:
                String(localized: "This account uses a certificate approved in the desktop client. Upload from the desktop client.")
            }
        }
    }

    private static let responseTimeout = Duration.seconds(2)
    private static let retryInterval = Duration.milliseconds(250)
    private static let startupTimeout = Duration.seconds(15)
    private let appIdentifier: String
    private let teamIdentifier: String
    private let brokerIdentifier: String
    private var connection: NSXPCConnection?

    init(appIdentifier: String, appGroupIdentifier: String) throws {
        guard let team = appGroupIdentifier.split(separator: ".").first,
              appGroupIdentifier == "\(team).\(appIdentifier)",
              !appIdentifier.isEmpty else {
            throw Failure.unavailable
        }

        self.appIdentifier = appIdentifier
        teamIdentifier = String(team)
        brokerIdentifier = appGroupIdentifier + ".ShareExtensionBroker"
    }

    deinit {
        connection?.invalidate()
    }

    func connect() async throws -> [ShareTarget] {
        disconnect()
        let clock = ContinuousClock()
        let deadline = clock.now + Self.startupTimeout

        repeat {
            try Task.checkCancellation()
            do {
                let endpoint = try await fetchEndpoint()
                let accountConnection = NSXPCConnection(listenerEndpoint: endpoint)
                accountConnection.remoteObjectInterface = NSXPCInterface(with: ShareExtensionCredentialProtocol.self)
                accountConnection.setCodeSigningRequirement(requirement(for: appIdentifier))
                accountConnection.resume()
                connection = accountConnection

                let reply: Data = try await Self.request { continuation in
                    let service = try self.accountService(onError: {
                        continuation.finish(throwing: Failure.unavailable)
                    })
                    service.listAccounts { data in
                        Self.reply(data, to: continuation, missing: .unavailable)
                    }
                }
                return try JSONDecoder().decode([ShareTarget].self, from: reply)
            } catch {
                disconnect()
                try Task.checkCancellation()
                guard clock.now < deadline else { throw Failure.unavailable }
                try await clock.sleep(for: Self.retryInterval)
            }
        } while clock.now < deadline

        throw Failure.unavailable
    }

    func credentials(for accountID: ShareTarget.ID) async throws -> ShareCredentials {
        let reply: Data = try await Self.request { continuation in
            let service = try self.accountService(onError: {
                continuation.finish(throwing: Failure.unavailable)
            })
            service.credentials(accountIdentifier: accountID) { data in
                Self.reply(data, to: continuation, missing: .accountUnavailable)
            }
        }
        let decoder = JSONDecoder()
        if let refusal = try? decoder.decode(RefusedCredentials.self, from: reply) {
            throw refusal
        }
        return try decoder.decode(ShareCredentials.self, from: reply)
    }

    func disconnect() {
        connection?.invalidate()
        connection = nil
    }

    private func accountService(onError: @escaping @Sendable () -> Void) throws -> any ShareExtensionCredentialProtocol {
        let proxy = connection?.remoteObjectProxyWithErrorHandler { _ in onError() }
        guard let service = proxy as? any ShareExtensionCredentialProtocol else {
            throw Failure.unavailable
        }
        return service
    }

    private func fetchEndpoint() async throws -> NSXPCListenerEndpoint {
        let broker = NSXPCConnection(machServiceName: brokerIdentifier)
        broker.remoteObjectInterface = NSXPCInterface(with: ShareExtensionBrokerProtocol.self)
        broker.setCodeSigningRequirement(requirement(for: brokerIdentifier))
        broker.resume()
        defer { broker.invalidate() }

        return try await Self.request { continuation in
            let proxy = broker.remoteObjectProxyWithErrorHandler { _ in
                continuation.finish(throwing: Failure.unavailable)
            }
            guard let service = proxy as? any ShareExtensionBrokerProtocol else {
                throw Failure.unavailable
            }
            service.fetchShareExtensionEndpoint { endpoint in
                Self.reply(endpoint, to: continuation, missing: .unavailable)
            }
        }
    }

    private func requirement(for identifier: String) -> String {
        #if DEBUG
        let allowDevelopment = true
        #else
        let allowDevelopment = false
        #endif
        return NCShareExtensionPeerRequirement(identifier, teamIdentifier, allowDevelopment)
    }

    nonisolated private static func reply<Value: Sendable>(
        _ value: Value?,
        to continuation: AsyncThrowingStream<Value, Error>.Continuation,
        missing: Failure
    ) {
        if let value {
            continuation.yield(value)
            continuation.finish()
        } else {
            continuation.finish(throwing: missing)
        }
    }

    private static func request<Value: Sendable>(
        _ send: (AsyncThrowingStream<Value, Error>.Continuation) throws -> Void
    ) async throws -> Value {
        try Task.checkCancellation()
        let (stream, continuation) = AsyncThrowingStream<Value, Error>.makeStream()
        defer { continuation.finish() }
        try send(continuation)

        return try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask {
                var iterator = stream.makeAsyncIterator()
                guard let value = try await iterator.next() else { throw CancellationError() }
                return value
            }
            group.addTask {
                try await Task.sleep(for: responseTimeout)
                throw Failure.unavailable
            }

            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            try Task.checkCancellation()
            return result
        }
    }
}
