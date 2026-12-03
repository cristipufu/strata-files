"""One real filesystem operation per item, in a private fixture created by the runner."""
from __future__ import annotations

from collections import Counter
from dataclasses import dataclass
import hashlib
import os
from pathlib import Path
import stat

OPERATIONS = ("idle", "unchanged-event", "cursor-only", "create", "overwrite", "content-only", "append", "atomic-save", "touch", "rename", "move", "delete", "tree-move")
STAMP = 1_700_000_000


class Payload:
    """Deterministic, incompressible input with bounded memory even for a large overwrite."""
    block_size = 128 * 1024

    def __init__(self, number, size):
        self.seed = f"Strata benchmark {number}/".encode()
        self.size = size
        self.first = self.block(0)

    def block(self, offset):
        return hashlib.shake_256(self.seed + str(offset).encode()).digest(min(self.block_size, self.size - offset))

    def write(self, stream):
        written = 0
        while written < self.size:
            block = self.first if written == 0 else self.block(written)
            if stream.write(block) != len(block):
                raise OSError("Short fixture write")
            written += len(block)
        return written


def file_digest(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(128 * 1024), b""):
            digest.update(block)
    return digest.digest()


@dataclass(frozen=True)
class FileState:
    identity: tuple
    size: int
    modified: int
    digest: bytes | None


def inspect(paths, hash_content):
    result = {}
    for path in paths:
        try:
            info = path.lstat()
        except FileNotFoundError:
            continue
        folder = stat.S_ISDIR(info.st_mode)
        if not folder and not stat.S_ISREG(info.st_mode):
            raise ValueError(f"Unexpected fixture entry at {path.name}")
        identity = (info.st_dev, info.st_ino, getattr(info, "st_birthtime_ns", info.st_birthtime))
        digest = file_digest(path) if hash_content and not folder else None
        result[path] = FileState(identity, 0 if folder else info.st_size, info.st_mtime_ns, digest)
    return result


def changes(before, after):
    """Match identity before spelling, so a move, an overwrite and an atomic replacement stay distinct."""
    counts = Counter()
    removed, added = before.keys() - after.keys(), after.keys() - before.keys()
    destinations = {after[path].identity: path for path in added}
    for path in removed:
        destination = destinations.pop(before[path].identity, None)
        if destination is None:
            counts["delete"] += 1
        else:
            counts["rename" if destination.parent == path.parent else "move"] += 1
    counts["create"] += len(destinations)
    for path in before.keys() & after.keys():
        a, b = before[path], after[path]
        if a.identity != b.identity:
            counts["atomic-save"] += 1
        elif a.size != b.size:
            counts["resize"] += 1
        elif a.digest != b.digest:
            counts["overwrite"] += 1
        elif a.modified != b.modified:
            counts["touch"] += 1
    return +counts


class Workload:
    def __init__(self, base: Path, operation, rounds, batch, payloads, sync, tree_files):
        self.base = base
        self.operation = operation
        self.rounds = rounds
        self.batch = batch
        self.payloads = payloads
        self.sync = sync
        self.tree_files = tree_files
        self.staging = base.parent / "staging"
        for folder in ("left", "right", "surrounding"):
            (base / folder).mkdir()

    def path(self, folder, index, alternate=False):
        suffix = "-new" if alternate else ""
        return self.base / folder / f"benchitem-{index:08}{suffix}"

    def seed(self):
        if self.operation == "tree-move":
            self.staging.mkdir()
            for slot in range(self.batch):
                folder = self.staging / f"benchitem-tree-{slot}"
                folder.mkdir()
                for child in range(self.tree_files):
                    self.write_file(folder / f"benchitem-leaf-{child}", "xb", self.payloads[0], STAMP)
                self.sync_folders([folder])
            self.sync_folders([self.staging])
            return
        if self.operation == "create":
            return
        count = self.batch * self.rounds if self.operation == "delete" else self.batch
        for i in range(count):
            self.write_file(self.path("left", i), "xb", self.payloads[0], STAMP)
        self.sync_folders([self.base / "left"])

    def plan(self, step):
        pairs = []
        for slot in range(self.batch):
            index = step * self.batch + slot if self.operation in ("create", "delete") else slot
            src = self.path("left", index)
            dst = src
            if self.operation == "rename":
                src = self.path("left", index, alternate=bool(step % 2))
                dst = self.path("left", index, alternate=not bool(step % 2))
            if self.operation == "move":
                src, dst = (src, self.path("right", index)) if step % 2 == 0 else (self.path("right", index), src)
            if self.operation == "tree-move":
                name = f"benchitem-tree-{slot}"
                src, dst = self.staging / name, self.base / "left" / name
                if step % 2:
                    src, dst = dst, src
            pairs.append((src, dst))
        return pairs

    def observed_paths(self, pairs):
        paths = {path for pair in pairs for path in pair}
        if self.operation == "tree-move":
            children = {p / f"benchitem-leaf-{child}" for p in paths for child in range(self.tree_files)}
            paths.update(children)
        return paths

    def write_file(self, path, mode, data, stamp):
        with path.open(mode) as stream:
            count = data.write(stream)
            stream.flush()
            os.utime(stream.fileno(), (stamp, stamp))
            if self.sync:
                os.fsync(stream.fileno())
        return count

    def sync_folders(self, folders):
        if self.sync:
            for folder in sorted(set(folders)):
                fd = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
                try:
                    os.fsync(fd)
                finally:
                    os.close(fd)

    def perform(self, pairs, step):
        op = self.operation
        payload = self.payloads[(step + 1) % 2]
        stamp = STAMP + step + 1
        written = 0
        for src, dst in pairs:
            if op in ("create", "overwrite", "content-only", "append"):
                mode = {"create": "xb", "overwrite": "r+b", "content-only": "r+b", "append": "ab"}[op]
                written += self.write_file(dst, mode, payload, STAMP if op == "content-only" else stamp)
            elif op == "atomic-save":
                temporary = dst.with_name("." + dst.name + ".saving")
                written += self.write_file(temporary, "xb", payload, stamp)
                os.replace(temporary, dst)
            elif op in ("rename", "move", "tree-move"):
                if dst.exists():
                    raise ValueError("Unexpected occupied destination")
                src.rename(dst)
            elif op == "delete":
                src.unlink()
            elif op == "touch":
                with src.open("rb") as stream:
                    os.utime(stream.fileno(), (stamp, stamp))
                    if self.sync:
                        os.fsync(stream.fileno())
        folders = {p.parent for pair in pairs for p in pair}
        if op in ("create", "atomic-save", "rename", "move", "delete", "tree-move"):
            self.sync_folders(folders)
        return written, [] if op in ("idle", "cursor-only") else sorted(p.name for p in folders if p.parent == self.base)

    @property
    def hash_content(self):
        # Size proves append. For same-size operations, check actual bytes independently.
        return self.operation in ("overwrite", "content-only", "atomic-save", "unchanged-event", "idle")

    def verify_step(self, before, after, written):
        observed = changes(before, after)
        classification = {"append": "resize", "content-only": "overwrite"}.get(self.operation, self.operation)
        expected = {} if self.operation in ("idle", "unchanged-event", "cursor-only") else {classification: self.batch}
        if self.operation == "tree-move":
            expected = {"move": self.batch * (1 + self.tree_files)}
        if observed != expected:
            raise ValueError(f"{self.operation} changed {dict(observed)}, expected {expected}")
        if self.operation == "content-only" and any(after[p].modified != state.modified for p, state in before.items()):
            raise ValueError("Content-only overwrite changed the indexed timestamp")
        expected_bytes = self.batch * self.payloads[0].size if self.operation in ("create", "overwrite", "content-only", "append", "atomic-save") else 0
        if written != expected_bytes:
            raise ValueError("Observed file payload did not match the operation")
        return dict(observed)
