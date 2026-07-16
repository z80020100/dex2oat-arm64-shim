// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Cliff Wu <z800201002005@gmail.com>
//
// map32_probe.c — detect whether this host honors the x86_64 MAP_32BIT flag.
//
// Ask mmap for a MAP_32BIT region: a native x86_64 host honors the flag and the
// mapping lands below 4 GB (exit 0); under aarch64 emulation the kernel drops
// the flag and the mapping lands high (exit 1). A failed mmap also exits 1.
// enable.sh compiles and runs this to decide whether the dex2oat shim is needed.

#include <stddef.h>
#include <stdint.h>
#include <sys/mman.h>

#ifndef MAP_32BIT
#define MAP_32BIT 0x40
#endif

int main(void) {
  void* p =
      mmap(NULL, 0x1000, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_32BIT, -1, 0);
  if (p == MAP_FAILED) return 1; /* ambiguous -> assume needed */
  int high = (uintptr_t)p > 0xFFFFFFFFu;
  munmap(p, 0x1000);
  return high ? 1 : 0; /* 1 = flag ignored -> need shim */
}
