//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderXPC
import Testing

///
/// The system replaces an idle extension instance within the same process while the main app is still connected to it.
///
@Suite("Extension replacement", .timeLimit(.minutes(1)))
struct ExtensionReplacementTests {
    private func makeExtension(domain: String) -> FileProviderExtension {
        FileProviderExtension(domain: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(domain), displayName: "Test"))
    }

    private func connect(to provider: FileProviderExtension) throws -> NSXPCConnection {
        let connection = try NSXPCConnection(listenerEndpoint: provider.makeListenerEndpoint())
        connection.remoteObjectInterface = NSXPCInterface(with: ClientCommunicationProtocol.self)
        connection.exportedInterface = NSXPCInterface(with: AppProtocol.self)
        connection.exportedObject = SyncStatusCapturingAppProxy()
        connection.resume()
        return connection
    }

    /// The main app reconnects when this check fails.
    private func isReachable(through connection: NSXPCConnection) async -> Bool {
        await withCheckedContinuation { continuation in
            let service = connection.remoteObjectProxyWithErrorHandler { _ in
                continuation.resume(returning: false)
            } as! any ClientCommunicationProtocol
            service.getFileProviderDomainIdentifier { _, _ in
                continuation.resume(returning: true)
            }
        }
    }

    @Test func replacedInstanceDisconnectsTheApp() async throws {
        let domain = UUID().uuidString
        let replaced = makeExtension(domain: domain)
        let connection = try connect(to: replaced)
        defer { connection.invalidate() }
        try #require(await isReachable(through: connection))

        replaced.invalidate()
        #expect(await isReachable(through: connection), "Disconnecting an idle instance would make the app wake the extension again.")

        let replacement = makeExtension(domain: domain)
        defer { replacement.invalidate() }
        #expect(await isReachable(through: connection) == false)

        let newConnection = try connect(to: replacement)
        defer { newConnection.invalidate() }
        #expect(await isReachable(through: newConnection))
    }

    @Test func instanceOfAnotherDomainKeepsTheConnection() async throws {
        let provider = makeExtension(domain: UUID().uuidString)
        defer { provider.invalidate() }
        let connection = try connect(to: provider)
        defer { connection.invalidate() }
        try #require(await isReachable(through: connection))

        let other = makeExtension(domain: UUID().uuidString)
        defer { other.invalidate() }

        #expect(await isReachable(through: connection))
    }
}
