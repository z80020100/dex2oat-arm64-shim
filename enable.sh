#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Cliff Wu <z800201002005@gmail.com>
#
# One-shot integrator for dex2oat-arm64-shim.
#
# Drop this folder at your AOSP tree root, then call this script ONCE, after
# `lunch`, before your main build:
#
#     source build/envsetup.sh
#     lunch <your-target>
#     ./dex2oat-arm64-shim/enable.sh
#     ...                      # your normal build; dexpreopt now works
#
# It is SAFE TO ALWAYS CALL. It probes whether the kernel/emulator honors the
# x86_64-only MAP_32BIT mmap flag on this host:
#
#   * native x86_64            -> flag works  -> does nothing, exits 0
#   * x86_64 under arm64 emu   -> flag ignored -> compiles the shim, builds the
#     (Rosetta/QEMU/Box64/FEX)                    host dex2oat binaries, and
#                                                 wraps them with LD_PRELOAD
#
# No AOSP source is modified -- only files under the host tool bin dir
# ($OUT_DIR/soong/host/.../bin, or out/host/.../bin on newer AOSP) are touched.
# Requires a C compiler ($CC, default gcc) in the build environment.
#
# Overrides:
#   DEX2OAT_SHIM_DISABLE=1  skip wrapping entirely (dex2oat may crash under emu)
#   DEX2OAT_SHIM_FORCE=1    wrap even if the probe thinks the host is native
#   DEX2OAT_SHIM_DEBUG=1    verbose shim logging at dexpreopt time (read by the
#                           .so; export it before your main build to see it)

set -euo pipefail
shopt -s nullglob

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
say() { printf 'dex2oat-shim: %s\n' "$*" >&2; }

# --- 0. explicit disable -----------------------------------------------------
case "${DEX2OAT_SHIM_DISABLE:-}" in
  1 | true | yes)
    say "DEX2OAT_SHIM_DISABLE set -- not wrapping dex2oat."
    exit 0
    ;;
esac

# --- 1. must run after lunch -------------------------------------------------
: "${ANDROID_BUILD_TOP:?run this AFTER 'source build/envsetup.sh && lunch <target>'}"

# --- 2. need a C compiler ----------------------------------------------------
export CC="${CC:-gcc}"
command -v "$CC" >/dev/null 2>&1 || {
  say "ERROR: C compiler '$CC' not found in PATH."
  say "       Run enable.sh INSIDE your x86_64 build container."
  exit 1
}

# --- 2b. the shim must match dex2oat's x86_64 ABI ----------------------------
# The host dex2oat binaries are always x86_64 (out/soong/host/linux-x86). If the
# compiler here targets something else we are NOT in the x86_64 build container;
# building an arm64 .so and LD_PRELOAD'ing it into x86_64 dex2oat would break the
# binary. Fail loudly rather than produce a mismatched shim.
machine="$("$CC" -dumpmachine 2>/dev/null || true)"
case "$machine" in
  x86_64* | amd64*) ;; # correct: x86_64 toolchain
  "") ;;               # unknown compiler; let the probe decide
  *)
    say "ERROR: compiler '$CC' targets '$machine', not x86_64."
    say "       Run enable.sh INSIDE your x86_64 build container so the shim"
    say "       matches the emulated x86_64 dex2oat binaries."
    exit 1
    ;;
esac

# --- 3. self-detect: is MAP_32BIT honored on this host? ----------------------
# Returns 0 (true, "shim needed") when a MAP_32BIT request lands above 4 GB --
# i.e. the flag was silently dropped, which is exactly what crashes dex2oat.
# A native x86_64 host honors the flag (mapping < 4 GB) -> returns non-zero.
# Anything ambiguous (compile/run/mmap failure) is treated as "needed": a
# false wrap on a native host is harmless (the shim only relocates mappings
# that land high), whereas a false skip on an emulated host aborts dexpreopt.
need_shim() {
  case "${DEX2OAT_SHIM_FORCE:-}" in
    1 | true | yes) return 0 ;;
  esac
  local tmpd probe_c probe_bin probe_err ec line
  tmpd="$(mktemp -d)"
  probe_c="$tmpd/map32_probe.c"
  probe_bin="$tmpd/map32_probe"
  probe_err="$tmpd/map32_probe.err"
  cat >"$probe_c" <<'PROBE'
#include <sys/mman.h>
#include <stdint.h>
#include <stddef.h> /* for NULL */
#ifndef MAP_32BIT
#define MAP_32BIT 0x40
#endif
int main(void) {
    void *p = mmap(NULL, 0x1000, PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANONYMOUS | MAP_32BIT, -1, 0);
    if (p == MAP_FAILED) return 1;              /* ambiguous -> assume needed */
    int high = (uintptr_t)p > 0xFFFFFFFFu;
    munmap(p, 0x1000);
    return high ? 1 : 0;                        /* 1 = flag ignored -> need shim */
}
PROBE
  ec=0 # default: shim needed (probe says ignored, or the probe failed to build)
  if "$CC" -O0 -o "$probe_bin" "$probe_c" 2>"$probe_err"; then
    # probe exit 0 = MAP_32BIT honored (native) -> not needed;
    # non-zero = ignored (emulated) -> needed
    if "$probe_bin"; then
      say "probe ran: MAP_32BIT honored (mapped below 4GB)."
      ec=1
    else
      say "probe ran: MAP_32BIT ignored (mapped above 4GB)."
    fi
  else
    say "WARN: MAP_32BIT probe failed to compile; assuming the shim IS needed."
    while IFS= read -r line; do say "  $line"; done <"$probe_err"
  fi
  rm -rf "$tmpd"
  return "$ec"
}

if ! need_shim; then
  say "MAP_32BIT is honored here (native x86_64) -- nothing to do."
  exit 0
fi
say "MAP_32BIT is ignored here (emulated x86_64 on arm64) -- enabling shim."

# --- 4. compile the shim (.so path comes back on stdout) ---------------------
SHIM_SO="$("$DIR/build.sh")"
[ -f "$SHIM_SO" ] || {
  say "ERROR: build.sh did not produce a .so (got '$SHIM_SO')."
  exit 1
}

# --- 5. build the host dex2oat binaries --------------------------------------
# Equivalent of `m dex2oat dex2oatd`, but `m` is a non-exported shell function
# from envsetup.sh and does not exist in this child process, so call soong_ui
# the same way `m` does.
say "building host dex2oat (soong_ui) ..."
(cd "$ANDROID_BUILD_TOP" &&
  build/soong/soong_ui.bash --build-mode --all-modules --dir="$ANDROID_BUILD_TOP" \
    dex2oat dex2oatd)

# --- 6. wrap each host dex2oat binary ----------------------------------------
BIN_DIR="${OUT_DIR:-out}/soong/host/linux-x86/bin"
case "$BIN_DIR" in /*) ;; *) BIN_DIR="$ANDROID_BUILD_TOP/$BIN_DIR" ;; esac
if [ ! -d "$BIN_DIR" ]; then
  # Newer AOSP (e.g. Android 15) installs host tools directly under out/host instead
  # of out/soong/host -- fall back without disturbing the original path.
  BIN_DIR="${OUT_DIR:-out}/host/linux-x86/bin"
  case "$BIN_DIR" in /*) ;; *) BIN_DIR="$ANDROID_BUILD_TOP/$BIN_DIR" ;; esac
fi
[ -d "$BIN_DIR" ] || {
  say "ERROR: host bin dir not found: $BIN_DIR"
  exit 1
}

# write_wrapper <path> -- install a shell wrapper that execs the real binary
# with LD_PRELOAD set to the shim. readlink -f resolves the invoked path first,
# so a preferred-arch symlink (dex2oat -> dex2oat64) still finds dex2oat64.real.
# $0 and $@ are literal here -- they expand when the wrapper runs, not now.
write_wrapper() {
  # shellcheck disable=SC2016
  printf '#!/bin/bash\nexec env LD_PRELOAD=%s "$(readlink -f "$0").real" "$@"\n' \
    "$SHIM_SO" >"$1"
  chmod +x "$1"
}

wrapped=0
active=0
for f in "$BIN_DIR"/dex2oat*; do
  [ -f "$f" ] || continue
  case "$f" in *.real) continue ;; esac
  [ ! -L "$f" ] || continue # skip preferred-arch symlinks (dex2oat -> dex2oat64)
  active=$((active + 1))
  if head -c2 "$f" | grep -q '^#!'; then
    # Already a wrapper. Keep it as-is if it points at the current shim;
    # otherwise re-point below (leaving the .real binary untouched). The
    # trailing space anchors the match so /a/b does not match a /a/bc path.
    if grep -qF "LD_PRELOAD=$SHIM_SO " "$f"; then
      continue
    fi
    msg="re-pointed ${f##*/} -> $SHIM_SO"
  else
    mv "$f" "$f.real"
    msg="wrapped ${f##*/}"
  fi
  write_wrapper "$f"
  wrapped=$((wrapped + 1))
  say "$msg"
done

if [ "$active" -eq 0 ]; then
  say "ERROR: no dex2oat* binaries in $BIN_DIR -- the soong build must have failed."
  say "       Refusing to continue: dexpreopt would run unwrapped and crash."
  exit 1
fi

say "done -- $wrapped newly wrapped, $active dex2oat binaries now LD_PRELOAD $SHIM_SO"
