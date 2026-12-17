# Opening from other apps

Strata Files follows the action you chose and keeps the rest of your workspace in place.

| Action | What Strata Files does |
| --- | --- |
| New Window (⌘N) | Opens a separate window, even when macOS prefers tabs. A two-pane window gives you another two-pane window. Both sides start at the location chosen in Settings. |
| New Tab (⌘T) | Opens a tab in the current pane when “Tabs in each pane” is on, or a native macOS window tab when it’s off. |
| Click the Dock icon | Brings the front browser window back, including a minimized window. With no window open, Strata Files restores the saved session if enabled or opens the start folder. |
| Open With Strata Files, `open -b dev.strata.app` or drop onto the Dock icon | Opens folders and browses ZIP, RAR, 7z, TAR and compressed TAR archives in the active pane. Other files and packages are selected in their enclosing folder. |
| `stratafiles path` or `stratafiles://open?path=…` | Opens a folder or selects a file, archive or package in its enclosing folder. |
| Reveal in Finder | Selects the item in its enclosing folder, including when the item is itself a folder. A pane already showing that folder takes priority, starting with the active pane. Otherwise Strata Files uses the active pane. |

The reveal action applies when macOS sends the request to Strata Files as the default file browser. An app that specifically
asks Finder to do something can still open Finder.

Choosing Strata Files in Finder’s Open With menu opens an archive as a read-only folder, even when you’ve turned off
archive browsing on double-click inside Strata Files. Strata Files registers as an alternate viewer and leaves existing
defaults alone. macOS may choose Strata Files for formats that have no other viewer.

Strata Files uses a private copy and asks before unpacking a large archive. Choose **Extract All** while browsing to
unpack the contents beside the archive, or in Downloads if its folder is read-only. For a password-protected
archive, select the file and choose **Extract** to enter the password.

Strata Files registers for TAR archives compressed with gzip, bzip2, xz, lzip, LZMA or Unix compress. Its archive
reader on macOS 26 can't decode Zstandard, so Strata Files leaves `.tar.zst` and `.tzst` out of its registrations.
macOS can offer the same apps for `backup.tar.gz` and a single compressed file such as `notes.gz`. Strata Files
checks the full name and selects `notes.gz` in its folder.

Strata Files uses the selected tab of each browser window and the visible tab on each side. In Columns, the displayed folder
can be several columns deep. Navigating to a different folder adds a Back step. Revealing items where they already
appear keeps the history and clears a filter that would hide the selection.

Strata Files groups items by folder in the order you supplied them and selects all the requested siblings together. Each
archive opened for browsing gets its own view. Additional views open according to the macOS tab preference.
Other panes and tabs keep their locations. With no window open, an external request keeps the last window’s one-
or two-pane layout, even with “Reopen windows from last time” off. In a new two-pane window, opening an archive
shows its contents on one side and its enclosing folder on the other.

A slow disk can’t redirect an open into a different pane. Changing focus leaves the request with its original pane.
Switching its tab, navigating elsewhere, closing the window or issuing a newer request for that pane cancels it.

## Upgrading to 0.9.0

The file manager is now **Strata Files**. Its bundle ID is still `dev.strata.app`. Keep your existing settings,
workspaces and data in place.

- **Homebrew** — Run `brew update` and then `brew upgrade --cask --greedy cristipufu/tap/strata-files`.
  Homebrew manages the app and command together. If you already moved the old file manager, first check
  that another app hasn’t taken its place. If Homebrew asks you to trust the renamed cask, review the
  [tap](https://github.com/cristipufu/homebrew-tap) and run `brew trust --cask cristipufu/tap/strata-files`.
- **In-app updates outside Homebrew** — Sparkle keeps the existing filename. To find the right copy, open the file
  manager and ⌘-click its Dock icon. Quit the app, then check **Get Info → Name & Extension** in Finder.
  If it still has the old name and the new name is free, rename that copy to `Strata Files.app`.
- **Manual downloads** — Follow the same steps to rename your copy first, then drag the new app into Applications.
  Replace only your copy of the file manager. Another app may also be called Strata.
- **Terminal** — If you installed the command from Settings, install it again after moving the app. Update scripts
  to use `stratafiles`. The installer leaves any existing `strata` command alone.
- **Links and shortcuts** — Change the scheme to `stratafiles://` and keep the rest of each link. Update hard-coded
  app paths and replace stale Dock shortcuts. Use the bundle ID in AppleScript and with `open -b`.

## Terminal and links

Install the command in **Settings → General → Command Line** or install the Homebrew cask.
Use percent encoding for spaces and special characters in link parameters.

| Action | Terminal | Link |
| --- | --- | --- |
| Open a folder | `stratafiles ~/Documents` | `stratafiles://open?path=~/Documents` |
| Search | `stratafiles -s "invoice pdf"` | `stratafiles://search?q=invoice%20pdf` |
| Open a workspace | `stratafiles -w "My Project"` | `stratafiles://workspace?name=My%20Project` |

Use `-i` to limit a search to a folder, or add `&in=/path/to/folder` to a search link.
You can also open `stratafiles://recents`, `stratafiles://duplicates` and `stratafiles://shortcuts`.

## AppleScript

Open Strata Files’ dictionary in Script Editor with File → Open Dictionary. The first time you run a script, macOS may
ask to let the sending app control Strata Files. The same commands work in the Run AppleScript action in Shortcuts.

Read the folder and selection of the active pane. A read leaves the current window and focus alone.

```applescript
tell application id "dev.strata.app"
    set currentPane to front pane
    if currentPane is missing value then return missing value
    return {folder path of currentPane, selected paths of currentPane}
end tell
```

List the open browser windows from front to back, including windows minimized to the Dock. Each record gives the
macOS window number (`window id`), title (`name`), `bounds` and `minimized` flag. The panes run from left to right,
with a one-based `active pane index`. Only the selected tab in each window and on each side appears in the list.

`bounds` gives the full window frame as `{left, top, right, bottom}` in points from the top left of the primary
display. Coordinates increase to the right and down. Displays to the left or above can have negative coordinates.
If screen coordinates are unavailable, `bounds` is `missing value`.

```applescript
tell application id "dev.strata.app"
    set locations to {}
    repeat with browserWindow in (list browser windows)
        set activeIndex to active pane index of browserWindow
        set activePane to item activeIndex of (panes of browserWindow)
        set end of locations to {window id of browserWindow, name of browserWindow, ¬
            bounds of browserWindow, minimized of browserWindow, folder path of activePane}
    end repeat
    return locations
end tell
```

With no browser open, `front pane` returns `missing value` and `list browser windows` returns an empty list.
Each pane reports its current folder, including the current column in Columns. A pane without a local folder,
such as search results, has a `missing value` folder path. Selected paths are a list, empty when nothing is
selected. Strata Files excludes private working copies of server, container and archive files and clipboard staging paths.

Give `open path` or `reveal path` an absolute POSIX path or a list of them. Opening a folder enters it.
Revealing a folder selects it in its parent. Both commands select files, including archives and packages, without launching them.

```applescript
tell application id "dev.strata.app"
    open path "/Applications"
    reveal path {"/Applications", "/Users"} without new window
    open path "/Users/Shared" with new window
end tell
```

Omit the window option for the usual behavior in the table above. Use `without new window` to target the active
pane of the front browser even when another window already shows the folder. If a sheet or rename is in progress,
that request is cancelled. If no browser is open, Strata Files opens one. Use `with new window` to open a separate window
for each distinct destination, regardless of the macOS tab preference.

Strata Files checks the whole list before navigating. A malformed path or option gives AppleScript error `-1700`,
a missing or private path gives `-43`, and a cancelled request gives `-128`. If a disk doesn’t answer in time,
the command fails with `-10000`. A successful command means navigation has started. The folder contents and
selection can still be loading.

An app that addresses Finder directly needs to add support for Strata Files. Installing the dictionary alone
doesn’t redirect that app’s commands.
