# Cloud folders

Strata Files discovers iCloud Drive and physical account folders exposed by installed sync apps in
`~/Library/CloudStorage`. Accounts appear under Locations unless already pinned in Favorites, and as roots in the
Folders sidebar. Discovery runs in the background at launch, when Strata Files becomes active, and when volumes change.
Different accounts stay separate. An app must be signed in and have created its local account folder; installing
the app alone creates no shortcut. Symlinks and hidden scratch folders are skipped.

Items that need attention have a badge beside the name or on the icon. The down arrow marks a cloud-only item, an
outdated copy or a folder known to contain cloud-only items. The up arrow marks uploads, including files waiting to
upload. A circled down arrow marks a download in progress. An exclamation mark indicates a sync problem. Hover over
a badge for the specific state.

In List view, choose iCloud Status from the header menu or View Options to move the badges into their own column.
Only that column shows a plain cloud for a file confirmed current on the Mac and uploaded to iCloud. This follows
[Finder’s display rules](https://support.apple.com/guide/mac-help/mchlc994344b/mac). Sorting by status puts transfers
and sync issues first. Search results can have no cached status.

iCloud reports a folder’s own state. Strata Files uses the children it has already listed to indicate a partial folder
or an active download, including in expanded folders and deeper columns. It never walks the subtree to draw a badge.
An empty status does not guarantee offline availability.

File Provider placeholders show the badge of an item only in the cloud. Download Now uses a coordinated read to ask the installed provider
to materialize an individual file. Reading and coordination run on a worker, and the chosen item and parent are
verified before requesting and after coordination. Links, replaced items and redirected parents are refused.
Provider folders can be browsed normally; making an entire folder available offline remains a provider action.

Local File Provider content is not assumed to have finished uploading. Strata Files does not invent an upload-complete
badge or expose Remove Download for that unknown state. Use Show in Finder for the provider's offline/online-only,
pinning and sharing controls. Apple restricts NSFileProviderManager to the provider's own extension and related
processes; Strata Files does not use private APIs or shell out to undocumented tools to bypass that boundary.

Download Now asks iCloud for each selected item once. If you select a folder and a file inside it, Strata Files asks
for the folder. iCloud decides how to handle its contents. Strata Files never sends separate requests for unselected
children. Leaving a folder or closing the pane cancels pending requests. A transfer already accepted by iCloud can
continue.

Remove Download is offered for current, uploaded iCloud files. It frees local space and keeps the cloud copy.
Strata Files checks every chosen item before starting a batch. If one is already unavailable, the batch stops
before any requests are sent. It checks each file, its parent and its sync status again when its turn arrives.
A stale copy, a folder or an unknown upload state cannot authorize removal. A provider can still refuse an
individual request after the batch starts.

## iCloud activity and disk space

Click the indicator next to iCloud Drive in either sidebar mode to see uploads and downloads reported by macOS.
The list covers iCloud Drive and folders open in visible panes. Each subscription covers that folder and its
immediate children. Strata Files follows up to 64 folders at once, including the drive itself. Other activity
can be missing. The list is read-only because the system owns these transfers.

The indicator shows a fraction when the byte counts can be combined. If a folder total might include a listed
file, multiple transfers use the same path or the size is unknown, the indicator shows dots. Each row still
shows its own progress when available.

The status bar labels the free space on the disk that holds the folder. Hover over the figure for more detail.
Strata Files does not query your iCloud storage quota.

When you browse, media details, child counts and previews skip files that require a download. Once a file
is local, visible views can request its details again.

Headless tests cover discovery, both sidebar modes, multiple accounts, pinned-folder deduplication, delayed
discovery, local/cloud-only state, coordinated reads and refused changes. Tests inject discovery and eviction;
they never sign into accounts or materialize real cloud files. Live provider verification remains necessary for
Google Drive, OneDrive and Dropbox before claiming compatibility with every account configuration, legacy sync
client, external-drive setup or provider-specific menu command.
