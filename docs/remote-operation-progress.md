# Progress for changes on a server

## What users need

[Issue #147](https://github.com/cristipufu/strata-files/issues/147) describes an FTP delete that looked like it had
never started. After another confirmation, the server said the folder was missing. The same uncertainty affects
creating files and folders.

## North star

**One confirmation should start one visible change.** A person looking at the folder should be able to tell what
Strata is doing, whether it is safe to try again, and what the server has already confirmed. They should be able
to leave that folder and still find the operation in Transfers.

## What went wrong

In the original implementation, uploads appeared in Transfers. Delete, New File, New Folder, Rename and moves on
the same server ran in a separate task in `ServerCommands`. Starting another command replaced the pane’s reference
to that task. The first request kept running. The folder’s loading indicator covered reads, so it could stay idle
throughout a change.

The browser shows a local copy. The server may finish a change before Strata receives the next folder listing.
During that interval, the original selection can still look actionable. A progress indicator alone leaves this
race open.

### Reproducing the problem

Use the browser and the FTP backend with an in-memory server. Select a folder containing two files, confirm
Delete, and hold the next parent listing after the server removes the folder. Keep a sibling alongside it.

| While the listing is held | Observed in the original implementation |
| --- | --- |
| Inspect the browser and Transfers | The deleted folder stays selected, Delete is enabled and no job appears. |
| Confirm Delete again | A second request reaches the server and reports “No such file or directory.” |
| Recreate the folder with a new file before confirming again | The second request deletes the replacement and its contents. |
| In a separate run, refuse the second file deletion | The first file is gone. The cached child listing can still show both files because only successfully removed roots triggered invalidation. |

These are reproducible outcomes with controlled replies. The report does not identify the user’s exact build,
server implementation or sequence of replies.

Even a small change can take several round trips. In this fixture, deleting the two files and their folder used
nine FTP listing calls and three write calls. Creating an empty file used eleven listing calls and nine write
calls, including checks and temporary names. Creating a folder used three listing calls and one write call.
These counts illustrate the work in this fixture. They are neither timings nor a progress scale.

## Recommendations

1. **Acknowledge the command immediately.** Show the operation and its target in the folder and in Transfers
   before the first server request. Keep the existing confirmation for permanent deletion. Avoid a second modal
   dialog for routine progress.
2. **Prevent overlapping changes.** Check availability before offering a command, again after confirmation and
   when accepting work. Cover other panes using the same queue, nested selections and the delay before the
   folder is current. Keep unrelated items available. An old confirmation must never authorize a new item
   that happens to reuse the same name.
3. **Count confirmed changes.** Show a checking phase while discovering work. FTP already walks a tree to
   validate it before removal. Use that plan to show completed and total entries, including the folder itself.
   When the total is unknown, show a running count and indeterminate progress. Avoid an extra walk just to
   calculate a percentage.
4. **Distinguish the server’s reply from refreshing the folder.** Keep the operation visible during the
   listing. Invalidate affected folders even after a partial failure. If the change succeeded and the listing
   failed, tell the user to reload the folder. Repeating the write is unsafe.
5. **Be precise when work stops.** Keep the confirmed count and the server’s explanation available. Stopping
   further work cannot restore deleted items. Never automatically retry a permanent change. A connection loss
   can leave the outcome of the last request unknown.

## How Strata handles a change

For multiple items, the footer shows “Checking…” while the pane prepares the Delete confirmation in the
background. Changing the selection, navigating or hiding the tab cancels this check. The confirmation names
one saved server. Strata refuses the whole selection if it contains an item from another server, the server
root or a bucket root. Only confirmation hands the deletion to Transfers.

The folder footer shows the current operation and its progress. The Transfers button opens a list of active
and completed jobs, so switching folders or closing the original pane does not hide the outcome.

| What the user sees | What it means |
| --- | --- |
| Deleting “Drafts” · Studio FTP · Checking… | Strata accepted the confirmation and is checking the selection. |
| 3 of 8 items | The server has confirmed three removals. Five entries remain, including the folder. |
| 8 deleted · Refreshing folder… | The removals succeeded. Strata is waiting for the folder listing. |
| 3 deleted · Stopping… | Strata is waiting for the reply to a request it already sent. |
| 4 deleted · Stopped | The fourth removal succeeded. Strata sent no more removals. |
| 3 deleted · Permission denied for 4.txt | The server refused the next removal. The remaining items need a fresh decision. |
| The server confirmed the change. Reload the folder to see the result. | The write succeeded and the listing failed. Reload only reads the folder. |
| Listing incomplete | Rows may be stale. Reload reads the affected folder, including in a deeper column. |

New File and New Folder show the name the server accepted when they finish. If the initiating pane is still
showing the same folder and selection, it selects that item for inline rename. Moving to another tab or folder
leaves the result in Transfers without starting an edit there.

FTP plans each selected tree separately. For a batch, the exact total first becomes available when the last
tree is planned. SFTP walks folders as it deletes and can report a count without a total. Object storage
counts keys that match the selected prefix. A folder marker counts only when it is itself a key. The initial
name checks, FTP staging files and refresh requests never count as user items.

Stop is available for deletion and for moves with more than one item. Strata lets a request already sent
finish and counts its reply. If it was the last request, the job can still complete successfully. A single
create or rename has no safe intermediate stopping point.

### Ownership

- [ServerCommands](../Sources/Strata/Browser/ServerCommands.swift) captures the originating pane’s decision
  and server definition. Only a current presentation may select or start renaming a result.
- [ServerDeletionPlan](../Sources/Strata/Browser/ServerDeletionPlan.swift) checks ownership, excludes nested
  duplicates and rejects a batch that cannot be covered by one confirmation.
- [RemoteChangeScope](../Sources/Strata/Queue/RemoteChangeScope.swift) checks names and their ancestors within
  the owning queue. A move protects both ends. New File and New Folder reserve creation in their folder.
- [RemoteChangeJob](../Sources/Strata/Queue/RemoteChangeJob.swift) lives in Transfers for the duration of
  the operation. It samples a shared snapshot so a large tree does not enqueue a UI callback per item.
- [RemoteFiles](../Sources/Strata/Remote/RemoteFiles.swift) validates the sources, calls the owning backend,
  invalidates affected folders and reconciles the copy. Each backend counts its own acknowledgements.
- [The browser](../Sources/Strata/Browser/BrowserViewController+Servers.swift) retires stale selection decisions
  across panes and waits for the affected listing to appear. A deeper column owns its own listing.

## Acceptance checks

- Change the selection during preparation, edit the saved server while the sheet is open and switch tabs
  before approving. Verify each case leaves the server untouched. Include a protected root or an item from
  another server in an otherwise valid batch and verify no confirmation appears.
- Hold the initial check, a child deletion and the final listing independently. Verify each visible state and
  that another Delete cannot reach the server for the same selection.
- Reuse a deleted name from another client. Verify the replacement, its children and neighboring names survive
  a stale confirmation.
- Refuse a child deletion. Verify the count includes only confirmed removals and a subsequent read shows
  exactly what remains. Separately fail a listing after the last removal. Restore the connection, choose
  Reload in List and in a deeper column, and verify no new deletion starts.
- Stop during the first rename of a batch move. Verify that both folders show the confirmed move and that
  later items stay put. Stop during an object deletion and before the SFTP worker starts. Verify the count,
  surviving items and continued access to the server.
- Navigate away or close the originating pane. Keep progress in Transfers and keep completion from selecting
  or renaming an item in another location.
- Exercise both creation commands, Rename and a same-server move. Check an independent server and an
  unrelated sibling remain usable. Preserve the existing upload, local-file and server-root protections.

FTP paths alone cannot identify an item across independent clients. These safeguards address stale actions
inside Strata. A fresh confirmation after a fresh listing is a new decision.
