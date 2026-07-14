# dex2oat-arm64-shim

Lets AOSP's `dex2oat` / dexpreopt run under an **x86_64 emulation layer on an
arm64 build host** so you can keep boot-image compilation **on** instead of
disabling it.

It fixes emulated builds that abort with `Check failed: ref <= 0xFFFFFFFFU`
during `dex2oat`. No AOSP source changes — drop in the folder and call one
script after `lunch`.

## Quick start

Inside your x86_64 build container after `lunch` and before the main build:

```bash
source build/envsetup.sh
lunch <your-target>
./dex2oat-arm64-shim/enable.sh      # compiles the shim and wraps dex2oat
# ... then build as usual (m / make) ...
```

That's the whole integration. `enable.sh` is safe to always call from inside the
container — it probes whether the host needs the shim and does **nothing** on a
native x86_64 host so the same build script works everywhere. It modifies no
AOSP source — it builds the host `dex2oat`, moves each binary aside as
`dex2oat*.real` and installs a wrapper in its place that re-execs the real
binary under `LD_PRELOAD` of the shim.

Requires a C compiler in the container. It refuses to run when that compiler is
not x86_64 so it can never build a mismatched shim.

## Revert

Restore the original `dex2oat` binaries (for example before a native build of
the same tree):

```bash
./dex2oat-arm64-shim/disable.sh
```

`disable.sh` removes each wrapper and moves the `.real` binary back. Safe to
run repeatedly and safe when nothing is wrapped.

## Debugging

Set `DEX2OAT_SHIM_DEBUG=1` before your build to log shim activation and each
low-memory placement to stderr.

## Background

Building AOSP on an arm64 host — an Apple Silicon Mac or an ARM server — runs
the x86_64 build under emulation and boot-image compilation is the step that
breaks. The standard workaround is to set `WITH_DEXPREOPT=false` and accept a
slow first boot while everything JIT-compiles on device. This shim removes that
compromise for the emulated route.

Two routes show up in practice:

- **Native macOS** — `dex2oat` does not run on darwin at all so dexpreopt is
  turned off. An AOSP developer states "Running dex2oat isn't supported on
  Mac."[^mac]
- **x86_64 Linux container under Rosetta** — the route this shim targets.
  `dex2oat` runs but aborts while compiling the boot image so guides again
  disable dexpreopt. A write-up building Android 14 on an M1[^m1] and one on a
  MacBook Pro M3 Max[^m3] both hit the same boot-image failure and build with
  `WITH_DEXPREOPT=false`.

The abort comes from ART's host `dex2oat`. It keeps managed objects in the low
4 GB with `MAP_32BIT` — an x86_64-only mmap flag. Under arm64 emulation the layer
ignores the flag so the mapping lands above 4 GB and ART's `ObjPtr` 32-bit
assumption fails. The shim intercepts `mmap` inside `dex2oat` and forces those
mappings back below 4 GB.

## Compatibility

Only Rosetta 2 is verified. The others run the same x86_64 binaries so the shim
should apply if they ignore `MAP_32BIT` as well — this is untested.

| Emulator                  | Status   |
| ------------------------- | -------- |
| Rosetta 2 (Apple Silicon) | Tested   |
| QEMU                      | Untested |
| Box64                     | Untested |
| FEX                       | Untested |

Android 11 and Android 15 are verified. Nearby releases use the same ART
internals and should behave the same but are untested.

| Tag                | Version    | Status   |
| ------------------ | ---------- | -------- |
| android-11.0.0_r39 | Android 11 | Tested   |
| —                  | Android 12 | Untested |
| —                  | Android 13 | Untested |
| —                  | Android 14 | Untested |
| android-15.0.0_r36 | Android 15 | Tested   |

On Android 12+ ART ships as an updatable Mainline module. If your tree does not
build the host `dex2oat` from source then the `dex2oat dex2oatd` build step in
`enable.sh` may need adjusting. On newer trees where host tools install under
`out/host` instead of `out/soong/host` the scripts fall back automatically.

## See also

- [FEX-Emu — 32-bit syscall woes](https://wiki.fex-emu.com/index.php/Development:32Bit_Syscall_Woes)
  — an x86-on-arm64 emulator's notes on low-memory placement. It documents that
  `MAP_32BIT` is unavailable on AArch64 so the emulator reserves and places low
  mappings with its own allocator.
- [`Neopallium/mmap_lowmem`](https://github.com/Neopallium/mmap_lowmem) — the
  closest existing tool: an `LD_PRELOAD` shim that tunes `MAP_32BIT` placement
  for LuaJIT on native x86_64. Opposite direction — it extends the range where
  the kernel already honors the flag rather than emulating it where the flag is
  ignored.

## License

[Apache-2.0](LICENSE).

[^mac]: [AOSP (master) fails to build on MacOS](https://groups.google.com/g/android-building/c/lGawwN0LQP0)

[^m1]: [Building an Android 14 AOSP emulator on Apple M1](https://medium.com/@d3xter/building-an-android-14-aosp-emulator-on-apple-m1-c9203ff39e2b)

[^m3]: [Build AOSP on a MacBook Pro M3 Max](https://shumxin.github.io/2024/04/05/build-aosp-in-mackbook-pro-m3-max/)
