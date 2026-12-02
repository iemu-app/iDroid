# Kernel families

Kernel inputs are scoped by source family and version:

- [`mainline-6.18/`](mainline-6.18/README.md) owns the maintained stable Linux
  source pins (iemu-linux submodules) and their identity, configuration
  overlays, standalone build, and accepted publications: the Linux arm64 and
  x86_64 kernels, and the Android kernel built from the same tree. Every guest
  page is 4 KiB.
- [`common/`](common/README.md) owns only contracts deliberately shared between
  families, including the kernel configuration policy both overlays extend.
- [`CMakeLists.txt`](CMakeLists.txt) imports accepted local artifacts for Apple
  products without reading a source checkout or invoking Kbuild.

The Android product (LineageOS 24) and its rootfs release are independently
owned by [`../android/lineage-24`](../android/lineage-24/README.md). Kernel and
rootfs release selection must remain independent.

Maintained kernel changes are commits on the branches of the
[iemu-linux](https://github.com/iemu-app/iemu-linux) repository, which are
iemu-specific and never submitted upstream. The outer repository's source of
truth is each submodule's pinned commit and the identity its line records.
