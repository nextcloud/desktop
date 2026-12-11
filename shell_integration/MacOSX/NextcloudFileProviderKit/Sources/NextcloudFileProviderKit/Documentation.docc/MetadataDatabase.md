<!--
SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
SPDX-License-Identifier: LGPL-3.0-or-later
-->

# Metadata Database

How the extension stores item metadata, and what happens when a database written by another build is found.

## Overview

Each File Provider domain keeps its metadata in one SQLite database, `<domain identifier>.sqlite`, next to its logs in the domain's support directory. ``FilesDatabaseManager`` is the only type which opens it. It uses GRDB with a database pool: one writer at a time, readers served from snapshots, write-ahead logging on.

Every method of ``FilesDatabaseManager`` enters the database exactly once and does its work in a worker which receives the open connection. Workers only call other workers. This matters because GRDB refuses nested access on the same pool, so a method must never call another public method while it holds the connection.

Rows leave the database as ``SendableItemMetadata`` and the other value types; the record types under `Database/Records` stay inside the database layer.

## Storage choices

- Item rows are keyed by `itemIdentifier`, the raw value of the item's `NSFileProviderItemIdentifier`. The server's `ocId` is an indexed column which several rows may share. Store version 2 rebuilt the table from version 1, which was keyed by `ocId`, and gave every existing row its `ocId` as identifier.
- A domain identifies its items either by `ocId` or by a UUID minted when an item is first stored, as recorded in `itemIdentifierScheme` of the domain's defaults on the first open of its database. The extension sets up a domain without any earlier database, Realm file or recorded version to mint UUIDs; every other domain keeps identifying its items by `ocId`. In such a domain every server listing is matched to the stored rows by `ocId` inside the write which stores it, and an item without a row gets a new UUID.
- Dates are stored as `REAL` seconds since the reference date, the same number a `Date` holds, so they round-trip exactly. Predicates bind that number, never a `Date`, because GRDB would bind a `Date` as text.
- The location keys `normalizedServerUrl` and `normalizedFileName` hold the NFC form of the raw location. See <doc:UnicodePathNormalization>.
- Items below a directory are matched with a byte-wise range over the location index rather than a pattern, so names with pattern characters or different case never match by accident.
- Array fields are stored as JSON text. Booleans are integers.
- Recorded upload chunks are keyed by upload identifier and chunk number and returned in chunk order.
- The `fileId` column is indexed for the push-notification lookup, which asks for thousands of identifiers at once.
- `itemMetadata.revision`, `itemMetadata.reportedRevision` and `itemMetadata.scannedRemoteState` are the columns outside their record type. The record's upsert assigns every record column on conflict, and all three have to survive every rewrite of a row. The trigger `itemMetadata_revision` raises `revision` on every write of a record column, whichever statement makes it; `reportedRevision`, the revision of the row state last handed to the framework, is written only by `markReported(_:unless:)` and by the carry of the mark across a rewrite which changed nothing the framework sees; `scannedRemoteState`, the etag and permissions at which the working-set scan last reconciled everything below a directory, is written only by `recordScannedRemoteStates(_:forgetting:)` and `recordEnumeratedDirectoryState(_:of:)`. See <doc:ChangeEnumeration> for what they are for.

## Durability

Writes run with `PRAGMA synchronous = FULL` by default: when a write returns, its commit is on disk. This covers everything the server cannot give back, such as pins, exclusion markers, lock tokens and upload bookkeeping. Bulk writes of server-derived rows, that is the depth-1 and paginated enumeration writes, the startup repair and the materialized-item mirror, run with `synchronous = NORMAL`; in write-ahead-log mode that survives a crash of the process and risks only the last commits before a power loss. A change-delivery session is created with `FULL`, because the item rows it describes are written before it and a session lost after them would leave nothing to deliver; its batch bookkeeping runs with `NORMAL`, since a lost acknowledgement is repeated and a lost batch marker expires the anchor. The level is a property of the writer connection and cannot change inside a transaction, so `FilesDatabaseManager.write(durability:)` sets it right before each transaction.

## When the database cannot be read

Lookups return the empty value when a read fails, and the failure is logged. Two lookups guard an action which must not happen on a guess: `excludedFromSyncMarkerExists(itemIdentifier:)` throws, and `Item.delete` then refuses the deletion with `cannotSynchronize` instead of deleting on the server; `hasRemoteFileChunks(uploadId:)` answers `true`, so local chunks are kept; `remoteFileChunks(uploadId:)` and `remoteChunkStoreFolderNames()` return `nil`, so an upload is not started from scratch and no stale upload is discarded on a guess. The two `changeDeliverySession` lookups and `prepareChangeDeliveryBatch` throw, so a failed read is never taken for an absent session or an empty batch. `pendingWorkingSetChanges(since:)` returns `nil`, which the working-set enumeration treats like a failed server scan: it keeps the incoming anchor so the changes are retried on the next signal.

A single damaged value does not take a query with it. A list column holding malformed JSON decodes as empty and is logged with the item's identifier; a mistyped scalar reads as the column type's zero value, which is how SQLite coerces it. Item rows are decoded one by one, so a row which cannot be decoded at all is skipped and logged rather than failing the result; such a row behaves like a missing one, and the next write of that item replaces it. `materialisedItemMetadatas(account:)` returns `nil` when the read itself fails; the working-set enumeration then finishes with an error, the working-set scan keeps its sync point, and the materialized-item reconciliation does nothing.

The change-delivery buffer treats a failed read of its stored session or items the same way: it finishes the enumeration with an error and keeps the session, instead of taking an empty read for the last batch and acknowledging changes which were never delivered. The startup cleanup of chunk uploads decides in one read and skips the cleanup when that read fails.

A failed write of the reported state leaves the rows unmarked, so they are reported once more; a failed read of it delivers a change batch unfiltered. Both err towards reporting.

On open, a file SQLite reports as corrupt is set aside with the suffix `.unreadable-<timestamp>` and replaced. The replacement carries a new store identity, so every anchor the framework kept for the domain expires and the containers are enumerated afresh. Any other open failure, and a failed import, keep the files untouched and make the open throw; the extension then reports the setup as failed and the domain stays unavailable until a later setup succeeds. Nothing is served from a substitute database, because nothing written to one would survive.

## Store version

`StoreVersion.current` names the generation of the on-disk format. It is bumped with every migration registered in `DatabaseSchema` and recorded twice after a successful open: in the file as `PRAGMA user_version`, and in the domain's defaults as `latestSeenDatabaseVersion`.

On open, the higher of the two recorded versions is compared with the running build:

- Absent: a new domain, or an import from Realm.
- Lower: the migrator brings the file up to date.
- Equal: nothing to do.
- Higher: the database was written by a newer build. It is removed and set up from scratch, because an older build cannot tell which of its assumptions the newer format broke. The marker is lowered to the running version.

The store version and the store identity are part of every sync anchor, so after such a reset the framework re-enumerates every container and the database is repopulated from the server.

## Store identity

Every database file carries a random identity in its `storeIdentity` table, minted the first time the file is opened and read once per `FilesDatabaseManager`. Together with the store version it is part of every sync anchor the enumerators hand to the framework. An anchor from another file, whether that file was set aside as corrupt, removed after a downgrade or deleted by hand, is answered with `syncAnchorExpired`, so the framework re-enumerates the container instead of taking an empty store for a store without changes.

Every open records the identity of its file as `lastSeenStoreIdentity` in the domain's defaults, so only the first open of a new file reports it as a replacement. A domain identified by `ocId` needs nothing more, because its item identifiers are the server's `ocId` values and survive the replacement. A domain which mints its own identifiers loses the ones the system knows with the file, so the extension requests `reimportItems(below: .rootContainer)` once per replaced file. The system then offers every item it finds on disk to `createItem` with `.mayAlreadyExist`, which matches it by path: a live row stored there, or else the server item there, is adopted, and stored as downloaded when the system offers its contents; an item of another kind, or a file whose size or modification date differs, is answered with a collision error naming the item at the path, which the system then resolves; a file without contents which the server no longer has is refused, so the system removes it; any other item missing on the server is created; and a failed lookup returns its error rather than a refusal. A request which fails, unless the system answers that there is nothing to reimport, is made again by the next open.

## Import from Realm

Builds before the switch kept the same tables in a Realm database, `<domain identifier>.realm`. When that file exists, it is imported before the SQLite database is opened: the Realm file is opened with the last Realm schema so Realm applies its own upgrades first, every table is copied into a staging file, and the staging file is moved into place in one step. The Realm files are removed only after the move succeeded, so a crash leaves either the untouched Realm file or a complete database behind. A Realm file which cannot be read is renamed with the suffix `.import-failed` and the database starts empty.

A Realm file next to an existing SQLite database means an older, Realm-based build ran last, so its content replaces the SQLite database. Only a Realm file which cannot be read at all is set aside; a file Realm cannot open for a passing reason, such as a permission or lock problem, is left in place and the open fails until the import succeeds.

The Realm dependency and the `LegacyRealm` models exist only for this import and are removed one release after the switch.

## Debug archives

The debug archive created from the desktop client's settings collects the `.sqlite` file and its `-wal` journal, and any Realm file which could not be imported.
