#!/usr/bin/env python3
import os
import select
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path


def check_order(base, timeout_ms, release):
    base.mkdir()
    mount, root = base / "mnt", base / "root"
    mount.mkdir()
    root.mkdir()
    command, events = base / "commands", base / "events"
    os.mkfifo(events)
    config = base / "config.toml"
    config.write_text(f'''
[faults]
fifo_path = "{command}"
fifo_path_completed = "{events}"
[cache.simple]
custom_size = "1mb"
blocks_per_page = 1
[[injection]]
type = "hold-write"
file = "{root}/a"
timeout_ms = {timeout_ms}
''')
    with os.fdopen(
        os.open(events, os.O_RDWR | os.O_NONBLOCK), "rb", buffering=0
    ) as notify:
        subprocess.run(
            [
                sys.argv[1],
                str(mount),
                "--config-path",
                str(config),
                "-o",
                "modules=subdir",
                "-o",
                f"subdir={root}",
            ],
            check=True,
        )
        try:
            with (
                (mount / "a").open("wb", buffering=0) as a,
                ThreadPoolExecutor(1) as pool,
            ):
                started = time.monotonic()
                first = pool.submit(os.pwrite, a.fileno(), b"A", 0)
                assert select.select([notify], [], [], 5)[0], (
                    "no held-write notification"
                )
                assert notify.read(64) == b"held::write\n"
                if release:
                    with (mount / "b").open("wb", buffering=0) as b:
                        assert os.pwrite(b.fileno(), b"B", 0) == 1
                        os.fsync(b.fileno())
                    assert (root / "b").read_bytes() == b"B"
                    assert (root / "a").read_bytes() == b""
                    assert not first.done(), "A replied before B"
                    with command.open("wb", buffering=0) as fifo:
                        fifo.write(b"lazyfs::release-write\n")
                    assert first.result(timeout=2) == 1
                else:
                    assert first.result(timeout=3) == 1
                    assert time.monotonic() - started >= timeout_ms / 1000
                os.fsync(a.fileno())
                assert (root / "a").read_bytes() == b"A"
                assert os.pwrite(a.fileno(), b"C", 0) == 1
                assert not select.select([notify], [], [], 0)[0], "rule fired twice"
        finally:
            subprocess.run(["fusermount3", "-u", str(mount)], check=True)


tmp = Path(os.environ["TEST_TMPDIR"])
check_order(tmp / "release", 10000, True)
check_order(tmp / "timeout", 250, False)
