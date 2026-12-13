# Opening from other apps

Strata follows the action you chose and keeps the rest of your workspace in place.

| Action | What Strata does |
| --- | --- |
| New Window (⌘N) | Opens a separate window, even when macOS prefers tabs. A two-pane window gives you another two-pane window. Both sides start at the location chosen in Settings. |
| New Tab (⌘T) | Opens a tab in the current pane when “Tabs in each pane” is on, or a native macOS window tab when it’s off. |
| Click the Dock icon | Brings the front browser window back, including a minimized window. With no window open, Strata restores the saved session if enabled or opens the start folder. |
| Open With Strata, `open -a Strata` or drop onto the Dock icon | Opens folders and browses ZIP, RAR, 7z, TAR and compressed TAR archives in the active pane. Other files and packages are selected in their enclosing folder. |
| `strata path` or `strata://open?path=…` | Opens a folder or selects a file, archive or package in its enclosing folder. |
| Reveal in Finder | Selects the item in its enclosing folder, including when the item is itself a folder. A pane already showing that folder takes priority, starting with the active pane. Otherwise Strata uses the active pane. |

The reveal action applies when macOS sends the request to Strata as the default file browser. An app that specifically
asks Finder to do something can still open Finder.

Choosing Strata in Finder’s Open With menu opens an archive as a read-only folder, even when you’ve turned off
archive browsing on double-click inside Strata. Strata registers as an alternate viewer and leaves existing
defaults alone. macOS may choose Strata for formats that have no other viewer.

Strata uses a private copy and asks before unpacking a large archive. Choose **Extract All** while browsing to
unpack the contents beside the archive, or in Downloads if its folder is read-only. For a password-protected
archive, select the file and choose **Extract** to enter the password.

Strata registers for TAR archives compressed with gzip, bzip2, xz, lzip, LZMA or Unix compress. Its archive
reader on macOS 26 can't decode Zstandard, so Strata leaves `.tar.zst` and `.tzst` out of its registrations.
macOS can offer the same apps for `backup.tar.gz` and a single compressed file such as `notes.gz`. Strata
checks the full name and selects `notes.gz` in its folder.

Strata uses the selected tab of each browser window and the visible tab on each side. In Columns, the displayed folder
can be several columns deep. Navigating to a different folder adds a Back step. Revealing items where they already
appear keeps the history and clears a filter that would hide the selection.

Strata groups items by folder in the order you supplied them and selects all the requested siblings together. Each
archive opened for browsing gets its own view. Additional views open according to the macOS tab preference.
Other panes and tabs keep their locations. With no window open, an external request keeps the last window’s one-
or two-pane layout, even with “Reopen windows from last time” off. In a new two-pane window, opening an archive
shows its contents on one side and its enclosing folder on the other.

A slow disk can’t redirect an open into a different pane. Changing focus leaves the request with its original pane.
Switching its tab, navigating elsewhere, closing the window or issuing a newer request for that pane cancels it.

## AppleScript

Open Strata’s dictionary in Script Editor with File → Open Dictionary. The first time you run a script, macOS may
ask to let the sending app control Strata. The same commands work in the Run AppleScript action in Shortcuts.

Read the folder and selection of the active pane. A read leaves the current window and focus alone.

```applescript
tell application "Strata"
    set currentPane to front pane
    if currentPane is missing value then return missing value
    return {folder path of currentPane, selected paths of currentPane}
end tell
```

List the open browser windows from front to back. Each record contains the macOS window number, the panes from
left to right, and the one-based index of the active pane. Only the selected tab in each window and on each side
appears in the list. An app integrating with a file dialog can match a window by its number.

```applescript
tell application "Strata"
    set locations to {}
    repeat with browserWindow in (list browser windows)
        set activeIndex to active pane index of browserWindow
        set activePane to item activeIndex of (panes of browserWindow)
        set end of locations to {window id of browserWindow, folder path of activePane}
    end repeat
    return locations
end tell
```

With no browser open, `front pane` returns `missing value` and `list browser windows` returns an empty list.
Each pane reports its current folder, including the current column in Columns. A pane without a local folder,
such as search results, has a `missing value` folder path. Selected paths are a list, empty when nothing is
selected. Strata excludes private working copies of server, container and archive files and clipboard staging paths.

Give `open path` or `reveal path` an absolute POSIX path or a list of them. Opening a folder enters it.
Revealing a folder selects it in its parent. Both commands select files, including archives and packages, without launching them.

```applescript
tell application "Strata"
    open path "/Applications"
    reveal path {"/Applications", "/Users"} without new window
    open path "/Users/Shared" with new window
end tell
```

Omit the window option for the usual behavior in the table above. Use `without new window` to target the active
pane of the front browser even when another window already shows the folder. If a sheet or rename is in progress,
that request is cancelled. If no browser is open, Strata opens one. Use `with new window` to open a separate window
for each distinct destination, regardless of the macOS tab preference.

Strata checks the whole list before navigating. A malformed path or option gives AppleScript error `-1700`,
a missing or private path gives `-43`, and a cancelled request gives `-128`. If a disk doesn’t answer in time,
the command fails with `-10000`. A successful command means navigation has started. The folder contents and
selection can still be loading.

An app that addresses Finder directly needs to add support for Strata. Installing the dictionary alone
doesn’t redirect that app’s commands.
