# Opening from other apps

Strata follows the action you chose and keeps the rest of your workspace in place.

| Action | What Strata does |
| --- | --- |
| New Window (⌘N) | Opens a separate window, even when macOS prefers tabs. A two-pane window gives you another two-pane window. Both sides start at the location chosen in Settings. |
| New Tab (⌘T) | Opens a tab in the current pane when “Tabs in each pane” is on, or a native macOS window tab when it’s off. |
| Click the Dock icon | Brings the front browser window back, including a minimized window. With no window open, Strata restores the saved session if enabled or opens the start folder. |
| Open With Strata, drop onto the Dock icon, `strata .` or `strata://open?path=…` | Opens a folder in the active pane. A file or package is selected in its enclosing folder. |
| Reveal in Finder | Selects the item in its enclosing folder, including when the item is itself a folder. A pane already showing that folder takes priority, starting with the active pane. Otherwise Strata uses the active pane. |

The reveal action applies when macOS sends the request to Strata as the default file browser. An app that specifically
asks Finder to do something can still open Finder.

Strata uses the selected tab of each browser window and the visible tab on each side. In Columns, the displayed folder
can be several columns deep. Navigating to a different folder adds a Back step. Revealing items where they already
appear keeps the history and clears a filter that would hide the selection.

Strata groups items by folder in the order you supplied them and selects all the requested siblings together. Each
additional folder that needs a view opens according to the macOS tab preference. Other panes and tabs keep their
locations. With no window open, an external request keeps the last window’s one- or two-pane layout, even with
“Reopen windows from last time” off. Both panes of a new two-pane window start at the requested folder.

A slow disk can’t redirect an open into a different pane. Changing focus leaves the request with its original pane.
Switching its tab, navigating elsewhere, closing the window or issuing a newer request for that pane cancels it.
