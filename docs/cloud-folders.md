# Cloud folders

Strata Files discovers iCloud Drive and physical account folders exposed by installed sync apps in
`~/Library/CloudStorage`. Accounts appear under Locations unless already pinned in Favorites, and as roots in the
Folders sidebar. Discovery runs in the background at launch, when Strata Files becomes active, and when volumes change.
Different accounts stay separate. An app must be signed in and have created its local account folder; installing
the app alone creates no shortcut. Symlinks and hidden scratch folders are skipped.

An item only in the cloud has a cloud with a down arrow, and one in both places a cloud without an arrow, as in Finder's
iCloud Status column. One still to upload or uploading has a cloud with an up arrow, and a circled down arrow marks one
that is downloading.

A folder is in both places only when everything in it is. iCloud reports just the folder itself, so Strata Files looks
through what it holds, without fetching anything: one thing only in the cloud, at any depth, gives the folder the down
arrow, and Download Now asks for each such thing. The search stops at the first it finds, or after 10,000 items.

List view has an iCloud Status column, hidden until chosen from the header's menu or View Options. While it shows, the
names carry no badge. Sorting by it, there or with View → Sort By, puts items on the move first, then those in both
places, then folders not fully downloaded, then those only in the cloud. States are read for the folders shown, not for search results.

File Provider placeholders show the badge of an item only in the cloud. Download Now uses a coordinated read to ask the installed provider
to materialize an individual file. Reading and coordination run on a worker, and the chosen item and parent are
verified before requesting and after coordination. Links, replaced items and redirected parents are refused.
Provider folders can be browsed normally; making an entire folder available offline remains a provider action.

Local File Provider content is not assumed to have finished uploading. Strata Files does not invent an upload-complete
badge or expose Remove Download for that unknown state. Use Show in Finder for the provider's offline/online-only,
pinning and sharing controls. Apple restricts NSFileProviderManager to the provider's own extension and related
processes; Strata Files does not use private APIs or shell out to undocumented tools to bypass that boundary.

iCloud retains Download Now and Remove Download. Removing a download requires fresh confirmation that the item
has uploaded and still matches the captured item and parent. It never deletes the cloud copy.

## iCloud's transfers and space

The sidebar's iCloud Drive row shows a progress pie while iCloud downloads or uploads, and a click lists the files.
The pie follows the progress macOS publishes for `~/Library/Mobile Documents` (`Progress.addSubscriber`). A file's own
progress is published only to subscribers of the folder it is in, so while the list is open and files are missing from
it, `brctl status` names the folders with unfinished files. That makes iCloud's daemon work for seconds, so it never runs
while the list is closed, and repeated searches wait 10 seconds, then twice as long each time up to 160.

Stop cancels a download through that same published progress, and is offered only where macOS says it can be cancelled.
The file stays in iCloud. Uploads have no Stop: iCloud publishes them as not cancellable.

In a folder kept in iCloud, the status bar shows the space left in the iCloud account, from `brctl quota`, read at most
once a minute. The disk's own figures stay in its tooltip.

macOS has no public call for either answer. `brctl` is Apple's command-line tool for iCloud Drive; its built-in help lists
both commands, its manual page doesn't. When an answer is missing or reads differently, the list has only the total and
the files in folders open in Strata Files, and the status bar shows no figure for iCloud.

Getting Info on a file that is only in iCloud, such as a movie's dimensions under its icon, must not open it: reading any
of it downloads all of it. `MediaInfo.read` and `ItemInfoLoader` skip such files.

Headless tests cover discovery, both sidebar modes, multiple accounts, pinned-folder deduplication, delayed
discovery, local/cloud-only state, coordinated reads and refused changes. Tests inject discovery and eviction;
they never sign into accounts or materialize real cloud files. Live provider verification remains necessary for
Google Drive, OneDrive and Dropbox before claiming compatibility with every account configuration, legacy sync
client, external-drive setup or provider-specific menu command.
