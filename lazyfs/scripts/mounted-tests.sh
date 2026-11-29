#!/usr/bin/env bash
set -eu

lazyfs=$1
config=$2
shift 2

mount_dir=$(realpath -m -- "${LAZYFS_TEST_MOUNT_DIR:-$TEST_TMPDIR/mnt}")
root_dir=$(realpath -m -- "${LAZYFS_TEST_ROOT_DIR:-$TEST_TMPDIR/root}")
if [[ "$mount_dir/" == "$root_dir/"* || "$root_dir/" == "$mount_dir/"* ]]; then
	echo "Mount and backing directories must be separate, non-nested paths." >&2
	exit 1
fi
export LAZYFS_TEST_FIFO="$TEST_TMPDIR/faults.fifo"
mkdir -p "$mount_dir" "$root_dir"
for dir in "$mount_dir" "$root_dir"; do
	if mountpoint -q "$dir" || [[ -n $(ls -A -- "$dir") ]]; then
		echo "Test directory must be empty and unmounted: $dir" >&2
		exit 1
	fi
done

sed -e "s|^fifo_path=.*|fifo_path=\"$LAZYFS_TEST_FIFO\"|" \
	-e 's/^log_all_operations=.*/log_all_operations=true/' \
	-e "s|^logfile=.*|logfile=\"$TEST_TMPDIR/operations.log\"|" \
	-e 's/^custom_size=.*/custom_size="1mb"/' "$config" >"$TEST_TMPDIR/test.toml"
for phase in before during after; do
	printf '\n[[injection]]\ntype="fsync-eio"\nfile="%s/%s"\ntiming="%s"\noccurrence=2\n' \
		"$root_dir" "$phase" "$phase" >>"$TEST_TMPDIR/test.toml"
done
for rule in "reader read EIO" "writer write ENOSPC" "concurrent write EIO"; do
	read -r file op error <<<"$rule"
	printf '\n[[injection]]\ntype="io-error"\nfile="%s/%s"\nop="%s"\nerrno="%s"\noccurrence=2\n' \
		"$root_dir" "$file" "$op" "$error" >>"$TEST_TMPDIR/test.toml"
done
printf 'read me' >"$root_dir/reader"
"$lazyfs" "$mount_dir" --config-path "$TEST_TMPDIR/test.toml" \
	-o modules=subdir -o "subdir=$root_dir"
trap 'fusermount3 -u "$mount_dir"' EXIT
findmnt -rn -M "$mount_dir" -t fuse.lazyfs >/dev/null

for test in "$@"; do
	"$test" "$mount_dir"
done

python3 - "$mount_dir" "$root_dir" <<'PY'
import errno
import fcntl
import mmap
import os
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

mount, root = map(Path, sys.argv[1:])

def expect_error(operation, expected):
    try:
        operation()
    except OSError as error:
        assert error.errno == expected, error
    else:
        raise AssertionError(f"expected errno {expected}")

reader = mount / "reader"
with reader.open("rb", buffering=0) as f:
    # Set O_DIRECT after FUSE_OPEN so the backing descriptor stays buffered.
    flags = fcntl.fcntl(f, fcntl.F_GETFL)
    fcntl.fcntl(f, fcntl.F_SETFL, flags | os.O_DIRECT)
    with mmap.mmap(-1, 4096) as buffer:
        def read_one():
            return os.preadv(f.fileno(), [buffer], 0)
        assert read_one() == 7
        expect_error(read_one, errno.EIO)
        assert read_one() == 7 and buffer[:7] == b"read me"
reader.unlink()

with (mount / "writer").open("w+b", buffering=0) as f:
    os.ftruncate(f.fileno(), 8192)
    assert os.pwrite(f.fileno(), b"A", 8192) == 1
    expect_error(lambda: os.pwrite(f.fileno(), b"B", 8192), errno.ENOSPC)
    assert os.pread(f.fileno(), 1, 8192) == b"A"
    assert os.pwrite(f.fileno(), b"C", 8192) == 1
    os.fsync(f.fileno())
assert (root / "writer").read_bytes() == bytes(8192) + b"C"
(mount / "writer").unlink()

with (mount / "concurrent").open("wb", buffering=0) as f:
    def write_one(index):
        try:
            return os.pwrite(f.fileno(), b"X", 0)
        except OSError as error:
            return -error.errno
    with ThreadPoolExecutor(max_workers=8) as pool:
        assert sorted(pool.map(write_one, range(8))) == [-errno.EIO] + [1] * 7
(mount / "concurrent").unlink()

old = b"A" * 8192
new = b"B" * 8192
for phase, expected in [("before", old), ("during", new[:4096] + old[4096:]), ("after", new)]:
    with (mount / phase).open("w+b", buffering=0) as f:
        f.write(old)
        os.fsync(f.fileno())
        f.seek(0)
        f.write(new)
        try:
            os.fdatasync(f.fileno())
        except OSError as error:
            assert error.errno == errno.EIO, error
        else:
            raise AssertionError(f"{phase}: expected EIO")
        assert (root / phase).read_bytes() == expected, phase
        if phase != "after":
            os.fsync(f.fileno())
            assert (root / phase).read_bytes() == new, phase
PY

test "$(grep -Fc "[lazyfs.ops]: lfs_write(path=$root_dir/writer,size=1,off=8192)" "$TEST_TMPDIR/operations.log")" -eq 3
test "$(grep -Fc "[lazyfs.ops]: lfs_read(path=$root_dir/reader," "$TEST_TMPDIR/operations.log")" -eq 3

fusermount3 -u "$mount_dir"
printf '\n[[injection]]\ntype="torn-op"\nfile="%s/torn"\noccurrence=1\nparts=2\npersist=[1]\n' \
	"$root_dir" >>"$TEST_TMPDIR/test.toml"
"$lazyfs" "$mount_dir" --config-path "$TEST_TMPDIR/test.toml" \
	-o modules=subdir -o "subdir=$root_dir"
python3 - "$mount_dir" "$root_dir" <<'PY'
import errno
import os
import sys
from pathlib import Path

mount, root = map(Path, sys.argv[1:])
for phase in ["before", "during", "after"]:
    path = mount / phase
    assert path.read_bytes() == b"B" * 8192, phase
    path.unlink()

# The daemon crashes after persisting the first half of the caller's sparse write.
with (mount / "torn").open("wb", buffering=0) as f:
    try:
        os.pwrite(f.fileno(), b"ABCD", 8192)
    except OSError as error:
        assert error.errno in (errno.ECONNABORTED, errno.ENOTCONN, errno.EIO), error
    else:
        raise AssertionError("torn-op did not interrupt the first write")
assert (root / "torn").read_bytes() == bytes(8192) + b"AB"
(root / "torn").unlink()
PY
