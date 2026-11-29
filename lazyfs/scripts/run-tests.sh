#!/usr/bin/env bash
set -eu

args=()
while [[ $# -gt 0 ]]; do
	case $1 in
	-m | --mount.dir) args+=("--test_env=LAZYFS_TEST_MOUNT_DIR=$(realpath -m -- "$2")") ;;
	-r | --root.dir) args+=("--test_env=LAZYFS_TEST_ROOT_DIR=$(realpath -m -- "$2")") ;;
	-h | --help)
		echo "Usage: $0 [-m EMPTY_MOUNT_DIR] [-r EMPTY_ROOT_DIR]"
		exit 0
		;;
	*)
		echo "Unknown option: $1" >&2
		exit 1
		;;
	esac
	shift 2
done

cd "$(dirname "$0")/.."
exec bazel test --nocache_test_results --test_output=errors "${args[@]}" //lazyfs:mounted_tests
