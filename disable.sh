#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Cliff Wu <z800201002005@gmail.com>
#
# Reverse of enable.sh: restore the original dex2oat host binaries by removing
# the LD_PRELOAD wrappers and moving each dex2oat*.real back into place.
#
#     source build/envsetup.sh
#     lunch <your-target>
#     ./dex2oat-arm64-shim/disable.sh
#
# Safe to run repeatedly and safe when nothing is wrapped (it reports zero). It
# does not delete libdex2oat_shim.so -- only the wrappers under the host tool
# bin dir ($OUT_DIR/soong/host/.../bin, or out/host/.../bin on newer AOSP) are
# touched.

set -euo pipefail
shopt -s nullglob

say() { printf 'dex2oat-shim: %s\n' "$*" >&2; }

# Must run after lunch so OUT_DIR / ANDROID_BUILD_TOP resolve the host bin dir.
: "${ANDROID_BUILD_TOP:?run this AFTER 'source build/envsetup.sh && lunch <target>'}"

BIN_DIR="${OUT_DIR:-out}/soong/host/linux-x86/bin"
case "$BIN_DIR" in /*) ;; *) BIN_DIR="$ANDROID_BUILD_TOP/$BIN_DIR" ;; esac
if [ ! -d "$BIN_DIR" ]; then
  # Newer AOSP (e.g. Android 15) installs host tools directly under out/host instead
  # of out/soong/host -- fall back without disturbing the original path.
  BIN_DIR="${OUT_DIR:-out}/host/linux-x86/bin"
  case "$BIN_DIR" in /*) ;; *) BIN_DIR="$ANDROID_BUILD_TOP/$BIN_DIR" ;; esac
fi
[ -d "$BIN_DIR" ] || {
  say "host bin dir not found: $BIN_DIR -- nothing to unwrap."
  exit 0
}

unwrapped=0
for real in "$BIN_DIR"/dex2oat*.real; do
  [ -f "$real" ] || continue
  f="${real%.real}"
  mv -f "$real" "$f"
  unwrapped=$((unwrapped + 1))
  say "unwrapped ${f##*/}"
done

say "done -- $unwrapped dex2oat binaries restored."
