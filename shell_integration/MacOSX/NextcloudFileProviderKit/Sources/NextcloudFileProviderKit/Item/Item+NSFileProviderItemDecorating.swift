//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import FileProvider
import NextcloudKit

extension Item: NSFileProviderItemDecorating {
    ///
    /// Who holds the server lock of an item, as far as Finder decorations tell it apart.
    ///
    enum LockHolder: Equatable {
        /// The user locked the item from this client or another one of their sessions.
        case currentUser
        /// Someone else, or a web app editing session, holds the lock. The name is the person's or the app's.
        case others(name: String)
        /// The lock carries no name to show.
        case unknown
    }

    ///
    /// The holder of the item's server lock, or `nil` if the item is not locked or the lock has expired.
    ///
    /// Web app locks (e.g. Nextcloud Office) and token locks without a known token count as held by others, even if the same account took them, like in the classic sync context menu.
    ///
    var lockHolder: LockHolder? {
        guard metadata.lock else {
            return nil
        }

        if let lockTimeOut = metadata.lockTimeOut, lockTimeOut <= Date() {
            return nil
        }

        // The server names the lock owner by user ID.
        let ownLock = metadata.lockOwner == account.id
        let name: String?

        switch metadata.lockOwnerType {
            case NKLockType.user.rawValue:
                if ownLock {
                    return .currentUser
                }
                name = metadata.lockOwnerDisplayName.nonEmpty ?? metadata.lockOwner.nonEmpty
            case NKLockType.token.rawValue:
                if ownLock, metadata.lockToken.nonEmpty != nil {
                    return .currentUser
                }
                name = metadata.lockOwnerDisplayName.nonEmpty ?? metadata.lockOwner.nonEmpty
            default:
                name = metadata.lockOwnerDisplayName.nonEmpty ?? metadata.lockOwnerEditor.nonEmpty
        }

        guard let name else {
            return .unknown
        }

        return .others(name: name)
    }

    ///
    /// Finder overlay badges declared by the extension's Info.plist.
    ///
    /// Finder shows only the first badge, so a lock, which keeps the user from editing, comes before "Always keep downloaded".
    /// The label of the badge for locks held by others reads the holder's name from `userInfo["lockOwnerName"]`.
    ///
    public var decorations: [NSFileProviderItemDecorationIdentifier]? {
        guard let identifier = Bundle.main.bundleIdentifier else {
            return nil
        }

        var decorations = [NSFileProviderItemDecorationIdentifier]()

        switch lockHolder {
            case .currentUser:
                decorations.append(NSFileProviderItemDecorationIdentifier(rawValue: "\(identifier).locked-by-you"))
            case .others:
                decorations.append(NSFileProviderItemDecorationIdentifier(rawValue: "\(identifier).locked-by-others"))
            case .unknown:
                decorations.append(NSFileProviderItemDecorationIdentifier(rawValue: "\(identifier).locked"))
            case nil:
                break
        }

        if metadata.keepDownloaded {
            decorations.append(NSFileProviderItemDecorationIdentifier(rawValue: "\(identifier).keep-downloaded"))
        }

        return decorations.isEmpty ? nil : decorations
    }
}

private extension Optional where Wrapped == String {
    var nonEmpty: String? {
        guard let self, !self.isEmpty else {
            return nil
        }

        return self
    }
}
