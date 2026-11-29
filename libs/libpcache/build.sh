#!/bin/sh
cd "$(dirname "$0")" || exit 1
exec bazel build //libs/libpcache:pcache
