#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Cliff Wu <z800201002005@gmail.com>
#
# Build the LD_PRELOAD shim that works around the missing MAP_32BIT flag when
# x86_64 dex2oat runs under aarch64 emulation. See dex2oat_shim.c for details.
#
# Must be run inside the x86_64 build container so the resulting .so is the
# right arch. enable.sh invokes this automatically when needed.

set -e

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$DIR/dex2oat_shim.c"
OUT="$DIR/libdex2oat_shim.so"

if [ ! -f "$SRC" ]; then
  echo "dex2oat-shim: missing source $SRC" >&2
  exit 1
fi

# Always rebuild with $CC. The .so must match the compiler that will load it
# into dex2oat, so we never trust a cached artifact: an mtime check would keep a
# stale .so built for a different arch (e.g. an arm64 .so left by an earlier
# bare-host run) even with the source unchanged. Compiling this one small file
# costs ~100 ms.
echo "dex2oat-shim: compiling $SRC -> $OUT" >&2
"${CC:-gcc}" -shared -fPIC -O2 -o "$OUT" "$SRC" -ldl -lpthread

echo "$OUT"
