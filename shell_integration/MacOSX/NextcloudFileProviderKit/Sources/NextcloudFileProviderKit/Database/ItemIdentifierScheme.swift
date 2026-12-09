//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

///
/// How a domain identifies its items to the system.
///
/// Decided once, when the domain's metadata database is first opened, and recorded in ``FileProviderDomainDefaults``. The raw values are persisted and must not change.
///
public enum ItemIdentifierScheme: String, Sendable {
    /// The server's `ocId`, which domains set up before item identifiers were minted keep for good.
    case ocId

    /// A random UUID minted when an item is first stored, so several items can share an `ocId`.
    case uuid
}
