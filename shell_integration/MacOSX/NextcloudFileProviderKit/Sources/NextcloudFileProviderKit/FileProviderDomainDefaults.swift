//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import Foundation
import os

///
/// Abstraction for the user defaults specific to file provider domains.
///
public struct FileProviderDomainDefaults {
    ///
    /// > Warning: Do not change the raw values of these keys, as they are used in UserDefaults. Any change would make the already stored value inaccessible and be like a reset.
    ///
    private enum ConfigKey: String {
        ///
        /// Obsolete and kept only for documentation to avoid future collisions.
        ///
        case trashDeletionEnabled
        case user
        case userId
        case serverUrl
        case lastSeenExtensionVersion
        case debugLoggingEnabled
        case blockSync
        case latestSeenDatabaseVersion
        case itemIdentifierScheme
        case lastSeenStoreIdentity
    }

    ///
    /// The file provider domain identifier which the current settings belong to.
    ///
    let identifier: NSFileProviderDomainIdentifier

    let logger: FileProviderLogger

    ///
    /// The store of the per-domain settings.
    ///
    let domainDefaults: UserDefaults
    /// The store of settings shared by all File Provider domains.
    let globalDefaults: UserDefaults

    public init(identifier: NSFileProviderDomainIdentifier, log: any FileProviderLogging, defaults: UserDefaults = .standard) {
        self.init(identifier: identifier, log: log, domainDefaults: defaults, globalDefaults: .standard)
    }

    init(
        identifier: NSFileProviderDomainIdentifier,
        log: any FileProviderLogging,
        domainDefaults: UserDefaults = .standard,
        globalDefaults: UserDefaults
    ) {
        self.identifier = identifier
        logger = FileProviderLogger(category: "FileProviderDomainDefaults", log: log)
        self.domainDefaults = domainDefaults
        self.globalDefaults = globalDefaults
    }

    ///
    /// Either fetch the existing settings for the given domain identifier or create a new empty dictionary.
    ///
    private var internalConfig: [String: Any] {
        get {
            if let settings = domainDefaults.dictionary(forKey: identifier.rawValue) {
                return settings
            }

            let dictionary: [String: Any] = [:]
            domainDefaults.setValue(dictionary, forKey: identifier.rawValue)

            return dictionary
        }

        set {
            domainDefaults.setValue(newValue, forKey: identifier.rawValue)
        }
    }

    ///
    /// The highest ``StoreVersion`` which has opened this domain's metadata database.
    ///
    /// The value only grows while builds move forward. A build which finds a value above its own ``StoreVersion/current`` is a downgrade and sets the database up from scratch instead of misreading a newer format (nextcloud/desktop#9046).
    ///
    public var latestSeenDatabaseVersion: Int? {
        get {
            internalConfig[ConfigKey.latestSeenDatabaseVersion.rawValue] as? Int
        }

        set {
            if let newValue {
                internalConfig[ConfigKey.latestSeenDatabaseVersion.rawValue] = newValue
            } else {
                internalConfig.removeValue(forKey: ConfigKey.latestSeenDatabaseVersion.rawValue)
            }
        }
    }

    ///
    /// How this domain identifies its items to the system, recorded when its metadata database is first opened and never changed afterwards.
    ///
    public var itemIdentifierScheme: ItemIdentifierScheme? {
        get {
            (internalConfig[ConfigKey.itemIdentifierScheme.rawValue] as? String).flatMap(ItemIdentifierScheme.init(rawValue:))
        }

        set {
            if let newValue {
                internalConfig[ConfigKey.itemIdentifierScheme.rawValue] = newValue.rawValue
            } else {
                internalConfig.removeValue(forKey: ConfigKey.itemIdentifierScheme.rawValue)
            }
        }
    }

    ///
    /// The identity of the metadata database this domain was last served from.
    ///
    /// A database opened with another identity replaced the one before it, see ``FilesDatabaseManager/storeWasReplaced``.
    ///
    public var lastSeenStoreIdentity: String? {
        get {
            internalConfig[ConfigKey.lastSeenStoreIdentity.rawValue] as? String
        }

        set {
            if let newValue {
                internalConfig[ConfigKey.lastSeenStoreIdentity.rawValue] = newValue
            } else {
                internalConfig.removeValue(forKey: ConfigKey.lastSeenStoreIdentity.rawValue)
            }
        }
    }

    ///
    /// The address of the server to connect to.
    ///
    public var serverUrl: String? {
        get {
            let identifier = identifier.rawValue

            if let value = internalConfig[ConfigKey.serverUrl.rawValue] as? String {
                logger.debug("Returning existing value \"\(value)\" for \"serverUrl\" for file provider domain \"\(identifier)\".")
                return value
            } else {
                logger.debug("No existing value for \"serverUrl\" for file provider domain \"\(identifier)\" found.")
                return nil
            }
        }

        set {
            let identifier = identifier.rawValue

            if newValue == nil {
                logger.debug("Removing key \"serverUrl\" for file provider domain \"\(identifier)\" because the new value is nil.")
                internalConfig.removeValue(forKey: ConfigKey.serverUrl.rawValue)
            } else if newValue == "" {
                logger.error("Ignoring new value for \"serverUrl\" because it is an empty string for file provider domain \"\(identifier)\"!")
            } else {
                internalConfig[ConfigKey.serverUrl.rawValue] = newValue
            }
        }
    }

    ///
    /// The user name associated with the domain.
    ///
    public var user: String? {
        get {
            let identifier = identifier.rawValue

            if let value = internalConfig[ConfigKey.user.rawValue] as? String {
                logger.debug("Returning existing value \"\(value)\" for \"user\" for file provider domain \"\(identifier)\".")
                return value
            } else {
                logger.debug("No existing value for \"user\" for file provider domain \"\(identifier)\" found.")
                return nil
            }
        }

        set {
            let identifier = identifier.rawValue

            if newValue == nil {
                logger.debug("Removing key \"user\" for file provider domain \"\(identifier)\" because the new value is nil.")
                internalConfig.removeValue(forKey: ConfigKey.user.rawValue)
            } else if newValue == "" {
                logger.error("Ignoring new value for \"user\" because it is an empty string for file provider domain \"\(identifier)\"!")
            } else {
                internalConfig[ConfigKey.user.rawValue] = newValue
            }
        }
    }

    ///
    /// The full user identifier associated with the domain.
    ///
    public var userId: String? {
        get {
            let identifier = identifier.rawValue

            if let value = internalConfig[ConfigKey.userId.rawValue] as? String {
                logger.debug("Returning existing value \"\(value)\" for \"userId\" for file provider domain \"\(identifier)\".")
                return value
            } else {
                logger.debug("No existing value for \"userId\" for file provider domain \"\(identifier)\" found.")
                return nil
            }
        }

        set {
            let identifier = identifier.rawValue

            if newValue == nil {
                logger.debug("Removing key \"userId\" for file provider domain \"\(identifier)\" because the new value is nil.")
                internalConfig.removeValue(forKey: ConfigKey.userId.rawValue)
            } else if newValue == "" {
                logger.error("Ignoring new value for \"userId\" because it is an empty string for file provider domain \"\(identifier)\"!")
            } else {
                internalConfig[ConfigKey.userId.rawValue] = newValue
            }
        }
    }

    ///
    /// The extension bundle's `CFBundleShortVersionString` as last seen for this domain.
    ///
    /// Used by ``FileProviderExtension`` to detect app updates and, on first launch after a bump, iterate the database to call `NSFileProviderManager.requestModification(of: [.lastUsedDate], …)` for every non-deleted item — which nudges the framework to refresh its cached `NSFileProviderItem` snapshots so newly derived `userInfo` / `contentPolicy` / fileSystemFlags reach the system. The value is only persisted after the iteration has issued every nudge, so a launch that's interrupted mid-iteration redoes the work on the next start.
    ///
    /// See nextcloud/desktop#10065.
    ///
    public var lastSeenExtensionVersion: String? {
        get {
            let identifier = identifier.rawValue

            if let value = internalConfig[ConfigKey.lastSeenExtensionVersion.rawValue] as? String {
                logger.debug("Returning existing value \"\(value)\" for \"lastSeenExtensionVersion\" for file provider domain \"\(identifier)\".")
                return value
            } else {
                logger.debug("No existing value for \"lastSeenExtensionVersion\" for file provider domain \"\(identifier)\" found.")
                return nil
            }
        }

        set {
            let identifier = identifier.rawValue

            if newValue == nil {
                logger.debug("Removing key \"lastSeenExtensionVersion\" for file provider domain \"\(identifier)\" because the new value is nil.")
                internalConfig.removeValue(forKey: ConfigKey.lastSeenExtensionVersion.rawValue)
            } else if newValue == "" {
                logger.error("Ignoring new value for \"lastSeenExtensionVersion\" because it is an empty string for file provider domain \"\(identifier)\"!")
            } else {
                internalConfig[ConfigKey.lastSeenExtensionVersion.rawValue] = newValue
            }
        }
    }

    ///
    /// Controls whether `.debug`-level messages are included in logging output.
    ///
    /// Unlike the other properties on this type, this value is **process-global and shared across all file provider domains**.
    /// It is stored at the top level of `UserDefaults.standard`, bypassing the per-domain `internalConfig` dictionary, because `FileProviderLog` is instantiated once per process and administrators configure it with a single `defaults write` command per extension bundle.
    ///
    /// When unset, debug logging is enabled in DEBUG builds and disabled in release builds, matching the previous compile-time behavior.
    /// Administrators can override at runtime for troubleshooting.
    ///
    public var debugLoggingEnabled: Bool? {
        get {
            let key = ConfigKey.debugLoggingEnabled.rawValue

            if let value = UserDefaults.standard.object(forKey: key) as? Bool {
                logger.debug("Returning existing value \"\(value)\" for \"debugLoggingEnabled\" (process-global).")
                return value
            } else {
                logger.debug("No existing value for \"debugLoggingEnabled\" (process-global) found.")
                return nil
            }
        }

        set {
            let key = ConfigKey.debugLoggingEnabled.rawValue

            if let newValue {
                UserDefaults.standard.set(newValue, forKey: key)
            } else {
                logger.debug("Removing key \"debugLoggingEnabled\" (process-global) because the new value is nil.")
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    ///
    /// Controls whether synchronization with the server is blocked.
    ///
    /// Like ``debugLoggingEnabled`` and unlike the other properties on this type, this value is **process-global and shared across all file provider domains**. It is stored at the top level of `UserDefaults.standard`, bypassing the per-domain `internalConfig` dictionary, so that it can be flipped with a single `defaults write` command per extension bundle.
    ///
    /// While this is `true` the extension performs no network input or output with the server: every request from the system which would require it fails with `NSFileProviderErrorServerUnreachable`, which is what the situation genuinely is from the perspective of the file provider framework. Work already in progress when the value is set runs to completion, because blocking refuses new requests rather than cancelling accepted ones.
    ///
    /// When unset, synchronization is not blocked. This holds in every build configuration: a debug build must not synchronize differently from a release build, and a value which cannot be read as a boolean is treated as unset rather than as a reason to stop synchronizing.
    ///
    public var blockSync: Bool? {
        get {
            let key = ConfigKey.blockSync.rawValue

            guard let value = globalDefaults.object(forKey: key) as? Bool else {
                logger.debug("No existing value for \"blockSync\" (process-global) found.")
                return nil
            }

            logger.debug(value ? "Synchronization is blocked (process-global)." : "Synchronization is not blocked (process-global).")

            return value
        }

        set {
            let key = ConfigKey.blockSync.rawValue

            guard let newValue else {
                logger.debug("Removing key \"blockSync\" (process-global) because the new value is nil.")
                globalDefaults.removeObject(forKey: key)

                return
            }

            globalDefaults.set(newValue, forKey: key)
        }
    }
}
