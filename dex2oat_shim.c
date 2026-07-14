// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Cliff Wu <z800201002005@gmail.com>
//
// dex2oat_shim.c — force ART/dex2oat's low-4GB mmap below 4 GB, scoped to
// dex2oat only.
//
// When x86_64 dex2oat runs under aarch64 emulation (Rosetta 2 / QEMU / FEX /
// Box64), the kernel ignores x86_64's MAP_32BIT flag, so ART's low-4GB
// allocator gets high addresses and its ObjPtr<T>::Encode() check fires.
//
// This shim:
//   - Intercepts mmap(addr=NULL, flags=MAP_ANONYMOUS, ...) from ART.
//   - If MAP_32BIT is requested, or the normal result is > 4GB, it
//     forcibly places the mapping in the low 4GB by scanning
//     /proc/self/maps for a free gap and using MAP_FIXED_NOREPLACE.
//
// We ONLY redirect anonymous mappings — file-backed mmap (loading .so,
// reading .jar/.oat inputs) keeps its native behavior, which is
// important for performance and correctness.
//
// Scoping: the shim is loaded only into dex2oat by enable.sh, which
// replaces out/soong/host/linux-x86/bin/dex2oat* with tiny shell wrappers
// that exec the real binary with LD_PRELOAD=libdex2oat_shim.so. Other
// build tools (soong_ui, ckati, ninja, clang, javac, python, go ...)
// never see LD_PRELOAD — important because any global mmap interception
// deadlocks ckati under Rosetta.
//
// As defense in depth we also gate at constructor time by readlink
// /proc/self/exe: if the basename does not contain "dex2oat", the mmap
// wrapper falls through to libc's real mmap unchanged.

#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#ifndef MAP_32BIT
#define MAP_32BIT 0x40
#endif
#ifndef MAP_FIXED_NOREPLACE
#define MAP_FIXED_NOREPLACE 0x100000
#endif

#define LOW4GB_MIN 0x10000000UL /* 256MB */
#define LOW4GB_MAX 0xFFFFE000UL /* just under 4GB */

static void* (*real_mmap)(void*, size_t, int, int, int, off_t) = NULL;
static pthread_mutex_t g_mutex = PTHREAD_MUTEX_INITIALIZER;
static int g_debug = 0;
static int g_active = 0;              /* only remap for dex2oat */
static uintptr_t g_hint = LOW4GB_MIN; /* rolling bump pointer */

/* Scan /proc/self/maps for a free gap ≥ len bytes at or after 'after'. */
static uintptr_t find_free_gap(size_t len, uintptr_t after) {
  FILE* fp = fopen("/proc/self/maps", "r");
  if (!fp) return 0;

  char line[512];
  uintptr_t prev_end = after;
  uintptr_t result = 0;
  if (prev_end < LOW4GB_MIN) prev_end = LOW4GB_MIN;

  while (fgets(line, sizeof(line), fp)) {
    uintptr_t s = 0, e = 0;
    if (sscanf(line, "%lx-%lx", &s, &e) != 2) continue;
    if (e <= prev_end) continue;
    if (s >= LOW4GB_MAX) break;

    if (s > prev_end) {
      uintptr_t gap = s - prev_end;
      if (gap >= len && prev_end + len <= LOW4GB_MAX) {
        result = prev_end;
        break;
      }
    }
    prev_end = e > prev_end ? e : prev_end;
  }
  if (result == 0 && prev_end + len <= LOW4GB_MAX) {
    result = prev_end;
  }
  fclose(fp);
  if (result) result = (result + 0xFFFFUL) & ~0xFFFFUL; /* 64K align */
  return result;
}

static void __attribute__((constructor)) init_shim(void) {
  real_mmap = (void* (*)(void*, size_t, int, int, int, off_t))dlsym(RTLD_NEXT, "mmap");
  if (getenv("DEX2OAT_SHIM_DEBUG")) g_debug = 1;

  /* Gate: only activate remapping for dex2oat / dex2oatd / dex2oat64 etc.
   * Every other process in the build gets transparent pass-through mmap. */
  char self[4096];
  ssize_t n = readlink("/proc/self/exe", self, sizeof(self) - 1);
  if (n > 0) {
    self[n] = '\0';
    const char* base = strrchr(self, '/');
    base = base ? base + 1 : self;
    if (strstr(base, "dex2oat") != NULL) {
      g_active = 1;
      if (g_debug) {
        fprintf(stderr, "[dex2oat-shim] active for %s pid=%d\n", base, getpid());
      }
    }
  }
}

static void* try_low_alloc(size_t len, int prot, int flags_no_map32, int fd, off_t off) {
  for (int attempt = 0; attempt < 16; ++attempt) {
    pthread_mutex_lock(&g_mutex);
    uintptr_t low = find_free_gap(len, g_hint);
    if (low == 0 && g_hint > LOW4GB_MIN) {
      /* wrap around and try again from the beginning */
      g_hint = LOW4GB_MIN;
      low = find_free_gap(len, g_hint);
    }
    if (low) g_hint = low + ((len + 0xFFFFUL) & ~0xFFFFUL);
    pthread_mutex_unlock(&g_mutex);
    if (low == 0) return MAP_FAILED;

    // The shim's whole purpose is to place a mapping at a computed low
    // address, so this integer-to-pointer cast is intentional.
    // NOLINTNEXTLINE(performance-no-int-to-ptr)
    void* r = real_mmap((void*)low, len, prot, flags_no_map32 | MAP_FIXED_NOREPLACE, fd, off);
    if (r != MAP_FAILED) {
      if (g_debug) {
        fprintf(stderr, "[dex2oat-shim] %s sz=0x%zx -> %p (attempt %d)\n",
                (flags_no_map32 & MAP_ANONYMOUS) ? "anon" : "file", len, r, attempt);
      }
      return r;
    }
    if (errno != EEXIST) return MAP_FAILED;
  }
  return MAP_FAILED;
}

void* mmap(void* addr, size_t len, int prot, int flags, int fd, off_t off) {
  if (!real_mmap) {
    real_mmap = (void* (*)(void*, size_t, int, int, int, off_t))dlsym(RTLD_NEXT, "mmap");
  }

  /* Not dex2oat: pure pass-through. Don't touch anything — the build's
   * Go runtime, ckati, ninja, clang, etc. rely on kernel placement. */
  if (!g_active) {
    return real_mmap(addr, len, prot, flags, fd, off);
  }

  /* Don't touch: already fixed. */
  if (addr != NULL && (flags & (MAP_FIXED | MAP_FIXED_NOREPLACE))) {
    return real_mmap(addr, len, prot, flags, fd, off);
  }
  /* >= 1GB without MAP_32BIT: leave alone — such a huge mapping likely
   * shouldn't be low. MAP_32BIT is a hard low-4GB contract regardless of
   * size — ART's region space reaches ~1GB at -Xmx512m (app/system_server
   * dexpreopt) — and falls through to the want_low placement below. */
  if (len >= 0x40000000UL && (flags & MAP_32BIT) == 0) {
    return real_mmap(addr, len, prot, flags & ~MAP_32BIT, fd, off);
  }

  int want_low = (flags & MAP_32BIT) != 0;
  int flags_clean = flags & ~MAP_32BIT;

  if (want_low) {
    void* r = try_low_alloc(len, prot, flags_clean, fd, off);
    if (r != MAP_FAILED) return r;
    /* Fall through to native mmap; ART check will fail but we tried. */
    if (g_debug) fprintf(stderr, "[dex2oat-shim] FAILED low alloc for 0x%zx\n", len);
    return real_mmap(addr, len, prot, flags_clean, fd, off);
  }

  /* Not an explicit low_4gb request. Do native mmap first, then
   * if the result is above 4GB *and* it's anonymous, relocate. */
  void* r = real_mmap(addr, len, prot, flags_clean, fd, off);
  if (r == MAP_FAILED) return r;

  if ((flags & MAP_ANONYMOUS) && (uintptr_t)r + len > 0x100000000UL && len < 0x10000000UL) {
    /* Result crosses 4GB boundary. Try to relocate to low 4GB. */
    void* low = try_low_alloc(len, prot, flags_clean, fd, off);
    if (low != MAP_FAILED) {
      /* Copy contents (for MAP_ANONYMOUS new page is zero, so no copy needed). */
      int old_munmap = munmap(r, len);
      (void)old_munmap;
      return low;
    }
  }
  return r;
}
