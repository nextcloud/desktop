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
| Working set | Scans materialised items on the server and combines those results with the pending local changes the system has not received yet. | A new current anchor. Only when the pending local changes cannot be read is the incoming anchor retained. |
| Regular directory | Reads the directory from WebDAV and compares it with local metadata. | The incoming anchor. |
| Trash | Lists the server trash and finds local trash rows that no longer exist there. | The incoming anchor. |

Only the working set is signalled by remote-change notifications. A working-set
scan can read changed descendants of materialised directories, so it may find
changes that are not represented by the local pending-change query alone.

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
the framework sees carries the mark along with the rewrite.
The root container row is never reported, the framework synthesises that item.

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

The working-set scan continues after an individual remote read fails. It
skips that item for the current pass and logs how many it skipped. The changes
found from other items are still delivered, and the anchor advances as after a
clean pass.

Nothing is lost by advancing. Remote changes are found by comparing the server
with the stored rows, not by date, and every materialised item is read again
on the next pass, so the unreadable item is retried either way. Keeping the
incoming anchor instead, as earlier versions did, made the next pass derive
and deliver every change since the old date again, and on a server which
fails one read in thousands the anchor never moved.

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

If a remote read fails, look for the corresponding
`Read of materialised item failed during working-set scan` message and, at
the end of the pass, for the count of skipped items in
`Working-set remote-change scan skipped`.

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

These tests exercise the delivery logic in the package. A signed macOS build
is still required to verify the interaction with the real `fileproviderd`.
