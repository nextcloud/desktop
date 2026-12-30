<!--
  - SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
  - SPDX-License-Identifier: GPL-2.0-or-later
-->

# Codebase terminology

Use these terms consistently in comments and documentation. The client has two related but different engines, so vocabulary is scoped below:

- The **classic sync engine** is the C++ `SyncEngine`/`Folder` path. On Windows and Linux, it drives both classic and VFS sync through platform-specific VFS integrations such as suffix, xattr, and Windows CfAPI.
- The **File Provider engine** is the macOS file provider extension built on Apple's File Provider framework and written in Swift.

Do not automatically carry a term from one engine into the other. The framework's terms are often the right choice for File Provider code, even when the classic sync engine has a similar concept with a different name.

## State and lifetime

| Term | Use it for | Do not use it for |
| --- | --- | --- |
| **persisted** | Data saved in the metadata database, settings, a journal, or a file. | Data held only in memory. |
| **cached** | A copy that can be stale, discarded, or rebuilt. | The authoritative record. |
| **runtime-only** | State that is not saved across the relevant boundary. | State saved for recovery. |
| **retained** | An object, reference, or resource kept alive. | A field copied through a merge; use **preserved**. |
| **preserved** | A value copied into an updated record without being overwritten. | Object ownership or lifetime. |
| **survives** | A value or object that remains after a named event. | An unqualified claim about persistence. |

When the lifecycle guarantee matters, describe it separately from storage: “persisted in the metadata database and survives an extension restart” states both facts clearly.

## State, results, and configuration

| Term | Use it for | Do not use it for |
| --- | --- | --- |
| **state** | The current condition of an object, account, or operation. | A requested setting; use **policy** or **configuration**. |
| **result** | The result of an operation, especially a transfer. | Every kind of state. Use the exact enum name when one exists. |
| **mode** | The selected VFS implementation, represented by `Vfs::Mode` (`Off`, `WithSuffix`, `WindowsCfApi`, or `XAttr`). | A temporary result or transfer state. |
| **policy** | A rule or preference that controls what should happen, such as pinning or keeping a file downloaded. | Proof that the requested result has already happened. |
| **configuration** | Values that select or set up how a component operates. | A live operation result. |
| **error** | A failure or failure result. | A conflict or warning unless the code treats it as an error. |
| **conflict** | A specific sync outcome where changes cannot be applied together automatically. | A general failure. |

Use the exact enum or property name when the distinction matters. For example, File Provider transfer results and classic-engine sync results are different concepts.

## Classic sync lifecycle

| Term | Use it for |
| --- | --- |
| **sync run** | One complete classic-engine cycle for a folder. |
| **discovery** | Reading local and remote state and building the items that need action. |
| **local discovery** | Reading the local filesystem or local database during discovery. |
| **remote discovery** | Reading the server state during discovery. |
| **sync item** | One file or folder operation represented in a sync run. |
| **propagation** | Applying accepted sync items through operations such as upload, download, move, or delete. |
| **reconcile** | Comparing incoming state with existing state and deciding how to combine or resolve it. |

Use **enumeration** for File Provider requests. Do not use it as a general replacement for classic-engine **discovery**.

## Classic sync engine and VFS

| Term | Use it for | Do not use it for |
| --- | --- | --- |
| **virtual file** | A VFS-managed local file representation whose contents may not be available locally. | The file's contents themselves. |
| **placeholder** | The filesystem representation of a virtual file. | The download operation itself. |
| **hydrated** | A placeholder whose contents are available locally. | A file that is merely pinned. |
| **dehydrated** | A placeholder whose contents are not available locally. | A file that has been deleted. |
| **hydration** | Downloading the contents of a virtual file. | Changing its pin state. |
| **pin state** | The VFS availability policy, represented by `PinState` and related APIs. | The current hydration state. |

In this engine, a placeholder can be hydrated or dehydrated. Hydration is the download operation; pinning is the user's availability preference. They are related, but one does not imply the other.

## File Provider engine

File Provider uses its own vocabulary. Prefer these terms in the Swift package and extension rather than translating them into classic-sync terminology:

| Term | Use it for |
| --- | --- |
| **domain** | A registered File Provider account scope. |
| **binding** | The link between a File Provider domain and its remote root folder. The client records the server URL and DAV user ID when it registers the domain. |
| **container** | An enumeration scope within a domain, such as root, working set, or trash. |
| **account key** | The string (`Account.ncKitAccount`) the extension uses to look up an account's database records and NextcloudKit session. New domains use their domain identifier. Older domains keep the key derived from the original login name and server URL so signing in with an alias still finds pending uploads. |
| **item** | A File Provider object identified by an item identifier. Use **file** or **folder** when its type matters. |
| **receipt** | A local upload verification record that lets the extension check whether the server saved the file before retrying. A receipt alone does not confirm that the upload succeeded. |
| **enumeration** | A File Provider request that lists items or reports changes. |
| **enumerator** | The object handling an enumeration request. |
| **working-set scan** | A check for remote changes to items that File Provider tracks. It can take several passes to check all relevant folders. |
| **pass** | One attempt to scan the working set, starting at the account root. Each folder listing reads one directory and its immediate children. |
| **listing budget** | The time a pass has to start new folder listings. Requests already in progress can finish after the budget expires. |
| **cut pass** | A pass that defers one or more folder listings because its time budget expired. A failed request alone does not make a pass a cut pass. |
| **deletion candidate** | An item missing from its previous folder that may have moved to a folder the scan has yet to check. |
| **tombstone** | A metadata row marked as deleted and retained so the extension can report the deletion or restore the item if it finds it elsewhere. |
| **change batch** | A group of item changes delivered in one enumeration response. |
| **paginated listing** | A folder listing the extension retrieves in pages. Each page contains a subset of the items in the folder. |
| **cached result set** | The folder contents the server saved to answer later page requests. If the server reads the folder again between pages, the pages can reflect different points in time. |
| **pagination token** | A value the server returns so the extension can request more pages from the same cached result set. |
| **page cursor** | The information File Provider passes back to the extension to request the next page. It includes the page position and, when available, the server's pagination token. |
| **materialized** | An item in File Provider's local materialized set. This can include a downloaded file or a visited directory. |
| **downloaded** | The local file-content flag used for a File Provider file. |
| **visitedDirectory** | A directory that has been enumerated locally; it does not mean the directory was downloaded. |
| **dataless** | A File Provider item with no local materialized content, typically after eviction. |
| **evict** | Removing an item's local File Provider representation without treating it as a server deletion. |
| **keepDownloaded** | The stored intent behind “Always keep downloaded”; it is not the current downloaded or materialized state. |
| **reported** | Item state an enumeration observer or a request's completion handler has handed to the framework. The metadata database keeps the revision of the last reported state as `reportedRevision`. |
| **reconciled** | A directory whose listing the working-set scan compared with the stored rows, together with every materialized item below it. The metadata database keeps the etag and permissions at that moment, as the parent's listing reports them, as `scannedRemoteState`. |
| **parked folder** | A folder whose path another folder has taken. The extension gives the original folder a temporary name in the metadata database and marks it as deleted. Its children stay associated with it in case a later listing finds it elsewhere. |
| **holding path** | The temporary path of a parked folder or one of its descendants. It exists only in the metadata database. Parking does not move files on disk or on the server. |
| **anchor** | The framework value passed between enumeration requests to identify where enumeration should continue. |
| **store identity** | The random value a metadata database file receives when it is first opened. It is part of every anchor, so the anchors of a replaced file expire. |
| **cursor** | The position within a stored change list or delivery session. |

An anchor may identify the container's change position or a pending batch. The specific anchor formats belong in the change-enumeration documentation, not in the general vocabulary list.

Use **materialized** in new prose. Preserve exact existing identifiers, including `MaterializedEnumerationObserver`.

The terms do not map one-to-one between engines:

| Classic sync engine | File Provider engine | Notes |
| --- | --- | --- |
| virtual file / placeholder | File Provider item | Both are local representations, but `item` is the actual framework object regardless of its state (either `dataless` or `materialized`), not a placeholder. |
| hydrated / dehydrated | materialized / dataless | These describe related local-content states, but are not interchangeable API terms. |
| `PinState` | `keepDownloaded` / content policy | Both express availability intent, but belong to different implementations. |
| hydration | File Provider materialization or download | Use the term exposed by the code path being discussed. |

## Paths and deletion

| Term | Use it for |
| --- | --- |
| **local filesystem** | Files and directories on the computer. |
| **local database** | Client-side stored metadata or state. |
| **remote server** | Data and operations on the Nextcloud server. |
| **directory** | A filesystem or path structure. |
| **folder** | A user-facing or sync-folder concept. |
| **delete** | A deletion operation. |
| **soft-deleted** | A record marked as deleted but not yet removed. |
| **trash** | The client or server's deleted-item area and its related operations. Describe permanent removal directly when needed. |

## Data representations

| Term | Use it for | Do not use it for |
| --- | --- | --- |
| **record** | A stored database object, such as a sync-journal or metadata database record. | An arbitrary in-memory object. |
| **row** | A specific SQL or table row. | Every database record. |
| **metadata** | Stored descriptive data about an item or operation. Qualify it when the source matters. | The item or file itself. |
| **properties** | Values exposed by a platform or API object, such as a File Provider item. | Stored database data unless the API calls it properties. |
| **attributes** | Filesystem or platform attributes, such as size, dates, or permissions. | Sync metadata in general. |
| **snapshot** | A copied view of values used after the live object may have changed. | The live object or database record. |
