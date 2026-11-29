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
"$lazyfs" "$mount_dir" --config-path "$TEST_TMPDIR/test.toml" \
	-o modules=subdir -o "subdir=$root_dir"
trap 'fusermount3 -u "$mount_dir"' EXIT
findmnt -rn -M "$mount_dir" -t fuse.lazyfs >/dev/null

for test in "$@"; do
	"$test" "$mount_dir"
done
