//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Publishes the app's credential listener endpoint for the Share extension.
/// Both endpoint peers verify each other's signing identity before exchanging credentials.
final class ShareExtensionBroker: NSObject, NSXPCListenerDelegate, ShareExtensionBrokerProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var connections: [ObjectIdentifier: NSXPCConnection] = [:]
    private var publication: (endpoint: NSXPCListenerEndpoint, publisher: ObjectIdentifier)?

    func listener(_: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let id = ObjectIdentifier(connection)
        connection.exportedInterface = NSXPCInterface(with: ShareExtensionBrokerProtocol.self)
        connection.exportedObject = self
        connection.interruptionHandler = { [weak connection] in
            connection?.invalidate()
        }
        connection.invalidationHandler = { [weak self] in
            self?.forget(id)
        }
        lock.withLock { connections[id] = connection }
        connection.resume()
        return true
    }

    func publishShareExtensionEndpoint(_ endpoint: NSXPCListenerEndpoint, reply: @escaping (Bool) -> Void) {
        guard let connection = NSXPCConnection.current() else {
            reply(false)
            return
        }

        let id = ObjectIdentifier(connection)
        let published = lock.withLock {
            guard connections[id] != nil else { return false }
            publication = (endpoint, id)
            return true
        }
        reply(published)
    }

    func fetchShareExtensionEndpoint(reply: @escaping (NSXPCListenerEndpoint?) -> Void) {
        reply(lock.withLock { publication?.endpoint })
    }

    private func forget(_ id: ObjectIdentifier) {
        lock.withLock {
            connections.removeValue(forKey: id)
            if publication?.publisher == id {
                publication = nil
            }
        }
    }
}
