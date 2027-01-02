#!/usr/bin/env python3
"""Measure index bookkeeping on synthetic data, without reading the user's files or stores."""
import argparse
import os
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent
STORE_SOURCES = tuple(f"Sources/Strata/Index/{name}.swift" for name in (
    "IndexStore", "IndexSizes", "IndexRanks", "IndexColumn", "IndexByteColumn", "IndexNameCache", "IndexTopology",
    "IndexCompaction", "IndexFolderKind", "IndexFolderListing",
)) + ("Sources/Strata/Support/PathSpelling.swift",)


def source_at(path, revision):
    if revision:
        return subprocess.check_output(["git", "show", f"{revision}:{path}"], cwd=ROOT, text=True)
    return (ROOT / path).read_text()


def storage_commit_hook(revision):
    """The v10 store's commit hook lived beside the database writer. Compile the original method alone."""
    source = source_at("Sources/Strata/Index/IndexPersistence.swift", revision)
    hook = re.search(r"^    mutating func clearCommittedBlocks\(\) \{.*?^    \}$", source, re.MULTILINE | re.DOTALL)
    if hook is None:
        raise RuntimeError(f"No standalone storage commit hook found in {revision}")
    return "nonisolated extension IndexStore.Storage {\n" + hook.group() + "\n}\n"


def store_inputs(scratch, revision):
    """Use each revision's own store and columns with the same arithmetic and timing harness."""
    scratch.mkdir()
    if revision:
        available = subprocess.check_output(
            ["git", "ls-tree", "-r", "--name-only", revision, "--", *STORE_SOURCES],
            cwd=ROOT, text=True).splitlines()
    else:
        available = STORE_SOURCES
    sources = {Path(path).name: source_at(path, revision) for path in available}
    if revision and "clearCommittedBlocks()" in sources["IndexStore.swift"] and not any(
            "func clearCommittedBlocks()" in source for source in sources.values()):
        sources["StorageCommit.swift"] = storage_commit_hook(revision)
    paths = []
    for name, source in sources.items():
        local = scratch / name
        local.write_text(source.replace("import StrataSupport\n", ""))
        paths.append(str(local))
    if "IndexFolderKind.swift" not in sources:
        paths.extend(["-D", "LEGACY_INDEX_CLASSIFICATION"])
    return paths


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", help="Also measure this git revision before the working tree")
    args = parser.parse_args()
    environment = dict(os.environ)
    environment.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    variants = []
    if args.baseline:
        revision = subprocess.check_output(
            ["git", "rev-parse", "--verify", "--end-of-options", args.baseline + "^{commit}"],
            cwd=ROOT, text=True).strip()
        variants.append(("baseline", revision))
    variants.append(("current", None))
    with tempfile.TemporaryDirectory(prefix="strata-index-maintenance-") as temporary:
        scratch = Path(temporary)
        executables = []
        for label, revision in variants:
            sources = store_inputs(scratch / (label + "-sources"), revision)
            executable = scratch / label
            subprocess.run([
                "xcrun", "swiftc", "-O", "-swift-version", "6", "-parse-as-library", "-package-name", "Strata",
                "-default-isolation", "MainActor", "-enable-upcoming-feature", "NonisolatedNonsendingByDefault",
                "-Xllvm", "-sil-disable-pass=optimize-hop-to-executor", "-module-cache-path", str(scratch / "modules"),
                *sources, "Sources/Strata/Support/Format.swift", "Tests/Benchmarks/IndexMaintenanceBenchmark.swift",
                "-o", str(executable),
            ], cwd=ROOT, env=environment, check=True)
            executables.append((label, executable))
        # Compile both first, then alternate process order between runs.
        for run in range(3):
            for label, executable in executables[::1 if run % 2 == 0 else -1]:
                print(f"variant={label} run={run + 1}", flush=True)
                subprocess.run([str(executable)], cwd=ROOT, env=environment, check=True)


if __name__ == "__main__":
    main()
