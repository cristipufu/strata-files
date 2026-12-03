"""Line-delimited protocol with one optimized indexer. Keep all report I/O outside its counters."""
import fcntl
import json
import os
from pathlib import Path
import selectors
import subprocess
import time


class Indexer:
    def __init__(self, binary, root, token, surrounding, timeout):
        self.binary, self.root, self.token = binary, root, token
        self.surrounding, self.timeout = surrounding, timeout
        self.pending = bytearray()

    def __enter__(self):
        args = [self.binary, "serve", self.root, self.token, str(self.surrounding)]
        self.process = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
        try:
            self.ready = self.reply()
            counters = self.ready.get("counters", {})
            if not {"writer", "index", "sqlite", "sqlTransactions", "physicalDuringTransactions"} <= counters.keys():
                raise ValueError("The index helper does not support this version of transaction accounting")
            return self
        except BaseException:
            self.close(preserve_failure=True)
            raise

    def reply(self):
        deadline = time.monotonic() + self.timeout
        with selectors.DefaultSelector() as selector:
            selector.register(self.process.stdout, selectors.EVENT_READ)
            while b"\n" not in self.pending:
                if not selector.select(max(0, deadline - time.monotonic())):
                    raise TimeoutError("Timed out waiting for the indexer")
                data = os.read(self.process.stdout.fileno(), 4096)
                if not data:
                    raise RuntimeError("Indexer exited before acknowledging the operation")
                self.pending.extend(data)
                if len(self.pending) > 65536:
                    raise ValueError("Invalid indexer response")
        line, _, self.pending = self.pending.partition(b"\n")
        return json.loads(line)

    def send(self, action, **fields):
        self.process.stdin.write(json.dumps(dict(action=action, **fields)).encode() + b"\n")
        return self.reply()

    def close(self, preserve_failure=False):
        try:
            try:
                self.process.stdin.close()  # EOF ends the helper without another save.
            except BrokenPipeError:
                pass  # The worker may already have exited. Still reap it.
            try:
                status = self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()
                if not preserve_failure:
                    raise RuntimeError("Indexer did not stop on EOF")
            else:
                if status and not preserve_failure:
                    raise RuntimeError(f"Indexer exited with status {status}")
        finally:
            self.process.stdout.close()

    def __exit__(self, kind, value, trace):
        self.close(preserve_failure=kind is not None)


def verify(binary, root, token, minimum, maximum, timeout):
    args = [binary, "verify", root, token, str(minimum), str(maximum)]
    return json.loads(subprocess.check_output(args, timeout=timeout))


def snapshot(root, destination, timeout):
    state = root / "state"
    fd = os.open(state, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        # Both endpoints follow a completed request. Share the index owner's publication lock.
        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        files = list(state.glob("index-v*.sealed"))
        if len(files) != 1 or any(Path(str(files[0]) + ext).exists() for ext in ("-wal", "-shm", "-journal")):
            raise RuntimeError("The diagnostic checkpoint is not a standalone published index")
        subprocess.run(["/bin/cp", "-c", files[0], root / destination / files[0].name], check=True, timeout=timeout)
    finally:
        os.close(fd)


def explain(binary, root, token, timeout):
    return json.loads(subprocess.check_output([binary, "explain", root, token], timeout=timeout))


def optimized_helper(repo: Path, product="StrataIndexWriteBench"):
    env = os.environ.copy()
    env.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    scratch = repo / ".build" / "benchmarks" / "index-writes"
    base = ["swift", "build", "-c", "release", "--scratch-path", str(scratch), "--disable-automatic-resolution", "--jobs", "4"]
    subprocess.run(base + ["--product", product], cwd=repo, env=env, check=True)
    directory = subprocess.check_output(base + ["--show-bin-path"], cwd=repo, env=env, text=True).strip()
    return Path(directory) / product
