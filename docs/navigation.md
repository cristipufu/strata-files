# Dual Pane

Choose **View ▸ Dual Pane** (⌘\\) to open a second folder. The two panes start side by side.
Choose **View ▸ Stack Panes Vertically** to put the first pane above the second. Choose it again to return
to side by side. Strata Files remembers the layout for all windows. Each pane keeps its tabs and selection.

Drag the divider to resize the panes. It snaps near the middle. Double-click it to give both panes equal space.
Tab switches focus. **Swap Panes** (⌃⌘\\) trades their positions and keeps the focus with the same folder.
In Compare and Sync, the top folder appears on the left and the bottom folder on the right.

# Pointer navigation

Strata Files uses mouse side buttons 3 and 4 for Back and Forward. They act on the pane under the pointer and give that
pane keyboard focus. Primary, secondary and middle clicks keep their normal behavior. Events stay within the
browser window; the app installs no global event monitor and needs no Accessibility permission for this feature.

Page-swipe gestures use macOS's own swipe tracking and the setting in System Settings. Horizontal scrolling in
Columns and Gallery keeps its existing meaning. Discrete page-swipe events and mouse buttons can still navigate
those views. Swipe directions mirror the window's layout direction.

A fluid swipe captures its pane and navigation revisions. Starting another folder open, changing the location or
view, removing that pane, closing the window, losing key status or cancelling the gesture prevents a late commit.
The gesture commits only once, after AppKit settles the swipe. Editable text keeps its scrolling and editing.

Headless tests send private synthetic mouse events directly to unshown browser windows, never to the system event
queue. They exercise both panes in all five views and control swipe completions to cover stale and cancelled work,
right-to-left layout and teardown. Hardware gesture feel and native animation still need a manual check on a
trackpad or Magic Mouse; these tests do not simulate physical touches.

With “Tabs in each pane” on, ⌘-double-click opens a folder in a new tab next to the current tab in the clicked pane.
The first click changes the selection as usual. The second leaves that selection intact. Files and folders with the
setting off keep their usual double-click behavior. A view still showing rows from a previous folder can't open a tab
for one of those rows.

Headless tests send synthetic clicks to List, Columns and Disk Usage. They call the Icons and Gallery hooks directly
because a real mouse-down on those views enters AppKit's tracking loop.

With “Tabs in each pane” on, drop files directly on a tab to send them to the folder it shows. In Columns this
includes a folder already open to the right of the selection. To pick a subfolder, hold the drag over the tab until
it comes forward, then continue into its file list. The delay follows the spring-loading setting in macOS Pointer
Control. Turning spring loading off still allows direct drops. Dragging a tab itself still moves the tab.

A tab opened by hovering is a preview. After dropping or cancelling, the original tabs and focus return, even in
Dual Pane. Subfolders opened during the preview leave the tab’s own folder and history alone. A temporary “..” row
appears above each subfolder even with hidden files off. Hold the drag there to go back one step or drop there to
send the files to the previous folder. Leave and re-enter the row to go up another step.
