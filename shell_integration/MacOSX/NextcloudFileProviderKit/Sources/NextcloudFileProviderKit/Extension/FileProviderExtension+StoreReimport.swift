//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation

extension FileProviderExtension {
    ///
    /// Ask the system to reimport the domain when its metadata database was replaced and the domain mints its own item identifiers.
    ///
    /// Such identifiers cannot be derived from the server again, so the identifiers the system knows are lost with the database. The system drops them and offers every item it finds on disk to `createItem` with `.mayAlreadyExist`, which matches it to the item at its path.
    ///
    /// The request is not awaited, because the system may stop the extension before it answers. A request which fails is made again by the next open of the database, unless the system answers that there is nothing to reimport or that a reimport is still pending.
    ///
    func reimportIfIdentifiersWereLost(_ dbManager: FilesDatabaseManager) {
        guard dbManager.storeWasReplaced, dbManager.identifierScheme == .uuid else {
            return
        }

        logger.fault("The metadata database was replaced, so the item identifiers known to the system are lost. Requesting a reimport.", [.url: dbManager.databaseURL])

        requestReimport(.rootContainer) { [logger] error in
            guard let error else {
                return
            }

            guard (error as? NSFileProviderError)?.code != .noSuchItem else {
                logger.error("The system has nothing to reimport or a reimport is still pending.", [.error: error])
                return
            }

            logger.fault("Could not request a reimport. Requesting it again on the next open of the metadata database.", [.error: error])
            dbManager.reportReplacementAgainOnNextOpen()
        }
    }
}
