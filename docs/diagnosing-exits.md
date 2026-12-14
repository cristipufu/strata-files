# When Strata Files quits unexpectedly

Note the time and time zone, your macOS version, and the version and build in **Strata Files → About Strata Files**. Include
the view, what was selected, whether file indexing was enabled, and whether Strata Files was in the background.

If Terminal says `zsh: killed`, the process received [SIGKILL](https://developer.apple.com/documentation/xcode/sigkill).
The app cannot handle that signal to write a final message. A PDF or sandbox warning just before the exit can help
establish the timing, but the warning alone cannot tell us why the process ended.

## Get recent log entries

Within five minutes of the exit, run this in Terminal. If more time has passed, replace `5m` with a longer interval.

```sh
/usr/bin/log show --last 5m --style compact --predicate '
  (subsystem == "dev.strata.app" AND category IN {"lifecycle", "memory", "pdf-text", "read-workers"}) OR
  (eventType == logEvent AND process IN {"kernel", "launchd", "runningboardd", "amfid", "tccd"} AND
   eventMessage MATCHES[c] ".*(^|[^a-z0-9])strata([^a-z0-9]|$).*" AND
   (eventMessage CONTAINS[c] "kill" OR eventMessage CONTAINS[c] "exit" OR
    eventMessage CONTAINS[c] "terminat" OR eventMessage CONTAINS[c] "invalid page"))'
```

Look for the Strata Files process ID and any exit reason at that time. The app entries cover startup, AppKit shutdown,
system memory pressure, PDF reads that reached a resource limit and read service errors. Older builds may show only macOS entries.
An empty result is possible. Check **Console → Crash Reports** and **Diagnostic Reports** for a matching report
as well. If one exists, include its exception type and termination reason.

## If a crash report mentions the Swift executor

If the crashing thread includes `swift_task_isCurrentExecutor` or `swift_task_isMainExecutor`, an earlier
AppKit exception may help explain the crash. Within five minutes, run this in Terminal. If the crash report names
the process `Strata`, replace `process == "Strata Files"` with `process == "Strata"` before you run it.

```sh
/usr/bin/log show --last 5m --style compact --predicate '
  process == "Strata Files" AND
  (category == "HIExceptions" OR
   (subsystem == "com.apple.AppKit" AND category == "General" AND (messageType == error OR messageType == fault)) OR
   eventMessage CONTAINS[c] "uncaught exception" OR eventMessage CONTAINS[c] "assertion failure")'
```

Match the process ID to the crash report, especially if you launched Strata Files several times. Include the first
exception, its reason and the call stack that follows it, if available. The full crash report can also contain
`SOME_OTHER_THREAD_SWALLOWED_AT_LEAST_ONE_EXCEPTION` on a different thread. That line alone cannot identify
what threw the exception. Note the starting view, sidebar mode, approximate folder size and whether you saw
the first window. Review the log and report for private information before sharing them.

## If you can reproduce it

Quit Strata Files normally first. Launch it from Terminal using the path to your copy. For the older `Strata.app`, use
`/Applications/Strata.app/Contents/MacOS/Strata`. For either version, a Homebrew installation may require
`/Applications/Casks` in place of `/Applications`.

```sh
/usr/bin/time -l "/Applications/Strata Files.app/Contents/MacOS/Strata Files"
```

When Strata Files exits, copy the signal or exit message, maximum resident set size and peak memory footprint. These
measurements cover the app process. A resource limit in a separate PDF worker can skip a document while Strata Files
keeps running.

**Review everything before posting.** Share just the lines around the exit in the
[issue](https://github.com/cristipufu/strata-files/issues). Remove names, paths, document contents and identifiers
such as serial numbers. Keep the time and process ID so the events can be matched. No files are uploaded by these
commands.
