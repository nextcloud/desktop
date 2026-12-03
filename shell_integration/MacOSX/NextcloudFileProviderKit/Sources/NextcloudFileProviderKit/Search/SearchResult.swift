//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import UniformTypeIdentifiers

///
/// A file or folder found by a ``SearchEnumerator``, described the way ``Item`` describes it.
///
@available(macOS 26.0, *)
final class SearchResult: NSObject, NSFileProviderSearchResult {
    let itemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let creationDate: Date?
    let contentModificationDate: Date?
    let lastUsedDate: Date?
    let contentType: UTType
    let documentSize: NSNumber?

    init(metadata: SendableItemMetadata) {
        itemIdentifier = NSFileProviderItemIdentifier(metadata.ocId)
        filename = Item.filename(for: metadata)
        creationDate = metadata.creationDate
        contentModificationDate = metadata.date
        lastUsedDate = metadata.date
        contentType = Item.contentType(for: metadata)
        documentSize = NSNumber(value: metadata.size)
    }
}
