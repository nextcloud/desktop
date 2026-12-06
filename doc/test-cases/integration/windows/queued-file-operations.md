<!--
  - SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
  - SPDX-License-Identifier: GPL-2.0-or-later
-->

# File operations in a Windows sync folder

A rename or a move of a synced item sends a DAV `MOVE`. Removing a synced item sends `DELETE`. The Windows desktop application can hand these operations to the worker on a server that advertises version 1 of the operation queue. A local copy creates a new file, which the sync engine uploads. Encrypted items and requests with specialized DAV preconditions follow the existing sync code paths.

## Setup

Use a dedicated account, an empty sync folder and a server with the operation worker installed. Create two remote files with distinct contents. Use a second DAV client to check the remote paths and contents independently. Repeat with virtual files enabled and with each writable external mount in scope. Use read-only mounts to verify access denials separately. Only clean up data belonging to the test account.

## Expected results

| Action | Check |
| --- | --- |
| Rename a synced file in Explorer | The new path has the original contents and the old path is absent. In server mode the queue-aware `MOVE` receives `202`. The local sync journal records completion after the worker finishes. |
| Move a file or subdirectory into another synced directory | Check the old and new paths, the child file contents and identity as applicable to the storage. |
| Delete the renamed file | In server mode `DELETE` is accepted and polled to a terminal state. An independent DAV request confirms the source is gone. |
| Copy a file locally | A new remote file appears with the original contents. The client uploads the new file through its regular upload path. |
| Open an online-only file | The Cloud Files placeholder hydrates on read and supplies the expected bytes. Rename and removal propagate through the same sync folder. |
| Select client execution or use a server without the extension | Regular DAV returns the final result in the original mutation response. |
| Stop the client after persisting its request ID but before delivery | An explicit missing-receipt response triggers fresh sync discovery of the source and destination. If the identical object still needs that operation, a server advertising `NC-FILE-OP-REPLAY` can accept it under the original request ID. A changed destination is preserved. |
| Switch execution mode, downgrade the server or block the guarded method during recovery | The client retains an unconfirmed receipt, including after a proxy returns 405. No ordinary MOVE or DELETE is issued as a fallback for the ambiguous request. |
| Return 401, 403, 429 or 503 at initial discovery | No mutation is sent. The sync reports the discovery error. |
| Close the application after the worker accepts a command | On the next sync the client looks up the saved request ID and reconciles the result before committing its journal. Check the original file and destination for duplicates. |
| Keep the worker busy beyond two minutes | While the server reports `queued` or `running`, the client keeps polling. A prolonged loss of status leaves a receipt for reconciliation. |
| Mount the same account over HTTPS using Windows WebClient | The mapped drive uses synchronous DAV. Creating a folder, saving, renaming, copying and removing test files work independently of the desktop sync client. |

From a configured Windows build directory, build the test executables and the suffix VFS plug-in used by `SyncMoveTest`.

```sh
cmake --build . --target QueuedDavMutationTest SyncMoveTest SyncDeleteTest nextcloudsync_vfs_suffix
ctest -R "^(QueuedDavMutation|SyncMove|SyncDelete)Test$" --output-on-failure
```

The protocol tests exercise negotiation, lost responses, mode changes, journal commit failures and delayed worker completion.

## Recovery after a client restart

* After the server accepts a queued rename, stop the test process and restart it against the same journal. Check the original and new paths and the saved request ID. When a different file appears at the original path, a replay must preserve that file.
* After that restart, rename the same file back to its original name and let it sync. Rename it to the second name once more. Check that the worker completes a new move with a distinct request ID, the new path contains the original bytes and the local journal agrees. A server that cannot validate the source identity must not receive an unguarded replay.
