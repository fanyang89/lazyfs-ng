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
	-e 's/^custom_size=.*/custom_size="1mb"/' "$config" >"$TEST_TMPDIR/test.toml"
for phase in before during after; do
	printf '\n[[injection]]\ntype="fsync-eio"\nfile="%s/%s"\ntiming="%s"\noccurrence=2\n' \
		"$root_dir" "$phase" "$phase" >>"$TEST_TMPDIR/test.toml"
done
"$lazyfs" "$mount_dir" --config-path "$TEST_TMPDIR/test.toml" \
	-o modules=subdir -o "subdir=$root_dir"
trap 'fusermount3 -u "$mount_dir"' EXIT
findmnt -rn -M "$mount_dir" -t fuse.lazyfs >/dev/null

for test in "$@"; do
	"$test" "$mount_dir"
done

python3 - "$mount_dir" "$root_dir" <<'PY'
import errno
import os
import sys
from pathlib import Path

mount, root = map(Path, sys.argv[1:])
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

fusermount3 -u "$mount_dir"
"$lazyfs" "$mount_dir" --config-path "$TEST_TMPDIR/test.toml" \
	-o modules=subdir -o "subdir=$root_dir"
python3 - "$mount_dir" <<'PY'
import sys
from pathlib import Path

for phase in ["before", "during", "after"]:
    path = Path(sys.argv[1]) / phase
    assert path.read_bytes() == b"B" * 8192, phase
    path.unlink()
PY
