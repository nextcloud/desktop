//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

///
/// Error codes originating from the file provider extension module.
///
enum FileProviderErrorCode: Int {
    case connection
    case invalidCredentials
    case missingAccountInformation
    case databaseUnavailable
    case credentialStorageUnavailable

    var localizedDescription: String {
        switch self {
            case .connection:
                String(localized: "There was a network connection error.")
            case .invalidCredentials:
                String(localized: "Authentication failed due to invalid credentials.")
            case .missingAccountInformation:
                String(localized: "The account information is not available.")
            case .databaseUnavailable:
                String(localized: "The local metadata database could not be opened.")
            case .credentialStorageUnavailable:
                String(localized: "The password could not be saved in Keychain.")
        }
    }
}

extension NSError {
    ///
    /// Convenience initializer for custom error objects to pass over XPC.
    ///
    convenience init(_ code: FileProviderErrorCode) {
        self.init(
            domain: Bundle.main.bundleIdentifier ?? "com.nextcloud.desktopclient.FileProviderExt",
            code: code.rawValue,
            userInfo: [NSLocalizedDescriptionKey: code.localizedDescription]
        )
    }
}
