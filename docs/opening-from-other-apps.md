# Opening from other apps

"Reveal in Finder" from another app, Open With Strata and a folder dropped on the Dock icon show their folder in the
window in front, with a file selected in its folder. Strata has no key window while another app is active, so the
front window is found among its own: the key or main one, else the frontmost visible browser window, else any open one.

With no window open, the new window has two panes if the last window shown had two (read from the last session, which
is kept even with "Reopen windows from last time" off), the second starting at the same folder. Items in several
folders open the first in the window in front and each of the others in a window of its own: in one window they would
only replace one another.

Headless tests open windows through `BrowserWindows` and call `AppDelegate.openFiles` and `revealInStrata`, which
return the task that shows the folders.
