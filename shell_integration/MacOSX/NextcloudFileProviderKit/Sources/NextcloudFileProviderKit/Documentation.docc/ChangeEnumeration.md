<!--
SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
SPDX-License-Identifier: LGPL-3.0-or-later
-->

# Change enumeration

Change enumeration reports items that changed after a sync anchor. It is
different from item enumeration:

- Item enumeration reports the current contents of a container through
  `NSFileProviderEnumerationObserver`.
- Change enumeration reports updates and deletions through
  `NSFileProviderChangeObserver`.

Server-side WebDAV pagination, where used by a remote read, is also separate
from File Provider change batching. The remote read must finish before its
changes can be delivered to the observer.

The main entry point is
``Enumerator/enumerateChanges(for:from:)``. It performs three steps:

1. Recognises a continuation from an earlier batch.
2. Validates a normal sync anchor when the request is not a continuation.
3. Dispatches the request to the working set, trash, or a regular directory.

## Containers

The enumerator has a different change source for each container type.

| Container | Change source | Final anchor |
| --- | --- | --- |
| Working set | Lists the account root and walks down into the directories whose remote state changed since the scan last reconciled them, then combines what the listings found with the pending local changes the system has not received yet. | A new current anchor. Only when the pending local changes cannot be read is the incoming anchor retained. |
| Regular directory | Reads the directory from WebDAV and compares it with local metadata. | The incoming anchor. |
| Trash | Lists the server trash and finds local trash rows that no longer exist there. | The incoming anchor. |

Only the working set is signalled by remote-change notifications. A working-set
scan lists changed directories, so it finds changes that are not represented
by the local pending-change query alone.

## Normal sync anchors

Normal anchors use this format:

```text
<extension-version>+store<store-version>+<store-identity>|<ISO-8601-date>
```

`Enumerator.syncAnchor(at:)` creates them for the enumerator's open database.
The extension checks the format and the embedded tag in
`validatedSyncAnchorDate(_:reportingTo:)`.

An invalid anchor, or one from another build or another database file, is
reported as `NSFileProviderError(.syncAnchorExpired)`. File Provider can then
discard its cached state and request a fresh item enumeration.

The final anchor is not necessarily the anchor passed to the request. A
working-set scan advances to the enumerator's current anchor, also when some
remote reads failed. Only a scan which could not read the pending local
changes keeps the incoming anchor, so they are derived again on the next
signal.

## Deriving and storing changes

The working-set and regular-directory scans update local metadata while they
run. Repeating a scan for every batch could therefore hide changes that were
already written to the database.

Each scan first creates one ordered change list:

1. Created and updated items are sorted by remote path length, so parents come
   before children.
2. Deleted items follow the updates.
3. The complete list is stored in the change-delivery buffer.

The buffer stores the list in the File Provider domain's metadata database. A
`ChangeDeliverySessionRecord` records the current anchor, cursor, final anchor,
and incomplete-scan state. Each `ChangeDeliveryItemRecord` stores one metadata
value, its sequence number, and whether it is a deletion.

This state is separate from the live item metadata. It preserves the exact
value that was derived, including metadata for an item that may be removed from
the live database before the next batch is requested.

### Reported state

Every item row carries a `revision`, which a trigger raises on every write of
a record column, and the revision of the state last handed to the framework,
`reportedRevision`. An item enumeration page marks every row of the page right
before the observer takes it, and a successful `createItem` or `modifyItem`
reply marks the returned item together with the reply. Both run on the main
actor, so the marks follow the order in which the framework receives the
states. Change batches do not mark anything: the framework may ask again from
the anchor a batch started at, and the advancing anchor already keeps
delivered rows out of the next derivation.

A hand-over is compared with the stored row rather than trusted by its stamp,
because `syncTime` is stamped when a value is built, and some writers store a
value built earlier. When the handed state is the stored state, the row is
marked at its current revision. Otherwise the framework holds something else
than the database, so the mark is set below every revision and the row is
stamped with the current time, which brings it past every anchor taken before.
A row without a mark is treated as one the framework never received. When the
mark of a page cannot be written, the page is not handed over and the
enumeration fails with `cannotSynchronize`.

The working-set derivation reports a materialised row changed after the anchor
only while its `revision` is newer than its mark, and the direct children of
every such directory under the same rule. Without this, every item a folder
listing just handed to the framework came back as a working-set change, and
the framework ingests change batches far more slowly than item pages. A row
changed after the anchor which carries a mark older than its revision is
reported too, wherever it is: once the anchor passed its parent's stamp,
nothing else reaches a row outside the materialised set. Deletions are
reported whether the row was marked or not. A listing which changed nothing
the framework sees carries the mark along with the rewrite, and so does the
move of a directory for every row below it, which keeps its parent and name,
unless the move clears the row's lock token.
The root container row is never reported, the framework synthesises that item.

Conversion reads the current locations of buffered changes and working-set
items together with their parent identifiers in one database snapshot.
Folder pages keep the server's listed values. A path lookup on the server
cannot confirm which folder contains the child, so enumeration never uses
one to supply a missing parent. An unresolved parent expires a folder page
or leaves a change batch unacknowledged for retry.

A paginated listing keeps a missing folder while a descendant has a
pending upload. Acknowledging the deletion would otherwise remove the
parent but keep the upload. Once the upload settles, a subsequent
listing can report the deletion.

Stored item lookups also read the item and its parent together. Downloads
and thumbnails can be retried when the parent is available locally.
Restoring from trash requires the original folder to be known before
the restore request, even when the item will then move to another folder.

Right before a batch is handed over, a buffered snapshot is left out when its
row carries a mark and the snapshot differs from the stored state. The snapshot
was the stored state when the batch was derived, so the stored state is newer.
When the framework received it, the snapshot would overwrite it; when it did
not, the row's mark is below its revision, and the derivation reports the
stored state once its stamp is after the anchor. A buffered deletion is left
out when its row is live again.

A write which changes state the framework must learn about through
enumeration therefore stamps a `syncTime` after the anchor, as the lock state
does, or is followed by a hand-over which marks the row.

An anchor dated later than the current time was handed out before the clock
was set back. The rows written since carry earlier stamps, and so do the rows
whose stamps from the future the database set back to the current time, so
the derivation then considers every row.

## Working-set scan

``Enumerator/scanMaterialisedItemsForRemoteChanges()`` finds the remote
changes to materialised items without reading any item on its own. The
server bumps the etag of every ancestor when something changes below it, so
the scan lists the account root and descends only where that is needed:

- A directory is descended into when it is visited or holds a materialised
  item somewhere below, unless its remote state, that is etag and permissions
  as its parent's listing reports them, equals the state at which the scan
  last reconciled everything below it. `ScanDescentDecision` holds the rule.
- The reconciled state is kept per directory in `scannedRemoteState`, in the
  parent's view. The server rewrites a mount point's permissions in the
  parent's listing (`View::getDirectoryContent()` adds or removes update and
  delete), so the directory's own listing is not comparable for shares,
  group folders and app mounts. The scan writes the state in one write once
  the batch carrying the pass's changes is stored, only for directories whose descents all succeeded; an item
  enumeration writes it for the one directory it listed, see below. Every
  other writer of a directory's etag stores it without looking below the
  directory, so the stored etag cannot stand in for "subtree reconciled". A
  directory the scan never reconciled is therefore listed once, whatever its
  etag.
- A directory is considered once per pass. One reached again at another path
  or in another state moved or changed during the pass, so the directory where
  it was reached again is not recorded as reconciled, and the next pass lists it.
- A directory on an external storage is listed on every pass, with every
  directory above it on the way down and everything below it: the server
  notices changes made behind its back only when the directory is read.
- A scan listing does not mark a directory as visited. Only an item
  enumeration the framework asked for does.
- The directories below one listing are read together, up to
  ``WorkingSetScanLimits/concurrentListings`` at a time across the whole pass,
  because nothing one of them finds decides what another descends into. Each
  walks a state of its own, and what they found is taken over in the order
  their parent listed them, so what a pass reports does not depend on which
  subtree answered first. Two subtrees read at the same time cannot see each
  other's listings, so a directory which moved into both of them during the
  pass is listed by each; the listings agree, and the item is reported once.
  A listing which would move back an item that was stored at the path read
  when the listing was requested, and that another write moved away since,
  writes nothing, because it may be older than that write: it counts as
  failed, and the directory is listed again on the next pass.
- An item enumeration the framework asked for reconciles the directory it
  listed, when its pages compared the children with the stored rows and
  stored every child as listed, no child directory is left for the scan to
  descend into, the directory is not a mount point, and it is still stored
  at the path and in the state its listing reported. Never an ancestor: an
  ancestor's stored etag may have been refreshed by a listing of its own
  parent without its children having been compared. A tree walk through
  Finder therefore leaves only the ancestors of already-materialised items
  for the scan; without this, every visited directory waited for the first
  change under its parent, and that pass then listed all of them at once.
  The first visit of a directory brings its subtree into the scan's scope,
  so when its listing does not reconcile it, as when the system stops after
  the first page, it forgets the states of its ancestors.

The listings write the rows they return like a folder enumeration does, so a
file which changed is persisted and reported by its parent's listing. A
directory missing from its parent's listing is
expanded to everything stored below it after the pass, once the moves of the
pass are known: a directory met alive elsewhere in the same pass was moved,
and a deleted directory whose name a live directory took is reported alone,
because the new directory's listing reconciles the children. Every tombstone
the scan writes is stamped with a fresh `syncTime`, so a deletion lost with
its batch is derived again from the database.

An idle domain costs one request per pass, and nothing when nothing is
materialised. A change deep in the tree costs the listings on its path from
the root. Unchanged downloaded files are not re-reported, their rows are not
rewritten.

The framework issues no folder enumeration for the domain while a
working-set change enumeration is outstanding, so a long pass freezes Finder
for its duration. A pass therefore starts no further listing after its
budget (`WorkingSetScanLimits`, 20 seconds) is spent; the listings in flight
finish on their own, and the chain of first directories down from the root
is still read, so every pass completes one chain. The budget is checked
before a listing waits for its slot and again once it has one, so a listing
which gets its slot after the deadline reads nothing, unless it continues that
chain, and counts as unfinished. The changes found so far are delivered and
the anchor advances.

A missing item may have moved to a folder the scan has yet to list. A cut
pass normally restores the item's metadata row and defers reporting the
deletion. It marks the original folder for another listing. If a different
item occupies the same path, the scan reports the original item as deleted
immediately.

The next pass resumes at the unfinished folders. `WorkingSetScanProgress`
tracks how recently the scan covered each subtree. The scan visits the
least recently covered folders first so a slow listing cannot keep the
scan from reaching its siblings. Once the scan has covered the whole tree
since an item first went missing, a pass that still finds it missing can
report the deferred deletion.

Once the last batch of the pass is acknowledged, the extension signals the working
set itself after a delay (5 seconds), so the folder enumerations the
framework queued meanwhile get their turn first. It does so only while the
passes which stopped early in a row have not listed between them every
directory the scan descends into, each since its last change, or an item
found missing waits for a later pass to decide it, and for at most 10 passes
in a row; a pass which asks for no further pass starts that count anew. A
directory counts as changed when its parent's listing reports another state
than the one it was listed in. Directories on an external storage and the
ones above them are listed on every pass, so when they cannot all be listed
within the budget, every pass stops early, and the passes go idle once each
of them was listed. The server notices a change made to an external storage
outside Nextcloud only when it reads the directory, so once the passes went
idle, such a change waits until a pass started by a later signal from the
app lists that directory. The request and the record
are kept with the domain's database manager, so an enumerator which
replaces another, as the framework may do between batches, goes on where
that one stopped. They live in memory: after a restart of the extension the
rest waits for the next signal from the app, and the next pass walks in
listing order. An item a cut pass found missing may have moved into a
directory whose listing failed, so a pass with a failed listing keeps the
record, without the candidates it met alive. Such a pass still reports
deleted what it finds missing in a directory it listed, but the tombstones
the record holds keep their rows until a later pass decides.

### When another item takes the same path

Two files can have the same last known path in the database. Only one
should be marked as present. File Provider distinguishes them by their
identifiers, A and B in this example.

1. A moves from `/report.txt` to `/Archive/report.txt`. B takes its place at
   `/report.txt`. The scan lists the root and stops before reaching `Archive`.
   It reports A as deleted and B as the new file. Even after File Provider
   acknowledges the deletion, the database keeps A's row marked deleted so
   it can preserve A's download state and pin.
2. A listing fails while the Mac is offline. The scan keeps A's ID in
   `unrevived`. Meanwhile, someone deletes B on the server.
3. The next scan lists the root but still stops before reaching `Archive`.
   Both rows are now marked deleted, so a check for a live file at `/report.txt`
   finds nothing. Excluding the IDs in `unrevived` means the scan restores
   only B's database row. This leaves B's deletion pending without putting
   A back at its old path.
4. A complete scan finds A in `Archive`, updates its path using its ID and
   reports B as deleted.

Restoring a row changes local metadata only. It does not recreate a file
on the server.

## Batches

File Provider supplies `suggestedBatchSize` on the change observer. The
enumerator uses that value, falls back to 1,000 when it is absent or zero, and
limits it to 4,000.

`ChangeDeliveryBuffer.prepareChangeDeliveryBatch(maxItems:)` then:

1. Reads the next `maxItems + 1` stored changes.
2. Reports at most `maxItems` changes.
3. Uses the extra item to determine `moreComing`.
4. Stores a pending acknowledgement boundary without advancing the committed cursor.

These steps run in one database transaction. If a batch is already pending, the same batch is returned again instead.

After `finishEnumeratingChanges(upTo:moreComing:)` returns, the enumerator acknowledges the batch and
advances the committed cursor. If delivery is interrupted before that acknowledgement, the same batch is
replayed from its original anchor.

File Provider may request the next batch before that acknowledgement runs, also on a new enumerator. A request with the continuation anchor of a batch means that File Provider accepted that batch, so such a request acknowledges it first. Each acknowledgement names its batch by session and end position and is ignored when that batch is no longer pending, so a late acknowledgement never commits a later batch.

The saved list is found by its committed anchor or by the anchor of its pending batch, read in one query so a concurrent acknowledgement cannot hide it.

If the stored session or its items cannot be read, the enumeration finishes
with `NSFileProviderError(.cannotSynchronize)`. Nothing is reset or
acknowledged, so the next request from the same anchor finds the session as it
was. An absent session, which another instance finished meanwhile, yields an
empty final batch.

Updates and deletions share the same limit. For a limit of three, two updates
and one deletion consume the whole batch.

One call to `enumerateChanges(for:from:)` reports one batch. The enumerator
does not loop through all batches. It calls
`finishEnumeratingChanges(upTo:moreComing:)`; when `moreComing` is true, File
Provider requests the next batch in a later call.

For example:

```text
Stored changes: 0 1 2 3 4 5 6 7 8 9
Batch size:     3

Request 1:      0 1 2, moreComing = true
Request 2:      3 4 5, moreComing = true
Request 3:      6 7 8, moreComing = true
Request 4:      9,     moreComing = false
```

## Continuation anchors

An intermediate batch returns an opaque continuation anchor. It is not a
normal version-tagged sync anchor. The anchor identifies the saved pending
change list and its next position.

The next request must check for this continuation before normal sync-anchor
validation. When the saved list is found, the enumerator reads the next batch
without contacting the server again. The final batch returns the container's
final sync anchor instead of a continuation anchor.

The framework may invalidate the current `Enumerator` after an intermediate
batch and create another one for the next request. The extension process may
also be restarted. Pending changes must therefore be stored outside the
enumerator instance or be exactly reconstructible from the anchor. This
implementation uses the database-backed list for both cases.

Do not assume that a process restart causes File Provider to provide the
original anchor again. The last anchor returned for a batch may be the anchor
used for the next request. See Apple's documentation for
[`NSFileProviderChangeObserver`](https://developer.apple.com/documentation/fileprovider/nsfileproviderchangeobserver),
[`finishEnumeratingChanges(upTo:moreComing:)`](https://developer.apple.com/documentation/fileprovider/nsfileproviderchangeobserver/finishenumeratingchanges%28upto%3Amorecoming%3A%29),
and [`NSFileProviderSyncAnchor`](https://developer.apple.com/documentation/fileprovider/nsfileprovidersyncanchor).

## Failed reads during a working-set scan

The working-set scan continues after a listing fails. The failed directory and
its ancestors forget their reconciled state, so the next pass descends there
again from the root whatever else changed, while the rest of the pass keeps
its state. The changes found elsewhere are still delivered, and the anchor
advances as after a clean pass. A directory which answers 404, or whose listing
lacks it, although its parent listed it in the same pass, is treated alike: the
next listing of the parent settles whether it is gone.

Nothing is lost by advancing. Remote changes are found by comparing the server
with the stored rows, not by date, so the forgotten directories are retried
either way. Keeping the incoming anchor instead, as earlier versions did, made
the next pass derive and deliver every change since the old date again, and
on a server which fails one read in thousands the anchor never moved.

A listing which returns another directory than the one the parent's listing
showed at that path counts as failed as well. Another directory took the path
between the two requests, and a directory moved within its storage keeps its
etag, so recording that etag would skip the directory at its new location.

A listing the store could not persist counts the same way: the read reports
`metadataDatabaseWriteFailed`, the item is skipped for the pass and read
again on the next one. Only the store itself being unreadable keeps the
incoming anchor, because the pending local changes are derived from its date.

Only a scan which could not read the pending local changes from the database
keeps the incoming anchor. Those changes are derived from the anchor date, so
advancing past a failed read would lose them.

Regular-directory and trash enumeration use their own remote-read error paths.
A missing regular directory is reported as a deletion, a no-change response
finishes without changes, and other read errors finish with an error.

## Diagnostics

The following messages describe one multi-batch sequence:

```text
Reporting change batch. updated: 200, deleted: 0, moreComing: true
Enumerator is being invalidated.
System requested enumerator.
Enumerating changes (anchor: ...).
```

The last request may be handled by a different `Enumerator` instance. That is
expected. The important check is that the returned anchor is recognised and
the next batch is delivered without re-running the remote change scan.

Every pass ends with `Working-set scan finished.` and the number of
directories it listed, skipped as unchanged, and failed to list. A failed
listing logs `Directory listing failed; the directory and its ancestors are
scanned again on the next pass.` with the directory. At debug level, each
listing logs `Listing a directory for working-set changes.` and each skipped
directory `Skipping a directory whose subtree is unchanged since the last
scan.`, so the directories a pass touched can be read off the log.

## Tests

The change-enumeration tests are in
`Tests/NextcloudFileProviderKitTests/EnumeratorTests.swift`:

- `testWorkingSetChangesDeliveredInBatchesRespectingSuggestedBatchSize`
  checks the combined batch limit, ordering, unique continuation anchors, and
  that the server scan runs once.
- `testWorkingSetChangesResumeAcrossNewEnumeratorInstances` creates a new
  enumerator for every continuation request and checks that no changes are
  lost or duplicated.
- `testWorkingSetChangesBatchMixingUpdatesAndDeletions` checks the shared
  update/deletion budget.
- `testContainerChangesDeliveredInBatches` checks regular-directory changes.
- `testTrashChangesDeliveredInBatches` checks batched trash deletions.
- `testWorkingSetContinuationFinishesWithAnErrorWhenStoredChangesCannotBeRead`,
  `testWorkingSetContinuationFinishesWithAnErrorWhenTheStoredSessionCannotBeRead`
  and `testWorkingSetChangesFinishWithAnErrorWhenTheStoredSessionCannotBeRead`
  check that an unreadable item or session table ends the enumeration with an
  error instead of an empty batch.
- `testFolderEnumerationHandOverIsNotReportedAsWorkingSetChange` and
  `testRelistingAnUnchangedPaginatedFolderReportsNoWorkingSetChange` check
  that a folder page handed to the framework does not come back as a
  working-set change, while a later remote change does.
- `testWorkingSetChangeDeliverySkipsSnapshotsOlderThanTheReportedState` checks
  the delivery-time filter.
- `RemoteChangePropagationTests.testAFailedFolderReadIsRetriedOnTheNextPassFromTheAdvancedAnchor`
  checks that a failed remote read advances the anchor and is retried on the
  next pass.

`Tests/NextcloudFileProviderKitTests/Database/ChangeDeliveryBufferTests.swift` checks that a late acknowledgement from another enumerator or an earlier session never commits a later batch. `ChangeDeliveryStoreTests.swift` next to it covers preparation, replay, acknowledgement by session and end position, and removal of sessions.

The derivation rule itself is covered by the `Reported state` suite in
`Tests/NextcloudFileProviderKitTests/Database/ReportedStateTests.swift`.

The working-set scan is covered by the `Working-set scan` suite in
`Tests/NextcloudFileProviderKitTests/Enumeration/WorkingSetScanTests.swift`,
which counts the listings of each pass on a mock server, and its per-directory
state by the `Scanned remote state` suite in
`Tests/NextcloudFileProviderKitTests/Database/ScannedRemoteStateTests.swift`.
`EnumeratorBenchmarkTests.testBenchmarkWorkingSetScanPasses` asserts the
request count of an idle pass and of one changed leaf file on a larger tree
and reports the timings when `NCFPK_BENCHMARKS=1` is set.

These tests exercise the delivery logic in the package. A signed macOS build
is still required to verify the interaction with the real `fileproviderd`.
