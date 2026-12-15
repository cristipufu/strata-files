#!/usr/bin/env python3
"""Run the real resource loaders and Mermaid renderer using only an app's packaged resources."""
import pathlib
import plistlib
import shutil
import subprocess
import sys
import tempfile

PROBE_TIMEOUT_SECONDS = 45


def check(app, probe, sample, run):
    with tempfile.TemporaryDirectory(prefix="strata-packaged-resources-") as scratch:
        host = pathlib.Path(scratch) / "ResourceCheck.app" / "Contents"
        (host / "MacOS").mkdir(parents=True)
        resources = host / "Resources"
        resources.mkdir()
        for bundle in (app / "Contents" / "Resources").glob("*.bundle"):
            shutil.copytree(bundle, resources / bundle.name)
        executable = host / "MacOS" / "StrataResourceCheck"
        shutil.copy2(probe, executable)
        with (host / "Info.plist").open("wb") as output:
            plistlib.dump({"CFBundleIdentifier": "dev.strata.tests.resources", "CFBundlePackageType": "APPL",
                          "CFBundleExecutable": executable.name}, output)
        return run([str(executable), str(sample.resolve())], capture_output=True, text=True,
                   errors="replace", timeout=PROBE_TIMEOUT_SECONDS, cwd=scratch)


def main(arguments, run):
    if len(arguments) != 3:
        print("Usage: check-app-resources.py APP PROBE SAMPLE", file=sys.stderr)
        return 1
    try:
        app, probe, sample = (pathlib.Path(value).resolve() for value in arguments)
        result = check(app, probe, sample, run)
    except subprocess.TimeoutExpired as error:
        print(f"Packaged resource check timed out after {error.timeout} seconds.", file=sys.stderr)
        return 124
    except OSError as error:
        print(f"Could not run the packaged resource check ({error})", file=sys.stderr)
        return 1
    print(result.stdout, end="")
    print(result.stderr, end="", file=sys.stderr)
    return result.returncode


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:], subprocess.run))
