# Custom actions in Strata Files

**Design and usage for [#78](https://github.com/cristipufu/strata-files/issues/78)**

Use **Settings → Actions** to add a script, a command-line tool or a macOS Shortcut. Choose it from
**File → Custom Actions** or the context menu for matching files and folders. Every installation starts
with an empty list.

The central rule is **one invocation with the entire selection**. If one item doesn't qualify, the action is
unavailable for that selection. Strata Files must never silently omit an item or substitute the enclosing folder.

## Set up an action

1. Open **Settings → Actions → New Action**. Give the menu item a name and choose an icon.
2. Pick the kinds of items it accepts. For a file filter, choose **Only these** and enter extensions separated
   by commas. To accept the folder itself when you click empty space, enable **Also show on folder backgrounds**.
3. Choose **Script or Tool** and select an executable, or choose **Shortcut** and select a saved Shortcut.
4. Save, select matching items and right-click or Control-click. Choose the action under **Custom Actions**.
5. By default, a review sheet appears. Check every path before clicking **Run**. Open **Transfers** for progress and any output.

To skip the review sheet for all custom actions, turn off **Settings → Actions → Ask before running custom actions**.
The menu then shows action names without the trailing ellipsis. Choosing one runs it as soon as the checks pass.
Strata Files still verifies the tool or Shortcut and every selected item before launch. An action already
offered with an ellipsis cannot silently start without review.

### Keyboard shortcuts and toolbar buttons

Assign keys in **Settings → Shortcuts**. If another command already uses them, Strata Files asks before
moving the shortcut. If that assignment changes while the sheet is open, choose the keys again.
The Keyboard Shortcuts window lists actions that have keys.

Use **Customize Toolbar** to add an individual action or the **Custom Actions** menu. File menu commands,
keys and toolbar buttons use the focused file view’s selection. Finish editing a name or search field before
using them. Only an explicit context click on empty space can target the enclosing folder.

Renaming or reordering an action keeps its keys and toolbar position. Removing the action clears them
after a successful catalog read. A new action with the same name starts without the old bindings.

### Examples

| Menu item | Show for | File extensions | Run |
| --- | --- | --- | --- |
| Make Contact Sheet | Files | jpg, jpeg, png | The “Contact Sheet” Shortcut |
| Inspect Project | Folders | — | A local executable script |
| Create Windows-Compatible ZIP | Files and Folders | Any | A local ZIP tool |

Right-clicking two selected photos offers **Custom Actions → Make Contact Sheet…**. Adding a PDF to that
selection hides the action. Right-clicking an unselected project folder targets that folder alone and offers
**Inspect Project…**.

The sheet opens in the originating window. It shows the name, chosen and resolved tool paths or Shortcut name
and identifier, the item count and a scrollable numbered list of paths. Line breaks in filenames appear escaped.
**Cancel** is the default whenever the sheet appears.

> This action can read or change files using your permissions. Strata Files can’t undo those changes.

Choose only tools and Shortcuts you trust. They run with your permissions and can affect files outside the selection.

### Sharing a ZIP with Windows

For the archive use case in [#133](https://github.com/cristipufu/strata-files/issues/133), install
[Harmo](https://github.com/novaculite/harmo) separately. Choose **Files and Folders**, **Any** and
**Script or Tool**. Pick the installed `harmo` executable, for example `/opt/homebrew/bin/harmo` on Apple silicon.
In the file picker, press ⇧⌘G to enter a path. You can leave folder backgrounds off.

Selecting a report and a folder passes both to Harmo in one call. Harmo 0.1.2 writes its ZIP beside the first
input, even when the selection spans several folders. It uses NFC names inside the archive.
After a tool update, edit the action and choose the executable again to approve the new version.

The tool controls archive names, excluded files and collision handling. The browser passes the original paths
unchanged. For password protection or one ZIP per selected folder, use Strata Files’ built-in
[Compress with Options…](archive-sandbox.md#creating-a-zip). It has no NFC conversion setting.
An undoable NFC batch rename and preserving name spelling during copies and moves remain separate work.

## Creating and managing actions

The Actions pane lists enabled state, icon, name, scope and target. Provide Add, Edit, Duplicate, Remove and
reordering, including keyboard-accessible Move Up and Move Down controls. Start with an empty list. A duplicate
gets a new ID and starts disabled. Removing a definition leaves its program or Shortcut alone.

| Editor field | Behavior |
| --- | --- |
| Name | Require a unique, trimmed label of 1–64 characters. Reject control characters and case-only duplicates. |
| Icon | Offer a small SF Symbols picker. Preview the selected symbol and name in the header. Fall back to the default for an unknown symbol. |
| Show for | Files, Folders, or Files and Folders. Start with Files. |
| File extensions | Any or Only these. Use a comma-separated field. Hide for Folders. Never interpret an empty “Only these” list as Any. |
| Folder background | An opt-in checkbox for actions that accept folders. Start unchecked. |
| Run | Choose **Script or Tool** or **Shortcut**. Show the exact destination below the picker. |
| Enabled | Disabled actions stay editable and disappear from menus. |

Use a draft until Save. Show validation errors next to the fields and retain unfinished edits. Cancel discards
the draft. Previewing a menu item, browsing a directory and saving settings never run user code.

**Script or Tool.** Use a single-file picker. A script needs an interpreter line and execute permission.
Accept an explicitly chosen executable link, as used by Homebrew. Keep its stable path, display the resolved
program and require a regular executable on a local disk. Show how to correct a missing prerequisite. Never
change permissions, clear quarantine, search the current folder for a program, or request elevated privileges.

**Shortcut.** Load the picker only when requested. Run `/usr/bin/shortcuts list --show-identifiers`
off the main thread. Save the selected identifier and display name. Disambiguate duplicate names. A renamed
Shortcut keeps its identity. If it disappears, ask the user to choose again. A new Shortcut with the same name
must never inherit the old binding.

## Menu and selection rules

Keep the native right-click behavior of each view. Clicking a selected item keeps the selection. Clicking an
unselected item selects it first. Use the resulting ordered URLs, including children of expanded List rows and
items in deeper Columns. Preserve explicitly selected parents and children. Never enumerate a selected directory.

Place one **Custom Actions** submenu after the open and share commands, before file operations. In the folder
background menu, place it with Open in Terminal.
Keep the saved order and end the submenu with **Manage Actions…**. Omit the submenu and its separator when
nothing matches. Leave Open With, Share, Services, built-in shortcuts and their validation intact.

| Context | Rule |
| --- | --- |
| Files | Match regular files by their actual names, even when extensions are hidden in the view. |
| Folders | Match plain directories. A dot in a folder name has no special meaning. |
| Files and Folders | Apply the extension filter to files only. A folder plus a matching file qualifies. A folder plus a nonmatching file fails. |
| Folder background | Require an actual background click, an empty selection and an opted-in action. Pass the loaded folder of the clicked pane or column once. Exclude results, Disk Usage, virtual folders and incomplete or failed listings. |
| Search results and Disk Usage tiles | Accept concrete local items, including files with different parents. A heading, aggregate tile or result container supplies no input. |
| Unsupported inputs | Refuse the whole selection for Trash, volume roots, packages, aliases, symbolic links, special files, online-only items, archive contents, server or container copies, and private staging paths. |

Never download or extract anything to make an action qualify. The executable link rule applies only to the
program chosen in Settings. A selected link in the browser still disqualifies the selection.

Normalize extension tokens on Save. Trim whitespace, allow one leading dot, fold case independently of the
current locale and remove duplicates. Reject blanks, wildcards, separators and embedded dots. Allow up to 32
characters per extension and 1,024 UTF-8 bytes for the list. A saved filter must still fit when reopened.
Match the final suffix of `FileEntry.name`. Thus `PHOTO.JPG` matches `jpg`, `backup.tar.gz` matches `gz`, and `.env`,
`README` and `report.` qualify only for Any. Keep path spelling and case intact when passing arguments.

## Wiring it into the browser

1. **Capture once.** In [`makeContextMenu`](../Sources/Strata/Browser/BrowserViewController+Menus.swift),
   capture the existing `SelectionTarget`, the pane’s `currentSelectionDecision()`, the clicked folder for a
   background request and the current actions snapshot. Carry an explicit item or background hit from the view.
   An item that vanished during hit testing must never become a background click.
2. **Match without I/O.** Give [`BrowserContextMenu`](../Sources/Strata/Browser/BrowserContextMenu.swift) the
   matching menu items through an injected builder. A pure matcher uses the cached definitions, selection facts
   and the window’s `CopyProviders`. Check individual URLs with `ReadOnlyCopies` and Trash rules, including mixed
   results. Exclude `copies.promisedDrops.root` explicitly. Menu construction and validation use only cached facts.
3. **Bind by identity.** Each `NSMenuItem` targets its originating browser. Put the captured request, action UUID
   and catalog revision in `representedObject`. Use one selector for dynamic items. Keep the fixed command catalog
   and shortcut overrides independent of user labels and row positions. Share the same eligibility check between
   `validateMenuItem` and dispatch.
4. **Verify uncertain entries.** Index hits can have `isListed == false`. Use the lazy submenu lifetime of
   [`OpenWithMenu`](../Sources/Strata/Browser/OpenWithMenu.swift) to verify missing facts off the main thread.
   Keep candidates disabled while checking. Cancel outstanding lookups on close, replacement or a catalog
   edit. An open submenu disables old commands as soon as editing starts. Carry the verified file and parent
   identities into dispatch. Never treat missing metadata as proof of a regular file.

The limits are 64 saved actions and 256 selected paths. Bound work before scanning a large selection.
When the selection exceeds the limit, explain it in a disabled item. Never take the first 256. Keep these limits
in one policy and test the boundaries.

## From a click to a running job

The pane owns a single pending request until handoff. A new request cancels its predecessor. Keep the browser
and window weak. Dismissing a menu cancels menu lookups only, so the chosen action can finish dispatching.

1. Validate the originating pane, visit, mode, selection revision, ordered URLs and action revision. Recheck
   after each suspension and sheet callback. Navigating away and back, changing selection and restoring it,
   editing the action or closing the pane invalidates the request. Moving focus alone never redirects it.
2. On a worker, check every path against the current filesystem and provider state. Refuse missing items,
   redirected parents, unavailable cloud data and changed kinds. Use `ChosenFile(url, resolveParent: false)`
   to capture each item and parent as `FileIdentity` values. Check the listing’s file number and creation
   time when available. Close descriptors as each check finishes.
   Validate the target program or Shortcut too. Only a complete, verified set reaches the review sheet.
3. Recheck all identities and the action binding off the main thread after **Run**, or immediately if confirmation
   was off when the menu was built and remains off. Compare the action UUID, catalog revision, target,
   ordered path bytes, items and parents before offering **Run** if confirmation is back on at handoff. Two hard links
   can share an identity while naming different entries. Read the stored revision again after checking the files.
   If any check fails, launch nothing and explain which item or action needs review. A closed window or missing
   presenter cancels. Consume the approved request once, even if a callback reenters the browser.
4. Hand the immutable invocation to the originating `TransferQueue`. From this point the queue owns it.
   Navigation, changing tabs and closing the pane cannot redirect or restart the job.

Approval applies to the items observed at preflight. A path alone cannot establish what occupied it before
the first identity read. There is also a race between the final check and an external program opening a path.
Passing paths gives the program ordinary user access. It can act beyond the selection. The review sheet must
make that boundary clear.

## Invocation contract

Run once in the selection order supplied by the view. Pass each absolute path as a separate argument. Preserve
the original UTF-8 bytes, including decomposed characters, spaces, quotes, newlines and leading dashes in names.
Use [`FilePathKey`](../Sources/Strata/Support/FilePathKey.swift) for byte-exact path comparisons. Build arguments
from the captured URLs. Never join paths, interpolate a command string, invoke a shell to parse it or pass data
through the clipboard. Reject remote hosts and ambiguous file URLs, including encoded path separators.
Ordinary filenames containing a literal percent sign, question mark or number sign still work.

| Target | Executable | Argument array |
| --- | --- | --- |
| Script or Tool | The verified executable resolved from the chosen path | `[path1, path2, …]` |
| Shortcut | `/usr/bin/shortcuts` | `["run", shortcutID, "--input-path", path1, path2, …]` |

For example, selecting `/Photos/A & B.jpg` and `/Photos/Front view.png` sends exactly two arguments to a
script. For Shortcuts, [Apple’s input-path option](https://support.apple.com/guide/shortcuts-mac/run-shortcuts-from-the-command-line-apd455c82f02/mac)
hands over files as inputs. Run only the chosen identifier. Shortcut contents remain editable in macOS.

[`ProcessRunner`](../Sources/Strata/Archives/ProcessRunner.swift) starts the verified executable directly in
the user’s home directory. Standard input comes from `/dev/null`. The process gets `HOME`, `TMPDIR`,
`LANG`, `LC_ALL` and a system-only `PATH` of `/usr/bin:/bin:/usr/sbin:/sbin`. Scripts that need a Homebrew
interpreter or command can use its absolute path.

Tools can print a result path or warnings even on success. Offer **Details** in Transfers with up to 16 KiB
of plain text per stream. Drain both streams concurrently past that limit, indicate truncation and release
the text when the row is cleared. Discard binary output and Shortcut results. Never open a printed path
automatically. Keep the existing terminate-on-overflow policy for other callers.

Reject argument lists over 128 KiB before launch and handle `E2BIG` as a request to select fewer items.
Never split, retry or reissue the command automatically. Report missing tools, permission failures, nonzero
exits, timeouts and cancellation distinctly. Keep selected paths and program output out of persistent logs.

## Ownership and persistence

- **Boundaries.** [`StrataActions`](../Sources/Strata/Actions) owns definitions, selection rules, target
  verification, approval and process execution. It depends only on the file and process libraries.
  The browser presents the decision and the queue tracks approved work. Icons, localized scope labels,
  native menus, editors and review sheets stay in the interface.
- **Definitions.** A `CustomActionStore` owns the ordered definitions and publishes immutable snapshots after
  successful saves. Store a versioned, authenticated `custom-actions.sealed` through the injected
  `SecureStorage.Context` under `~/Library/Application Support/dev.strata.app/`. Include each UUID, label,
  symbol, enabled state, scope, extension rule, background opt-in and typed target. Keep scripts, input paths
  and run output out of the catalog.
- **Trust.** Record the resolved program path and a streaming SHA-256 digest when the user chooses the tool.
  Resolve the saved link and verify both again off the main thread before running. An upgrade or changed link
  requires explicit review. Editing the label cannot approve a new program. Never discover code in browsed folders.
- **Recovery.** An absent catalog starts empty. A locked, damaged or newer catalog stays untouched and offers no actions.
  Require complete UUIDs for every action, catalog revision and Shortcut, including identifiers returned by macOS.
  Show the error in Settings and allow retry. Serialize writes and reject a save over a newer revision.
- **Composition.** [`BrowserServices`](../Sources/Strata/Browser/BrowserServices.swift) owns startup loading and
  supplies its store to `SettingsWindowController`. The store finishes confirmed list edits even if Settings
  closes. The editor can inspect targets but has no runner. At handoff the browser passes its runner to the
  job. Isolated environments use
  private stores and recording fakes. The searchable `SettingID.customActions` lets the command palette open
  the Actions pane without running anything.

## Transfers and cancellation

`CustomActionJob` is a [`ListedJob`](../Sources/Strata/Queue/QueueJob.swift) in `StrataQueue`.
Install the cancellable task before notifying observers. Show the name, item
count, indeterminate progress, Details and Stop. Offer no Pause, Retry, Undo or History entry.

Jobs expose an optional reveal destination. Ordinary transfers keep their destinations. An action supplies
none, so the panel, toolbar and window callbacks skip destination lookup and Reveal.

The timeout is five minutes. Stop and Quit use the existing process-group cancellation. The quit message
warns when an action is active. Stopping a runner cannot reverse earlier changes or guarantee that another
process has stopped work for a Shortcut. Release callbacks on every terminal path. Let watchers pick up changes
even after failure. A completion asks the originating pane to refresh only while the same results view is
still visible. The pane discards an earlier folder scan or rechecks duplicate groups, keeping the current
selection and focus.

## Verification and scope

Existing installations require no migration. Inline script editing, imported actions and per-item runs
are outside this version’s scope.

| Headless checks | Required evidence |
| --- | --- |
| Rules and storage | Exercise every row above, count and byte limits, missing keys, unknown versions, duplicate IDs, failed saves, reopen and two independent environments. |
| Native menus | Test both panes, expanded List rows, Icons, deeper Columns, Gallery, Disk Usage and results. Cover right-click inside and outside a selection, folder background opt-in, empty menus, ordering, Services and Open With. |
| Keyboard and toolbar | Check focus, shortcut conflicts, renamed and removed commands, independent windows, toolbar customization, recorder teardown and policy changes while menus are open. |
| Stale requests | Hold lookups and confirmations. Change the selection and restore it, navigate away and back, replace the item, parent or executable, change the definition, close the pane and deliver replies in both orders. Assert zero launches. |
| Argument handling | A recording fixture receives spaces, quotes, NFD and NFC names, newlines and shell punctuation. Assert one call, exact ordered bytes and unchanged neighbors. Fake the Shortcuts catalog and runner. |
| Tool updates | Test a valid executable link, a broken link, a replacement at the same path and an upgrade. Require fresh approval when the target changes. |
| Job lifetime | Cover cancellation before launch, Stop from the first notification, output floods, timeout, partial failure, window closure, quit and late completion. Assert one terminal state and no replay after restart. |

The [destructive-action map](destructive-actions.md#custom-actions) points to the implementation and suites.
`python3 scripts/mutate.py 'Custom action'` checks that the tests catch partial matching, stale dispatch,
argument joining and other regressions. Run it on a clean commit, separately from any other test run.

Manual release checks include keyboard navigation, VoiceOver labels, long names and both appearances on
macOS 26 and 27. Use a disposable folder and a purpose-built Shortcut that records only its test inputs.
