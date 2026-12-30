iDroid Emu
===

Run Android apps on iPhone and iPad, on a real Linux kernel inside an ordinary iOS app. No jailbreak.

iDroid Emu is a fork of [Andarium](https://github.com/imxieyi/Kernarium), the Android app of the Kernarium project by imxieyi and contributors. Kernarium runs a Linux kernel natively on iOS through [User-mode Linux](https://en.wikipedia.org/wiki/User-mode_Linux); the kernel host, the CPU engines, the GPU path and the Android bring-up are its work. The fork adds a deeper integration of Android with iOS: Android's files as ordinary folders, web pages by WKWebView, a native home screen, and notifications, location, camera, sharing and networking from iOS. [idroid.iemu.app](https://idroid.iemu.app/) describes what is different.

## About the name

**iDroid Emu** is not affiliated with other projects of the same or a similar name.

The name is inspired by the [iDroid Project](https://theapplewiki.com/wiki/IDroid), which ran Android on iOS devices years ago and is close to this project in spirit. We have used the **iDroid Emu** name since 11/21/2026, and published our source code on 12/2,/2026, before the [iDroid.run](https://idroid.run/) project, released on 12/9/2026, which runs iOS on Android. The shared name is purely a coincidence.

Another project with a similar name is iDroid PSP, a PSP emulator for Android, is not affiliated with us, either.

None of these projects are ours, but we are glad to see the emulator community thrive, and we wish them all the best.

## Install

iDroid Emu needs iOS or iPadOS 26 or later and an A14 or M1 chip or newer. Android 17 (LineageOS 24 with microG) is in the app; there is nothing else to download.

### AltStore Classic or SideStore

Add this source, so that updates show up in [AltStore](https://altstore.io) or [SideStore](https://sidestore.io):

```
https://idroid.iemu.app/altstore/classic.json
```

Or install the IPA by hand:

1. Download `iDroidEmu-<version>.ipa` from [releases](https://github.com/iemu-app/iDroid/releases) on the device. It is about 1.4 GB.
2. Open AltStore or SideStore, tap `+` in **My Apps** and pick the IPA.

A few things to know:

- A free Apple ID works, but the app expires after 7 days and must be refreshed in AltStore or SideStore.
- With a free Apple ID, Android gets less memory unless your tool keeps the increased memory limit: AltStore 2.2 or later does, SideStore doesn't by default.
- JIT is optional. To use it, assign the universal script to iDroid Emu in StikDebug once, then open iDroid Emu from StikDebug.
- To update by hand, install the new IPA with the same Apple ID and the same tool. It replaces the old version and keeps your virtual machine.
- Apps that ask Google's Play Integrity for a certified device, such as some banking apps, don't work.

### AltStore PAL

A notarized version for [AltStore PAL](https://altstore.io) in the European Union is planned. It has no JIT.

## Source code

| Repository | Contents |
|---|---|
| this one | the iOS app ([`Andarium/`](/Andarium/)), the kernel host and the Android build, from Kernarium |
| [iDroidBridge](https://github.com/iemu-app/iDroidBridge) | the Android side: the launcher, the bridge apps and the changes to LineageOS |
| [iemu-linux](https://github.com/iemu-app/iemu-linux) | the Linux kernel, a submodule of this repository |

The source of a release is the tag with its version, here and in iDroidBridge. [`Kernarium/`](/Kernarium/), upstream's Linux emulator app, is still in the tree, but the fork does not release it.

## Overview

The User-mode Linux kernel is compiled to native arm64 code, then linked to an iOS runtime framework. The kernel runs natively without emulation. Userspace programs are emulated using an [iSH](https://github.com/ish-app/ish)-style threaded interpreter, with SMP support. Guest GPU acceleration is provided by [KosmicKrisp](https://docs.mesa3d.org/drivers/kosmickrisp.html), a translation layer from Vulkan to Metal.

This emulator architecture sits between a full system emulator (like [UTM](https://github.com/utmapp/UTM)) and a full userspace emulator (like [iSH](https://github.com/ish-app/ish)). It combines the benefits of a real Linux kernel and a userspace emulator that only needs to emulate userspace code. It's capable of running advanced workloads including Docker containers, Linux desktops, Wine/Proton and a full Android system at decent speed on modern iOS devices.

## Features

- Kernel
    - Mainline 6.18 LTS kernel for both Linux and Android guests
    - Supports most kernel features, including namespaces, SELinux and more
- CPU emulation
    - Supports `arm64`, `arm32`, `x86_64` guest instructions
    - Both interpreter and JIT execution modes
- GPU acceleration
    - Vulkan 1.4 via [KosmicKrisp](https://docs.mesa3d.org/drivers/kosmickrisp.html)
    - OpenGL 4.6 & GLES 3.2 via [Zink](https://docs.mesa3d.org/drivers/zink.html)
    - Hardware video encoding and decoding (H.264, HEVC; VP9 decoding) via [VideoToolbox](https://developer.apple.com/documentation/videotoolbox)
- Storage
    - Supports virtual disks via UBD driver, with discard support
    - Supports any Linux filesystem including ext2/3/4, erofs, xfs, ...
    - Supports loop devices and FUSE
    - Android's data in ordinary folders of the app, through the `darwinfs` file system
- Network
    - Full Linux networking stack
    - Guest network access via [libslirp](https://gitlab.freedesktop.org/slirp/libslirp), or directly through the iOS network stack for Android

## Build or Embed

Point your coding agent at this repo if you want to build the project or embed its runtime in other apps. The agent guide is [`AGENTS.md`](/AGENTS.md), and the documentation is under [`docs/`](/docs/).

Building the Android system image requires a powerful remote x86_64 Linux building machine ([requirements](https://source.android.com/docs/setup/start/requirements)).

## License

This project is licensed under GPL-2.0-or-later, except where a file's SPDX header says otherwise; see [`LICENSES/`](/LICENSES/).
