# Reopen browsing history

When Reopen Windows is enabled, Strata Files’ automatic session keeps each pane's recent Back and Forward history as well
as its folder and view, the active side, and the selected tab. Local searches, Recents and Duplicates remain places
in that history. A saved local results view can reopen without adding an extra Back step. Named workspaces keep
saving just their layout and views; opening one starts fresh.

`Workspace` carries optional session fields, so sessions from older releases still open and older app versions can
ignore the new fields. `WorkspacePlan` carries each pane's metadata through skipped folders; missing panes and tabs
cannot transfer their history or active state to a neighbor. Removing saved folders prunes the matching metadata.

When a side of a window holds several tabs, `tabs`, `modes` and `navigation` describe the tab on show, as before. The
optional `paneTabs` field, shaped like `tabs` (per window tab, per side), holds the tabs before and after that one,
each with its path and view and, in the automatic session, its history. It is absent when no side has other tabs, so
such data is saved exactly as before, and an older app version opens the same window with the tabs that were on show.
A side that lost its shown folder gives its place to the right neighbor, else the left one, as closing a tab does; a
side with no tab left is dropped like a missing pane. Restoring background tabs leaves their folders’ Frequent visit counts unchanged. A tab
waiting for a share, disk or server keeps its place and history like a waiting pane, and a saved search, Recents or
Duplicates view runs when its tab is first shown. Named workspaces keep these tabs, without history. Removing saved
folders removes the matching tabs too and keeps `paneTabs` aligned with `tabs`; shares used only by other tabs keep
their address. The window remembers the side hidden by Dual Pane in memory. Showing that side again resumes a server
folder while the same saved connection is still active. A disconnected folder waits for an explicit connection.

`SavedDestination` stores server IDs and remote paths, never their physical cache paths. Restoration resolves them
through the owning `RemoteServices`. Reopening does not start a remote search or a server login. Waiting panes keep
their history; server locations are read only after an explicit navigation or connection. Container, archive and
clipboard staging locations are omitted from remembered history and replaced with Home for a session's base folder.

`SessionStorage` bounds the input to 4 MiB and restoration to 20 windows, 80 tabs overall and two panes per tab. It
keeps up to 100 recent steps per stack and budgets encoded history before allocation, including JSON escaping.
A side keeps at most 20 other tabs, each counted against the 80-tab budget after the tabs on show of every window, so
the layout always comes first; when a side has more, those nearest the one on show stay. If metadata is unusually
large the layout can still be saved without it, and the other tabs lose their history the same way. A failed encoding preserves the previous
session. Invalid independent window records are skipped; malformed optional metadata cannot broaden a scoped search. An
unreadable tab in `paneTabs` is dropped and its neighbors stay, and an unreadable entry for a window tab leaves only
that window tab without other tabs.
Decoding never rewrites the source data.

Headless tests run the real snapshot → encode → preferences → decode → reopen path, navigate both panes and retain
the entire file fixture. They also cover older sessions, missing panes, pruning, limits, malformed fields and two
server environments with the same ID. Connection tests inject a connector that cannot access the network.
