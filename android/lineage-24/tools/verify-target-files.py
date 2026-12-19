#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
import array
import collections
import functools
import hashlib
import io
import json
import re
import stat
import struct
import sys
import zipfile
import zlib
import xml.etree.ElementTree as ET
from pathlib import Path, PurePosixPath
from collections.abc import Callable
from typing import NamedTuple

sys.path.insert(0, str(Path(__file__).resolve().parent))

import android_image  # noqa: E402
import camera_layouts  # noqa: E402
import default_wallpaper  # noqa: E402
from release_common import (  # noqa: E402
    BUILD_VARIANTS,
    OTA_CERTIFICATE_ARCHIVES,
    SPEECH_INIT_ENTRY,
    SPEECH_RELAY_ENTRY,
    configured_build_variant,
    ota_certificate_member,
    sha256_path,
    speech_version,
)


ET_EXEC = 2
ET_DYN = 3
MAX_PROGRAM_HEADERS_SIZE = 1 << 20
APEX_PAYLOAD_MAGIC_SIZE = (
    android_image.EROFS_SUPERBLOCK_OFFSET + android_image.EROFS_SUPERBLOCK_SIZE
)
EXT4_MAGIC_OFFSET = 1024 + 0x38
EXT4_MAGIC = b"\x53\xef"
# The Mesa Virgl GLES stack: the EGL and GLES libraries the platform loader
# finds through ro.hardware.egl, and the gallium driver they link. The boot
# command line's androidboot.hardware.egl must name the same suffix.
MESA_EGL_SUFFIX = "kernarium"
MESA_GALLIUM_DRIVER = "venus_gallium_dri.so"
# The 64-bit applications load the stack from lib64, and with 32-bit
# applications an armeabi-v7a one loads it from lib. The ABI directory decides
# the machine check_mesa_gles_stack requires.
MESA_ABI_DIRECTORIES = {"lib64": android_image.EM_AARCH64}
MULTILIB_MESA_ABI_DIRECTORIES = {**MESA_ABI_DIRECTORIES, "lib": android_image.EM_ARM}
# The hardware video codecs: the vendor Codec2 service of external/v4l2_codec2
# and the components it serves, two encoders and three decoders. The codec list
# names exactly those, beside the updates to the software decoders' limits. The
# properties enable those components, admit one instance per stream the host
# serves, and state the pixel rate the host sustains, which the service reports
# as its capacity and which no published performance point may exceed.
VIDEO_ENCODER_SERVICE = "android.hardware.media.c2-service-v4l2"
VIDEO_ENCODER_CODECS = {
    "c2.v4l2.avc.encoder": "video/avc",
    "c2.v4l2.hevc.encoder": "video/hevc",
}
VIDEO_ENCODER_PROPERTIES = {
    "ro.vendor.v4l2_codec2.encoder.supported.h264": "true",
    "ro.vendor.v4l2_codec2.encoder.supported.hevc": "true",
    "ro.vendor.v4l2_codec2.encode_concurrent_instances": "8",
    "ro.vendor.v4l2_codec2.video_pixel_rate": "108000000",
}
VIDEO_DECODER_CODECS = {
    "c2.v4l2.avc.decoder": "video/avc",
    "c2.v4l2.hevc.decoder": "video/hevc",
    "c2.v4l2.vp9.decoder": "video/x-vnd.on2.vp9",
}
VIDEO_DECODER_PROPERTY_PREFIX = "ro.vendor.v4l2_codec2.decoder.supported."
VIDEO_DECODER_PROPERTIES = {
    "ro.vendor.v4l2_codec2.decoder.supported.h264": "true",
    "ro.vendor.v4l2_codec2.decoder.supported.hevc": "true",
    "ro.vendor.v4l2_codec2.decoder.supported.vp9": "true",
    "ro.vendor.v4l2_codec2.decode_concurrent_instances": "4",
    "ro.vendor.v4l2_codec2.video_decode_pixel_rate": "456192000",
}
# CTS demands that the use of the largest published performance point be at least this share of
# the capacity (VideoEncoderAvailabilityTest and VideoDecoderAvailabilityTest, resource
# consumption for performance points), so a capacity cannot be far above what the codec publishes.
VIDEO_MIN_CAPACITY_SHARE = 0.6
# The smallest picture and the lowest bit rate of the encoders: the floors that the host lists
# (the platform's kVideoEncodeMinimumSide and the bit rate control's minimum), below which its
# streams fail CTS's quality bar. The codec list states exactly them.
VIDEO_ENCODER_MINIMUM_SIZE = "64x64"
VIDEO_ENCODER_MINIMUM_BITRATE = "20000"
VIDEO_ENCODER_UEVENTD = "/dev/video* 0660 system camera"
# The service reads this policy beside its default one. The poller of the V4L2
# device wakes its thread through an eventfd, which the default lacks.
VIDEO_ENCODER_SECCOMP_CALLS = ("eventfd2",)
# The crash handler of debuggerd runs in the service when it faults.
VIDEO_CRASH_HANDLER_SECCOMP_CALLS = ("getppid", "recvfrom", "setsockopt", "uname")
VIDEO_ENCODER_SECCOMP_DEFAULT = "android.hardware.media.c2-default-seccomp_policy"
VIDEO_ENCODER_SECCOMP_EXTENDED = "android.hardware.media.c2-extended-seccomp_policy"
# The host's audio codecs: the vendor Codec2 store of codec2/, whose AAC decoder and encoder code
# through the host's AudioToolbox, reached on vsock 5563. Its seccomp policy adds the socket calls
# that listening for the host takes.
AUDIO_CODEC_SERVICE = "android.hardware.media.c2-service-andarium"
AUDIO_DECODER_CODECS = {"c2.andarium.aac.decoder": "audio/mp4a-latm"}
AUDIO_ENCODER_CODECS = {"c2.andarium.aac.encoder": "audio/mp4a-latm"}
AUDIO_CODEC_SECCOMP = "android.hardware.media.c2-andarium-seccomp_policy"
AUDIO_CODEC_SECCOMP_CALLS = ("bind", "listen", "accept4", "sendto", "recvfrom", "shutdown")
AUDIO_CODEC_SOCKET_RULE = "socket: arg0 == 40"
AUDIO_CODEC_INSTANCE = b"IComponentStore/default1"
# The media module carries no software AAC, H.264 or HEVC: the host's codecs serve those formats
# (route p0028). Its other software codecs stay.
SWCODEC_APEX = "SYSTEM/apex/com.android.media.swcodec.apex"
SWCODEC_APEX_LIMIT = 48 << 20
SWCODEC_ABSENT_LIBRARIES = (
    "libFraunhoferAAC.so",
    "libcodec2_soft_aacdec.so",
    "libcodec2_soft_aacenc.so",
    "libcodec2_soft_xheaacenc.so",
    "libcodec2_soft_avcdec.so",
    "libcodec2_soft_avcenc.so",
    "libcodec2_soft_hevcdec.so",
    "libcodec2_soft_hevcenc.so",
    "libcodec2_soft_iamfdec.so",
)
SWCODEC_KEPT_LIBRARY = "lib64/libcodec2_soft_mp3dec.so"
# The fingerprint sensor that is the host's biometrics (overlay/fingerprint). Its process also takes
# part in the shared secret negotiation, whose key signs its auth tokens, and the framework mirrors
# the templates the HAL owns. It is the only fingerprint HAL.
FINGERPRINT_SERVICE = "android.hardware.biometrics.fingerprint-service.andarium"
FINGERPRINT_INSTANCES = (
    ("android.hardware.biometrics.fingerprint", "IFingerprint/default"),
    ("android.hardware.security.sharedsecret", "ISharedSecret/fingerprint"),
)
FINGERPRINT_HAL_OWNS_ENROLLMENTS = "config_fingerprintHalOwnsEnrollments"


def mesa_egl_entries(abis: dict[str, int]) -> set[str]:
    return {
        f"VENDOR/{abi}/egl/lib{name}_{MESA_EGL_SUFFIX}.so"
        for abi in abis
        for name in ("EGL", "GLESv1_CM", "GLESv2")
    }


def mesa_elf_entries(abis: dict[str, int]) -> set[str]:
    return {*(f"VENDOR/{abi}/{MESA_GALLIUM_DRIVER}" for abi in abis), *mesa_egl_entries(abis)}


def mesa_hal_entries(abis: dict[str, int]) -> set[str]:
    """The Vulkan HAL and the buffer allocator and mapper Mesa queries through
    gralloc: same-process HALs of each ABI."""
    return {
        f"VENDOR/{abi}/hw/{module}.so"
        for abi in abis
        for module in ("vulkan.virtio", "gralloc.minigbm", "mapper.minigbm")
    }


MESA_EGL_ENTRIES = mesa_egl_entries(MESA_ABI_DIRECTORIES)
MESA_ELF_ENTRIES = mesa_elf_entries(MESA_ABI_DIRECTORIES)
MESA_HAL_ENTRIES = mesa_hal_entries(MESA_ABI_DIRECTORIES)
# The graphics HAL selections. The product init script copies each
# androidboot.hardware.<name> into ro.hardware.<name> at early-init, so the
# boot command line is each property's one writer and must name these values;
# a vendor property would make that setprop fail.
BOOT_HAL_SELECTIONS = {
    "egl": MESA_EGL_SUFFIX,
    "vulkan": "virtio",
    "gralloc": "minigbm",
}
# The OpenGL ES claim. The product init script copies the boot command line's
# androidboot.opengles.version into ro.opengles.version at early-init, the
# version the framework reports and the CTS gates its dEQP lists on; 0x30002
# is OpenGL ES 3.2. Every ES 3.1 or later context of the driver lists
# GL_ANDROID_extension_pack_es31a, and the CTS requires the
# android.hardware.opengles.aep feature exactly when a device that reports 3.1
# or later lists it. A declared dEQP level makes the CTS run every EGL and GLES
# list dated up to it, so the level is pinned to the one whose lists passed
# whole: a platform update that moves the "latest" file fails here instead of
# raising the claim unqualified.
BOOT_OPENGLES_VERSION = 0x30002
OPENGLES_DEQP_LEVEL_FEATURE = "android.software.opengles.deqp.level"
OPENGLES_DEQP_LEVEL = 132776705  # 2026-03-01
UML_INIT_OPENGLES_COPY = "setprop ro.opengles.version ${ro.boot.opengles.version}"
# The Venus HAL makes vkAllocateMemory wait for the host's reply, so a refusal of the host's GPU
# budget reaches the application as VK_ERROR_OUT_OF_DEVICE_MEMORY instead of failing the ring and
# aborting the process. Mesa reads its VN_PERF option as this property; vendor init sets it at
# early-init, before any process that loads the driver starts, and only there. The driver loads in
# applications, SurfaceFlinger and programs run from the shell (the CTS among them), and each must
# be able to read the property, or Mesa reads no option and allocates asynchronously.
VENUS_PERF_PROPERTY = "debug.mesa.vn.perf"
VENUS_PERF_COPY = f"setprop {VENUS_PERF_PROPERTY} no_async_mem_alloc"
VENUS_DRIVER_DOMAINS = ("untrusted_app", "surfaceflinger", "shell")
# The retired AOSP external/mesa3d stack: its EGL and GLES libraries, and the
# directory it loaded its driver from.
RETIRED_EGL_ENTRIES = {
    f"VENDOR/{abi}/egl/{name}.so"
    for abi in MULTILIB_MESA_ABI_DIRECTORIES
    for name in ("libGLES_mesa", "libEGL_mesa", "libGLESv1_CM_mesa", "libGLESv2_mesa")
}
RETIRED_DRI_DIRECTORIES = tuple(f"VENDOR/{abi}/dri/" for abi in MULTILIB_MESA_ABI_DIRECTORIES)
REQUIRED_SDK_APEX_ENTRIES = {
    "SYSTEM/apex/com.android.bt.apex",
    "SYSTEM/apex/com.android.devicelock.apex",
    "SYSTEM/apex/com.android.nfcservices.apex",
    "SYSTEM/apex/com.android.rkpd.apex",
    "SYSTEM/apex/com.android.telephonycore.apex",
    "SYSTEM/apex/com.android.tethering.apex",
    "SYSTEM/apex/com.android.uwb.apex",
    "SYSTEM/apex/com.android.virt.apex",
    "SYSTEM/apex/com.android.wifi.apex",
}
# RenderScript's runtime, whose intrinsics need no compiler (UNUSED_COMPONENT_ENTRIES).
RENDERSCRIPT_RUNTIME_ENTRIES = {
    "SYSTEM/lib64/libRS.so",
    "SYSTEM/lib64/libRSCpuRef.so",
    "SYSTEM/lib64/libRSDriver.so",
}

# The product runs 64-bit code only, unless the iDroid build configuration the
# image records (the build's config/idroid.config) chooses 32-bit applications:
# the product then adds the arm second architecture (UML_ANDROID_MULTILIB,
# BoardConfig.mk). main() reads the record before any check and every ABI check
# holds the image to the product the record names. The build writes each ABI list
# per partition (ro.<partition>.product.cpu.abilist*), the 32-bit one empty on
# the 64-bit-only product, and the runtime derives the unprefixed ones from them.
IDROID_BUILD_CONFIG = "PRODUCT/etc/idroid/build-config.txt"
THIRTY_TWO_BIT_OPTION = "CONFIG_ABI_32BIT_APPS"
ABI_PROPERTY = re.compile(
    r"ro\.(?:(?:system|vendor|odm)\.product|product)\.cpu\.(abi|abi2|abilist|abilist32|abilist64)"
)
EXPECTED_ABIS = {
    "abi": "arm64-v8a",
    "abi2": "",
    "abilist": "arm64-v8a",
    "abilist32": "",
    "abilist64": "arm64-v8a",
}
# With 32-bit applications: armeabi-v7a and its armeabi fallback after the
# 64-bit ABI.
MULTILIB_EXPECTED_ABIS = {
    **EXPECTED_ABIS,
    "abilist": "arm64-v8a,armeabi-v7a,armeabi",
    "abilist32": "armeabi-v7a,armeabi",
}
# Partitions whose build properties list the ABIs.
ABI_LIST_PROPERTY_FILES = {
    "SYSTEM/build.prop": "system",
    "VENDOR/build.prop": "vendor",
    "ODM/etc/build.prop": "odm",
}
# What only the vendor properties describe: the one zygote, which is 64-bit,
# the 64-bit compiler ART Service runs, and that compiler's variant and
# features (the runtime's JIT reads them too: LSE atomics and the dot product,
# no half-precision arithmetic; the board names them).
VENDOR_ABI_PROPERTIES = {
    "ro.zygote": "zygote64",
    "dalvik.vm.dex2oat64.enabled": "true",
    "dalvik.vm.isa.arm64.variant": "cortex-a53",
    "dalvik.vm.isa.arm64.features": "lse,dotprod",
}
# The second architecture's variants for bionic and dex2oat, which a
# 64-bit-only product does not have. The build still writes the bionic ones,
# empty (ro.bionic.2nd_arch=), so only a value names a second architecture.
SECOND_ARCH_PROPERTY_PREFIXES = ("ro.bionic.2nd_", "dalvik.vm.isa.arm.")
# The 32-bit runtime a multilib product adds: the second zygote's process, the
# bootstrap linker that starts 32-bit processes, and ART's images of the arm
# ISA. The platform installs every zygote init script whatever the product;
# ro.zygote picks the one init imports, which check_abi_properties requires
# to be zygote64. BoringSSL's self tests are left out for either ABI (route
# p0037): FORBIDDEN_STATIC_ENTRIES refuses them.
THIRTY_TWO_BIT_RUNTIME_ENTRIES = {
    "SYSTEM/bin/app_process32",
    "SYSTEM/bin/bootstrap/linker",
}
THIRTY_TWO_BIT_RUNTIME_DIRECTORIES = ("SYSTEM/framework/arm/",)
# With 32-bit applications the vendor properties describe both zygotes, the
# 64-bit compiler ART Service runs for both instruction sets and its variant
# and features, and the second architecture's variant for bionic and dex2oat:
# a Cortex-A53, whose ART features (division, single-copy atomic LDRD and
# STRD, the Armv8 additions) the AArch32 engine implements
# (darwin/cpu/arm64/aarch32/a32_profile.hpp).
MULTILIB_VENDOR_PROPERTIES = {
    "ro.zygote": "zygote64_32",
    "dalvik.vm.dex2oat64.enabled": "true",
    "dalvik.vm.isa.arm64.variant": "cortex-a53",
    "dalvik.vm.isa.arm64.features": "lse,dotprod",
    "ro.bionic.2nd_arch": "arm",
    "ro.bionic.2nd_cpu_variant": "cortex-a53",
    "dalvik.vm.isa.arm.variant": "cortex-a53",
    "dalvik.vm.isa.arm.features": "default",
}
# The 32-bit runtime the image must then carry: the second zygote's process,
# the bootstrap linker that starts 32-bit processes, ART's boot image of the
# arm ISA, and the multilib zygote script ro.zygote imports.
MULTILIB_REQUIRED_ENTRIES = {
    *THIRTY_TWO_BIT_RUNTIME_ENTRIES,
    "SYSTEM/framework/arm/boot.oat",
    "SYSTEM/framework/arm/boot-framework.oat",
    "SYSTEM/etc/init/hw/init.zygote64_32.rc",
    *mesa_elf_entries(MULTILIB_MESA_ABI_DIRECTORIES),
    *mesa_hal_entries(MULTILIB_MESA_ABI_DIRECTORIES),
}
# The secondary zygote does not start at boot (route p0037): the multilib
# script defines it disabled and starts it on each request of the system
# server (sys.zygote_secondary.start, route p0007), and init.rc starts it at
# zygote-start only for zygote32_64, whose secondary zygote is the 64-bit one.
INIT_RC = "SYSTEM/etc/init/hw/init.rc"
MULTILIB_ZYGOTE_RC = "SYSTEM/etc/init/hw/init.zygote64_32.rc"
SECONDARY_ZYGOTE_SERVICE_PREFIX = "service zygote_secondary /system/bin/app_process32 "
SECONDARY_ZYGOTE_REQUEST_TRIGGER = "on property:sys.zygote_secondary.start=1"
SECONDARY_ZYGOTE_INIT_RC_TRIGGER = "on zygote-start && property:ro.zygote=zygote32_64"
# The properties the runtime's compiler and ART Service read. No other property
# file may give one a different value: the vendor partition's is the contract.
COMPILER_PROPERTIES = frozenset(
    key for key in MULTILIB_VENDOR_PROPERTIES if key.startswith("dalvik.vm.isa.")
)
# What the packaged code records about the compiler it came from, which the
# vendor properties must agree with: the boot image's OAT header names the
# instruction set and the feature set dex2oat compiled for, and one native
# library built from source shows the target of the native compiler.
BOOT_OAT_ARM64 = "SYSTEM/framework/arm64/boot.oat"
BOOT_OAT_ARM = "SYSTEM/framework/arm/boot.oat"
NATIVE_TARGET_LIBRARY = "SYSTEM/lib64/libhwui.so"
OAT_MAGIC = b"oat\n"
# OatHeader::kOatVersion (art/runtime/oat/oat.h) of the art revision that base-manifest.xml pins, which
# its dex2oat writes after the magic: the r33 and proof boot images carry it. The fields read below
# are at the offsets of this layout only, so another version is refused; a new art revision changes
# the version and this constant together.
OAT_VERSION = b"275\0"
OAT_VERSION_OFFSET = 4
# The magic, the version, the checksum, the instruction set and the feature bitmap.
OAT_HEADER_SIZE = 20
OAT_INSTRUCTION_SET_ARM64 = 2
OAT_INSTRUCTION_SET_THUMB2 = 3
OAT_INSTRUCTION_SET_OFFSET = 12
# ART's feature bitmaps. The arm64 one is the Cortex-A53 variant's (bit 0, the
# erratum workaround, and bit 1, CRC32) plus the features the vendor property
# lists; the arm one is the 32-bit compiler's "default" for its variant.
OAT_ARM64_VARIANT_FEATURES = 0x3
OAT_ARM64_FEATURE_BITS = {"lse": 0x4, "fp16": 0x8, "dotprod": 0x10, "sve": 0x20}
OAT_ARM_DEFAULT_FEATURES = 0x7
BOOT_OAT_LIMIT = 64 << 20
NATIVE_LIBRARY_LIMIT = 64 << 20
PF_EXECUTE = 1


# "Start in safe mode": the host passes androidboot.kernarium.safe_mode=1 on the first boot of a run
# (ro.boot.kernarium.safe_mode in the guest), and one platform init file turns it into ro.sys.safemode, which
# is Android's own safe-mode switch. It is a system_ext file because ro.sys.safemode is a system-internal property that vendor_init may not set. The file
# is exactly one action, and nothing else sets the property: an image that set it always would be in safe
# mode at every boot.
SAFE_MODE_RC = "SYSTEM_EXT/etc/init/kernarium_safe_mode.rc"
SAFE_MODE_PROPERTY = "ro.sys.safemode"
SAFE_MODE_ARGUMENT_PROPERTY = "ro.boot.kernarium.safe_mode"
SAFE_MODE_LINES = [
    f"on early-init && property:{SAFE_MODE_ARGUMENT_PROPERTY}=1",
    f"setprop {SAFE_MODE_PROPERTY} 1",
]


SPEECH_APK = "SYSTEM_EXT/priv-app/KernariumSpeech/KernariumSpeech.apk"
SPEECH_RELAY = "kernarium_speech_relay"
SPEECH_RELAY_BINARY = "/" + SPEECH_RELAY_ENTRY.lower()
SPEECH_SOCKET = "/dev/socket/kernarium_speech"
SPEECH_SOCKET_TYPE = "kernarium_speech_socket"
SPEECH_PACKAGE = "android.kernarium.speech"
# The engine's one activity: the page Android's speech settings open from the engine's metadata.
SPEECH_PAGE = f"{SPEECH_PACKAGE}.SpeechAboutActivity"
REQUIRED_ENTRIES = {
    "VENDOR/bin/hw/android.hardware.sensors-service.multihal",
    "VENDOR/etc/sensors/hals.conf",
    "VENDOR/etc/vintf/manifest/android.hardware.sensors-multihal.xml",
    "VENDOR/lib64/hw/android.hardware.sensors@2.1-impl.andarium.so",
    "VENDOR/etc/init/android.hardware.sensors-service-multihal.rc",
    "VENDOR/bin/hw/android.hardware.vibrator-service.andarium",
    "VENDOR/etc/init/android.hardware.vibrator-service.andarium.rc",
    "ODM/etc/vintf/manifest_haptics.xml",
    "VENDOR/bin/hw/android.hardware.gnss-service.andarium",
    "VENDOR/etc/init/android.hardware.gnss-service.andarium.rc",
    "VENDOR/etc/vintf/manifest/android.hardware.gnss-service.andarium.xml",
    "VENDOR/bin/hw/android.hardware.thermal-service.andarium",
    "VENDOR/etc/init/android.hardware.thermal-service.andarium.rc",
    "VENDOR/etc/vintf/manifest/android.hardware.thermal-service.andarium.xml",
    "VENDOR/bin/hw/android.hardware.bluetooth-service.andarium",
    "VENDOR/etc/init/android.hardware.bluetooth-service.andarium.rc",
    "VENDOR/etc/vintf/manifest/android.hardware.bluetooth-service.andarium.xml",
    "VENDOR/etc/permissions/kernarium_bluetooth/android.hardware.bluetooth.xml",
    "VENDOR/etc/permissions/kernarium_bluetooth/android.hardware.bluetooth_le.xml",
    "VENDOR/etc/permissions/kernarium_bluetooth/kernarium_bluetooth_settings.xml",
    "SYSTEM_EXT/etc/init/kernarium_bluetooth.rc",
    "VENDOR/etc/displayconfig/default.xml",
    "VENDOR/bin/kernarium_gamepad",
    "VENDOR/etc/init/kernarium_gamepad.rc",
    "VENDOR/bin/hw/android.hardware.camera.provider@2.7-service-google-lazy",
    "VENDOR/etc/init/android.hardware.camera.provider@2.7-service-google-lazy.rc",
    "VENDOR/lib64/libgooglecamerahwl_impl.so",
    "VENDOR/etc/config/emu_camera_v4l2.json",
    "BOOT/kernel",
    "INIT_BOOT/RAMDISK/init",
    "IMAGES/init_boot.img",
    "IMAGES/odm.img",
    "IMAGES/product.img",
    "IMAGES/system.img",
    "IMAGES/system_ext.img",
    "IMAGES/vendor.img",
    "META/init_boot_filesystem_config.txt",
    "META/system_ext_filesystem_config.txt",
    "META/kernel_configs.txt",
    "META/kernel_version.txt",
    "META/misc_info.txt",
    "META/ramdisk_node_list",
    # The system server reads the mainline modules' metadata from it at
    # systemReady and stops the boot without it.
    "PRODUCT/app/ModuleMetadata/ModuleMetadata.apk",
    # Without odsign, init waits for the properties it would set (NO_ODSIGN_RC).
    "SYSTEM_EXT/etc/init/init.kernarium_no_odsign.rc",
    # Boot readahead (PREFETCH_RC) runs the platform's prefetch tool.
    "SYSTEM_EXT/etc/init/init.kernarium_prefetch.rc",
    "SYSTEM/bin/prefetch",
    "PRODUCT/etc/build.prop",
    "SYSTEM/build.prop",
    "SYSTEM_EXT/priv-app/LineageParts/LineageParts.apk",
    "SYSTEM_EXT/priv-app/LineageSettingsProvider/LineageSettingsProvider.apk",
    "SYSTEM_EXT/priv-app/Provision/Provision.apk",
    "SYSTEM_EXT/bin/kernarium_reclaim_boot_apps.sh",
    "SYSTEM_EXT/etc/init/kernarium_reclaim_boot_apps.rc",
    "SYSTEM_EXT/etc/sysconfig/kernarium_boot_components.xml",
    "SYSTEM_EXT/etc/sysconfig/kernarium_left_out_settings.xml",
    "SYSTEM_EXT/bin/kernarium_time_zone.sh",
    "SYSTEM_EXT/etc/init/kernarium_time_zone.rc",
    "SYSTEM_EXT/bin/kernarium_keyboard_default.sh",
    "SYSTEM_EXT/etc/init/kernarium_keyboard_default.rc",
    "SYSTEM_EXT/bin/kernarium_screen_default.sh",
    "SYSTEM_EXT/etc/init/kernarium_screen_default.rc",
    SAFE_MODE_RC,
    "SYSTEM_EXT/bin/kernarium_apps",
    "SYSTEM_EXT/framework/kernarium_apps.jar",
    "SYSTEM_EXT/bin/kernarium_media",
    "SYSTEM_EXT/framework/kernarium_media.jar",
    "VENDOR/usr/keylayout/Vendor_1af4_Product_0002.kl",
    "VENDOR/usr/idc/Vendor_1af4_Product_0003.idc",
    "VENDOR/usr/idc/Vendor_1af4_Product_0004.idc",
    "VENDOR/usr/idc/Vendor_1af4_Product_0005.idc",
    "SYSTEM_EXT/etc/selinux/system_ext_file_contexts",
    "SYSTEM_EXT/etc/selinux/system_ext_property_contexts",
    "SYSTEM_EXT/etc/selinux/system_ext_sepolicy.cil",
    "SYSTEM/etc/selinux/plat_property_contexts",
    "SYSTEM/etc/selinux/plat_sepolicy.cil",
    "VENDOR/bin/hw/android.hardware.health-service.example",
    "VENDOR/bin/kernarium_net_setup",
    "VENDOR/bin/suspend_blocker",
    "VENDOR/etc/audio_effects_config.xml",
    "VENDOR/etc/audio_policy_configuration.xml",
    "VENDOR/etc/audio_policy_volumes.xml",
    "VENDOR/etc/default_volume_tables.xml",
    "VENDOR/etc/fstab.uml",
    "VENDOR/etc/init/init.kernarium.rc",
    f"VENDOR/bin/hw/{VIDEO_ENCODER_SERVICE}",
    f"VENDOR/etc/init/{VIDEO_ENCODER_SERVICE}.rc",
    "VENDOR/etc/media_codecs_c2.xml",
    f"VENDOR/etc/seccomp_policy/{VIDEO_ENCODER_SECCOMP_DEFAULT}",
    f"VENDOR/etc/seccomp_policy/{VIDEO_ENCODER_SECCOMP_EXTENDED}",
    f"VENDOR/etc/vintf/manifest/{VIDEO_ENCODER_SERVICE}.xml",
    f"VENDOR/bin/hw/{AUDIO_CODEC_SERVICE}",
    f"VENDOR/etc/init/{AUDIO_CODEC_SERVICE}.rc",
    f"VENDOR/etc/seccomp_policy/{AUDIO_CODEC_SECCOMP}",
    f"VENDOR/etc/vintf/manifest/{AUDIO_CODEC_SERVICE}.xml",
    f"VENDOR/bin/hw/{FINGERPRINT_SERVICE}",
    f"VENDOR/etc/init/{FINGERPRINT_SERVICE}.rc",
    f"VENDOR/etc/vintf/manifest/{FINGERPRINT_SERVICE}.xml",
    "VENDOR/etc/permissions/android.hardware.fingerprint.xml",
    "VENDOR/lib64/libc2plugin_store.so",
    "VENDOR/etc/permissions/handheld_core_hardware.xml",
    "VENDOR/etc/primary_audio_policy_configuration.xml",
    "VENDOR/etc/r_submix_audio_policy_configuration.xml",
    "VENDOR/etc/selinux/vendor_file_contexts",
    "VENDOR/etc/selinux/vendor_property_contexts",
    "VENDOR/etc/selinux/vendor_sepolicy.cil",
    "VENDOR/etc/ueventd.rc",
    "VENDOR/etc/vintf/compatibility_matrix.xml",
    "VENDOR/etc/vintf/manifest.xml",
    "VENDOR_BOOT/RAMDISK/first_stage_ramdisk/fstab.uml",
    "VENDOR/build.prop",
    # The network setup tool's netlink library (Cuttlefish's).
    "VENDOR/lib64/cuttlefish_net.so",
    "SYSTEM_EXT/bin/kernarium_stream_relay",
    "SYSTEM_EXT/etc/init/kernarium_clipboard.rc",
    # The application that draws the launcher applications' icons for kernarium_apps (overlay/app_icons).
    "SYSTEM_EXT/app/KernariumIcons/KernariumIcons.apk",
    # The display edges helper (overlay/edges) and the allowlist that grants it its one privileged permission.
    "SYSTEM_EXT/priv-app/KernariumEdges/KernariumEdges.apk",
    SPEECH_APK,
    "SYSTEM_EXT/etc/permissions/privapp-permissions-android.kernarium.edges.xml",
    # The helper's exemption from battery saver, which defers the job that takes a request.
    "SYSTEM_EXT/etc/sysconfig/power-save-android.kernarium.edges.xml",
    *ABI_LIST_PROPERTY_FILES,
    *MESA_ELF_ENTRIES,
    *MESA_HAL_ENTRIES,
    *REQUIRED_SDK_APEX_ENTRIES,
    *RENDERSCRIPT_RUNTIME_ENTRIES,
    # vold executes sgdisk to scan and partition any disk it manages; without
    # it every such operation fails with ENOENT.
    "SYSTEM/bin/sgdisk",
    # The one zygote's init script.
    "SYSTEM/etc/init/hw/init.zygote64.rc",
    # The platform's init script, which labels the host's folders (PLATFORM_INIT_RC).
    "SYSTEM/etc/init/hw/init.rc",
    # The 64-bit code whose compiler the vendor properties describe: the boot
    # image and one library built from source.
    "SYSTEM/framework/arm64/boot.oat",
    "SYSTEM/lib64/libhwui.so",
}
REQUIRED_PREOPT_APKS = {
    "SYSTEM/priv-app/BlockedNumberProvider/BlockedNumberProvider.apk",
    "SYSTEM/priv-app/ContactsProvider/ContactsProvider.apk",
    "SYSTEM/priv-app/CredentialManager/CredentialManager.apk",
    "SYSTEM/priv-app/IntentResolver/IntentResolver.apk",
    "SYSTEM/priv-app/PackageInstaller/PackageInstaller.apk",
    "SYSTEM/priv-app/Shell/Shell.apk",
    "SYSTEM/priv-app/SoundPicker/SoundPicker.apk",
    "SYSTEM/priv-app/UserDictionaryProvider/UserDictionaryProvider.apk",
    "SYSTEM_EXT/priv-app/LineageParts/LineageParts.apk",
    "SYSTEM_EXT/priv-app/Provision/Provision.apk",
    "SYSTEM_EXT/priv-app/Settings/Settings.apk",
    "SYSTEM_EXT/priv-app/StorageManager/StorageManager.apk",
    "SYSTEM_EXT/priv-app/SystemUI/SystemUI.apk",
}
# The home screens an image may carry, preoptimized: LineageOS's Trebuchet (Launcher3QuickStep),
# whose taskbar draws the navigation bar, and iDroid's, with the navigation bar SystemUI's. An image
# carries at least one; the launcher checks below concern Trebuchet and apply when it is there.
LAUNCHER3_APK = "SYSTEM_EXT/priv-app/Launcher3QuickStep/Launcher3QuickStep.apk"
HOME_APKS = (
    LAUNCHER3_APK,
    "SYSTEM_EXT/priv-app/IDroidLauncher/IDroidLauncher.apk",
)
# The WebView providers an image may carry: LineageOS's Chromium WebView, and
# iDroid's, which shows each WebView with the host's web view. An image carries
# at least one; each runs its in-process library under either zygote, so it
# carries libraries for both ABIs, declares multiArch and is preoptimized for
# both.
WEBVIEW_PROVIDER_APKS = (
    "PRODUCT/app/webview/webview.apk",
    "SYSTEM_EXT/app/IDroidWebView/IDroidWebView.apk",
)
APP_ISAS = {"arm64"}
# With 32-bit applications the arm ISA adds to it.
MULTILIB_APP_ISAS = {"arm64", "arm"}


class AbiContract:
    """What the image's ABI configuration requires: the 64-bit-only product, or
    the one with 32-bit applications. main() sets ABI from the image's record."""

    def __init__(self, thirty_two_bit: bool) -> None:
        self.thirty_two_bit = thirty_two_bit
        self.expected_abis = MULTILIB_EXPECTED_ABIS if thirty_two_bit else EXPECTED_ABIS
        self.vendor_properties = (
            MULTILIB_VENDOR_PROPERTIES if thirty_two_bit else VENDOR_ABI_PROPERTIES
        )
        self.app_isas = MULTILIB_APP_ISAS if thirty_two_bit else APP_ISAS
        self.mesa_abi_directories = (
            MULTILIB_MESA_ABI_DIRECTORIES if thirty_two_bit else MESA_ABI_DIRECTORIES
        )


ABI = AbiContract(False)
DLKM_COMPONENTS = {"system_dlkm", "vendor_dlkm", "odm_dlkm"}
DLKM_COMPATIBILITY_ENTRIES = {
    "RECOVERY/RAMDISK/odm_dlkm",
    "RECOVERY/RAMDISK/odm_dlkm/etc",
    "RECOVERY/RAMDISK/system_dlkm",
    "RECOVERY/RAMDISK/vendor_dlkm",
    "RECOVERY/RAMDISK/vendor_dlkm/etc",
    "ROOT/odm_dlkm",
    "ROOT/odm_dlkm/etc",
    "ROOT/system_dlkm",
    "ROOT/vendor_dlkm",
    "ROOT/vendor_dlkm/etc",
    "SYSTEM/system_dlkm",
    "SYSTEM/system_dlkm/etc",
    "SYSTEM/system_dlkm/etc/build.prop",
    "VENDOR/odm_dlkm",
    "VENDOR/odm_dlkm/etc",
    "VENDOR/odm_dlkm/etc/build.prop",
    "VENDOR/vendor_dlkm",
    "VENDOR/vendor_dlkm/etc",
    "VENDOR/vendor_dlkm/etc/build.prop",
    "VENDOR_BOOT/RAMDISK/odm_dlkm",
    "VENDOR_BOOT/RAMDISK/odm_dlkm/etc",
    "VENDOR_BOOT/RAMDISK/system_dlkm",
    "VENDOR_BOOT/RAMDISK/vendor_dlkm",
    "VENDOR_BOOT/RAMDISK/vendor_dlkm/etc",
}
TARGET_PARTITIONS = {"SYSTEM", "SYSTEM_EXT", "PRODUCT", "VENDOR", "ODM"}
FORBIDDEN_STATIC_ENTRIES = {
    # The inherited product's unavailable-feature file for Bluetooth would take the
    # features back that the kernarium_bluetooth directory declares for a host that offers it.
    "VENDOR/etc/permissions/bluetooth_excluded_hardware.xml",
    "IMAGES/super.img",
    "IMAGES/super_empty.img",
    # /data and /metadata are the host's folders: no image seeds them and no tool
    # checks or grows an ext4 filesystem.
    "IMAGES/metadata.img",
    "IMAGES/userdata.img",
    "SYSTEM/bin/e2fsck",
    "SYSTEM/bin/resize2fs",
    # One fstab serves every launch.
    "VENDOR/etc/fstab.uml_hostdata",
    # There is no recovery: the host answers the bootloader message itself.
    "IMAGES/recovery.img",
    "RECOVERY/RAMDISK/system/bin/recovery",
    "IMAGES/system_other.img",
    "IMAGES/vbmeta.img",
    "IMAGES/vbmeta_system.img",
    "IMAGES/vbmeta_vendor.img",
    "META/ab_partitions.txt",
    "PRODUCT/app/QuickSearchBox/QuickSearchBox.apk",
    "PRODUCT/etc/init/init.rc",
    # The camera application's framework overlay and the overlays the build would generate for the camera
    # application and the keyboard from the product's overlays.
    "PRODUCT/overlay/ApertureFrameworksBaseOverlay.apk",
    "PRODUCT/overlay/Aperture__lineage_andarium__auto_generated_rro_product.apk",
    "PRODUCT/overlay/LatinIME__lineage_andarium__auto_generated_rro_product.apk",
    # The framework's runtime resource overlays: the product's overlay directories, Cuttlefish's
    # framework values and the home pin size build into framework-res, so the zygote runs no idmap2
    # for them before it forks the system server.
    "PRODUCT/overlay/framework-res__lineage_andarium__auto_generated_rro_product.apk",
    "VENDOR/overlay/cuttlefish_overlay_frameworks_base_core.apk",
    "VENDOR/overlay/cuttlefish_phone_overlay_frameworks_base_core.apk",
    "VENDOR/overlay/KernariumPinnerOverlay.apk",
    "PRODUCT/etc/permissions/privapp-permissions-org.fdroid.fdroid.privileged.xml",
    "PRODUCT/overlay/cuttlefish_overlay_nfc.apk",
    "PRODUCT/overlay/cuttlefish_overlay_uwb.apk",
    "SYSTEM_EXT/etc/permissions/privapp-permissions-com.android.threadnetwork.demoapp.xml",
    "SYSTEM_EXT/priv-app/ThreadNetworkDemoApp/ThreadNetworkDemoApp.apk",
    "SYSTEM/bin/boringssl_self_test32",
    "SYSTEM/bin/boringssl_self_test64",
    "SYSTEM/bin/wificond",
    # The host network service stands in for the Wi-Fi stack (route p0007), VPN consent is the iDroid
    # overlay's, and nothing is probed for a captive portal or set to a proxy auto-configuration.
    "SYSTEM/app/CaptivePortalLogin/CaptivePortalLogin.apk",
    "SYSTEM/app/PacProcessor/PacProcessor.apk",
    "SYSTEM/priv-app/ProxyHandler/ProxyHandler.apk",
    "SYSTEM/priv-app/VpnDialogs/VpnDialogs.apk",
    "SYSTEM_EXT/bin/kernarium_wifi_network.sh",
    "SYSTEM_EXT/etc/init/kernarium_wifi_network.rc",
    "VENDOR/overlay/KernariumWifiOverlay.apk",
    "VENDOR/bin/boringssl_self_test64",
    "VENDOR/apex/com.android.hardware.boot.apex",
    "VENDOR/apex/com.android.hardware.contexthub.apex",
    "VENDOR/apex/com.android.hardware.gnss.apex",
    "VENDOR/apex/com.android.hardware.neuralnetworks.apex",
    "VENDOR/apex/com.android.hardware.thermal.apex",
    "VENDOR/apex/com.android.hardware.threadnetwork.apex",
    "VENDOR/apex/com.android.hardware.uwb.apex",
    "VENDOR/apex/com.android.hardware.vibrator.apex",
    "VENDOR/apex/com.google.cf.bt.apex",
    "VENDOR/apex/com.google.cf.health.apex",
    "VENDOR/apex/com.google.cf.light.apex",
    "VENDOR/apex/com.google.cf.nfc.apex",
    "VENDOR/apex/com.google.cf.oemlock.apex",
    "VENDOR/apex/com.google.cf.rild.apex",
    "VENDOR/apex/com.google.cf.wifi.apex",
    "VENDOR/etc/bluetooth_with_le_audio_policy_configuration_7_0.xml",
    "VENDOR/etc/init/init_graphics.vendor.rc",
    "VENDOR/etc/init/seriallogging.rc",
    "VENDOR/etc/permissions/android.hardware.ethernet.xml",
    "VENDOR/etc/permissions/android.hardware.uwb.xml",
    "VENDOR/etc/recovery-resource.dat",
    "VENDOR/lib64/hw/android.hardware.sensors@2.1-impl.cuttlefish.so",
    "VENDOR/overlay/CuttlefishTetheringOverlay.apk",
    "VENDOR/overlay/CuttlefishWifiOverlay.apk",
    "VENDOR/overlay/cuttlefish_overlay_nfc_gsi.apk",
    "VENDOR/overlay/cuttlefish_overlay_uwb_gsi.apk",
    "VENDOR/bin/install-recovery.sh",
    "VENDOR/etc/recovery.img",
    "VENDOR/recovery-from-boot.p",
    "VENDOR/ueventd.rc",
    "SYSTEM/vendor/bin/install-recovery.sh",
    "SYSTEM/vendor/etc/recovery.img",
    "SYSTEM/vendor/etc/recovery-resource.dat",
    "SYSTEM/vendor/recovery-from-boot.p",
}
# Components nothing on the machine uses (KERNARIUM_UNUSED_PACKAGES in overlay/lineage_andarium.mk):
# gpuservice with the library and BPF programs only it brings, RenderScript's runtime compiler, and
# Cuttlefish's gfxstream guest GLES stack, which the EGL loader never opens because ro.hardware.egl
# names Mesa's driver. RenderScript's runtime stays (RENDERSCRIPT_RUNTIME_ENTRIES), so its
# intrinsics keep working.
UNUSED_COMPONENT_ENTRIES = {
    "SYSTEM/bin/gpuservice",
    "SYSTEM/etc/init/gpuservice.rc",
    "SYSTEM/lib64/libgpuwork.so",
    "SYSTEM/etc/bpf/gpuMem.bpf",
    "SYSTEM/etc/bpf/gpuWork.bpf",
    "SYSTEM/bin/bcc",
    "SYSTEM/bin/ld.mc",
    "SYSTEM/lib64/libbcc.so",
    "SYSTEM/lib64/libLLVM_android.so",
    "VENDOR/lib64/egl/libEGL_emulation.so",
    "VENDOR/lib64/egl/libGLESv1_CM_emulation.so",
    "VENDOR/lib64/egl/libGLESv2_emulation.so",
    "VENDOR/lib64/libGLESv1_enc.so",
    "VENDOR/lib64/libGLESv2_enc.so",
    "VENDOR/lib64/libOpenglCodecCommon.so",
    "VENDOR/lib64/libOpenglSystemCommon.so",
    "VENDOR/lib64/lib_renderControl_enc.so",
    "VENDOR/lib64/libandroidemu.so",
}
FORBIDDEN_APEX_FILENAMES = {
    # The CTS shim serves only the compatibility suite's update tests.
    "com.android.apex.cts.shim.apex",
    "com.android.hardware.authsecret.apex",
    "com.android.hardware.biometrics.face.virtual.apex",
    "com.android.hardware.biometrics.fingerprint.virtual.apex",
    "com.android.hardware.graphics.composer.ranchu.apex",
    "com.android.hardware.input.processor.apex",
    "com.android.hardware.net.nlinterceptor.apex",
    "com.android.hardware.rebootescrow.apex",
    "com.android.hardware.security.authgraph.apex",
    "com.android.hardware.security.secretkeeper.apex",
    "com.android.hardware.tetheroffload.apex",
    "com.android.hardware.usb.apex",
    # The Wi-Fi HAL and the supplicant: the host network service stands in for the Wi-Fi stack.
    "com.android.hardware.wifi.apex",
    "com.android.vndk.v31.apex",
    "com.android.vndk.v32.apex",
    "com.android.vndk.v33.apex",
    "com.android.vndk.v34.apex",
    "com.google.cf.confirmationui.apex",
    "com.google.cf.identity.apex",
    "com.google.cf.ir.apex",
    "com.google.cf.wpa_supplicant.apex",
}
FORBIDDEN_EXECUTABLE_FILENAMES = {
    "credstore",
    "odsign",
    "fastbootd",
    "gsi_tool",
    "gsid",
    "incident",
    "incident_helper",
    "incidentd",
    "kcmdlinectrl",
    "misctrl",
    "pmgd",
    "snapshotctl",
    "snapuserd",
    "socket_vsock_proxy",
    "tombstone_transmit",
    "traced",
    "traced_probes",
    "update_engine",
    "update_engine_client",
    "update_verifier",
    "usbd",
}
FORBIDDEN_APP_DIRECTORIES = {
    # The host stands in for the keyboard, the camera application and the SMS application, and the host's VoiceOver
    # reads Android's own accessibility tree; the image has no accessibility menu, easter egg or screen reader of
    # its own, and its one speech engine speaks with the host's voices (KernariumSpeech).
    "AccessibilityMenu",
    "Aperture",
    "ApertureLensLauncher",
    "EasterEgg",
    "eSpeakNG",
    "KernariumSms",
    "LatinIME",
    "messaging",
    "TalkBack",
    "AudioFX",
    "BasicDreams",
    "BluetoothMidiService",
    "Calendar",
    "Camera2",
    "CameraExtensionsProxy",
    "Canvas",
    "Contacts",
    "CuttlefishService",
    "DeskClock",
    "DeviceAsWebcam",
    "DeviceDiagnostics",
    "Dialer",
    "DynamicSystemInstallationService",
    "EmergencyInfo",
    "EyesFreeVidService",
    "F-Droid",
    "F-DroidPrivilegedExtension",
    "Gallery2",
    "Jelly",
    # In-tree test applications (tests/integration/android/{biometric,gamepad,keymouse,location,motion,webgl,storage}):
    # `m <module>` leaves them in the shared product output, and none belongs
    # in an image, whichever partition or DATA/app path it would reach.
    "AndariumBiometricProbe",
    "AndariumGamepadProbe",
    "AndariumKeyMouseProbe",
    "AndariumLocationProbe",
    "AndariumMotionProbe",
    "AndariumStorageTests",
    "AndariumWebGLProbe",
    "Profiles",
    "QuickAccessWallet",
    "QuickSearchBox",
    "Recorder",
    "SimpleSettingsConfig",
    "TeleService",
    "Telecom",
    "Updater",
    # Trimmed with KERNARIUM_TRIMMED_PACKAGES (overlay/lineage_andarium.mk).
    "AppSearchAiSealConfig",
    "AvatarPicker",
    "Backgrounds",
    "BackupRestoreConfirmation",
    "BuiltInPrintService",
    "DisplayCutoutEmulationCorner",
    "DisplayCutoutEmulationDouble",
    "DisplayCutoutEmulationHole",
    "DisplayCutoutEmulationTall",
    "DisplayCutoutEmulationWaterfall",
    "E2eeContactKeysProvider",
    "EyeDropper",
    "FontGoogleSansFlex",
    "FontNotoSerifSource",
    "LineageBlackTheme",
    "LiveWallpapersPicker",
    "LocalTransport",
    "ManagedProvisioning",
    "MtpService",
    "NotesRoleEnabled",
    "PartnerBookmarksProvider",
    "PrintRecommendationService",
    "SharedStorageBackup",
    "Tag",
    "ThemePicker",
    # The CTS shim applications, and private space, which needs a second profile.
    "CtsShimPrebuilt",
    "CtsShimPrivPrebuilt",
    "PrivateSpace",
    "ThemesStub",
    "WallpaperBackup",
}
FORBIDDEN_FEATURE_DECLARATIONS = {
    "android.hardware.bluetooth.xml",
    "android.hardware.bluetooth_le.xml",
    "android.hardware.camera.concurrent.xml",
    "android.hardware.camera.flash-autofocus.xml",
    "android.hardware.camera.front.xml",
    "android.hardware.camera.full.xml",
    "android.hardware.camera.raw.xml",
    "android.hardware.ethernet.xml",
    "android.hardware.telephony.xml",
    "android.hardware.usb.accessory.xml",
    "android.hardware.usb.host.xml",
    "android.hardware.uwb.xml",
    "android.hardware.wifi.aware.xml",
    "android.hardware.wifi.direct.xml",
    "android.hardware.wifi.passpoint.xml",
    "android.hardware.wifi.rtt.xml",
    "android.software.verified_boot.xml",
}
# The host's position is the guest's GPS on every device (overlay/gnss), so the product
# declares android.hardware.location and .gps permanently. The GNSS measurement tests of CTS
# fail by design: the host gives positions and no raw measurements.
# The Virtio sound capture stream is the product's microphone. A build
# fingerprint cannot report it only on some boots, so the declaration is
# permanent (CDD 7.8.1 C-0-7) and the audio policy carries its input.
# system_server starts the CompanionDeviceManager service only with
# android.software.companion_device_setup, which the handheld declaration the
# product replaces used to carry; the service runs without Bluetooth.
# The host network service answers for one Wi-Fi station, which is android.hardware.wifi
# and no more: there is no peer-to-peer, Aware, RTT or Passpoint. android.hardware.ethernet
# is not declared, because eth0 is the management NIC and the framework must not manage it.
# system_server starts MidiService only with android.software.midi, which no
# handheld declaration of the platform carries, and applications call
# MidiManager without a null check. Virtual MIDI devices (MidiDeviceService)
# need no hardware transport, so the declaration adds no USB or Bluetooth MIDI.
# FingerprintService starts only with android.hardware.fingerprint, and the
# sensor is the host's biometrics (overlay/fingerprint).
# Android's desktop windows (a large screen's PC mode) are freeform tasks, which
# the activity manager and WM Shell allow only with
# android.software.freeform_window_management.
REQUIRED_FEATURE_NAMES = {
    "android.hardware.location",
    "android.hardware.location.gps",
    "android.hardware.touchscreen",
    "android.hardware.touchscreen.multitouch",
    "android.hardware.touchscreen.multitouch.distinct",
    "android.hardware.touchscreen.multitouch.jazzhand",
    "android.hardware.sensor.accelerometer",
    "android.hardware.sensor.gyroscope",
    "android.hardware.microphone",
    "android.hardware.wifi",
    "android.software.companion_device_setup",
    "android.software.midi",
    "android.hardware.opengles.aep",
    "android.hardware.fingerprint",
    "android.software.freeform_window_management",
}
# The camera features are the host's to decide (overlay/camera): only the permission file of a
# camera layout may declare one, and check_camera compares those files with the generator's.
CAMERA_FEATURE_PREFIX = "android.hardware.camera"


@functools.cache
def camera_layout_files() -> frozenset[str]:
    """The files of the camera layouts, by their path in the target-files archive."""
    return frozenset(camera_layouts.installed())


# The Bluetooth features are not in this set: they are declared in one directory of their own
# and nowhere else (BLUETOOTH_FEATURES).
FORBIDDEN_FEATURE_NAMES = {
    "android.hardware.context_hub",
    "android.hardware.ethernet",
    "android.hardware.telephony",
    "android.hardware.telephony.messaging",
    "android.hardware.usb.accessory",
    "android.hardware.usb.host",
    "android.hardware.uwb",
    "android.hardware.wifi.aware",
    "android.hardware.wifi.direct",
    "android.hardware.wifi.passpoint",
    "android.hardware.wifi.rtt",
}
UML_FSTAB_ENTRIES = (
    "VENDOR/etc/fstab.uml",
    "VENDOR_BOOT/RAMDISK/first_stage_ramdisk/fstab.uml",
)
# The partitions of the read-only system disk the fstab mounts, and nothing else from a disk.
UML_FSTAB_PARTITIONS = ("system", "system_ext", "product", "vendor", "odm")
# /metadata and /data are directories the host shares (darwinfs), mounted in data mode: every
# guest name maps to one host name and nothing is revalidated. /metadata is mounted by the first
# stage, which waits for no source outside /dev; /data at mount_all --late. The bootloader message
# is the file /metadata/misc.
UML_FSTAB_FOLDERS = {
    "/metadata": ("hostmeta", "darwinfs", "nodev,noatime,nosuid,escape_names", "first_stage_mount"),
    "/data": ("hostdata", "darwinfs", "nodev,noatime,nosuid,escape_names", "latemount"),
    "/misc": ("/metadata/misc", "emmc", "defaults", "defaults"),
}
READ_ONLY_FILESYSTEMS = {
    "system_fs_type": "erofs",
    "system_ext_fs_type": "erofs",
    "product_fs_type": "erofs",
    "vendor_fs_type": "erofs",
    "odm_fs_type": "erofs",
}
READ_ONLY_PARTITIONS = ("system", "system_ext", "product", "vendor", "odm")
# The images use mkfs.erofs's defaults apart from the product's compressor and
# cluster size: no other EROFS policy may be set, for a partition or for all.
EROFS_FORBIDDEN_POLICY = (
    "erofs_blocksize",
    "erofs_enable_dedupe",
    "erofs_share_dup_blocks",
    "erofs_use_legacy_compression",
)
EROFS_PARTITION_POLICY = re.compile("^(?:" + "|".join(READ_ONLY_PARTITIONS) + ")_erofs_[a-z_]+$")
EROFS_COMPRESS_HINTS_ENTRY = "META/erofs_default_compress_hints.txt"
VENDOR_SPL_APP_READ = re.compile(
    rb"^\(allow appdomain(?:_[0-9]+)? vendor_security_patch_level_prop(?:_[0-9]+)? "
    rb"\(file \([^)]*\bread\b[^)]*\)\)\)$",
    re.MULTILINE,
)
# Neither /data nor /metadata is a filesystem the build makes: the folders have no casefolding and
# no project quota, so emulated storage folds case itself, and no image properties ask for either.
DATA_CASEFOLD_PROPERTY = ("external_storage.casefold.enabled", "0")
DATA_PROJID_PROPERTY = "external_storage.projid.enabled"
DATA_IMAGE_PROPERTIES = (
    "needs_casefold",
    "needs_projid",
    "userdata_size",
    "userdata_extfs_inode_count",
)
# 3840x2160 in the 16x16 blocks that the VP9 decoder's limits count (240 x 135 = 32,400).
MEDIA_C2_VP9_BLOCK_COUNT = 32_400
MEDIA_C2_SIZE = (3840, 2160)
# The ClearKey DRM HAL maps the shared buffers of applications, which are memfd files labelled with
# the application's domain on a kernel without ashmem (overlay/sepolicy/vendor/hal_drm_clearkey.te).
# The compiled rule names the application domains less the isolated ones through a generated
# attribute, a set expression of the form (and (appdomain) (not (isolated_app_all))).
CLEARKEY_MEMFD_RULE = re.compile(
    rb"^\(allow hal_drm_clearkey_aidl(?:_[0-9]+)? (\S+) \(memfd_file \(([^)]*)\)\)\)$",
    re.MULTILINE,
)
CLEARKEY_MEMFD_PERMISSIONS = frozenset({"getattr", "map", "read", "write"})
# The two example audio HAL processes share one domain and call each other's binder
# (overlay/sepolicy/vendor/hal_audio_default.te).
AUDIO_HAL_SELF_BINDER = re.compile(
    rb"^\(allow hal_audio_default(?:_[0-9]+)? hal_audio_default(?:_[0-9]+)? "
    rb"\(binder \([^)]*\bcall\b[^)]*\)\)\)$",
    re.MULTILINE,
)
# The camera HAL uses the display composer's file descriptors: the present fence that a preview buffer
# comes back with once an activity covers its surface (overlay/sepolicy/vendor/hal_camera_default.te).
CAMERA_HAL_COMPOSER_FENCE = re.compile(
    rb"^\(allow hal_camera_default(?:_[0-9]{6})? hal_graphics_composer(?:_[0-9]{6})? "
    rb"\(fd \([^)]*\buse\b[^)]*\)\)\)$",
    re.MULTILINE,
)
# adbd reports its host in this property and init holds a userspace wakelock while
# it is 1 (adbd's p0011 topic, overlay/config/init.vendor.rc,
# overlay/sepolicy/system_ext/private). The property is system-owned: adbd is a core
# domain, which the platform neverallow keeps from setting a vendor-owned property.
ADB_HOST_PROPERTY = "sys.kernarium.adb.host_connected"
ADB_HOST_PROPERTY_TYPE = "kernarium_adb_host_prop"
# The host application is the adb host of its guest and reaches adbd over virtio-vsock. adbd's p0011
# topics read two launch properties themselves: ro.boot.kernarium.adb_key, the public key the
# application authorizes for the boot, and ro.boot.kernarium.adb_tcp, 0 when the launch has no
# host forward, which keeps adbd off guest TCP (service.adb.listen_addrs would not do, as it is a
# system_prop that vendor_init may not set). The TCP property is a bootloader_prop, which every
# domain may read. The key is the installation's own, and a bootloader_prop is readable by every
# application, so the key has a type of its own (overlay/sepolicy/system_ext/private/
# adb_key_prop.te) that no application may read: adbd reads it, init sets it and dumpstate can
# read it, so a bug report that the user shares can carry the key. The adbd binary sits in its
# APEX, whose payload hints keep it uncompressed so that the verifier reads these names in the
# payload's bytes.
ADBD_APEX = "SYSTEM/apex/com.android.adbd.apex"
ADBD_BINARY = "bin/adbd"
ADB_KEY_PROPERTY = "ro.boot.kernarium.adb_key"
ADB_KEY_PROPERTY_TYPE = "kernarium_adb_key_prop"
ADBD_LAUNCH_PROPERTIES = (ADB_KEY_PROPERTY, "ro.boot.kernarium.adb_tcp")
# No application may read the key. The platform lists the concrete types that run applications in
# the attributes below (untrusted_app_29, untrusted_app_34, runas_app, sdk_sandbox_34, ...), and
# a rule is written against a concrete type or a generated attribute, so a rule for
# untrusted_app_34 does not reach the name untrusted_app. The check reads every concrete member,
# after the names that a rule is most likely to use.
ADB_KEY_APP_DOMAINS = (
    "appdomain",
    "untrusted_app",
    "isolated_app",
    "ephemeral_app",
    "platform_app",
    "priv_app",
    "system_app",
)
ADB_KEY_APP_ATTRIBUTES = ("appdomain", "untrusted_app_all", "isolated_app_all", "sdk_sandbox_all")
# The policies that may add application domains: the platform's, the vendor's and system_ext's, and
# the product's and the odm's when the image has them.
APP_POLICY_CIL = ("PRODUCT/etc/selinux/product_sepolicy.cil", "ODM/etc/selinux/odm_sepolicy.cil")
# The key rule of p0011 reads the guest's debugging setting: AdbService records USB debugging in
# persist.sys.usb.config (route p0007) and wireless debugging is persist.adb.tls_server.enable. adbd
# offers any key but the host's only while one is on, and logs the refusal line otherwise; the line
# is what only the guard topic adds, as stock adbd already holds the property names.
ADBD_DEBUGGING_PROPERTIES = ("persist.sys.usb.config", "persist.adb.tls_server.enable")
ADBD_REFUSAL_MARKER = b"kernarium: key refused, debugging is off"
# A guest that boots without ADB authorization is an unattended test host, and the p0011 bypass
# topic starts LineageOS's adb_root service with rooted debugging on for it. Only a debuggable
# build can act on that: a user build has no init trigger that restarts adbd as root, so adbd would
# announce a restart that never comes and `adb root` would hang. The topic leaves the switch off on
# a build that is not debuggable and logs this line; it is what only the guarded topic adds.
ADB_ROOT_BINARY = "SYSTEM_EXT/bin/adb_root"
ADB_ROOT_GUARD_MARKER = b"kernarium: rooted debugging stays off, this build is not debuggable"
CIL_PLATFORM_VERSION_SUFFIX = re.compile(r"_[0-9]{6}$")
CIL_PROPERTY_SET_RULE = re.compile(
    rb"^\(allow (\S+) (\S+) \(property_service \(([^)]*)\)\)\)$", re.MULTILINE
)
CIL_FILE_ALLOW_RULE = re.compile(rb"^\(allow (\S+) (\S+) \(file \(([^)]*)\)\)\)$", re.MULTILINE)
# An attribute's set: a list of names, or a set expression such as
# (and (domain) (not (appdomain coredomain))).
CIL_TYPE_ATTRIBUTE_SET = re.compile(rb"^\(typeattributeset (\S+) (\(.*\))\)$", re.MULTILINE)
CIL_SET_OPERATORS = frozenset({"all", "and", "not", "or", "xor"})
INIT_PROPERTY_TRIGGER = re.compile(r"property:([^=\s&]+)=")
# The property_contexts of every partition, in the order libselinux merges them.
PROPERTY_CONTEXT_FILES = (
    "SYSTEM/etc/selinux/plat_property_contexts",
    "SYSTEM_EXT/etc/selinux/system_ext_property_contexts",
    "PRODUCT/etc/selinux/product_property_contexts",
    "VENDOR/etc/selinux/vendor_property_contexts",
    "ODM/etc/selinux/odm_property_contexts",
)
CIL_DONTAUDIT_RULE = re.compile(rb"^\(dontaudit (\S+) (\S+) \((\w+) \(([^)]*)\)\)\)$", re.MULTILINE)
CIL_ALLOW_RULE = re.compile(rb"^\(allow (\S+) (\S+) \((\w+) \(([^)]*)\)\)\)$", re.MULTILINE)
CIL_NEVERALLOW_RULE = re.compile(
    rb"^\(neverallow (\S+) (\S+) \((\w+) \(([^)]*)\)\)\)$", re.MULTILINE
)
CIL_PERMISSIVE_TYPE = re.compile(rb"^\(typepermissive (\S+)\)$", re.MULTILINE)
CIL_TYPE_ATTRIBUTE = re.compile(rb"\(typeattribute\s+([^\s()]+)\s*\)")
# A CIL token: a comment, a string, a parenthesis or a name.
CIL_TOKEN = re.compile(r';[^\n]*|"[^"\n]*"|[()]|[^\s();"]+')
# The statements cil_statements returns.
CIL_ACCESS_RULES = frozenset(
    {"allow", "auditallow", "dontaudit", "allowx", "auditallowx", "dontauditx"}
)
CIL_LABEL_RULES = frozenset({"typetransition", "typechange", "typemember", "rangetransition"})
CIL_STATEMENTS = (
    CIL_ACCESS_RULES | CIL_LABEL_RULES | {"typeattributeset", "typealiasactual", "typepermissive"}
)
# The only domain that may be permissive, and only in the diagnostics build: the userdebug
# root shell. A user build has none.
PERMISSIVE_DOMAINS = {"user": frozenset(), "userdebug": frozenset({"su"})}
# What only a debuggable build installs (PRODUCT_PACKAGES_DEBUG, adbd's debuggable block): the
# root shell, `remount` and `procmem`. A user build must carry none of them; a userdebug build
# must carry the root shell the diagnostics need.
DEBUG_ONLY_ENTRIES = ("SYSTEM/xbin/su", "SYSTEM/bin/remount", "SYSTEM/bin/procmem")
DEBUG_REQUIRED_ENTRIES = ("SYSTEM/xbin/su",)
SUSPEND_BLOCKER_SERVICE = ("suspend_blocker", "/vendor/bin/suspend_blocker")
# The framework's host network service leases its address on wlan0, which the tool gives it as the
# boot's network mode wants (a mirror of the host's primary path, or the kernel's hostnet0) at
# post-fs-data (overlay/config/init.vendor.rc, tools/kernarium_net_setup.cpp).
NET_SETUP_SERVICE = ("kernarium_net_setup", "/vendor/bin/kernarium_net_setup")
NET_SETUP_TRIGGER = "post-fs-data"
NET_SETUP_TRANSITION = re.compile(
    rb"^\(typetransition init(?:_[0-9]+)? kernarium_net_setup_exec process kernarium_net_setup\)$",
    re.MULTILINE,
)
# Once boot has settled, and then every while, a script kills the cached processes of a
# reviewed list of system apps (overlay/tools/kernarium_reclaim_boot_apps.sh), in a core domain of
# its own on system_ext (overlay/sepolicy/system_ext/private); after the first look a package must
# have stayed cached for the script's age. The same script runs once more, with "now", whenever
# the host services set sys.kernarium.reclaim_apps as the host application leaves the foreground.
# Their receivers and bindings stay; only `cmd activity kill` runs on them, which kills nothing the
# system would not have chosen, and never `kill-all` or `force-stop`, which cancel alarms and jobs.
# Each entry is a package and the names of its processes.
RECLAIM_SERVICE = ("kernarium_reclaim_boot_apps", "/system_ext/bin/kernarium_reclaim_boot_apps.sh")
RECLAIM_TRIGGER = "property:sys.boot_completed=1"
RECLAIM_NOW_SERVICE = "kernarium_reclaim_apps_now"
RECLAIM_NOW_PROPERTY = "sys.kernarium.reclaim_apps"
RECLAIM_NOW_PROPERTY_TYPE = "kernarium_reclaim_apps_prop"
RECLAIM_NOW_TRIGGER = f"property:sys.boot_completed=1 && property:{RECLAIM_NOW_PROPERTY}=*"
# The product has no odsign: init waits for its key in post-fs-data and for its
# verification at zygote-start, so the script sets both, and a failed
# verification, before post-fs-data.
NO_ODSIGN_RC = "SYSTEM_EXT/etc/init/init.kernarium_no_odsign.rc"
# Boot readahead: the second boot of a build records the pages it reads, and later boots read them
# ahead, the read-only partitions' from early-init and the APEXes' at post-fs-data. No record covers
# /data: each records only the APEXes or leaves /data out.
PREFETCH_RC = "SYSTEM_EXT/etc/init/init.kernarium_prefetch.rc"
PREFETCH_ENABLED = "ro.prefetch_boot.enabled"
PREFETCH_GATE = " && property:ro.prefetch_boot.enabled=true"
PREFETCH_ACTIONS = {
    "early-init" + PREFETCH_GATE: ("start kernarium_prefetch_replay",),
    "init" + PREFETCH_GATE: (
        "start kernarium_prefetch_record",
        "start kernarium_prefetch_apex_record",
    ),
    "post-fs-data" + PREFETCH_GATE: ("start kernarium_prefetch_apex_replay",),
    "property:sys.boot_completed=1" + PREFETCH_GATE: ("setprop prefetch_boot.record_stop 1",),
}
PREFETCH_SERVICES = (
    "kernarium_prefetch_record",
    "kernarium_prefetch_replay",
    "kernarium_prefetch_apex_record",
    "kernarium_prefetch_apex_replay",
)
NO_ODSIGN_TRIGGER = "post-fs"
NO_ODSIGN_COMMANDS = (
    "setprop odsign.verification.success 0",
    "setprop odsign.key.done 1",
    "setprop odsign.verification.done 1",
)
RECLAIM_SETTLE = "settle=120"
RECLAIM_INTERVAL = "interval=120"
RECLAIM_AGE = "age=300"
RECLAIM_APPS = (
    ("android.ext.services", (".adservices", "android.ext.services")),
    ("com.stevesoltys.seedvault", ("com.stevesoltys.seedvault",)),
    ("org.calyxos.backup.contacts", ("org.calyxos.backup.contacts",)),
    ("com.android.localtransport", ("com.android.localtransport",)),
    ("com.android.rkpdapp", ("com.android.rkpdapp",)),
    ("com.android.statementservice", ("com.android.statementservice",)),
    ("com.android.healthconnect.controller", ("com.android.healthconnect.controller",)),
    # The SMS provider's process is named com.android.phone.
    ("com.android.providers.telephony", ("com.android.phone",)),
    ("com.kernarium.icons", ("com.kernarium.icons",)),
    ("com.android.settings", ("com.android.settings",)),
    ("com.android.permissioncontroller", ("com.android.permissioncontroller",)),
    ("com.android.photopicker", ("com.android.photopicker",)),
    ("com.android.keychain", ("com.android.keychain",)),
    ("org.protonaosp.deviceconfig", ("org.protonaosp.deviceconfig",)),
    ("com.android.printspooler", ("com.android.printspooler",)),
    ("com.android.externalstorage", ("com.android.externalstorage",)),
    # The contacts and download providers run in the shared processes of their uids.
    ("com.android.providers.contacts", ("android.process.acore",)),
    ("com.android.providers.downloads", ("android.process.media",)),
)
RECLAIM_KILL = 'cmd activity kill --user 0 "$pkg"'
RECLAIM_SCRIPT_REQUIRED = (
    "dumpsys activity lru",
    RECLAIM_KILL,
    RECLAIM_SETTLE,
    RECLAIM_INTERVAL,
    RECLAIM_AGE,
)
RECLAIM_SCRIPT_FORBIDDEN = (
    "kill-all",
    "force-stop",
    "kill -9",
    "kill -KILL",
    "kill -s",
    "pm disable",
    "pm clear",
    "pm uninstall",
    "set-inactive",
    "stop-app",
)
# Outside the one reviewed kill, the script runs nothing that ends a process (a command word, not part
# of a dotted name), and it assigns the list once.
RECLAIM_OTHER_KILL = re.compile(r"(?<![\w.])(?:kill|pkill|killall|am)(?![\w.])|force-stop")
RECLAIM_LIST_ASSIGNMENT = re.compile(r"\breclaim_list\s*\+?=")
RECLAIM_LIST = re.compile(r"^reclaim_list='\n(.*?)^'$", re.MULTILINE | re.DOTALL)
RECLAIM_TRANSITION = re.compile(
    rb"^\(typetransition init(?:_[0-9]+)? kernarium_reclaim_boot_apps_exec process "
    rb"kernarium_reclaim_boot_apps\)$",
    re.MULTILINE,
)
# Once boot completes a script applies the host's time zone, which the host application passes
# at every start (ro.boot.kernarium.timezone), through the platform's own setter, in a core domain
# of its own on system_ext (overlay/tools/kernarium_time_zone.sh, overlay/sepolicy/system_ext/
# private). The guest follows the host only while nobody in the guest has chosen a zone: the
# user's "Set time zone automatically" (Settings.Global.auto_time_zone, which the script reads and
# never writes) is not off, and the zone is still the one the script applied last, which it
# records in a marker property of its own. The platform has no automatic time zone here, so
# Settings has no switch and its zone picker is the only choice, which does not turn the setting
# off. The domain sets no time zone property: system_server writes persist.sys.timezone.
TIME_ZONE_SERVICE = ("kernarium_time_zone", "/system_ext/bin/kernarium_time_zone.sh")
TIME_ZONE_TRIGGER = "property:sys.boot_completed=1"
TIME_ZONE_MARKER = "persist.sys.kernarium.timezone_applied"
TIME_ZONE_MARKER_TYPE = "kernarium_time_zone_prop"
TIME_ZONE_SCRIPT_REQUIRED = (
    "ro.boot.kernarium.timezone",
    "cmd settings get global auto_time_zone",
    'cmd alarm set-timezone "$zone"',
    TIME_ZONE_MARKER,
    'setprop "$marker" "$zone"',
)
TIME_ZONE_SCRIPT_FORBIDDEN = (
    "settings put",
    "setprop persist.sys.timezone",
    "time_zone_detector",
    "set_auto_detection",
    "svc ",
)
TIME_ZONE_TRANSITION = re.compile(
    rb"^\(typetransition init(?:_[0-9]+)? kernarium_time_zone_exec process "
    rb"kernarium_time_zone\)$",
    re.MULTILINE,
)
# Android hides its on-screen keyboard while a hardware keyboard is attached unless the user's
# "Show on-screen keyboard" (Settings.Secure.show_ime_with_hard_keyboard) is on. The product's
# default is off, which SettingsProvider writes only when it first creates a guest's settings, so
# once boot completes a script changes a stored 1 to 0 in a guest that started with an older release,
# once (overlay/tools/kernarium_keyboard_default.sh, in a core domain of its own on system_ext in
# overlay/sepolicy/system_ext/private). A marker property records that it has looked, so a person who
# turns the setting on afterwards keeps it on.
KEYBOARD_DEFAULT_SERVICE = (
    "kernarium_keyboard_default",
    "/system_ext/bin/kernarium_keyboard_default.sh",
)
KEYBOARD_DEFAULT_TRIGGER = "property:sys.boot_completed=1"
KEYBOARD_DEFAULT_MARKER = "persist.sys.kernarium.keyboard_default"
KEYBOARD_DEFAULT_MARKER_TYPE = "kernarium_keyboard_default_prop"
KEYBOARD_DEFAULT_SCRIPT_REQUIRED = (
    "cmd settings get secure show_ime_with_hard_keyboard",
    "cmd settings put secure show_ime_with_hard_keyboard 0",
    KEYBOARD_DEFAULT_MARKER,
    'setprop "$marker" 1',
)
KEYBOARD_DEFAULT_SCRIPT_FORBIDDEN = (
    "settings put secure show_ime_with_hard_keyboard 1",
    "settings put global",
    "settings put system",
    "settings delete",
    "settings reset",
    "--user",
    "svc ",
)
# "Stay awake" while charging (Settings.Global.stay_on_while_plugged_in) is off, as on a phone: the
# product's default is off (the SettingsProvider overlay), and a script of the same shape turns it
# off once in a guest that an older release created with it on
# (overlay/tools/kernarium_screen_default.sh, in a core domain of its own).
SCREEN_DEFAULT_SERVICE = ("kernarium_screen_default", "/system_ext/bin/kernarium_screen_default.sh")
SCREEN_DEFAULT_MARKER = "persist.sys.kernarium.screen_default"
SCREEN_DEFAULT_MARKER_TYPE = "kernarium_screen_default_prop"
SCREEN_DEFAULT_SCRIPT_REQUIRED = (
    "cmd settings get global stay_on_while_plugged_in",
    "cmd settings put global stay_on_while_plugged_in 0",
    SCREEN_DEFAULT_MARKER,
    'setprop "$marker" 1',
)
SCREEN_DEFAULT_SCRIPT_FORBIDDEN = (
    "settings put secure",
    "settings put system",
    "settings delete",
    "settings reset",
    "--user",
    "svc ",
)


class SettingsDefaultScript(NamedTuple):
    """A script that moves a guest an older release created to one of the product's defaults, once."""

    service: str
    executable: str
    marker: str
    marker_type: str
    required: tuple[str, ...]
    forbidden: tuple[str, ...]
    # What the script may do, and the name of its domain in messages.
    allowed: str
    label: str

    @property
    def transition(self) -> re.Pattern[bytes]:
        return re.compile(
            rb"^\(typetransition init(?:_[0-9]+)? "
            + re.escape(self.service.encode())
            + rb"_exec process "
            + re.escape(self.service.encode())
            + rb"\)$",
            re.MULTILINE,
        )


SETTINGS_DEFAULT_SCRIPTS = (
    SettingsDefaultScript(
        *KEYBOARD_DEFAULT_SERVICE,
        KEYBOARD_DEFAULT_MARKER,
        KEYBOARD_DEFAULT_MARKER_TYPE,
        KEYBOARD_DEFAULT_SCRIPT_REQUIRED,
        KEYBOARD_DEFAULT_SCRIPT_FORBIDDEN,
        "read the on-screen keyboard setting and turn it off, once",
        "keyboard default",
    ),
    SettingsDefaultScript(
        *SCREEN_DEFAULT_SERVICE,
        SCREEN_DEFAULT_MARKER,
        SCREEN_DEFAULT_MARKER_TYPE,
        SCREEN_DEFAULT_SCRIPT_REQUIRED,
        SCREEN_DEFAULT_SCRIPT_FORBIDDEN,
        "read stay awake while charging and turn it off, once",
        "screen default",
    ),
)
# The launcher-application command of Add to Home Screen (overlay/app_shortcuts) is a Java tool
# started through app_process: a wrapper script and a jar on system_ext. It keeps no property and no
# file, so it has no policy of its own for the verifier to check.
APPS_COMMAND = "kernarium_apps"
APPS_WRAPPER = "SYSTEM_EXT/bin/kernarium_apps"
APPS_JAR = "SYSTEM_EXT/framework/kernarium_apps.jar"
APPS_CLASS = "com.kernarium.apps.Main"
APPS_WRAPPER_REQUIRED = (
    "#!/system/bin/sh",
    "CLASSPATH=$base/framework/kernarium_apps.jar",
    "base=/system_ext",
    f"exec app_process $base/bin {APPS_CLASS}",
)
# The media reader of the Lock Screen's Now Playing (overlay/media_bridge) is the same kind of shell tool. It keeps no
# property and no file and the shell domain reaches the media session service as it is, so it has no policy of its own
# for the verifier to check; the property that names its protocol version is the publisher's to read.
MEDIA_COMMAND = "kernarium_media"
MEDIA_WRAPPER = "SYSTEM_EXT/bin/kernarium_media"
# The mode of an installed file is the one that the partition's filesystem config gives it, not the one of the file
# in the target-files tree (the build stages a command as 644 and installs it as 755).
SYSTEM_EXT_FILESYSTEM_CONFIG = "META/system_ext_filesystem_config.txt"
MEDIA_FILESYSTEM_PATH = "system_ext/bin/kernarium_media"
MEDIA_JAR = "SYSTEM_EXT/framework/kernarium_media.jar"
MEDIA_CLASS = "com.kernarium.media.Main"
MEDIA_WRAPPER_REQUIRED = (
    "#!/system/bin/sh",
    "CLASSPATH=$base/framework/kernarium_media.jar",
    "base=/system_ext",
    f"exec app_process $base/bin {MEDIA_CLASS}",
)
# The host makes /metadata and /metadata/misc without labels, and the platform's init.rc labels
# both first thing at early-init, before any other script's early-init action (the boot readahead
# reads /metadata/prefetch from there): init parses init.rc before every script it imports or finds.
PLATFORM_INIT_RC = "SYSTEM/etc/init/hw/init.rc"
METADATA_RESTORECON = ("restorecon /metadata", "restorecon /metadata/misc")
# The bootloader message's type, and the domains that write it: those AOSP lets write the misc
# block device that the image runs (overlay/sepolicy/system_ext/private/kernarium_misc.te).
MISC_PATH = "/metadata/misc"
MISC_TYPE = "kernarium_misc_file"
MISC_WRITERS = ("init", "uncrypt", "vold")
MISC_ACCESS = frozenset({"getattr", "open", "read", "write"})
# The product init script names no data disk partition and runs no ext4 tool.
UML_INIT_DISK_TOKENS = (
    "/dev/block/by-name/metadata",
    "/dev/block/by-name/misc",
    "/dev/block/by-name/userdata",
    "e2fsck",
    "resize2fs",
)
# adbd keeps running for the host whatever the debugging setting: init starts it again after
# any stop.
ADBD_KEEP_ALIVE_TRIGGER = "property:init.svc.adbd=stopped"
ADBD_KEEP_ALIVE_COMMAND = "start adbd"
UML_INIT_REQUIRED = (
    "mount_all --early",
    "mount_all --late",
    "ro.hardware.audio.primary",
    "setprop service.adb.tcp.port ${ro.boot.kernarium.adb_port:-5555}",
    "start adbd",
)
# Only Kernarium passes a display density, so the product init script copies
# it inside an action gated on its presence; an unconditional copy fails on
# every standalone macOS boot.
UML_INIT_DENSITY_TRIGGER = "early-init && property:ro.boot.lcd_density=*"
UML_INIT_DENSITY_COPY = "setprop ro.sf.lcd_density ${ro.boot.lcd_density}"
# The framework scales its ANR, watchdog and input timeouts by the hardware timeout
# multiplier, which every launcher passes from the guest's vCPU count; the tracked
# command line does not set it. The copy defaults to 5 for a launch that passes none,
# because an unset property leaves the framework's scale at 1.
UML_INIT_TIMEOUT_COPY = "setprop ro.hw_timeout_multiplier ${ro.boot.hw_timeout_multiplier:-5}"
UML_INIT_TIMEOUT_PROPERTY = "setprop ro.hw_timeout_multiplier "
# A launch may add one ART option for a measurement; the boot image keeps its address.
UML_INIT_ART_OPTION_TRIGGER = "early-init && property:ro.boot.kernarium.art_option=*"
UML_INIT_ART_OPTION_COPY = (
    'setprop dalvik.vm.extra-opts "-Xnorelocate ${ro.boot.kernarium.art_option}"'
)
# KeyMint starts at post-fs, ahead of keystore2 and the early HALs at post-fs-data:
# keystore2 looks for an unregistered KeyMint only every 100 ms.
UML_INIT_KEYMINT_TRIGGER = "post-fs"
UML_INIT_KEYMINT_START = "start vendor.keymint-default"
# The boot command line expedites RCU grace periods until boot completes; the
# product init script then restores normal ones.
UML_INIT_RCU_TRIGGER = "property:sys.boot_completed=1"
UML_INIT_RCU_RESTORE = "write /sys/kernel/rcu_expedited 0"
# Compressed swap: one zram entry in the fstab, turned on once boot completes so
# that boot itself compresses nothing.
UML_ZRAM_DEVICE = "/dev/block/zram0"
UML_SWAPON_COMMAND = "swapon_all /vendor/etc/fstab.uml"
# The inherited Cuttlefish graphics script also copied the goldfish composer
# mode and the ANGLE feature overrides; this product has neither, and their
# androidboot sources never exist. It also told SurfaceFlinger to ignore the
# present fences, which keeps hardware vsync on while nothing is drawn; the
# virtio-gpu display's fences are reliable (PRESENT_FENCE_PROPERTY).
UML_INIT_FORBIDDEN = (
    "ro.vendor.hwcomposer.mode",
    "debug.angle.",
    "debug.sf.vsync_reactor_ignore_present_fences",
    "metrics_helper",
    "rename_eth0",
    "setup_wifi",
    "socket_vsock_proxy",
    "/dev/hvc",
    "/dev/block/by-name/custom",
)


def error(message: str) -> SystemExit:
    return SystemExit(f"Android target-files verifier: {message}")


def fail(message: str) -> None:
    raise error(message)


def sha256_member(archive: zipfile.ZipFile, info: zipfile.ZipInfo) -> str:
    digest = hashlib.sha256()
    with archive.open(info) as source:
        while chunk := source.read(1 << 20):
            digest.update(chunk)
    return digest.hexdigest()


def safe_name(name: str) -> PurePosixPath:
    if not name or "\\" in name or "\0" in name:
        fail(f"unsafe archive path: {name!r}")
    path = PurePosixPath(name)
    if path.is_absolute() or any(part in ("", ".", "..") for part in path.parts):
        fail(f"unsafe archive path: {name!r}")
    if str(path) != name:
        fail(f"non-normalized archive path: {name!r}")
    return path


def reject_module_payload(path: PurePosixPath) -> None:
    lowered = tuple(part.lower() for part in path.parts)
    if (
        any(part in DLKM_COMPONENTS for part in lowered)
        and str(path) not in DLKM_COMPATIBILITY_ENTRIES
    ):
        fail(f"DLKM payload is forbidden: {path}")
    basename = lowered[-1]
    if basename == "dlkm_loader":
        fail(f"kernel module loader is forbidden: {path}")
    if android_image.is_module_payload(basename):
        fail(f"kernel module or module metadata is forbidden: {path}")
    if any(lowered[index : index + 2] == ("lib", "modules") for index in range(len(lowered) - 1)):
        fail(f"kernel module directory is forbidden: {path}")


def reject_nonstatic_payload(path: PurePosixPath) -> None:
    canonical = str(path)
    if path.parts[0] == "SYSTEM_OTHER":
        fail(f"system_other payload is forbidden: {path}")
    if canonical in FORBIDDEN_STATIC_ENTRIES:
        fail(f"nonstatic image or metadata is forbidden: {path}")
    if canonical in UNUSED_COMPONENT_ENTRIES:
        fail(f"unused component is forbidden: {path}")
    if path.name in FORBIDDEN_APEX_FILENAMES and "apex" in path.parts:
        fail(f"unneeded APEX payload is forbidden: {path}")
    if path.name in FORBIDDEN_EXECUTABLE_FILENAMES:
        fail(f"unneeded static-layout executable is forbidden: {path}")
    if path.parts[:2] == ("OTA", "bin"):
        fail(f"OTA tool payload is forbidden: {path}")
    if path.parts[0] == "IMAGES" and path.name.endswith("_dlkm.img"):
        fail(f"DLKM image is forbidden: {path}")
    if path.name.startswith("fstab.cf.") and path.parts[0] in {"VENDOR", "VENDOR_BOOT"}:
        fail(f"Cuttlefish fstab is forbidden: {path}")
    if any(part in FORBIDDEN_APP_DIRECTORIES for part in path.parts):
        fail(f"unneeded built-in application payload is forbidden: {path}")
    if (
        path.name in FORBIDDEN_FEATURE_DECLARATIONS
        and "permissions" in path.parts
        and canonical not in BLUETOOTH_FEATURE_FILES
    ):
        fail(f"absent hardware feature declaration is forbidden: {path}")


# The platform's compiled policy (plat_sepolicy.cil) is 3.4 MB; the bound leaves
# room for it to grow about fivefold. The vendor and system_ext policies are
# a few hundred kilobytes and keep the default bound.
PLATFORM_POLICY_LIMIT = 16 << 20


def read_small(archive: zipfile.ZipFile, info: zipfile.ZipInfo, limit: int = 1 << 20) -> bytes:
    if info.is_dir() or info.file_size > limit:
        fail(f"policy file is missing or unexpectedly large: {info.filename}")
    try:
        return archive.read(info)
    except (zipfile.BadZipFile, zlib.error, OSError) as problem:
        fail(f"cannot read {info.filename} from the archive: {problem}")


def check_apex_payload_filesystem(archive: zipfile.ZipFile, info: zipfile.ZipInfo) -> None:
    """An APEX payload is EROFS compressed as the partitions are."""
    try:
        with zipfile.ZipFile(io.BytesIO(archive.read(info))) as apex:
            payload = apex.getinfo("apex_payload.img")
            with apex.open(payload) as source:
                prefix = source.read(APEX_PAYLOAD_MAGIC_SIZE)
                # SystemConfig reads the permission files of every APEX with the flags that allow features:
                # the .xml files of a payload stay readable in its bytes (the compress hints), and a declaration
                # of either Bluetooth feature there would give a host that offers none an adapter.
                chunk, carry = prefix, b""
                while chunk:
                    window = carry + chunk
                    if BLUETOOTH_FEATURE_DECLARATION.search(window):
                        fail(
                            f"APEX {info.filename} declares a Bluetooth feature: only {BLUETOOTH_PERMISSION_DIRECTORY} does"
                        )
                    # A window of raw bytes cannot tell a comment from an element (a comment may open in an earlier
                    # window, or in another file of the payload), so a match inside a comment is refused too: the
                    # safe side. A file that parses is read by its elements (overrides_bluetooth_settings).
                    if BLUETOOTH_COMPONENT_OVERRIDE.search(window):
                        fail(
                            f"APEX {info.filename} overrides a Settings page that needs Bluetooth: only "
                            f"{BLUETOOTH_SETTINGS_FILE} does"
                        )
                    carry = window[-512:]
                    chunk = source.read(1 << 20)
    except (KeyError, OSError, zipfile.BadZipFile) as error:
        fail(f"cannot inspect APEX payload {info.filename}: {error}")
    if prefix[EXT4_MAGIC_OFFSET : EXT4_MAGIC_OFFSET + len(EXT4_MAGIC)] == EXT4_MAGIC:
        fail(f"APEX payload must use compressed erofs, not ext4: {info.filename}")
    if prefix[android_image.EROFS_SUPERBLOCK_OFFSET :][:4] != android_image.EROFS_MAGIC:
        fail(f"APEX payload must use compressed erofs: {info.filename}")
    check_erofs_superblock(f"APEX payload {info.filename}", prefix)


def init_services(payload: str) -> dict[str, tuple[str, list[str]]]:
    """Map each service of an init script to its executable and its option lines."""
    services: dict[str, tuple[str, list[str]]] = {}
    options: list[str] | None = None
    for raw in payload.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        fields = line.split()
        if fields[0] == "service" and len(fields) >= 3:
            options = []
            services[fields[1]] = (fields[2], options)
        elif fields[0] in ("on", "import"):
            options = None
        elif options is not None and raw[:1].isspace():
            options.append(" ".join(fields))
    return services


def check_init_keychords(init_payload: str) -> None:
    """No service starts on a keychord: init counts keys across every input device, so with a
    hardware keyboard attached ordinary typing would start it (Cuttlefish's bugreport chord was A+B)."""
    for name, (_, options) in init_services(init_payload).items():
        for option in options:
            if option.split()[0] == "keycodes":
                fail(
                    f"UML init policy starts {name} on a keychord ('{option}'): init fires it whenever "
                    "those keys are down together on any input device, so typing on a hardware keyboard "
                    "would start it"
                )


def check_suspend_blocker(init_payload: str, actions: dict[str, list[str]]) -> None:
    """The wakelock that keeps the guest awake runs exactly while an adb host is connected."""
    name, executable = SUSPEND_BLOCKER_SERVICE
    service = init_services(init_payload).get(name)
    if service is None or service[0] != executable:
        fail(f"UML init policy does not declare the {name} service at {executable}")
    if "disabled" not in service[1]:
        fail(f"UML init policy starts {name} with its class instead of on an adb host")
    for trigger, commands in actions.items():
        if f"start {name}" in commands and trigger != f"property:{ADB_HOST_PROPERTY}=1":
            fail(f"UML init policy starts {name} under '{trigger}'")
    if f"start {name}" not in actions.get(f"property:{ADB_HOST_PROPERTY}=1", []):
        fail(f"UML init policy does not start {name} while an adb host is connected")
    if f"stop {name}" not in actions.get(f"property:{ADB_HOST_PROPERTY}=0", []):
        fail(f"UML init policy does not stop {name} when the last adb host leaves")


def check_zram_swap(actions: dict[str, list[str]]) -> None:
    """Swap goes on when boot completes and at no other point."""
    if actions.get(UML_INIT_RCU_TRIGGER, []).count(UML_SWAPON_COMMAND) != 1:
        fail(f"UML init policy does not run '{UML_SWAPON_COMMAND}' once at {UML_INIT_RCU_TRIGGER}")
    for trigger, commands in actions.items():
        for command in commands:
            if command.startswith("swapon_all") and (
                trigger != UML_INIT_RCU_TRIGGER or command != UML_SWAPON_COMMAND
            ):
                fail(f"UML init policy turns swap on under '{trigger}': {command}")


def check_zram_fstab(fstab: bytes, label: str) -> None:
    """The fstab names one zram swap entry that sizes itself from the RAM."""
    entries = [
        fields
        for fields in (line.split() for line in fstab.decode("utf-8", errors="strict").splitlines())
        if fields and not fields[0].startswith("#") and fields[2:3] == ["swap"]
    ]
    if len(entries) != 1 or entries[0][0] != UML_ZRAM_DEVICE:
        fail(f"UML fstab must have exactly one swap entry, on {UML_ZRAM_DEVICE}: {label}")
    flags = entries[0][4].split(",") if len(entries[0]) > 4 else []
    if not any(flag.startswith("zramsize=") and flag.endswith("%") for flag in flags):
        fail(f"UML fstab swap entry has no zramsize percentage: {label}")


def fstab_entries(fstab: bytes) -> list[list[str]]:
    """The fields of each entry of an fstab, without its comments."""
    return [
        fields
        for fields in (line.split() for line in fstab.decode("utf-8", errors="strict").splitlines())
        if fields and not fields[0].startswith("#")
    ]


def check_folder_fstab(fstab: bytes, label: str) -> None:
    """/metadata and /data are the host's folders and /misc a file in /metadata; the only disk is
    the read-only system disk, and nothing is ext4."""
    entries = fstab_entries(fstab)
    for mount_point, (source, fs_type, options, flags) in UML_FSTAB_FOLDERS.items():
        found = [fields for fields in entries if fields[1:2] == [mount_point]]
        if found != [[source, mount_point, fs_type, options, flags]]:
            fail(
                f"UML fstab must mount {mount_point} once as '{source} {mount_point} {fs_type} "
                f"{options} {flags}': {label} has {[' '.join(fields) for fields in found]}"
            )
    for fields in entries:
        if fields[0].startswith("/dev/block/by-name/") and (
            fields[0].removeprefix("/dev/block/by-name/") not in UML_FSTAB_PARTITIONS
        ):
            fail(f"UML fstab names a partition of no disk the guest has: {fields[0]} in {label}")
        if fields[2:3] in (["ext4"], ["f2fs"]):
            fail(f"UML fstab mounts a writable disk filesystem: {' '.join(fields)} in {label}")


def check_metadata_restorecon(init_rc: str) -> None:
    """init.rc labels /metadata and the bootloader message before any other early-init action."""
    commands: list[str] | None = None
    for raw in init_rc.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        keyword, _, rest = line.partition(" ")
        if commands is None:
            if keyword == "on" and " ".join(rest.split()) == "early-init":
                commands = []
            continue
        if not raw[:1].isspace():
            break
        commands.append(" ".join(line.split()))
    if commands is None:
        fail(f"{PLATFORM_INIT_RC} has no early-init action")
    if tuple(commands[: len(METADATA_RESTORECON)]) != METADATA_RESTORECON:
        fail(
            f"{PLATFORM_INIT_RC} does not start its first early-init action with "
            f"{' and '.join(repr(command) for command in METADATA_RESTORECON)}: the host's "
            "/metadata and bootloader message would stay unlabeled"
        )


def check_misc_policy(policies: tuple[bytes, ...], system_ext_file_contexts: bytes) -> None:
    """The bootloader message has a type of its own, which init, uncrypt and vold alone may write."""
    label = file_context_label(system_ext_file_contexts, MISC_PATH)
    if label != f"u:object_r:{MISC_TYPE}:s0":
        fail(f"system_ext file contexts label {MISC_PATH} {label}, not {MISC_TYPE}")
    granted: dict[tuple[str, str, str], set[str]] = {}
    for policy in policies:
        for match in CIL_ALLOW_RULE.finditer(policy):
            key = tuple(
                CIL_PLATFORM_VERSION_SUFFIX.sub("", value.decode())
                for value in match.group(1, 2, 3)
            )
            granted.setdefault(key, set()).update(match.group(4).decode().split())
    writers = sorted(
        {
            source
            for (source, target, object_class), permissions in granted.items()
            if target == MISC_TYPE and object_class == "file" and permissions & {"write", "append"}
        }
    )
    if writers != sorted(MISC_WRITERS):
        fail(f"{MISC_TYPE} is writable by {writers}, not by {sorted(MISC_WRITERS)} alone")
    for writer in MISC_WRITERS:
        missing = MISC_ACCESS - granted.get((writer, MISC_TYPE, "file"), set())
        if missing:
            fail(f"policy does not give {writer} {sorted(missing)} on {MISC_TYPE}:file")
    if "relabelto" not in granted.get(("init", MISC_TYPE, "file"), set()):
        fail(f"policy does not let init label {MISC_PATH} {MISC_TYPE}")
    if "search" not in granted.get(("uncrypt", "metadata_file", "dir"), set()):
        fail("policy does not let uncrypt search /metadata for the bootloader message")


def check_data_storage_properties(
    archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo], misc_info: dict[str, str]
) -> None:
    """Emulated storage folds case itself and uses no project quota, and no userdata image is made."""

    def values(name: str, key: str) -> list[str]:
        if name not in infos:
            return []
        lines = read_small(archive, infos[name]).decode("utf-8", errors="strict").splitlines()
        return [line.partition("=")[2].strip() for line in lines if line.partition("=")[0] == key]

    key, expected = DATA_CASEFOLD_PROPERTY
    if values("VENDOR/build.prop", key) != [expected]:
        fail(f"unexpected vendor {key}: {values('VENDOR/build.prop', key)}, expected {expected!r}")
    for name in DALVIK_JIT_LATER_PROPERTIES:
        if values(name, key):
            fail(f"{name} sets {key} after the vendor's: {values(name, key)}")
    for name in SOUND_PROPERTY_FILES:
        if "1" in values(name, DATA_PROJID_PROPERTY):
            fail(f"{name} turns on {DATA_PROJID_PROPERTY}: /data has no project quota")
    present = sorted(key for key in DATA_IMAGE_PROPERTIES if key in misc_info)
    if present:
        fail(f"META/misc_info.txt describes a userdata image the guest does not have: {present}")


def check_network_setup(init_payload: str, actions: dict[str, list[str]]) -> None:
    """init waits for the tool that names the mirrored host network's interface."""
    name, executable = NET_SETUP_SERVICE
    service = init_services(init_payload).get(name)
    if service is None or service[0] != executable:
        fail(f"UML init policy does not declare the {name} service at {executable}")
    for option in ("oneshot", "disabled"):
        if option not in service[1]:
            fail(f"UML init policy does not declare {name} as {option}")
    start = f"exec_start {name}"
    for trigger, commands in actions.items():
        if trigger != NET_SETUP_TRIGGER and (start in commands or f"start {name}" in commands):
            fail(f"UML init policy starts {name} under '{trigger}'")
    commands = actions.get(NET_SETUP_TRIGGER, [])
    if start not in commands:
        fail(f"UML init policy does not wait for {name} at {NET_SETUP_TRIGGER}")


def init_actions(payload: str) -> dict[str, list[str]]:
    """Map each action trigger of an init script to its commands."""
    actions: dict[str, list[str]] = {}
    commands: list[str] | None = None
    for raw in payload.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        keyword, _, rest = line.partition(" ")
        if keyword == "on":
            commands = actions.setdefault(" ".join(rest.split()), [])
        elif keyword in ("service", "import"):
            commands = None
        elif commands is not None and raw[:1].isspace():
            commands.append(" ".join(line.split()))
    return actions


# The Android product's identity: what the guest reports as its brand, maker, device,
# product name and model, and so the prefix of its fingerprint. The guest is iDroid's emulated
# device and carries the application's name: brand and maker iDroid, model iDroid Emu, device
# idroidemu and product lineage_idroidemu, which the product sets over the device tree's and the
# lunch target's names. It is not a Cuttlefish, "Darwin" or Andarium device; the host platform
# keeps the name darwin. The brand opens the fingerprint, whose fields hold no space.
PRODUCT_IDENTITY = {
    "brand": "iDroid",
    "manufacturer": "iDroid",
    "device": "idroidemu",
    "name": "lineage_idroidemu",
    "model": "iDroid Emu",
}


# The board and the SoC the guest reports as Build.BOARD, Build.SOC_MANUFACTURER and
# Build.SOC_MODEL. The board is the device's name, not Cuttlefish's. The SoC is the virtual CPU,
# split as a chip vendor writes it, the maker and the chip (Qualcomm and SM8550): joined with a
# space, the pair is the name the host gives the CPU (darwin/cpu/guest_identity.hpp), which a
# tooling test requires. The ODM partition states it (overlay/config/odm.prop); the vendor
# partition carries no SoC property, since the Cuttlefish values it would inherit are dropped.
BOARD_NAME = "idroidemu"
SOC_IDENTITY = {"ro.soc.manufacturer": "iDroid", "ro.soc.model": "UML vCPU"}
# What CTS accepts (android.os.cts.BuildTest#testBuildConstants): each value is trimmed, matches
# its pattern, and is not "unknown" (the test compares exactly; the check here ignores case).
BOARD_PATTERN = re.compile(r"^[0-9A-Za-z._-]+$")
SOC_PATTERNS = {
    "ro.soc.manufacturer": re.compile(r"^[0-9A-Za-z ]+$"),
    "ro.soc.model": re.compile(r"^[0-9A-Za-z ._/+-]+$"),
}


# brand/name/device:release/id/incremental:type/tags, the form of ro.build.fingerprint.
BUILD_FINGERPRINT = re.compile(
    r"^[^/]+/[^/]+/[^:/]+:[^/]+/(?P<id>[^/]+)/(?P<incremental>[^:/]+):(?P<type>[^/]+)/(?P<tags>.+)$"
)


def check_product_identity(
    system_properties: dict[str, str],
    product_properties: dict[str, str],
    vendor_properties: dict[str, str],
    build_variant: str,
) -> None:
    """The identity lives in the product and vendor partitions and in the public fingerprint.

    The system partition is AOSP's generic system (generic_system.mk): its ro.product.system.*
    and ro.system.build.fingerprint say Android / generic / Generic System, and the product
    leaves them so. What the guest reports as Build.BRAND, MODEL and the rest is the product
    partition's (and the vendor's) ro.product.<partition>.* through
    ro.product.property_source_order, and Build.FINGERPRINT is ro.build.fingerprint.
    """
    for partition, properties in (("product", product_properties), ("vendor", vendor_properties)):
        for key, expected in PRODUCT_IDENTITY.items():
            name = f"ro.product.{partition}.{key}"
            if properties.get(name) != expected:
                fail(f"unexpected product identity {name}: {properties.get(name)!r}")
    fingerprint = system_properties.get("ro.build.fingerprint", "")
    prefix = f"{PRODUCT_IDENTITY['brand']}/{PRODUCT_IDENTITY['name']}/{PRODUCT_IDENTITY['device']}:"
    if not fingerprint.startswith(prefix) or f":{build_variant}/" not in fingerprint:
        fail(f"unexpected build fingerprint for a {build_variant} build: {fingerprint!r}")
    # The vendor partition states its own build identity, which the guest reports as
    # ro.vendor.build.*. It must be the build's, not the identity of an earlier or smaller build
    # (a canary build leaves "eng.build" and a userdebug type there) that the partition kept.
    parts = BUILD_FINGERPRINT.match(fingerprint)
    if parts is None:
        fail(f"the build fingerprint has no build identity: {fingerprint!r}")
    for name, expected in (
        ("ro.vendor.build.fingerprint", fingerprint),
        ("ro.vendor.build.type", parts["type"]),
        ("ro.vendor.build.tags", parts["tags"]),
        ("ro.vendor.build.id", parts["id"]),
        ("ro.vendor.build.version.incremental", parts["incremental"]),
    ):
        if vendor_properties.get(name) != expected:
            fail(
                f"the vendor partition does not carry the build's identity: {name} is "
                f"{vendor_properties.get(name)!r}, expected {expected!r} from {fingerprint!r}"
            )


def cts_build_value_problems(name: str, value: str, pattern: re.Pattern[str]) -> list[str]:
    """Why CTS' BuildTest would reject a Build constant of this value, if it would."""
    problems = []
    if value != value.strip():
        problems.append("has surrounding whitespace")
    if pattern.fullmatch(value) is None:
        problems.append(f"does not match {pattern.pattern}")
    if value.strip().lower() == "unknown":
        problems.append("is unknown")
    return [f"{name} {value!r} {problem}" for problem in problems]


def check_hardware_identity(
    odm_properties: dict[str, str], vendor_properties: dict[str, str]
) -> None:
    """The board is the device's and the SoC is the virtual CPU, each stated once.

    ro.product.board is the vendor partition's, from the board's bootloader name. The SoC
    identity is the ODM partition's: the vendor partition carries no ro.soc.* property, because
    the inherited Cuttlefish product states Google and its device name there and the build drops
    them. The expected values themselves must pass CTS, so that a change to them fails here and
    not in BuildTest."""
    board = vendor_properties.get("ro.product.board")
    if board != BOARD_NAME:
        fail(
            f"unexpected board name ro.product.board in VENDOR/build.prop: {board!r}, "
            f"not {BOARD_NAME!r}"
        )
    problems = cts_build_value_problems("ro.product.board", BOARD_NAME, BOARD_PATTERN)
    for name, expected in SOC_IDENTITY.items():
        problems += cts_build_value_problems(name, expected, SOC_PATTERNS[name])
        value = odm_properties.get(name)
        if value != expected:
            fail(
                f"unexpected SoC identity {name} in ODM/etc/build.prop: {value!r}, not {expected!r}"
            )
    if problems:
        fail(f"the expected hardware identity fails CTS' BuildTest: {'; '.join(problems)}")
    for name, value in vendor_properties.items():
        if name.startswith("ro.soc."):
            fail(
                f"VENDOR/build.prop sets {name}={value}: the SoC identity is the ODM partition's, "
                "and PRODUCT_VENDOR_PROPERTY_BLACKLIST drops the inherited Cuttlefish values"
            )


def check_debuggable_payload(infos: dict[str, zipfile.ZipInfo], build_variant: str) -> None:
    """A user build carries nothing a debuggable build adds; a userdebug build carries su."""
    if build_variant == "user":
        for entry in DEBUG_ONLY_ENTRIES:
            if entry in infos:
                fail(f"a user build must not carry {entry}")
    else:
        for entry in DEBUG_REQUIRED_ENTRIES:
            if entry not in infos:
                fail(f"a {build_variant} build lacks {entry}")


def check_boot_policy(
    archive: zipfile.ZipFile,
    infos: dict[str, zipfile.ZipInfo],
    build_variant: str,
) -> None:
    system_properties = (
        read_small(archive, infos["SYSTEM/build.prop"])
        .decode("utf-8", errors="strict")
        .splitlines()
    )
    system_property_map = {
        line.partition("=")[0]: line.partition("=")[2].strip()
        for line in system_properties
        if line.partition("=")[1]
    }
    for property_name, expected in BUILD_VARIANTS[build_variant].items():
        if system_property_map.get(property_name) != expected:
            fail(
                f"unexpected {build_variant}-build property {property_name}: "
                f"{system_property_map.get(property_name)!r}"
            )
    check_product_identity(
        system_property_map,
        parse_properties(
            read_small(archive, infos["PRODUCT/etc/build.prop"]).decode("utf-8", errors="strict")
        ),
        parse_properties(
            read_small(archive, infos["VENDOR/build.prop"]).decode("utf-8", errors="strict")
        ),
        build_variant,
    )
    check_hardware_identity(
        parse_properties(
            read_small(archive, infos["ODM/etc/build.prop"]).decode("utf-8", errors="strict")
        ),
        parse_properties(
            read_small(archive, infos["VENDOR/build.prop"]).decode("utf-8", errors="strict")
        ),
    )
    check_debuggable_payload(infos, build_variant)

    fstab = android_image.tracked_fstab(error)
    for entry in UML_FSTAB_ENTRIES:
        check_folder_fstab(read_small(archive, infos[entry]), entry)
        check_zram_fstab(read_small(archive, infos[entry]), entry)
        if read_small(archive, infos[entry]) != fstab:
            fail(f"UML fstab differs from the fixed UBD contract: {entry}")
    check_metadata_restorecon(
        read_small(archive, infos[PLATFORM_INIT_RC]).decode("utf-8", errors="strict")
    )

    misc_info: dict[str, str] = {}
    for line in (
        read_small(archive, infos["META/misc_info.txt"])
        .decode("utf-8", errors="strict")
        .splitlines()
    ):
        key, separator, value = line.partition("=")
        if separator:
            misc_info[key] = value
    for key, expected in READ_ONLY_FILESYSTEMS.items():
        if misc_info.get(key) != expected:
            fail(f"{key} must select read-only erofs images")
    check_erofs_policy(archive, infos, misc_info)
    check_data_storage_properties(archive, infos, misc_info)

    init_payload = read_small(archive, infos["VENDOR/etc/init/init.kernarium.rc"]).decode(
        "utf-8", errors="strict"
    )
    for token in UML_INIT_REQUIRED:
        if token not in init_payload:
            fail(f"UML init policy is missing required action: {token}")
    for token in UML_INIT_FORBIDDEN:
        if token in init_payload:
            fail(f"UML init policy retains unsupported Cuttlefish action: {token}")
    for token in UML_INIT_DISK_TOKENS:
        if token in init_payload:
            fail(f"UML init policy names a data disk partition or an ext4 tool: {token}")
    actions = init_actions(init_payload)
    early_init = actions.get("early-init", [])
    for name in sorted(BOOT_HAL_SELECTIONS):
        copy = f"setprop ro.hardware.{name} ${{ro.boot.hardware.{name}}}"
        if copy not in early_init:
            fail(f"UML init policy does not copy the {name} HAL selection at early-init")
    if UML_INIT_OPENGLES_COPY not in early_init:
        fail("UML init policy does not copy the OpenGL ES version at early-init")
    for trigger, commands in actions.items():
        for command in commands:
            if command.startswith(UML_INIT_TIMEOUT_PROPERTY) and (
                trigger != "early-init" or command != UML_INIT_TIMEOUT_COPY
            ):
                fail(
                    f"UML init policy runs '{command}' at '{trigger}', not "
                    f"'{UML_INIT_TIMEOUT_COPY}' at early-init"
                )
    if UML_INIT_TIMEOUT_COPY not in early_init:
        fail("UML init policy does not copy the hardware timeout multiplier at early-init")
    for trigger, commands in actions.items():
        for command in commands:
            if command.startswith(f"setprop {VENUS_PERF_PROPERTY} ") and (
                trigger != "early-init" or command != VENUS_PERF_COPY
            ):
                fail(
                    f"UML init policy runs '{command}' at '{trigger}', not "
                    f"'{VENUS_PERF_COPY}' at early-init"
                )
    if VENUS_PERF_COPY not in early_init:
        fail(
            f"UML init policy does not run '{VENUS_PERF_COPY}' at early-init: a host GPU "
            "budget refusal would abort a Vulkan application"
        )
    for trigger, commands in actions.items():
        if UML_INIT_DENSITY_COPY in commands and trigger != UML_INIT_DENSITY_TRIGGER:
            fail(f"UML init policy copies the display density under '{trigger}'")
    if UML_INIT_DENSITY_COPY not in actions.get(UML_INIT_DENSITY_TRIGGER, []):
        fail("UML init policy does not copy a host-supplied display density")
    for trigger, commands in actions.items():
        for command in commands:
            if command.startswith("setprop dalvik.vm.extra-opts ") and (
                trigger != UML_INIT_ART_OPTION_TRIGGER or command != UML_INIT_ART_OPTION_COPY
            ):
                fail(
                    f"UML init policy runs '{command}' at '{trigger}', not '{UML_INIT_ART_OPTION_COPY}'"
                )
    if UML_INIT_KEYMINT_START not in actions.get(UML_INIT_KEYMINT_TRIGGER, []):
        fail(
            f"UML init policy does not run '{UML_INIT_KEYMINT_START}' at {UML_INIT_KEYMINT_TRIGGER}"
        )
    if UML_INIT_RCU_RESTORE not in actions.get(UML_INIT_RCU_TRIGGER, []):
        fail("UML init policy does not restore normal RCU grace periods after boot")
    if ADBD_KEEP_ALIVE_COMMAND not in actions.get(ADBD_KEEP_ALIVE_TRIGGER, []):
        fail(
            f"UML init policy does not run '{ADBD_KEEP_ALIVE_COMMAND}' at "
            f"{ADBD_KEEP_ALIVE_TRIGGER}: adbd would stay down after a stop"
        )
    check_zram_swap(actions)
    check_init_keychords(init_payload)
    check_suspend_blocker(init_payload, actions)
    check_network_setup(init_payload, actions)
    check_no_odsign(read_small(archive, infos[NO_ODSIGN_RC]).decode("utf-8", errors="strict"))
    check_prefetch(
        read_small(archive, infos[PREFETCH_RC]).decode("utf-8", errors="strict"),
        parse_properties(
            read_small(archive, infos["VENDOR/build.prop"]).decode("utf-8", errors="strict")
        ),
    )
    check_reclaim_boot_apps(
        read_small(archive, infos["SYSTEM_EXT/etc/init/kernarium_reclaim_boot_apps.rc"]).decode(
            "utf-8", errors="strict"
        ),
        read_small(archive, infos["SYSTEM_EXT/bin/kernarium_reclaim_boot_apps.sh"]),
    )
    check_time_zone(
        read_small(archive, infos["SYSTEM_EXT/etc/init/kernarium_time_zone.rc"]).decode(
            "utf-8", errors="strict"
        ),
        read_small(archive, infos["SYSTEM_EXT/bin/kernarium_time_zone.sh"]),
    )
    for script in SETTINGS_DEFAULT_SCRIPTS:
        check_settings_default(
            script,
            read_small(archive, infos[f"SYSTEM_EXT/etc/init/{script.service}.rc"]).decode(
                "utf-8", errors="strict"
            ),
            read_small(archive, infos[f"SYSTEM_EXT/bin/{script.service}.sh"]),
        )
    check_safe_mode(archive, infos)
    check_apps_command(
        read_small(archive, infos[APPS_WRAPPER]),
        read_small(archive, infos[APPS_JAR]),
        set(infos),
    )
    check_media_command(
        read_small(archive, infos[MEDIA_WRAPPER]),
        read_small(archive, infos[MEDIA_JAR]),
        set(infos),
        read_small(archive, infos[SYSTEM_EXT_FILESYSTEM_CONFIG], PLATFORM_POLICY_LIMIT).decode(
            "utf-8", errors="strict"
        ),
    )
    check_icons_app(
        archive,
        infos,
        "\n".join(
            read_small(archive, infos[name], PLATFORM_POLICY_LIMIT).decode("utf-8", errors="strict")
            for name in SEAPP_CONTEXT_FILES
            if name in infos
        ),
    )
    check_media_codecs_c2(read_small(archive, infos["VENDOR/etc/media_codecs_c2.xml"]))

    ueventd_payload = read_small(archive, infos["VENDOR/etc/ueventd.rc"]).decode(
        "utf-8", errors="strict"
    )
    ueventd_entries = {
        line.strip()
        for line in ueventd_payload.splitlines()
        if line.strip() and not line.lstrip().startswith("#")
    }
    for entry in (
        "/dev/ttyS0 0660 root shell",
        "/dev/hvc0 0660 root shell",
    ):
        if entry not in ueventd_entries:
            fail(f"UML ueventd policy is missing console entry: {entry}")
    for entry in ueventd_entries:
        device = entry.split(maxsplit=1)[0]
        if device.startswith("/dev/hvc") and device != "/dev/hvc0":
            fail(f"UML ueventd policy retains unsupported HVC device: {device}")
        for prefix in ("/dev/ion", "/dev/pmem", "/dev/vhci"):
            if device.startswith(prefix):
                fail(f"UML ueventd policy retains unsupported device: {device}")


# The runtime resource overlay Soong generates from the product's SimpleDeviceConfig
# overlays, and the DeviceConfig key whose value lists the app ops recorded into the discrete
# history. The default ops are DiscreteOpsRegistry's LEGACY_OPS and IMPORTANT_OPS_FOR_SECURITY:
# LineageOS's list predates most of them, and an op that is not listed never reaches the history.
DEVICE_CONFIG_OVERLAY = (
    "PRODUCT/overlay/SimpleDeviceConfig__lineage_andarium__auto_generated_rro_product.apk"
)
DISCRETE_OPS_KEY = b"privacy/discrete_history_ops_cslist="
DISCRETE_OPS_DEFAULT = frozenset(
    {
        0,
        1,
        2,
        25,
        26,
        27,
        41,
        42,
        63,
        73,
        88,
        89,
        100,
        101,
        120,
        136,
        141,
        147,
        149,
        150,
        152,
        170,
        171,
        172,
        173,
    }
)


def check_discrete_ops(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The discrete app-op history list must keep AOSP's default ops."""
    info = infos.get(DEVICE_CONFIG_OVERLAY)
    if info is None:
        fail(f"{DEVICE_CONFIG_OVERLAY} is missing")
    try:
        with zipfile.ZipFile(io.BytesIO(read_small(archive, info))) as overlay:
            table = overlay.read("resources.arsc")
    except (KeyError, OSError, zipfile.BadZipFile) as error:
        fail(f"{DEVICE_CONFIG_OVERLAY} has no readable resource table: {error}")
    lists = [
        {int(op) for op in match.group(1).split(b",") if op}
        for match in re.finditer(re.escape(DISCRETE_OPS_KEY) + rb"([0-9,]+)", table)
    ]
    if not lists:
        fail(f"{DEVICE_CONFIG_OVERLAY} does not set {DISCRETE_OPS_KEY.decode()}")
    missing = min((sorted(DISCRETE_OPS_DEFAULT - ops) for ops in lists), key=len)
    if missing:
        fail(
            f"no discrete app-op list in {DEVICE_CONFIG_OVERLAY} keeps AOSP's default ops; "
            f"the closest lacks {', '.join(map(str, missing))}"
        )


# LineageOS's anonymous statistics uploader posts the device name, build, country, carrier and a
# hash of the Android ID to stats.lineageos.org once its setting is on. LineageParts holds the
# uploader and the setting's switch, and the product removes the feature from it: the application
# carries no statistics components, no endpoint and no switch for the setting, so nothing can post
# whatever the setting says. Names are searched in the compiled manifest, resource table, layouts
# and every dex, as UTF-8 and as UTF-16 (the two string-pool encodings).
STATISTICS_APKS = ("SYSTEM_EXT/priv-app/LineageParts/LineageParts.apk",)
STATISTICS_MARKERS = (
    b"lineagestats",
    b"stats.lineageos.org",
    b"lineageos.org",
    b"stats_collection",
    b"send_metrics",
    b"services_metrics",
    b"anonymous_statistics",
    b"StatsUploadJobService",
    b"ReportingService",
)
STATISTICS_APK_LIMIT = 64 << 20


def check_no_statistics_uploader(
    archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]
) -> None:
    """No application can post statistics to LineageOS, whatever the setting says."""
    for entry in STATISTICS_APKS:
        info = infos.get(entry)
        if info is None:
            fail(f"{entry} is missing")
        try:
            with zipfile.ZipFile(
                io.BytesIO(read_small(archive, info, STATISTICS_APK_LIMIT))
            ) as apk:
                for name in apk.namelist():
                    if not (
                        name in ("AndroidManifest.xml", "resources.arsc")
                        or (name.startswith("classes") and name.endswith(".dex"))
                        or (name.startswith("res/") and name.endswith(".xml"))
                    ):
                        continue
                    payload = apk.read(name)
                    for marker in STATISTICS_MARKERS:
                        if marker in payload or marker.decode().encode("utf-16-le") in payload:
                            fail(
                                f"{entry} still carries LineageOS's statistics uploader: "
                                f"{name} contains {marker.decode()}"
                            )
        except (OSError, zipfile.BadZipFile) as error:
            fail(f"{entry} is not a readable application archive: {error}")


# A fresh guest has no setup wizard: the iOS host sets what its pages asked for, the language and the
# appearance through the host services' configuration and the time zone on the kernel command line.
# The product excludes LineageOS's Setup Wizard, so AOSP's Provision, which the wizard's module
# overrides, installs in its place: when user 0 first unlocks, Provision's HOME activity sets
# device_provisioned and user_setup_complete and disables itself, with no UI. The image carries
# neither the wizard nor the resource overlay Soong would generate for it from the product's
# overlays, and it carries Provision.
SETUP_WIZARD_ENTRIES = (
    "SYSTEM_EXT/priv-app/LineageSetupWizard/LineageSetupWizard.apk",
    "PRODUCT/overlay/LineageSetupWizard__lineage_andarium__auto_generated_rro_product.apk",
)
PROVISION_APK = "SYSTEM_EXT/priv-app/Provision/Provision.apk"


def check_first_boot_provisioning(infos: dict[str, zipfile.ZipInfo]) -> None:
    """The image has no setup wizard, and Provision provisions a fresh guest by itself."""
    for entry in SETUP_WIZARD_ENTRIES:
        if entry in infos:
            fail(
                f"{entry} is in the image: the product has no setup wizard (LineageSetupWizard is excluded)"
            )
    if PROVISION_APK not in infos:
        fail(f"{PROVISION_APK} is missing: nothing would provision a fresh guest")


# The navigation mode is the person's. A fresh guest runs the framework's default, three buttons,
# unless the product's build.prop names the gestural overlay as the default overlay
# (ro.boot.vendor.overlay.theme, as iDroid does): Android enables a default overlay at boot only
# while no overlay of its category is on, so a mode chosen in Settings stays. Settings can switch
# to gestures when the home screen answers them: both mode overlays are then in the image, and
# without such a home screen the gestural one is not, nor the gestural default. Trebuchet answers
# them, and so does iDroid's home screen when the service SystemUI binds for recents
# (QUICKSTEP_SERVICE) declares it, as the host recognises the gestures over its native launcher. No
# overlay configuration enables a mode overlay, and no other default overlay is named.
NAVIGATION_OVERLAY_DIRECTORIES = (
    "PRODUCT/overlay/NavigationBarMode3Button/",
    "PRODUCT/overlay/NavigationBarModeGestural/",
)
NAVIGATION_OVERLAY_PACKAGES = "com.android.internal.systemui.navbar."
IDROID_LAUNCHER_APK = HOME_APKS[1]
QUICKSTEP_SERVICE_ACTION = "android.intent.action.QUICKSTEP_SERVICE"
RECENTS_GESTURES_METADATA = "app.iemu.idroid.launcher.gestures"
OVERLAY_CONFIGURATION = re.compile(r"[A-Z_]+/overlay/config/[^/]+\.xml")
OVERLAY_THEME_PROPERTY = "ro.boot.vendor.overlay.theme"
NAVIGATION_DEFAULT_FILE = "PRODUCT/etc/build.prop"
NAVIGATION_GESTURAL_OVERLAY = NAVIGATION_OVERLAY_PACKAGES + "gestural"


def recents_answer_gestures(manifest: bytes) -> bool:
    """Whether a compiled manifest has a service, with an intent filter for QUICKSTEP_SERVICE, whose
    meta-data declares that it answers gesture navigation (a literal true)."""
    elements = manifest_tree(manifest)
    for index, (depth, name, _) in enumerate(elements):
        if name != "service":
            continue
        quickstep = gestures = False
        for inner_depth, inner_name, attributes in elements[index + 1 :]:
            if inner_depth <= depth:
                break
            if inner_name == "action" and attributes.get("name") == QUICKSTEP_SERVICE_ACTION:
                quickstep = True
            if (
                inner_name == "meta-data"
                and inner_depth == depth + 1
                and attributes.get("name") == RECENTS_GESTURES_METADATA
                and attributes.get("value") is True
            ):
                gestures = True
        if quickstep and gestures:
            return True
    return False


def home_answers_gestures(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> bool:
    """Whether a home screen of the image answers gesture navigation: Trebuchet, or iDroid's when its
    recents service declares it."""
    if LAUNCHER3_APK in infos:
        return True
    info = infos.get(IDROID_LAUNCHER_APK)
    if info is None:
        return False
    try:
        with zipfile.ZipFile(io.BytesIO(read_small(archive, info, 64 << 20))) as apk:
            return recents_answer_gestures(apk.read("AndroidManifest.xml"))
    except (KeyError, OSError, ValueError, struct.error, IndexError, zipfile.BadZipFile) as problem:
        fail(f"{IDROID_LAUNCHER_APK} has no readable manifest: {problem}")


def check_navigation_mode(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """Both navigation modes stay available with a home screen that answers gestures, three buttons
    alone with one that does not, no overlay configuration picks one, and only an image whose home
    screen answers gestures makes them the default."""
    gestures = home_answers_gestures(archive, infos)
    default = infos.get(NAVIGATION_DEFAULT_FILE)
    if default is not None and not gestures:
        theme = parse_properties(
            read_small(archive, default, 1 << 20).decode("utf-8", errors="replace")
        )
        if OVERLAY_THEME_PROPERTY in theme:
            fail(
                f"{NAVIGATION_DEFAULT_FILE} makes gesture navigation the default ({OVERLAY_THEME_PROPERTY}) "
                f"in an image whose home screen does not answer gestures"
            )
    directories = NAVIGATION_OVERLAY_DIRECTORIES if gestures else NAVIGATION_OVERLAY_DIRECTORIES[:1]
    for directory in directories:
        if not any(name.startswith(directory) and name.endswith(".apk") for name in infos):
            fail(
                f"the navigation mode overlay under {directory} is missing: Settings could not switch modes"
            )
    if not gestures and any(name.startswith(NAVIGATION_OVERLAY_DIRECTORIES[1]) for name in infos):
        fail(
            f"{NAVIGATION_OVERLAY_DIRECTORIES[1]} is in an image whose home screen does not answer gestures "
            f"(Trebuchet, or a recents service of iDroid's that declares {RECENTS_GESTURES_METADATA})"
        )
    for name in sorted(infos):
        if OVERLAY_CONFIGURATION.fullmatch(name) is None:
            continue
        try:
            configuration = ET.fromstring(read_small(archive, infos[name], 1 << 20))
        except ET.ParseError as error:
            fail(f"{name} is not well-formed XML: {error}")
        for element in configuration.iter():
            package = element.get("package", "")
            if (
                package.startswith(NAVIGATION_OVERLAY_PACKAGES)
                and element.get("enabled") != "false"
            ):
                fail(
                    f"{name} enables the navigation mode overlay {package}: the mode is the platform's"
                )


# Trebuchet's stock default workspace names Google applications and widgets that the image does not
# ship, so a fresh guest lost most of its items. The product's runtime resource overlay for
# Launcher3QuickStep carries one layout per grid the launcher can pick, and each holds the dock
# (hotseat) of Files and Settings and nothing else: no item on the workspace and no widget. Calendar,
# Gallery, Music and Calculator stay installed and reach the person through the app drawer. The tracked
# layouts are checked as a table of reviewed components (each one's APK must be in the image) and the
# overlay must hold every layout. The overlay compiles the layouts, so the check reads their strings
# in the overlay's string pools, as UTF-8 and as UTF-16, and a layout of the stock launcher fails on
# its Google names.
LAUNCHER_OVERLAY = (
    "PRODUCT/overlay/Launcher3QuickStep__lineage_andarium__auto_generated_rro_product.apk"
)
LAUNCHER_LAYOUTS = (
    Path(__file__).resolve().parents[1] / "overlay/overlay/packages/apps/Launcher3/res/xml"
)
LAUNCHER_NAMESPACE = "http://schemas.android.com/apk/res-auto/com.android.launcher3"
LAUNCHER_GRIDS = ("4x5", "5x5", "5x6", "5x7", "6x5", "6x6")
LAUNCHER_FILES = ("com.android.documentsui", "com.android.documentsui.LauncherActivity")
LAUNCHER_SETTINGS = ("com.android.settings", "com.android.settings.Settings")
# (package, class) of each application with a launcher activity, and where its APK is. Both stay in the
# image; the app drawer lists them.
LAUNCHER_APPS = {
    LAUNCHER_SETTINGS: "SYSTEM_EXT/priv-app/Settings/Settings.apk",
    LAUNCHER_FILES: "SYSTEM/priv-app/DocumentsUI/DocumentsUI.apk",
}
# Applications an earlier image put on the home screen and this one does not install: a layout that names
# one is an earlier release's.
LAUNCHER_REMOVED_APPS = (
    ("com.android.calculator2", "com.android.calculator2.Calculator"),
    ("org.lineageos.etar", "com.android.calendar.AllInOneActivity"),
    ("org.lineageos.glimpse", "org.lineageos.glimpse.MainActivity"),
    ("org.lineageos.twelve", "org.lineageos.twelve.MainActivity"),
)
# What the home screen holds: the dock, in the order Files then Settings, and nothing on the workspace.
LAUNCHER_DOCK = (LAUNCHER_FILES, LAUNCHER_SETTINGS)
LAUNCHER_HOTSEAT_CONTAINER = "-101"
# Each grid's dock slots and the slots of Files and Settings: the pair is centred in the dock.
LAUNCHER_DOCK_SLOTS = {"4x5": 4, "5x5": 5, "5x6": 5, "5x7": 5, "6x5": 6, "6x6": 6}
LAUNCHER_DOCK_RANKS = {
    "4x5": (1, 2),
    "5x5": (1, 3),
    "5x6": (1, 3),
    "5x7": (1, 3),
    "6x5": (2, 3),
    "6x6": (2, 3),
}
LAUNCHER_FORBIDDEN_NAMES = ("google", "vending", "deskclock", "alarmclock", "@string/", "@xml/")
LAUNCHER_ATTRIBUTES = ("packageName", "className", "container", "screen", "x", "y")


def check_launcher_layout(grid: str, source: str, text: str) -> None:
    """One tracked layout: Files and Settings in the dock of a grid, and nothing on the workspace."""
    try:
        root = ET.fromstring(text)
    except ET.ParseError as error:
        fail(f"{source} is not well-formed XML: {error}")
    if root.tag != "favorites":
        fail(f"{source} is not a favorites layout")
    # Comments are not in the parsed tree: the names that matter are the ones the launcher reads.
    for element in root.iter():
        for value in [element.tag, element.text or "", *element.attrib.values()]:
            for name in LAUNCHER_FORBIDDEN_NAMES:
                if name in value.lower():
                    fail(
                        f"{source} names {name!r} in {value!r}: the image ships no such application"
                    )
    slots = LAUNCHER_DOCK_SLOTS[grid]
    seen: dict[tuple[str, str], int] = {}
    ranks: set[int] = set()
    for item in root:
        if item.tag != "favorite":
            fail(f"{source} holds a <{item.tag}>: the layout may hold only applications")
        attributes = {
            (name[len(LAUNCHER_NAMESPACE) + 2 :] if name.startswith("{") else name): value
            for name, value in item.attrib.items()
        }
        if sorted(attributes) != sorted(LAUNCHER_ATTRIBUTES):
            fail(
                f"{source} has a favorite with attributes {sorted(attributes)}, "
                f"not {sorted(LAUNCHER_ATTRIBUTES)} (a folder, uri or title item is not allowed)"
            )
        if any(not name.startswith("{" + LAUNCHER_NAMESPACE + "}") for name in item.attrib):
            fail(f"{source} has a favorite attribute outside the launcher namespace")
        component = (attributes["packageName"], attributes["className"])
        if component not in LAUNCHER_APPS:
            fail(
                f"{source} names {component[0]}/{component[1]}, which is not in the reviewed table"
            )
        if attributes["container"] != LAUNCHER_HOTSEAT_CONTAINER:
            fail(
                f"{source} puts {component[1]} in container {attributes['container']}: the workspace is "
                "empty, and only the dock holds items"
            )
        if component not in LAUNCHER_DOCK:
            fail(
                f"{source} puts {component[1]} in the dock: only Files and Settings are there, the app drawer holds the rest"
            )
        if component in seen:
            fail(f"{source} names {component[0]}/{component[1]} twice")
        try:
            screen, x, y = (int(attributes[name]) for name in ("screen", "x", "y"))
        except ValueError:
            fail(f"{source} has a favorite whose screen, x or y is not a number")
        if not 0 <= screen < slots:
            fail(
                f"{source} puts {component[1]} in dock slot {screen}, outside the {slots} slots of the {grid} dock"
            )
        if x != screen or y != 0:
            fail(
                f"{source} puts {component[1]} at ({x}, {y}) in slot {screen}: a dock item's column is its slot and its row 0"
            )
        if screen in ranks:
            fail(f"{source} puts two items in dock slot {screen}")
        ranks.add(screen)
        seen[component] = screen
    if set(seen) != set(LAUNCHER_DOCK):
        missing = sorted(app[1] for app in set(LAUNCHER_DOCK) - set(seen))
        fail(f"{source} lacks {', '.join(missing)}: the dock holds exactly Files and Settings")
    if tuple(seen[component] for component in LAUNCHER_DOCK) != LAUNCHER_DOCK_RANKS[grid]:
        fail(
            f"{source} puts Files and Settings in slots {seen[LAUNCHER_FILES]} and {seen[LAUNCHER_SETTINGS]}, "
            f"not the centred {LAUNCHER_DOCK_RANKS[grid][0]} and {LAUNCHER_DOCK_RANKS[grid][1]} of the {slots} slots"
        )


def check_launcher_workspace(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The overlay carries the dock layouts, and every application of the image is installed."""
    if LAUNCHER3_APK not in infos:
        return
    for apk in LAUNCHER_APPS.values():
        if apk not in infos:
            fail(f"{apk} is missing: the launcher's default workspace names its application")
    info = infos.get(LAUNCHER_OVERLAY)
    if info is None:
        fail(f"{LAUNCHER_OVERLAY} is missing")
    try:
        with zipfile.ZipFile(io.BytesIO(read_small(archive, info, 16 << 20))) as overlay:
            members = {
                name: overlay.read(name)
                for name in overlay.namelist()
                if name.startswith("res/xml/")
            }
    except (OSError, zipfile.BadZipFile) as error:
        fail(f"{LAUNCHER_OVERLAY} is not a readable overlay: {error}")
    for grid in LAUNCHER_GRIDS:
        name = f"default_workspace_{grid}.xml"
        tracked = LAUNCHER_LAYOUTS / name
        check_launcher_layout(grid, str(tracked), tracked.read_text(encoding="utf-8"))
        payload = members.get(f"res/xml/{name}")
        if payload is None:
            fail(
                f"{LAUNCHER_OVERLAY} has no res/xml/{name}: a {grid} guest would show the stock layout"
            )

        def holds(text: str) -> bool:
            return text.encode() in payload or text.encode("utf-16-le") in payload

        for _package, component in LAUNCHER_DOCK:
            if not holds(component):
                fail(f"{LAUNCHER_OVERLAY}'s res/xml/{name} does not name {component}")
        for _package, component in sorted(
            (set(LAUNCHER_APPS) | set(LAUNCHER_REMOVED_APPS)) - set(LAUNCHER_DOCK)
        ):
            if holds(component):
                fail(
                    f"{LAUNCHER_OVERLAY}'s res/xml/{name} names {component}: the home screen holds only the dock"
                )
        for stock in LAUNCHER_FORBIDDEN_NAMES[:4]:
            if holds(stock):
                fail(f"{LAUNCHER_OVERLAY}'s res/xml/{name} is a stock layout: it names {stock}")


# The framework's resources, which the product's overlay directories build into
# (PRODUCT_ENFORCE_RRO_EXCLUDED_OVERLAYS in overlay/lineage_andarium.mk), hold the product's
# replacement for LineageOS's default wallpaper. Its two tablet variants are what every display of
# 600dp and more draws, and SystemUI sizes the wallpaper surface from the bitmap, so a variant of
# the default 1920 pixels keeps a 14 MiB buffer alive for a window that is the display's long side
# wide.
FRAMEWORK_RESOURCES = "SYSTEM/framework/framework-res.apk"
APK_RESOURCES_LIMIT = 96 << 20
DEFAULT_WALLPAPER_ENTRIES = tuple(
    f"res/{directory}-v13/{default_wallpaper.FILE_NAME}"
    for directory in default_wallpaper.VARIANT_DIRECTORIES
)


def check_default_wallpaper(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The tablet default wallpapers are the product's bounded square, not LineageOS's 1920."""
    info = infos.get(FRAMEWORK_RESOURCES)
    if info is None:
        fail(f"{FRAMEWORK_RESOURCES} is missing")
    try:
        with zipfile.ZipFile(io.BytesIO(read_small(archive, info, APK_RESOURCES_LIMIT))) as overlay:
            for entry in DEFAULT_WALLPAPER_ENTRIES:
                try:
                    header = default_wallpaper.png_size(overlay.read(entry))
                except KeyError:
                    fail(f"{FRAMEWORK_RESOURCES} has no {entry}")
                except default_wallpaper.WallpaperError as error:
                    fail(f"{entry} in {FRAMEWORK_RESOURCES} is {error}")
                width, height = header[:2]
                if width != height or width > default_wallpaper.MAX_SIDE:
                    fail(
                        f"{entry} in {FRAMEWORK_RESOURCES} is {width}x{height}: the tablet default "
                        f"wallpaper must be a square of at most {default_wallpaper.MAX_SIDE} pixels "
                        "(LineageOS's overlay wins the resource when the product lists "
                        f"{default_wallpaper.PRIORITY_OVERLAY} after its inherit-product calls)"
                    )
    except (OSError, zipfile.BadZipFile) as error:
        fail(f"{FRAMEWORK_RESOURCES} is not a readable archive: {error}")


# The guest's clock is the host's: the runtime hands the guest the host's wall clock at boot and at
# resume, so the platform gets no network time. NetworkTimeUpdateService polls NTP whenever a default
# network exists, whatever the time detector's origin priorities say, and NtpTrustedTime takes its
# servers from config_ntpServers. The one value that leaves it without a server is a list whose
# entries are not ntp:// URIs: the client rejects the list and refreshes nothing before any lookup,
# whereas an empty list makes NtpConfig throw in system_server. The origin priorities then leave
# the network out as well. An empty priority list means the platform default, which holds the
# network, and a list of telephony alone, on a device without telephony, would make the platform
# drop "Set time automatically"; "external" keeps automatic detection supported.
NETWORK_TIME_SERVERS = "config_ntpServers"
NETWORK_TIME_ORIGINS = "config_autoTimeSourcesPriority"


def resource_string_pool(table: bytes, offset: int) -> list[str]:
    """The strings of the ResStringPool chunk at offset."""
    count, _styles, flags, strings_start = struct.unpack_from("<IIII", table, offset + 8)
    offsets = struct.unpack_from(f"<{count}I", table, offset + 28)
    strings = []
    for start in offsets:
        position = offset + strings_start + start
        if flags & 0x100:
            # UTF-8: the length in characters, then the length in bytes, each one or two bytes.
            for _ in range(2):
                length = table[position]
                position += 1
                if length & 0x80:
                    length = ((length & 0x7F) << 8) | table[position]
                    position += 1
            strings.append(table[position : position + length].decode("utf-8", "replace"))
        else:
            length = struct.unpack_from("<H", table, position)[0]
            position += 2
            if length & 0x8000:
                length = ((length & 0x7FFF) << 16) | struct.unpack_from("<H", table, position)[0]
                position += 2
            strings.append(table[position : position + 2 * length].decode("utf-16-le", "replace"))
    return strings


def resource_entries(
    table: bytes, type_name: str, *, configurations: bool = False, identifiers: bool = False
):
    """The (name, position, flags) of every entry of one resource type in a compiled resource
    table, in each of its configurations. The position is that of the ResTable_entry, or of the
    compact entry whose key sits where a full entry keeps its size. With `configurations`, a
    fourth item says whether the entry is in the default configuration (no qualifier set). With
    `identifiers`, each item is (resource id, position, flags, default) instead."""
    position = struct.unpack_from("<H", table, 2)[0]
    chunk, _, size = struct.unpack_from("<HHI", table, position)
    if chunk != 0x0001:
        raise ValueError("the table does not start with a string pool")
    position += size
    while position + 8 <= len(table):
        chunk, header_size, size = struct.unpack_from("<HHI", table, position)
        if size < 8:
            break
        if chunk == 0x0200:
            type_pool, _, key_pool = struct.unpack_from("<III", table, position + 268)
            types = resource_string_pool(table, position + type_pool)
            keys = resource_string_pool(table, position + key_pool)
            inner, end = position + header_size, position + size
            while inner + 8 <= end:
                inner_chunk, inner_header, inner_size = struct.unpack_from("<HHI", table, inner)
                if inner_size < 8:
                    break
                if inner_chunk == 0x0201 and types[table[inner + 8] - 1] == type_name:
                    count, entries_start = struct.unpack_from("<II", table, inner + 12)
                    kind = table[inner + 9]
                    # The ResTable_config at +20 starts with its own size; the default one sets nothing after it.
                    config_size = struct.unpack_from("<I", table, inner + 20)[0]
                    default = not any(table[inner + 24 : inner + 20 + config_size])
                    indexes = range(count)
                    if kind & 0x01:  # sparse: (index, offset / 4) pairs of 16 bits
                        pairs = list(
                            struct.iter_unpack(
                                "<HH",
                                table[inner + inner_header : inner + inner_header + 4 * count],
                            )
                        )
                        indexes = [pair[0] for pair in pairs]
                        offsets = [4 * pair[1] for pair in pairs]
                    elif kind & 0x02:  # 16-bit offsets in units of 4 bytes
                        offsets = [
                            0xFFFFFFFF if value == 0xFFFF else 4 * value
                            for value in struct.unpack_from(
                                f"<{count}H", table, inner + inner_header
                            )
                        ]
                    else:
                        offsets = struct.unpack_from(f"<{count}I", table, inner + inner_header)
                    for index, entry_offset in zip(indexes, offsets):
                        if entry_offset == 0xFFFFFFFF:
                            continue
                        entry = inner + entries_start + entry_offset
                        key, flags = struct.unpack_from("<HH", table, entry)
                        if not flags & 0x08:  # a full entry: size, flags, then a 32-bit key
                            key = struct.unpack_from("<I", table, entry + 4)[0]
                        if identifiers:
                            package = struct.unpack_from("<I", table, position + 8)[0]
                            yield (
                                package << 24 | table[inner + 8] << 16 | index,
                                entry,
                                flags,
                                default,
                            )
                        elif configurations:
                            yield keys[key], entry, flags, default
                        else:
                            yield keys[key], entry, flags
                inner += inner_size
        position += size


def resource_default_names(table: bytes, type_name: str) -> set[str]:
    """The names of the resources of one type that a compiled resource table defines in its default
    configuration: the definitions that apply whatever the device's qualifiers are."""
    return {
        name
        for name, _, _, default in resource_entries(table, type_name, configurations=True)
        if default
    }


def resource_arrays(table: bytes) -> dict[str, list[list[str]]]:
    """Every array resource of a compiled resource table, by name: one list of its items'
    strings for each definition (an item that is not a string reads as "<type:data>")."""
    arrays: dict[str, list[list[str]]] = {}
    values = resource_string_pool(table, struct.unpack_from("<H", table, 2)[0])
    for name, entry, flags in resource_entries(table, "array"):
        if not flags & 1:
            continue
        item_count = struct.unpack_from("<I", table, entry + 12)[0]
        items = []
        for index in range(item_count):
            _, _, data_type, data = struct.unpack_from("<HBBI", table, entry + 16 + 12 * index + 4)
            items.append(values[data] if data_type == 3 else f"<{data_type}:{data}>")
        arrays.setdefault(name, []).append(items)
    return arrays


def resource_booleans(table: bytes) -> dict[str, list[bool]]:
    """Every bool resource of a compiled resource table, by name: its value in each definition."""
    booleans: dict[str, list[bool]] = {}
    for name, entry, flags in resource_entries(table, "bool"):
        if flags & 0x08:  # compact: the value type is the flags' high byte, the data follows
            data_type, data = flags >> 8, struct.unpack_from("<I", table, entry + 4)[0]
        elif flags & 0x01:
            continue
        else:
            size = struct.unpack_from("<H", table, entry)[0]
            _, _, data_type, data = struct.unpack_from("<HBBI", table, entry + size)
        if data_type == 0x12:  # TYPE_INT_BOOLEAN
            booleans.setdefault(name, []).append(data != 0)
    return booleans


def resource_integers(table: bytes) -> dict[str, list[int]]:
    """Every integer resource of a compiled resource table, by name: its signed value in each
    definition."""
    integers: dict[str, list[int]] = {}
    for name, entry, flags in resource_entries(table, "integer"):
        if flags & 0x08:  # compact: the value type is the flags' high byte, the data follows
            data_type, data = flags >> 8, struct.unpack_from("<I", table, entry + 4)[0]
        elif flags & 0x01:
            continue
        else:
            size = struct.unpack_from("<H", table, entry)[0]
            _, _, data_type, data = struct.unpack_from("<HBBI", table, entry + size)
        if data_type in (0x10, 0x11):  # TYPE_INT_DEC, TYPE_INT_HEX
            integers.setdefault(name, []).append(data - (1 << 32) if data >> 31 else data)
    return integers


def resource_integer_arrays(table: bytes) -> dict[str, list[list[int]]]:
    """Every array resource of a compiled resource table whose items are all integers, by name:
    its signed items in each definition."""
    arrays: dict[str, list[list[int]]] = {}
    for name, entry, flags in resource_entries(table, "array"):
        if not flags & 0x01:  # an array is a complex entry: a map entry and its items
            continue
        size, _, _, _, count = struct.unpack_from("<HHIII", table, entry)
        items = []
        for index in range(count):
            _, _, _, data_type, data = struct.unpack_from(
                "<IHBBI", table, entry + size + 12 * index
            )
            if data_type not in (0x10, 0x11):  # TYPE_INT_DEC, TYPE_INT_HEX
                break
            items.append(data - (1 << 32) if data >> 31 else data)
        else:
            arrays.setdefault(name, []).append(items)
    return arrays


def resource_file(table: bytes, reference: int, type_name: str) -> str | None:
    """The package member a resource of this type and id names, when its one definition is the default."""
    found = [
        (entry, flags, default)
        for identifier, entry, flags, default in resource_entries(
            table, type_name, identifiers=True
        )
        if identifier == reference
    ]
    if len(found) != 1 or not found[0][2]:
        return None
    entry, flags, _ = found[0]
    if flags & 0x08:  # compact: the value type is the flags' high byte, the data follows
        data_type, data = flags >> 8, struct.unpack_from("<I", table, entry + 4)[0]
    elif flags & 0x01:
        return None
    else:
        size = struct.unpack_from("<H", table, entry)[0]
        _, _, data_type, data = struct.unpack_from("<HBBI", table, entry + size)
    if data_type != AXML_STRING_TYPE:
        return None
    return resource_string_pool(table, struct.unpack_from("<H", table, 2)[0])[data]


def manifest_element_attributes(
    manifest: bytes, element_name: str
) -> dict[str, str | int | bool | None] | None:
    """The attributes, by name, of the first element of this name in a compiled manifest, or None when
    it has no such element. A value is a string, an integer or a boolean as the manifest typed it, and
    None for any other type."""
    if len(manifest) < 8 or struct.unpack_from("<HH", manifest, 0)[0] != 0x0003:
        raise ValueError("not a compiled XML file")
    strings: list[str] = []
    offset = struct.unpack_from("<H", manifest, 2)[0]
    while offset + 8 <= len(manifest):
        kind, header, size = struct.unpack_from("<HHI", manifest, offset)
        if size < 8 or offset + size > len(manifest):
            raise ValueError("truncated compiled XML chunk")
        if kind == AXML_STRING_POOL:
            strings = axml_strings(manifest, offset)
        elif kind == AXML_START_ELEMENT:
            body = offset + header
            element = struct.unpack_from("<I", manifest, body + 4)[0]
            if element < len(strings) and strings[element] == element_name:
                attribute_start, attribute_size, count = struct.unpack_from(
                    "<HHH", manifest, body + 8
                )
                attributes: dict[str, str | int | bool | None] = {}
                for index in range(count):
                    position = body + attribute_start + index * attribute_size
                    name, _, _, data_type, data = struct.unpack_from(
                        "<IIHxBI", manifest, position + 4
                    )
                    if name >= len(strings):
                        raise ValueError("an attribute name outside the string pool")
                    if data_type == AXML_STRING_TYPE:
                        if data >= len(strings):
                            raise ValueError("an attribute value outside the string pool")
                        attributes[strings[name]] = strings[data]
                    elif data_type in AXML_INTEGER_TYPES:
                        attributes[strings[name]] = data
                    elif data_type == AXML_BOOLEAN_TYPE:
                        attributes[strings[name]] = data != 0
                    else:
                        attributes[strings[name]] = None
                return attributes
        offset += size
    return None


def check_network_time(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The platform queries no NTP server and takes no time from the network."""
    info = infos.get(FRAMEWORK_RESOURCES)
    if info is None:
        fail(f"{FRAMEWORK_RESOURCES} is missing")
    try:
        with zipfile.ZipFile(io.BytesIO(read_small(archive, info, APK_RESOURCES_LIMIT))) as overlay:
            arrays = resource_arrays(overlay.read("resources.arsc"))
    except (KeyError, OSError, ValueError, struct.error, IndexError, zipfile.BadZipFile) as error:
        fail(f"{FRAMEWORK_RESOURCES} has no readable resource table: {error}")
    for name in (NETWORK_TIME_SERVERS, NETWORK_TIME_ORIGINS):
        if name not in arrays:
            fail(
                f"{FRAMEWORK_RESOURCES} does not set {name}: the platform would query time.android.com"
            )
    for items in arrays[NETWORK_TIME_SERVERS]:
        if not items:
            fail(
                f"{NETWORK_TIME_SERVERS} is empty in {FRAMEWORK_RESOURCES}: NtpConfig throws on an empty list in system_server"
            )
        for item in items:
            if re.match(r"(?i)ntp:", item):
                fail(
                    f"{NETWORK_TIME_SERVERS} names the NTP server {item} in {FRAMEWORK_RESOURCES}: no NTP query may be left"
                )
    for items in arrays[NETWORK_TIME_ORIGINS]:
        if not items:
            fail(
                f"{NETWORK_TIME_ORIGINS} is empty in {FRAMEWORK_RESOURCES}: the platform default holds the network"
            )
        if "network" in items:
            fail(
                f"{NETWORK_TIME_ORIGINS} lists the network in {FRAMEWORK_RESOURCES}: network time is not a time source"
            )
        if "external" not in items:
            fail(
                f'{NETWORK_TIME_ORIGINS} in {FRAMEWORK_RESOURCES} lacks external: without it a device without telephony loses "Set time automatically"'
            )


# The power manager's FaceDownDetector turns the screen off when the device lies face down. While
# it is enabled it holds an accelerometer connection (every 200 ms, batched over 2 s) for as long
# as the screen is on, so the host's motion sensor stays running although no application asked for
# a reading, and a virtual device that is never "face down" gains nothing from it. The detector is
# enabled only when the framework resource is true (and the attention_manager_service flag the
# platform leaves on), so the product's framework resources turn it off for every boot.
FLIP_TO_SCREEN_OFF = "config_flipToScreenOffEnabled"


def check_flip_to_screen_off(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The framework's resources disable flip-to-screen-off, which would hold the accelerometer."""
    info = infos.get(FRAMEWORK_RESOURCES)
    if info is None:
        fail(f"{FRAMEWORK_RESOURCES} is missing")
    try:
        with zipfile.ZipFile(io.BytesIO(read_small(archive, info, APK_RESOURCES_LIMIT))) as overlay:
            booleans = resource_booleans(overlay.read("resources.arsc"))
    except (KeyError, OSError, ValueError, struct.error, IndexError, zipfile.BadZipFile) as error:
        fail(f"{FRAMEWORK_RESOURCES} has no readable resource table: {error}")
    if FLIP_TO_SCREEN_OFF not in booleans:
        fail(
            f"{FRAMEWORK_RESOURCES} does not set {FLIP_TO_SCREEN_OFF}: the power manager's "
            "FaceDownDetector would hold an accelerometer connection while the screen is on"
        )
    if any(booleans[FLIP_TO_SCREEN_OFF]):
        fail(
            f"{FLIP_TO_SCREEN_OFF} is true in {FRAMEWORK_RESOURCES}: the power manager's "
            "FaceDownDetector would hold an accelerometer connection while the screen is on"
        )


# The guest never shows a lock screen, and Settings offers none to set: the host app gates the
# guest. LockPatternUtils.isLockScreenDisabled ORs the framework flag with the stored setting, so
# the flag keeps the swipe lock screen away whatever `locksettings set-disabled` or a fresh
# settings database holds, and Settings hides its screen lock entry when its flag is false.
LOCK_SCREEN_DISABLED = "config_disableLockscreenByDefault"
# Every user's screen lock is automatic: a random password that LockSettingsService alone knows and
# verifies at every start (route p0007), so keys and apps can require a screen lock.
AUTOMATIC_SCREEN_LOCK = "config_automaticScreenLock"
SETTINGS_OVERLAY = "PRODUCT/overlay/Settings__lineage_andarium__auto_generated_rro_product.apk"
SCREEN_LOCK_ENTRY = "config_show_unlock_set_or_change"


def overlay_booleans(
    archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo], name: str
) -> dict[str, list[bool]]:
    info = infos.get(name)
    if info is None:
        fail(f"{name} is missing")
    try:
        with zipfile.ZipFile(io.BytesIO(read_small(archive, info, APK_RESOURCES_LIMIT))) as overlay:
            return resource_booleans(overlay.read("resources.arsc"))
    except (KeyError, OSError, ValueError, struct.error, IndexError, zipfile.BadZipFile) as error:
        fail(f"{name} has no readable resource table: {error}")


# Features the inherited products declare that the guest takes away again (vendor permissions file,
# overlay/config/kernarium_excluded_features.xml): LineageOS's Trust interface, whose service warns
# about a phone's own security state and posts a notification at the first boot.
EXCLUDED_FEATURES_FILE = "VENDOR/etc/permissions/kernarium_excluded_features.xml"
EXCLUDED_FEATURES = frozenset(
    {
        "org.lineageos.trust",
        "org.lineageos.livedisplay",
        "org.lineageos.profiles",
        "org.lineageos.health",
        "android.software.sip",
        "android.software.sip.voip",
    }
)
# Their Settings entries are disabled by default (overlay/config/kernarium_left_out_settings.xml), and
# LineageParts holds route p0025's PartFeatures, which keeps their parts from opening, search and
# summaries.
LEFT_OUT_SETTINGS_FILE = "SYSTEM_EXT/etc/sysconfig/kernarium_left_out_settings.xml"
LEFT_OUT_SETTINGS = (
    ("org.lineageos.lineageparts", "org.lineageos.lineageparts.livedisplay.LiveDisplaySettings"),
    ("org.lineageos.lineageparts", "org.lineageos.lineageparts.profiles.ProfilesSettings"),
    ("org.lineageos.lineageparts", "org.lineageos.lineageparts.trust.TrustPreferences"),
)
LINEAGE_PARTS_APK = "SYSTEM_EXT/priv-app/LineageParts/LineageParts.apk"
PART_FEATURES_CLASS = b"Lorg/lineageos/lineageparts/PartFeatures;"
# No permissions file takes network location away: the host's location is the guest's network
# provider (the lineage overlay's idroid_location.xml declares it).
NETWORK_LOCATION_FEATURE = "android.hardware.location.network"
# Services and HALs the guest leaves out: Safety Center, virtual devices and the power-key gestures
# (framework values), LineageOS's LiveDisplay entry in Settings, the legacy DRM service and the
# memory-tracking HAL.
LEFT_OUT_FRAMEWORK_BOOLEANS = (
    "config_enableSafetyCenter",
    "config_enableVirtualDeviceManager",
    "config_cameraDoubleTapPowerGestureEnabled",
    "config_emergencyGestureEnabled",
)
DOUBLE_TAP_POWER_GESTURE_MODE = "config_doubleTapPowerGestureMode"
LINEAGE_PLATFORM_RESOURCES = "SYSTEM/framework/org.lineageos.platform-res.apk"
LIVE_DISPLAY_ENTRY = "config_enableLiveDisplay"
LEGACY_DRM_PROPERTY = "drm.service.enabled"
MEMTRACK_APEX = "VENDOR/apex/com.android.hardware.memtrack.apex"
# The system UI's default quick settings tiles are do not disturb, rotation and the next alarm: the
# guest is always on the host's network, casts nothing, pays with no NFC and runs on the host's power,
# and iOS has its own airplane mode, home controls and screen recording.
# SystemUI's resource shrinking drops the list its fixed internet tile flag does not read.
SYSTEM_UI_APK = "SYSTEM_EXT/priv-app/SystemUI/SystemUI.apk"
QUICK_SETTINGS_TILE_DEFAULTS = (
    "quick_settings_tiles_default",
    "quick_settings_tiles_default_split",
)
QUICK_SETTINGS_TILES_LEFT_OUT = frozenset(
    {
        "internet",
        "wifi",
        "cast",
        "wallet",
        "airplane",
        "battery",
        "controls",
        "screenrecord",
    }
)
# A new guest starts with notification cooldown off (route p0007): iOS presents the notifications, and
# cooldown would post its own explanation at the first burst of them.
SETTINGS_PROVIDER_OVERLAY = (
    "PRODUCT/overlay/SettingsProvider__lineage_andarium__auto_generated_rro_product.apk"
)
NOTIFICATION_COOLDOWN_DEFAULT = "def_notification_cooldown_enabled"


def check_excluded_features(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The vendor permissions take LineageOS's Trust interface away."""
    info = infos.get(EXCLUDED_FEATURES_FILE)
    if info is None:
        fail(f"{EXCLUDED_FEATURES_FILE} is missing")
    try:
        root = ET.fromstring(read_small(archive, info))
    except ET.ParseError as error:
        fail(f"cannot parse {EXCLUDED_FEATURES_FILE}: {error}")
    if root.tag != "permissions":
        fail(f"{EXCLUDED_FEATURES_FILE} has the root element <{root.tag}>, not <permissions>")
    removed = {
        element.attrib.get("name") for element in root if element.tag == "unavailable-feature"
    }
    missing = sorted(EXCLUDED_FEATURES - removed)
    if missing:
        fail(f"{EXCLUDED_FEATURES_FILE} does not take away {', '.join(missing)}")
    for name, file_info in sorted(infos.items()):
        path = PurePosixPath(name)
        if file_info.is_dir() or path.suffix != ".xml" or "permissions" not in path.parts:
            continue
        try:
            permissions = ET.fromstring(read_small(archive, file_info))
        except ET.ParseError as error:
            fail(f"cannot parse {name}: {error}")
        if any(
            element.tag == "unavailable-feature"
            and element.attrib.get("name") == NETWORK_LOCATION_FEATURE
            for element in permissions
        ):
            fail(
                f"{name} takes {NETWORK_LOCATION_FEATURE} away: the host's location is the guest's "
                "network provider"
            )


def check_left_out_services(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """Safety Center, virtual devices, the power-key gestures, the LiveDisplay entry, the legacy DRM
    service and the memory-tracking HAL are left out."""
    table = camera_resources(archive, infos, FRAMEWORK_RESOURCES, APK_RESOURCES_LIMIT)
    try:
        booleans, integers = resource_booleans(table), resource_integers(table)
    except (ValueError, struct.error, IndexError) as error:
        fail(f"{FRAMEWORK_RESOURCES} has no readable resource table: {error}")
    for name in LEFT_OUT_FRAMEWORK_BOOLEANS:
        if name not in booleans or any(booleans[name]):
            fail(f"{FRAMEWORK_RESOURCES} does not set {name} false in every definition")
    modes = integers.get(DOUBLE_TAP_POWER_GESTURE_MODE)
    if not modes or any(modes):
        fail(
            f"{FRAMEWORK_RESOURCES} does not set {DOUBLE_TAP_POWER_GESTURE_MODE} to 0 in every definition"
        )
    lineage = overlay_booleans(archive, infos, LINEAGE_PLATFORM_RESOURCES)
    if LIVE_DISPLAY_ENTRY not in lineage or any(lineage[LIVE_DISPLAY_ENTRY]):
        fail(
            f"{LINEAGE_PLATFORM_RESOURCES} does not set {LIVE_DISPLAY_ENTRY} false in every definition: "
            "Settings would offer LiveDisplay, whose service the product takes away"
        )
    vendor = read_small(archive, infos["VENDOR/build.prop"]).decode("utf-8", errors="strict")
    if any(line.partition("=")[0] == LEGACY_DRM_PROPERTY for line in vendor.splitlines()):
        fail(
            f"VENDOR/build.prop sets {LEGACY_DRM_PROPERTY}: init would start the legacy DRM service"
        )
    if MEMTRACK_APEX in infos:
        fail(f"{MEMTRACK_APEX} is in the image: the memory-tracking HAL reports nothing here")


def check_left_out_settings(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The left-out services' Settings entries are disabled, and LineageParts knows their parts are
    unavailable."""
    found = disabled_components(archive, infos, LEFT_OUT_SETTINGS_FILE)
    if found != LEFT_OUT_SETTINGS:
        fail(
            f"{LEFT_OUT_SETTINGS_FILE} disables {list(found)}, not the left-out services' Settings "
            f"entries {list(LEFT_OUT_SETTINGS)}"
        )
    try:
        with zipfile.ZipFile(
            io.BytesIO(read_small(archive, infos[LINEAGE_PARTS_APK], STATISTICS_APK_LIMIT))
        ) as apk:
            held = any(
                PART_FEATURES_CLASS in apk.read(name)
                for name in apk.namelist()
                if name.startswith("classes") and name.endswith(".dex")
            )
    except (OSError, zipfile.BadZipFile) as error:
        fail(f"{LINEAGE_PARTS_APK} is not a readable application archive: {error}")
    if not held:
        fail(
            f"{LINEAGE_PARTS_APK} has no PartFeatures (route p0025): its LiveDisplay, profiles, Trust "
            "and charging parts would open, list and summarise without their services"
        )


def check_quick_settings_tiles(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The system UI's default tiles leave out the ones nothing in the guest serves."""
    table = camera_resources(archive, infos, SYSTEM_UI_APK, APK_RESOURCES_LIMIT)
    try:
        strings = resource_strings(table)
    except (ValueError, struct.error, IndexError) as error:
        fail(f"{SYSTEM_UI_APK} has no readable resource table: {error}")
    present = [name for name in QUICK_SETTINGS_TILE_DEFAULTS if strings.get(name)]
    if not present:
        fail(f"{SYSTEM_UI_APK} has none of {', '.join(QUICK_SETTINGS_TILE_DEFAULTS)}")
    for name in present:
        for _, value in strings[name]:
            if value is None:
                fail(f"{SYSTEM_UI_APK} gives {name} a reference, not a list of tiles")
            tiles = sorted(
                {tile.strip() for tile in value.split(",")} & QUICK_SETTINGS_TILES_LEFT_OUT
            )
            if tiles:
                fail(
                    f"{SYSTEM_UI_APK} gives {name} the {', '.join(tiles)} tile: "
                    "nothing in the guest serves it (overlay/overlay SystemUI config)"
                )


def check_notification_cooldown(
    archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]
) -> None:
    """A new guest's settings start with notification cooldown off."""
    defaults = overlay_booleans(archive, infos, SETTINGS_PROVIDER_OVERLAY)
    if NOTIFICATION_COOLDOWN_DEFAULT not in defaults or any(
        defaults[NOTIFICATION_COOLDOWN_DEFAULT]
    ):
        fail(
            f"{SETTINGS_PROVIDER_OVERLAY} does not set {NOTIFICATION_COOLDOWN_DEFAULT} false in every "
            "definition: a new guest would post the cooldown's explanation at its first burst of "
            "notifications"
        )


def check_lock_screen(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """No lock screen: the framework disables it for good, and Settings offers none."""
    framework = overlay_booleans(archive, infos, FRAMEWORK_RESOURCES)
    if not framework.get(LOCK_SCREEN_DISABLED) or not all(framework[LOCK_SCREEN_DISABLED]):
        fail(
            f"{FRAMEWORK_RESOURCES} does not set {LOCK_SCREEN_DISABLED} true in every definition: "
            "the guest would show a swipe lock screen, which the host app replaces"
        )
    if not framework.get(AUTOMATIC_SCREEN_LOCK) or not all(framework[AUTOMATIC_SCREEN_LOCK]):
        fail(
            f"{FRAMEWORK_RESOURCES} does not set {AUTOMATIC_SCREEN_LOCK} true in every definition: "
            "users would have no screen lock for the keys and apps that require one"
        )
    settings = overlay_booleans(archive, infos, SETTINGS_OVERLAY)
    if SCREEN_LOCK_ENTRY not in settings or any(settings[SCREEN_LOCK_ENTRY]):
        fail(
            f"{SETTINGS_OVERLAY} does not set {SCREEN_LOCK_ENTRY} false in every definition: "
            "Settings would offer a screen lock, which the host app replaces"
        )


# The boot turns the screen on once the home activity has drawn: WindowManager would otherwise
# hold the end of the boot, and with it the user's unlock, until the wallpaper service has drawn.
BOOT_WALLPAPER_WAIT = "config_checkWallpaperAtBoot"


def check_boot_wallpaper_wait(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The boot does not wait for the wallpaper to draw."""
    framework = overlay_booleans(archive, infos, FRAMEWORK_RESOURCES)
    if not framework.get(BOOT_WALLPAPER_WAIT) or any(framework[BOOT_WALLPAPER_WAIT]):
        fail(
            f"{FRAMEWORK_RESOURCES} does not set {BOOT_WALLPAPER_WAIT} false in every definition: "
            "the boot would wait for the wallpaper to draw before it ends"
        )


# PinnerService locks the home app's APK and compiled code into memory, about 54 MiB at idle. The
# product's framework resources set the home pin size to zero; the WebView pin stays.
HOME_PIN_BYTES = "config_pinnerHomePinBytes"
# The framework attributes android:targetSdkVersion and android:debuggable, and the types a
# compiled manifest gives them: a number (TYPE_INT_DEC and TYPE_INT_HEX) and a literal
# boolean (TYPE_INT_BOOLEAN, all ones for true).
ATTR_TARGET_SDK_VERSION = 0x01010270
ATTR_DEBUGGABLE = 0x0101000F
ATTR_NAME = 0x01010003
AXML_STRING_POOL = 0x0001
AXML_START_ELEMENT = 0x0102
AXML_END_ELEMENT = 0x0103
AXML_RESOURCE_MAP = 0x0180
AXML_REFERENCE_TYPE = 0x01
AXML_STRING_TYPE = 0x03
AXML_UTF8_POOL = 0x100
AXML_INTEGER_TYPES = (0x10, 0x11)
AXML_BOOLEAN_TYPE = 0x12


def manifest_attribute(manifest: bytes, attribute: int) -> tuple[int, int] | None:
    """The (type, data) of the first element attribute with this framework ID in a compiled manifest, or None."""
    if len(manifest) < 8 or struct.unpack_from("<HH", manifest, 0)[0] != 0x0003:
        raise ValueError("not a compiled XML file")
    resource_ids: list[int] = []
    offset = struct.unpack_from("<H", manifest, 2)[0]
    while offset + 8 <= len(manifest):
        kind, header, size = struct.unpack_from("<HHI", manifest, offset)
        if size < 8 or offset + size > len(manifest):
            raise ValueError("truncated compiled XML chunk")
        if kind == AXML_RESOURCE_MAP:
            resource_ids = list(
                struct.unpack_from(f"<{(size - header) // 4}I", manifest, offset + header)
            )
        elif kind == AXML_START_ELEMENT:
            body = offset + header
            attribute_start, attribute_size, count = struct.unpack_from("<HHH", manifest, body + 8)
            for index in range(count):
                position = body + attribute_start + index * attribute_size
                name, _, _, data_type, data = struct.unpack_from("<IIHxBI", manifest, position + 4)
                if name < len(resource_ids) and resource_ids[name] == attribute:
                    return data_type, data
        offset += size
    return None


def axml_strings(manifest: bytes, chunk: int) -> list[str]:
    """The strings of the compiled XML string pool chunk at this offset."""
    _, header, size, count, _, flags, strings_start, _ = struct.unpack_from(
        "<HHIIIIII", manifest, chunk
    )

    def length8(position: int) -> tuple[int, int]:
        # One byte, or two when the high bit of the first is set.
        (first,) = struct.unpack_from("B", manifest, position)
        if first & 0x80:
            (second,) = struct.unpack_from("B", manifest, position + 1)
            return (first & 0x7F) << 8 | second, position + 2
        return first, position + 1

    strings = []
    for index in range(count):
        position = (
            chunk
            + strings_start
            + struct.unpack_from("<I", manifest, chunk + header + 4 * index)[0]
        )
        if flags & AXML_UTF8_POOL:
            _, position = length8(position)  # the character count, then the byte count
            length, position = length8(position)
            encoding = "utf-8"
        else:
            (length,) = struct.unpack_from("<H", manifest, position)
            position += 2
            if length & 0x8000:
                length = (length & 0x7FFF) << 16 | struct.unpack_from("<H", manifest, position)[0]
                position += 2
            length *= 2
            encoding = "utf-16-le"
        text = manifest[position : position + length]
        if position + length > chunk + size or len(text) != length:
            raise ValueError("truncated compiled XML string")
        strings.append(text.decode(encoding))
    return strings


# The manifest elements that request a permission.
PERMISSION_REQUEST_ELEMENTS = {"uses-permission", "uses-permission-sdk-23", "uses-permission-sdk-m"}


def manifest_requested_permissions(manifest: bytes) -> set[str]:
    """The permissions a compiled manifest requests with <uses-permission>.

    A manifest that declares a permission (framework-res.apk declares every platform permission)
    or guards a component with it does not request it, and is not listed."""
    if len(manifest) < 8 or struct.unpack_from("<HH", manifest, 0)[0] != 0x0003:
        raise ValueError("not a compiled XML file")
    strings: list[str] = []
    resource_ids: list[int] = []
    requested: set[str] = set()
    offset = struct.unpack_from("<H", manifest, 2)[0]
    while offset + 8 <= len(manifest):
        kind, header, size = struct.unpack_from("<HHI", manifest, offset)
        if size < 8 or offset + size > len(manifest):
            raise ValueError("truncated compiled XML chunk")
        if kind == AXML_STRING_POOL:
            strings = axml_strings(manifest, offset)
        elif kind == AXML_RESOURCE_MAP:
            resource_ids = list(
                struct.unpack_from(f"<{(size - header) // 4}I", manifest, offset + header)
            )
        elif kind == AXML_START_ELEMENT:
            body = offset + header
            element = struct.unpack_from("<I", manifest, body + 4)[0]
            if element < len(strings) and strings[element] in PERMISSION_REQUEST_ELEMENTS:
                attribute_start, attribute_size, count = struct.unpack_from(
                    "<HHH", manifest, body + 8
                )
                for index in range(count):
                    position = body + attribute_start + index * attribute_size
                    name, raw, _, data_type, data = struct.unpack_from(
                        "<IIHxBI", manifest, position + 4
                    )
                    if name < len(resource_ids) and resource_ids[name] == ATTR_NAME:
                        if data_type == AXML_STRING_TYPE:
                            if data >= len(strings):
                                raise ValueError("a permission name outside the string pool")
                            requested.add(strings[data])
                        elif data_type == AXML_REFERENCE_TYPE:
                            # The name is a resource, which this tool does not resolve: listed
                            # by its id, so that a check against a list of permissions refuses it.
                            requested.add(f"@resource 0x{data:08x}")
        offset += size
    return requested


def manifest_target_sdk(manifest: bytes) -> int | None:
    """The targetSdkVersion of a compiled manifest, or None when it has none or it is not a number."""
    value = manifest_attribute(manifest, ATTR_TARGET_SDK_VERSION)
    if value is None:
        return None
    data_type, data = value
    return data if data_type in AXML_INTEGER_TYPES else None


def manifest_debuggable(manifest: bytes) -> bool:
    """Whether a compiled manifest sets android:debuggable to true; a value that is not a literal boolean is an error."""
    value = manifest_attribute(manifest, ATTR_DEBUGGABLE)
    if value is None:
        return False
    data_type, data = value
    if data_type != AXML_BOOLEAN_TYPE:
        raise ValueError("android:debuggable is not a literal boolean")
    return data != 0


def check_home_pin(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The framework's resources release the home app's pin."""
    table = camera_resources(archive, infos, FRAMEWORK_RESOURCES, APK_RESOURCES_LIMIT)
    try:
        values = resource_integers(table).get(HOME_PIN_BYTES)
    except (ValueError, struct.error, IndexError) as error:
        fail(f"{FRAMEWORK_RESOURCES} has no readable resource table: {error}")
    if values != [0]:
        fail(
            f"{FRAMEWORK_RESOURCES} sets {HOME_PIN_BYTES} to {values}, not 0 alone: PinnerService "
            "would lock the home app's files into memory"
        )


# The permission that lets an application start Android's trade-in mode (TradeInModeService in
# system_server). An unprovisioned device enters it a few tens of seconds after boot when an
# application asks, which turns USB debugging on and restarts adbd twice. A virtual device has no
# use for it, and the service has no configuration switch, so the product carries no application
# that asks at boot: AOSP's DeviceDiagnostics, whose boot receiver does, is excluded from the
# product. The shell package holds the permission too, for the commands a person types over adb;
# nothing in it starts the mode by itself. Any other APK of the image partitions that requests the
# permission is refused.
TRADE_IN_MODE_PERMISSION = "android.permission.ENTER_TRADE_IN_MODE"
TRADE_IN_MODE_REQUESTERS = {"SYSTEM/priv-app/Shell/Shell.apk"}


def check_application_manifests(
    archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo], build_variant: str
) -> None:
    """No application opts in to debugging (a user build) or can start trade-in mode (every build).

    A debuggable application is open to `run-as` and to a debugger whatever ro.debuggable says,
    and release signing would not change that, so a test probe left in the shared product
    output (or a prebuilt built with --debug-mode) must stop the build here. Only a user build
    is checked for it: a userdebug build is the diagnostics variant. Trade-in mode can start only
    for an application that requests ENTER_TRADE_IN_MODE, and the privapp allowlist's entry for
    a package that is not installed grants nothing, so the request is what the check looks for,
    in every variant (a userdebug build never enters it, but the product list is one list), in
    every APK but the shell's (TRADE_IN_MODE_REQUESTERS). The check reads every APK of the
    image partitions; APKs inside an APEX payload are compressed EROFS and out of its reach.
    """
    for entry in sorted(infos):
        info = infos[entry]
        path = PurePosixPath(entry)
        if (
            info.is_dir()
            or path.suffix != ".apk"
            or path.parts[0] not in TARGET_PARTITIONS
            # A symbolic link holds its target's path; the target is checked as its own entry.
            or stat.S_ISLNK(info.external_attr >> 16)
        ):
            continue
        try:
            with zipfile.ZipFile(io.BytesIO(archive.read(info))) as apk:
                manifest = apk.read("AndroidManifest.xml")
            debuggable = build_variant == "user" and manifest_debuggable(manifest)
            requested = manifest_requested_permissions(manifest)
        except (KeyError, OSError, zipfile.BadZipFile, ValueError, struct.error) as error:
            fail(f"{entry} has no readable manifest: {error}")
        if debuggable:
            fail(f"a user build must not carry a debuggable application: {entry}")
        if TRADE_IN_MODE_PERMISSION in requested and entry not in TRADE_IN_MODE_REQUESTERS:
            fail(
                f"{entry} requests {TRADE_IN_MODE_PERMISSION}: trade-in mode would start on an "
                "unprovisioned first boot and restart adbd twice; the product must not carry "
                "an application that can start it (DeviceDiagnostics is excluded)"
            )


# The AOSP example HALs the product keeps, each packaged as the vendor APEX that Cuttlefish
# installs. The APEX payload holds the service binary, the VINTF fragment that declares the AIDL
# interface, and the init script that starts the service. The payload is compressed EROFS: the
# fragment and the script stay readable in its bytes because the payload's compress hints
# (overlay/config/erofs_apex_payload_hints.txt) store every .rc and .xml file uncompressed, and
# the binary is looked up in the payload's directories, since the init script names it too.
APEX_PAYLOAD_READ_LIMIT = 64 << 20
# MediaCas and CTS MediaCasTest need the default CAS HAL, which loads the ClearKey CAS plugin
# (CAS system id 63192) from /vendor/lib*/mediacas.
CAS_HAL = {
    "apex": "VENDOR/apex/com.android.hardware.cas.apex",
    "binary": b"android.hardware.cas-service.example",
    "fragment": (
        b"<name>android.hardware.cas</name>",
        b"<fqname>IMediaCasService/default</fqname>",
    ),
    "interface": "IMediaCasService/default",
    "service": "vendor.cas-default",
    "need": "the default CAS HAL",
}
CAS_PLUGINS = ("VENDOR/lib64/mediacas/libclearkeycasplugin.so",)


def read_apex_payload(
    archive: zipfile.ZipFile,
    infos: dict[str, zipfile.ZipInfo],
    apex_name: str,
    need: str,
    limit: int = 16 << 20,
) -> bytes:
    """The EROFS payload of a required APEX."""
    info = infos.get(apex_name)
    if info is None:
        fail(f"{apex_name} is missing: the product needs {need}")
    try:
        with zipfile.ZipFile(io.BytesIO(read_small(archive, info, limit))) as apex:
            payload_info = apex.getinfo("apex_payload.img")
            if payload_info.file_size > APEX_PAYLOAD_READ_LIMIT:
                fail(f"{apex_name} has an unexpectedly large payload")
            payload = apex.read(payload_info)
    except (KeyError, OSError, zipfile.BadZipFile) as problem:
        fail(f"cannot inspect {apex_name}: {problem}")
    if payload[android_image.EROFS_SUPERBLOCK_OFFSET :][:4] != android_image.EROFS_MAGIC:
        fail(f"cannot inspect {apex_name}: the payload is not EROFS")
    return payload


def check_payload_regular_file(payload: bytes, path: str, apex_name: str, what: str) -> None:
    """The payload's directories hold a regular file at this path."""
    try:
        file_type = android_image.erofs_file_type(payload, path, apex_name, error)
    except (struct.error, ValueError) as parse_error:
        fail(f"cannot read the directories of {apex_name}: {parse_error}")
    if file_type != android_image.EROFS_FILE_TYPE_REGULAR:
        fail(f"{apex_name} does not hold {what} {path}")


# The framework's AdbService carries the p0007 topics that record the USB debugging setting in
# persist.sys.usb.config and restart adbd, where stock stops it, when debugging is turned off.
# The jar stores its dex files uncompressed, so the topic's log line is in the bytes. A build
# without it would forget the user's choice at every boot and stop the host's channel.
# The display topic of the same route lets a display without a refresh rate throttling map use the
# default configuration's; without it the thermal HAL's SEVERE status holds no frame rate back.
# The SystemConfig topic reads the compass feature's directory when the launch says the host has a
# magnetometer; without it a host that has one would run an image with a sensor and no feature.
# The SensorPrivacyService topic withholds the reminder (dialog and notification) of a camera that the
# hardware toggle blocks; without it a session started with Camera off would offer, in SystemUI's
# "Unblock device camera?" dialog, an Unblock that cannot lift the hardware toggle.
# The display topic gives the built-in display the cutout and rounded corners the launch states for its
# size (DISPLAY_CUTOUT_PROPERTY); without it a guest that covers the host's screen would draw under the
# sensor housing and the home indicator.
SERVICES_JAR = "SYSTEM/framework/services.jar"
# Only the launch states the shape of the host's screens (androidboot.kernarium.display_cutout): no
# build.prop or init script of the image sets it, since a value of the image's would be the wrong
# screen's.
DISPLAY_CUTOUT_PROPERTY = "ro.boot.kernarium.display_cutout"
SERVICES_JAR_MARKERS = (
    (b"kernarium: USB debugging is now ", "the AdbService topics"),
    (
        b"RefreshRateThrottling: using the map of the default configuration",
        "the display topic that reads the default configuration's refresh rate throttling map",
    ),
    (
        b"ro.boot.kernarium.compass",
        "the SystemConfig topic that reads the compass feature for a host with a magnetometer",
    ),
    (b"kernarium_compass", "the directory that SystemConfig topic reads"),
    (
        b"ro.boot.kernarium.bluetooth",
        "the SystemConfig topic that reads the Bluetooth features for a host that offers Bluetooth",
    ),
    (b"kernarium_bluetooth", "the directory that SystemConfig topic reads"),
    (
        b"kernarium: no reminder for a camera that the hardware toggle blocks",
        "the SensorPrivacyService topic that withholds the reminder of a camera under the hardware toggle",
    ),
    (
        DISPLAY_CUTOUT_PROPERTY.encode(),
        "the display topic that takes the built-in display's cutout and corners from the launch",
    ),
    (
        b"Host network: the device's network, as one Wi-Fi station on ",
        "the net topic whose host network service stands in for the Wi-Fi service",
    ),
    (
        b"host_network_metered",
        "the setting through which the host network service learns the host's cost",
    ),
    (
        b"ro.boot.kernarium.net_mode",
        "the network mode through which the host network service learns a boot without a network",
    ),
)
SERVICES_JAR_LIMIT = 48 << 20


def check_services_jar(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    info = infos.get(SERVICES_JAR)
    if info is None:
        fail(f"{SERVICES_JAR} is missing")
    try:
        with zipfile.ZipFile(io.BytesIO(read_small(archive, info, SERVICES_JAR_LIMIT))) as jar:
            dex = [name for name in jar.namelist() if re.fullmatch(r"classes[0-9]*\.dex", name)]
            if not dex:
                fail(f"{SERVICES_JAR} holds no dex file")
            for marker, topic in SERVICES_JAR_MARKERS:
                if not any(marker in jar.read(name) for name in dex):
                    fail(
                        f"{SERVICES_JAR} lacks {topic} of route p0007 "
                        f"({marker.decode()!r} is not in its dex files)"
                    )
    except (OSError, zipfile.BadZipFile) as problem:
        fail(f"cannot inspect {SERVICES_JAR}: {problem}")


# The network is the host's: with config_hostNetwork the system server starts the host network
# service in the Wi-Fi service's place (route p0007), which leases an address on wlan0 and answers
# WifiManager. Without it the system server would start the Wi-Fi service, whose stack the image no
# longer carries, and applications would have no network. VpnDialogs is left out, so an overlay of
# the framework names both VPN consent screens of another package (the iDroid overlay's, which asks
# the person in the network mode with the guest's own stack and declines in the others):
# VpnService.prepare and VpnManager.provisionVpnProfile hand applications those components, and one
# that does not resolve makes an application's startActivityForResult throw.
HOST_NETWORK_CONFIG = "config_hostNetwork"
VPN_CONSENT_COMPONENTS = (
    "config_customVpnConfirmDialogComponent",
    "config_platformVpnConfirmDialogComponent",
)
VPN_DIALOGS_PACKAGE = "com.android.vpndialogs"
OVERLAY_DIRECTORIES = (
    "SYSTEM/overlay/",
    "SYSTEM_EXT/overlay/",
    "PRODUCT/overlay/",
    "VENDOR/overlay/",
)


def check_host_network(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    framework = overlay_booleans(archive, infos, FRAMEWORK_RESOURCES)
    if not framework.get(HOST_NETWORK_CONFIG) or not all(framework[HOST_NETWORK_CONFIG]):
        fail(
            f"{FRAMEWORK_RESOURCES} does not set {HOST_NETWORK_CONFIG} true in every definition: the "
            "system server would start the Wi-Fi service, whose stack the image does not carry"
        )
    components: dict[str, list[tuple[str, str]]] = {name: [] for name in VPN_CONSENT_COMPONENTS}
    for entry in sorted(infos):
        if not (
            entry == FRAMEWORK_RESOURCES
            or (entry.startswith(OVERLAY_DIRECTORIES) and entry.endswith(".apk"))
        ):
            continue
        try:
            with zipfile.ZipFile(
                io.BytesIO(read_small(archive, infos[entry], APK_RESOURCES_LIMIT))
            ) as apk:
                strings = resource_strings(apk.read("resources.arsc"))
        except (KeyError, OSError, ValueError, struct.error, IndexError, zipfile.BadZipFile):
            continue
        for name in VPN_CONSENT_COMPONENTS:
            components[name] += [(entry, value) for _, value in strings.get(name, []) if value]
    for name, found in components.items():
        if not any(value.split("/", 1)[0] != VPN_DIALOGS_PACKAGE for _, value in found):
            fail(
                f"no framework overlay names a {name} outside {VPN_DIALOGS_PACKAGE}, which the image "
                f"leaves out ({found or 'no definition found'}): an application asking for VPN consent "
                "would be handed a component that does not resolve"
            )


# The p0029 topic makes NetworkMonitor validate the virtual Wi-Fi before it checks it, so a blocked
# validation server cannot leave the guest's one network unvalidated, and report a check that failed,
# or that a sign-in or block page answered, only as the HTTPS probe attempted and not succeeded.
# NetworkStack is a priv-app of the system partition, and its APK stores the dex file uncompressed,
# so the topic's validation log lines are in the bytes. A build without them would probe the virtual
# Wi-Fi as a network that has to pass its probes (the first line) or leave a failed check unreported
# (the second).
NETWORK_STACK_APK = "SYSTEM/priv-app/NetworkStack/NetworkStack.apk"
NETWORK_STACK_MARKERS = (
    b"Wi-Fi is validated before its internet check",
    b"Wi-Fi internet check failed, the network stays validated",
)
NETWORK_STACK_LIMIT = 16 << 20


def check_network_stack(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    info = infos.get(NETWORK_STACK_APK)
    if info is None:
        fail(f"{NETWORK_STACK_APK} is missing")
    try:
        with zipfile.ZipFile(io.BytesIO(read_small(archive, info, NETWORK_STACK_LIMIT))) as apk:
            dex = [name for name in apk.namelist() if re.fullmatch(r"classes[0-9]*\.dex", name)]
            if not dex:
                fail(f"{NETWORK_STACK_APK} holds no dex file")
            for marker in NETWORK_STACK_MARKERS:
                if not any(marker in apk.read(name) for name in dex):
                    fail(
                        f"{NETWORK_STACK_APK} lacks the NetworkMonitor topic of route p0029 "
                        f"({marker.decode()!r} is not in its dex files): the guest's Wi-Fi would not "
                        "be validated before its check, or a failed check would not be reported"
                    )
    except (OSError, zipfile.BadZipFile) as problem:
        fail(f"cannot inspect {NETWORK_STACK_APK}: {problem}")


# The p0033 topic makes WifiTrackerLib show a failed check of a validated network: the Wi-Fi mark in
# the status bar and in the Wi-Fi list. Settings and SystemUI link the library statically and store
# their dex files uncompressed. The optimizer inlines a small method away, so the check looks for the
# key of the connectivity report that the topic's predicate reads (the bitmask of the probes
# attempted): a string constant of the live code, which no other code of either application holds.
# A build without the topic would show nothing for a network whose check failed.
WIFI_TRACKER_APKS = (
    "SYSTEM_EXT/priv-app/Settings/Settings.apk",
    "SYSTEM_EXT/priv-app/SystemUI/SystemUI.apk",
)
WIFI_TRACKER_MARKERS = (b"networkProbesAttempted",)
WIFI_TRACKER_LIMIT = 192 << 20


def check_wifi_tracker_users(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    for apk_path in WIFI_TRACKER_APKS:
        info = infos.get(apk_path)
        if info is None:
            fail(f"{apk_path} is missing")
        try:
            with zipfile.ZipFile(io.BytesIO(read_small(archive, info, WIFI_TRACKER_LIMIT))) as apk:
                dex = [name for name in apk.namelist() if re.fullmatch(r"classes[0-9]*\.dex", name)]
                if not dex:
                    fail(f"{apk_path} holds no dex file")
                contents = [apk.read(name) for name in dex]
                for marker in WIFI_TRACKER_MARKERS:
                    if not any(marker in content for content in contents):
                        fail(
                            f"{apk_path} lacks the WifiTrackerLib topic of route p0033 "
                            f"({marker.decode()!r} is not in its dex files): a Wi-Fi network whose "
                            "internet check failed would show no warning"
                        )
        except (OSError, zipfile.BadZipFile) as problem:
            fail(f"cannot inspect {apk_path}: {problem}")


def check_ota_certificates(
    archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo], build_variant: str, signed: bool
) -> None:
    """Every otacerts.zip holds the one member the build state names: the system's, which every
    build has, and the recovery's, which the signer writes although the image has no recovery.

    An unsigned build of either variant holds the AOSP test certificate's file name. The signed
    target files of a release trust the release certificate alone: sign_target_files_apks names it
    after the path it is given for the release key, so a signed archive holds that one member and
    an archive still carrying the test certificate holds another. Only a user build is signed, with
    the one release key set; the signer checks the certificate's digest, which needs the keys.
    """
    member = ota_certificate_member(build_variant, signed)
    state = "signed" if signed else "unsigned"
    for name in OTA_CERTIFICATE_ARCHIVES:
        if name not in infos:
            fail(f"{name} is missing from the {state} target files")
    for name in sorted(
        {*OTA_CERTIFICATE_ARCHIVES, *(path for path in infos if path.endswith("/otacerts.zip"))}
    ):
        try:
            with zipfile.ZipFile(io.BytesIO(read_small(archive, infos[name]))) as certificates:
                members = sorted(certificates.namelist())
        except zipfile.BadZipFile as problem:
            fail(f"{name} is not a zip archive: {problem}")
        if members != [member]:
            fail(
                f"{name} holds the members {members}, not only {member}: the target files are "
                + ("not signed with the release keys" if signed else "not an unsigned build")
            )


def check_adbd_launch_properties(
    archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]
) -> None:
    """The APEX's adbd reads the host application's key and the launch's TCP policy.

    The payload hints store bin/adbd uncompressed, so the names that the p0011 topics add are
    in the payload's bytes. A build whose adbd lacks them would ignore the key and keep
    listening on guest TCP, which no other check would notice.
    """
    payload = read_apex_payload(archive, infos, ADBD_APEX, "the adb daemon")
    check_payload_regular_file(payload, ADBD_BINARY, ADBD_APEX, "the adb daemon")
    for name in ADBD_LAUNCH_PROPERTIES + ADBD_DEBUGGING_PROPERTIES:
        if name.encode() not in payload:
            fail(
                f"{ADBD_APEX} holds an adbd that does not read {name}: the p0011 topics are "
                "missing from the build, or the payload hints no longer store bin/adbd "
                "uncompressed"
            )
    if ADBD_REFUSAL_MARKER not in payload:
        fail(
            f"{ADBD_APEX} holds an adbd without the key rule of route p0011 "
            f"({ADBD_REFUSAL_MARKER.decode()!r} is not in bin/adbd): it would offer every "
            "key a prompt while debugging is off"
        )


def check_adb_root_service(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The adb_root service must not turn rooted debugging on for a build that is not debuggable.

    Stock adb_root has no such rule and the bypass topic of route p0011 would otherwise enable it on
    every build whose boot policy skips authorization, which makes `adb root` on a user build print
    "restarting adbd as root" and wait for a restart that no init trigger performs. The service binary
    is in the target files as a file, so the guarded topic's log line is in its bytes.
    """
    info = infos.get(ADB_ROOT_BINARY)
    if info is None or info.is_dir():
        fail(f"{ADB_ROOT_BINARY} is missing: the product needs LineageOS's adb_root service")
    if ADB_ROOT_GUARD_MARKER not in read_small(archive, info, 64 << 20):
        fail(
            f"{ADB_ROOT_BINARY} does not hold the debuggable-build rule of route p0011 "
            f"({ADB_ROOT_GUARD_MARKER.decode()!r} is not in it): it would enable rooted debugging on "
            "a user build, whose `adb root` then waits for an adbd restart that never comes"
        )


# The input topic of route p0022 lights LED_MISC on a cursor device that advertises it while pointer
# capture is on, which is how the host's mouse learns that an application captured the pointer. The
# mapper's dump line for it is in libinputflinger.so's bytes. A build without the topic never tells the
# host, and a game that captures the mouse would hold a pointer that the host does not release.
INPUT_FLINGER = "SYSTEM/lib64/libinputflinger.so"
INPUT_FLINGER_MARKER = b"PointerCaptureLed: "
INPUT_FLINGER_LIMIT = 64 << 20


def check_input_flinger(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    info = infos.get(INPUT_FLINGER)
    if info is None or info.is_dir():
        fail(f"{INPUT_FLINGER} is missing")
    if INPUT_FLINGER_MARKER not in read_small(archive, info, INPUT_FLINGER_LIMIT):
        fail(
            f"{INPUT_FLINGER} lacks the pointer capture LED topic of route p0022 "
            f"({INPUT_FLINGER_MARKER.decode()!r} is not in it): the mouse would not tell the host "
            "that an application captured the pointer"
        )


def check_example_hal(
    archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo], hal: dict
) -> None:
    """The vendor APEX must hold the example service, its VINTF fragment and its init script."""
    apex_name = hal["apex"]
    binary = hal["binary"]
    payload = read_apex_payload(archive, infos, apex_name, hal["need"])
    check_payload_regular_file(
        payload, f"bin/hw/{binary.decode()}", apex_name, "the service binary"
    )
    if not all(marker in payload for marker in hal["fragment"]):
        fail(f"{apex_name} does not declare {hal['interface']} in a VINTF fragment")
    apex_dir = PurePosixPath(apex_name).stem
    service = f"service {hal['service']} /apex/{apex_dir}/bin/hw/".encode() + binary
    if service not in payload:
        fail(f"{apex_name} does not start the {hal['service']} service")


# The privacy sandbox, on-device personalization, Bluetooth, UWB, device lock and NFC ship their
# APIs only (routes p0037, p0038 and p0040 to p0044): each APEX keeps its framework and system
# server jars, so the SDK's classes stay, and holds no JNI library, nor an application other than
# the ones named beside it, nor its stack files. The package manager requires exactly one SDK
# sandbox package, which also defines the AdServices permissions. The system server does not start the personalization system service,
# whose switch is a system_ext property; the hardware modules' services wait for features the
# image does not declare, the device lock's for the one the controller's permission file declared.
# Health Connect stays whole: its controller defines the health permissions, which the platform's
# split permissions name for every app that asks for the body sensors.
SLIM_APEXES = (
    (
        "SYSTEM/apex/com.android.adservices.apex",
        (
            "framework-adservices",
            "framework-sdksandbox",
            "service-adservices",
            "service-sdksandbox",
        ),
        (),
        ("SdkSandbox",),
    ),
    (
        "SYSTEM/apex/com.android.ondevicepersonalization.apex",
        ("framework-ondevicepersonalization", "service-ondevicepersonalization"),
        (),
        (),
    ),
    (
        "SYSTEM/apex/com.android.bt.apex",
        ("framework-bluetooth", "service-bluetooth"),
        ("etc/bluetooth",),
        (),
    ),
    (
        "SYSTEM/apex/com.android.uwb.apex",
        ("framework-ranging", "framework-uwb", "service-ranging", "service-uwb"),
        (),
        (),
    ),
    (
        "SYSTEM/apex/com.android.devicelock.apex",
        ("framework-devicelock", "service-devicelock"),
        ("etc/permissions",),
        (),
    ),
    ("SYSTEM/apex/com.android.nfcservices.apex", ("framework-nfc",), ("etc/libnfc-nci.conf",), ()),
)
SLIM_APEX_ABSENT = ("priv-app", "lib", "lib64")
SERVICE_SWITCHES_FILE = "SYSTEM_EXT/etc/build.prop"
SERVICE_SWITCHES = (("ro.system_settings.service.odp_enabled", "false"),)


def check_slim_apexes(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The API-only APEXes keep their jars and hold no application or native library, and the
    system server's switches leave their services out."""
    for apex_name, jars, stack_files, apps in SLIM_APEXES:
        payload = read_apex_payload(
            archive, infos, apex_name, "the module's SDK classes", limit=APEX_PAYLOAD_READ_LIMIT
        )
        for jar in jars:
            check_payload_regular_file(payload, f"javalib/{jar}.jar", apex_name, "the jar")
        try:
            for path in (*SLIM_APEX_ABSENT, *stack_files):
                if android_image.erofs_file_type(payload, path, apex_name, error) is not None:
                    fail(f"{apex_name} holds {path}: the module ships its APIs only")
            # An application's directory carries the module's version after an "@".
            held = sorted(
                name.split("@", 1)[0]
                for name in (
                    android_image.erofs_directory_entries(payload, "app", apex_name, error) or {}
                )
            )
        except (struct.error, ValueError) as parse_error:
            fail(f"cannot read the directories of {apex_name}: {parse_error}")
        if held != sorted(apps):
            fail(f"{apex_name} holds the applications {held}: it ships {sorted(apps)} only")
    info = infos.get(SERVICE_SWITCHES_FILE)
    if info is None or info.is_dir():
        fail(f"{SERVICE_SWITCHES_FILE} is missing: it holds the system server's service switches")
    properties = parse_properties(read_small(archive, info).decode("utf-8", errors="strict"))
    for key, value in SERVICE_SWITCHES:
        if properties.get(key) != value:
            fail(f"{SERVICE_SWITCHES_FILE} lacks {key}={value}: {properties.get(key)!r}")


# The default audio HAL's APEX keeps both services and every effect but the sound eraser (route p0005):
# neither its library, nor the TensorFlow Lite runtime it links, nor its models, and the effects
# configuration does not list it.
AUDIO_HAL_APEX = "VENDOR/apex/com.android.hardware.audio.apex"
AUDIO_HAL_SERVICES = (
    "bin/hw/android.hardware.audio.service-aidl.example",
    "bin/hw/android.hardware.audio.effect.service-aidl.example",
)
AUDIO_HAL_ERASER_FILES = ("lib64/soundfx/liberaser.so", "lib64/libtflite.so", "etc/models")
AUDIO_EFFECTS_CONFIG = "VENDOR/etc/audio_effects_config.xml"
AUDIO_EFFECTS_ERASER = (b"liberaser.so", b'name="eraser"')


def check_audio_hal(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    payload = read_apex_payload(
        archive, infos, AUDIO_HAL_APEX, "the default audio HAL", limit=APEX_PAYLOAD_READ_LIMIT
    )
    for service in AUDIO_HAL_SERVICES:
        check_payload_regular_file(payload, service, AUDIO_HAL_APEX, "the service binary")
    try:
        for path in AUDIO_HAL_ERASER_FILES:
            if android_image.erofs_file_type(payload, path, AUDIO_HAL_APEX, error) is not None:
                fail(f"{AUDIO_HAL_APEX} holds {path}: the product leaves the sound eraser out")
    except (struct.error, ValueError) as parse_error:
        fail(f"cannot read the directories of {AUDIO_HAL_APEX}: {parse_error}")
    config = read_small(archive, infos[AUDIO_EFFECTS_CONFIG])
    for marker in AUDIO_EFFECTS_ERASER:
        if marker in config:
            fail(
                f"{AUDIO_EFFECTS_CONFIG} names {marker.decode()}: the product leaves the sound eraser out"
            )


def check_cas_hal(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    check_example_hal(archive, infos, CAS_HAL)
    for plugin in CAS_PLUGINS:
        if plugin not in infos:
            fail(f"the ClearKey CAS plugin is missing: {plugin}")


# The motion sub-HAL lists a device-orientation sensor, which the window manager then follows instead of
# judging the accelerometer, when the launch passes androidboot.kernarium.orientation=1. The sub-HAL logs
# the property when it lists its sensors, and the format string of that line is in the library's bytes.
# A build whose sub-HAL lacks it never offers the sensor, and no other check would notice: Andarium's
# host would wait for a guest that does not say it takes orientations.
MOTION_SUB_HAL = "VENDOR/lib64/hw/android.hardware.sensors@2.1-impl.andarium.so"
MOTION_SUB_HAL_MARKER = b"Andarium motion: ro.boot.kernarium.orientation="
MOTION_SUB_HAL_LIMIT = 16 << 20
# Only the launch states it (the host's "androidboot.kernarium.orientation=1" argument); a build.prop that
# set it would list the sensor for a host that does not feed it, and the window manager would follow a
# sensor that nothing drives.
MOTION_ORIENTATION_PROPERTY = "ro.boot.kernarium.orientation"
# The same sub-HAL lists a magnetometer when the launch passes androidboot.kernarium.compass=1, which the
# guest reads as ro.boot.kernarium.compass; its log line names the property and the sensor's name is in
# the bytes. The compass feature is declared for that launch alone: the file below is read by SystemConfig
# (the p0007 topic) only when the property is true, and nothing else may declare the feature, since a host
# without a magnetometer would then claim a compass no application can use. The directory holds that file
# alone for the same reason, and no build.prop sets the property, as for the orientation sensor.
MOTION_SUB_HAL_COMPASS_MARKERS = (
    (b"ro.boot.kernarium.compass=", "the property that decides whether it lists the magnetometer"),
    (b"Host Magnetometer", "the magnetometer"),
)
MOTION_COMPASS_PROPERTY = "ro.boot.kernarium.compass"
COMPASS_FEATURE = "android.hardware.sensor.compass"
COMPASS_PERMISSION_DIRECTORY = "VENDOR/etc/permissions/kernarium_compass"
COMPASS_FEATURE_FILE = f"{COMPASS_PERMISSION_DIRECTORY}/{COMPASS_FEATURE}.xml"


def check_motion_sensors(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    configuration = read_small(archive, infos["VENDOR/etc/sensors/hals.conf"]).decode().strip()
    if configuration != "/vendor/lib64/hw/android.hardware.sensors@2.1-impl.andarium.so":
        fail("motion multi-HAL must load only the Andarium backend")
    fragment = ET.fromstring(
        read_small(
            archive, infos["VENDOR/etc/vintf/manifest/android.hardware.sensors-multihal.xml"]
        )
    )
    if not any(
        hal.get("format") == "aidl"
        and hal.findtext("name") == "android.hardware.sensors"
        and hal.findtext("fqname") == "ISensors/default"
        for hal in fragment.findall("hal")
    ):
        fail("motion sensor HAL is not declared as AIDL ISensors/default")
    script = read_small(
        archive, infos["VENDOR/etc/init/android.hardware.sensors-service-multihal.rc"]
    ).decode()
    if not re.search(
        r"^service \S+ /vendor/bin/hw/android\.hardware\.sensors-service\.multihal$", script, re.M
    ):
        fail("motion sensor HAL service does not start the multi-HAL binary")
    # The marker counts only in a shared library the image can load: bytes that merely contain the text
    # would pass for a sub-HAL.
    info = infos[MOTION_SUB_HAL]
    prefix = read_elf_prefix(archive, info)
    if prefix is None:
        fail(f"{MOTION_SUB_HAL} is not an ELF file")
    elf_type, machine = struct.unpack_from("<HH", prefix, 16)
    if elf_type != ET_DYN or machine != android_image.EM_AARCH64:
        fail(f"{MOTION_SUB_HAL} is not an AArch64 shared library")
    check_target_elf(info, prefix)
    library = read_small(archive, info, MOTION_SUB_HAL_LIMIT)
    if MOTION_SUB_HAL_MARKER not in library:
        fail(
            f"{MOTION_SUB_HAL} lacks the device-orientation sensor ({MOTION_SUB_HAL_MARKER.decode()!r} "
            "is not in it): a launch that asks for the sensor would find none"
        )
    for marker, what in MOTION_SUB_HAL_COMPASS_MARKERS:
        if marker not in library:
            fail(
                f"{MOTION_SUB_HAL} lacks {what} ({marker.decode()!r} is not in it): "
                "a launch that says the host has a magnetometer would find none"
            )
    check_compass_feature(archive, infos)


def check_compass_feature(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The compass feature is one file in a directory of its own, which only a launch that says the
    host has a magnetometer makes SystemConfig read."""
    info = infos.get(COMPASS_FEATURE_FILE)
    if info is None or info.is_dir():
        fail(
            f"{COMPASS_FEATURE_FILE} is missing: a host with a magnetometer would have no compass feature"
        )
    try:
        root = ET.fromstring(read_small(archive, info))
    except ET.ParseError as error:
        fail(f"cannot parse {COMPASS_FEATURE_FILE}: {error}")
    features = [
        element.attrib.get("name")
        for element in root.iter()
        if element.tag.rsplit("}", 1)[-1] == "feature"
    ]
    if features != [COMPASS_FEATURE]:
        fail(f"{COMPASS_FEATURE_FILE} declares {features}, not {COMPASS_FEATURE} alone")
    # SystemConfig reads <permissions> files; the file is that root with the one feature and nothing that
    # takes a feature away again.
    if root.tag != "permissions":
        fail(f"{COMPASS_FEATURE_FILE} has the root element <{root.tag}>, not <permissions>")
    if any(element.tag.rsplit("}", 1)[-1] == "unavailable-feature" for element in root.iter()):
        fail(
            f"{COMPASS_FEATURE_FILE} holds an unavailable-feature element: it declares the compass feature alone"
        )
    children = list(root)
    if len(children) != 1 or children[0].tag != "feature" or set(children[0].attrib) != {"name"}:
        fail(
            f"{COMPASS_FEATURE_FILE} is not one <feature name=...> in <permissions>: {[c.tag for c in children]}"
        )
    for name in sorted(infos):
        if name.startswith(f"{COMPASS_PERMISSION_DIRECTORY}/") and name != COMPASS_FEATURE_FILE:
            fail(
                f"{name} is in {COMPASS_PERMISSION_DIRECTORY}, which holds the compass feature alone"
            )
        # SystemConfig reads etc/sysconfig of every partition with the flags that allow features, as it
        # reads etc/permissions: a declaration there would be read for every launch.
        path = PurePosixPath(name)
        if infos[name].is_dir() or path.suffix != ".xml" or "sysconfig" not in path.parts:
            continue
        try:
            other = ET.fromstring(read_small(archive, infos[name]))
        except ET.ParseError:
            continue
        if any(
            element.tag.rsplit("}", 1)[-1] == "feature"
            and element.attrib.get("name") == COMPASS_FEATURE
            for element in other.iter()
        ):
            fail(
                f"the compass feature is declared in the sysconfig file {name}: only a host with a "
                f"magnetometer has a compass, and SystemConfig reads {COMPASS_PERMISSION_DIRECTORY} for "
                "such a host alone"
            )
    check_motion_properties_in_init(archive, infos)


def init_commands(text: str) -> list[list[str]]:
    """The logical commands of an init script as init's tokenizer reads them: words split at blanks, double
    quotes group (and are dropped), a backslash continues the line at a newline and escapes inside a word, and a
    # that starts a word comments out the rest of the line. A newline outside a quote ends the command."""
    commands: list[list[str]] = []
    words: list[str] = []
    word: list[str] = []
    in_word = in_quote = False
    index, length = 0, len(text)

    def end_word() -> None:
        nonlocal in_word
        if in_word:
            words.append("".join(word))
            word.clear()
        in_word = False

    def end_command() -> None:
        nonlocal in_quote
        end_word()
        in_quote = False
        if words:
            commands.append(list(words))
        words.clear()

    while index < length:
        character = text[index]
        if character == "\\":
            following = text[index + 1] if index + 1 < length else ""
            if following in ("\n", "\r"):
                # A continued line: the newline and the blanks after it are not part of the command.
                index += 2 if following == "\n" or text[index + 1 : index + 3] != "\r\n" else 3
                while index < length and text[index] in " \t":
                    index += 1
                if not in_quote:
                    end_word()
                continue
            word.append({"n": "\n", "r": "\r", "t": "\t"}.get(following, following))
            in_word = True
            index += 2
            continue
        if in_quote:
            if character == '"':
                in_quote = False
            elif character == "\n":
                end_command()
            else:
                word.append(character)
            index += 1
            continue
        if character == '"':
            in_quote = in_word = True
        elif character == "\n":
            end_command()
        elif character in " \t\r":
            end_word()
        elif character == "#" and not in_word:
            while index < length and text[index] != "\n":
                index += 1
            continue
        else:
            word.append(character)
            in_word = True
        index += 1
    end_command()
    return commands


def check_safe_mode(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The one init file that sets ro.sys.safemode does so once, for the host's argument, and no other init
    file sets it (build.prop is checked with every property file)."""
    payload = read_small(archive, infos[SAFE_MODE_RC]).decode("utf-8", errors="strict")
    lines = [
        " ".join(line.split())
        for line in payload.splitlines()
        if line.strip() and not line.lstrip().startswith("#")
    ]
    if lines != SAFE_MODE_LINES:
        fail(
            f"{SAFE_MODE_RC} is not the one action {SAFE_MODE_LINES[0]!r} with the one command "
            f"{SAFE_MODE_LINES[1]!r}: {lines}"
        )
    for name in sorted(infos):
        if name == SAFE_MODE_RC or infos[name].is_dir() or not name.endswith(".rc"):
            continue
        for command in init_commands(
            read_small(archive, infos[name]).decode("utf-8", errors="replace")
        ):
            if len(command) >= 2 and command[0] == "setprop" and command[1] == SAFE_MODE_PROPERTY:
                fail(
                    f"{name} sets {SAFE_MODE_PROPERTY}: only {SAFE_MODE_RC} does, for the host's one-shot "
                    "safe-mode argument"
                )


def check_motion_properties_in_init(
    archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]
) -> None:
    """The launch alone states what the host feeds and what its screens are: no init script of the image
    sets the properties the sensors' list, the compass feature and the display's cutout follow (build.prop
    is checked with every property file). A command is read as init reads it, so a quoted word or a
    continued line is the command it is."""
    for name in sorted(infos):
        if infos[name].is_dir() or not name.endswith(".rc"):
            continue
        for command in init_commands(
            read_small(archive, infos[name]).decode("utf-8", errors="replace")
        ):
            if (
                len(command) >= 2
                and command[0] == "setprop"
                and command[1]
                in (MOTION_ORIENTATION_PROPERTY, MOTION_COMPASS_PROPERTY, BLUETOOTH_PROPERTY)
            ):
                fail(
                    f"{name} sets {command[1]}: the launch alone states whether the host feeds the "
                    "device-orientation sensor, has a magnetometer and offers Bluetooth"
                )
            if (
                len(command) >= 2
                and command[0] == "setprop"
                and command[1] == DISPLAY_CUTOUT_PROPERTY
            ):
                fail(
                    f"{name} sets {command[1]}: the launch alone states the shape of the host's screens"
                )


# The vibrator HAL exists only on a device with haptics. The host passes the "haptics" ODM SKU for
# one; the SKU's manifest is the one place that declares a vibrator, and the service's init script
# starts it for that SKU alone. Cuttlefish's vibrator (an APEX of the AOSP example HAL) is not
# installed, and no other manifest, fragment or APEX declares the HAL.
VIBRATOR_HAL_NAME = "android.hardware.vibrator"
VIBRATOR_SKU = "haptics"
VIBRATOR_SKU_MANIFEST = f"ODM/etc/vintf/manifest_{VIBRATOR_SKU}.xml"
VIBRATOR_SERVICE = "android.hardware.vibrator-service.andarium"
VIBRATOR_INTERFACE = "android.hardware.vibrator.IVibrator/default"
# The file_contexts line itself is a regular expression, so the check looks for its text.
VIBRATOR_FILE_CONTEXT = re.compile(
    re.escape(rb"/(vendor|system/vendor)/bin/hw/android\.hardware\.vibrator-service\.andarium")
    + rb"\s+u:object_r:hal_vibrator_default_exec:s0"
)


def declared_hals(root: ET.Element) -> list[tuple[str | None, str | None, list[str]]]:
    """The (name, version, fully qualified names) of each HAL a VINTF manifest declares."""
    hals = []
    for hal in root.iter("hal"):
        interfaces = [
            f"{interface.findtext('name')}/{instance.text}"
            for interface in hal.iter("interface")
            for instance in interface.iter("instance")
        ]
        interfaces += [fqname.text or "" for fqname in hal.iter("fqname")]
        hals.append((hal.findtext("name"), hal.findtext("version"), interfaces))
    return hals


def check_haptics_vibrator(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    for name, info in infos.items():
        path = PurePosixPath(name)
        if (
            info.is_dir()
            or path.suffix != ".xml"
            or path.parts[0] not in TARGET_PARTITIONS
            or path.parts[1:3] != ("etc", "vintf")
            or not (path.name.startswith("manifest") or "manifest" in path.parts)
            or name == VIBRATOR_SKU_MANIFEST
        ):
            continue
        try:
            root = ET.fromstring(read_small(archive, info))
        except ET.ParseError as error:
            fail(f"cannot parse VINTF manifest {name}: {error}")
        if any(hal_name == VIBRATOR_HAL_NAME for hal_name, _, _ in declared_hals(root)):
            fail(
                f"{name} declares a vibrator HAL: only {VIBRATOR_SKU_MANIFEST} may, so that a "
                "device without haptics has none"
            )
    try:
        manifest = ET.fromstring(read_small(archive, infos[VIBRATOR_SKU_MANIFEST]))
    except ET.ParseError as error:
        fail(f"cannot parse {VIBRATOR_SKU_MANIFEST}: {error}")
    hals = declared_hals(manifest)
    if (
        len(hals) != 1
        or hals[0][0] != VIBRATOR_HAL_NAME
        or hals[0][1] != "4"
        or hals[0][2] != ["IVibrator/default"]
        or any(hal.get("format") != "aidl" for hal in manifest.iter("hal"))
    ):
        fail(
            f"{VIBRATOR_SKU_MANIFEST} must declare exactly the AIDL IVibrator/default at version 4: {hals}"
        )
    skus = sorted(
        PurePosixPath(name).name
        for name in infos
        if re.fullmatch(r"ODM/etc/vintf/manifest_[^/]+\.xml", name)
    )
    if skus != [PurePosixPath(VIBRATOR_SKU_MANIFEST).name]:
        fail(f"the ODM SKU manifests must be exactly the {VIBRATOR_SKU} one: {skus}")
    skus_line = [
        line
        for line in read_small(archive, infos["META/misc_info.txt"]).decode("utf-8").splitlines()
        if line.startswith("vintf_odm_manifest_skus=")
    ]
    if skus_line != [f"vintf_odm_manifest_skus={VIBRATOR_SKU}"]:
        fail(f"META/misc_info.txt must name only the {VIBRATOR_SKU} ODM manifest SKU: {skus_line}")
    script = read_small(archive, infos[f"VENDOR/etc/init/{VIBRATOR_SERVICE}.rc"]).decode(
        "utf-8", errors="strict"
    )
    lines = [
        line.strip()
        for line in script.splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]
    service = [line for line in lines if line.startswith("service ")]
    if len(service) != 1 or not re.fullmatch(
        rf"service \S+ /vendor/bin/hw/{re.escape(VIBRATOR_SERVICE)}", service[0]
    ):
        fail("the vibrator init script must define one service that runs the Andarium vibrator HAL")
    for required in (f"interface aidl {VIBRATOR_INTERFACE}", "disabled"):
        if required not in lines:
            fail(
                f"the vibrator service must carry '{required}': it starts for the haptics SKU alone"
            )
    name = service[0].split()[1]
    trigger = f"on boot && property:ro.boot.product.hardware.sku={VIBRATOR_SKU}"
    if trigger not in lines:
        fail(f"the vibrator service must start on '{trigger}'")
    after = lines[lines.index(trigger) + 1 :]
    if after[:2] != [f"enable {name}", f"start {name}"]:
        fail(f"'{trigger}' must enable and start {name}")
    if any(line.startswith("on ") for line in lines if line != trigger):
        fail("the vibrator init script may have no trigger but the haptics SKU's boot trigger")
    if not VIBRATOR_FILE_CONTEXT.search(
        read_small(archive, infos["VENDOR/etc/selinux/vendor_file_contexts"])
    ):
        fail(
            "vendor_file_contexts does not give the vibrator HAL its hal_vibrator_default_exec label"
        )


# The GNSS HAL (overlay/gnss) reads the host's receiver, /dev/gnss0, which every device has, so
# every device declares it: one vendor fragment, an init script that starts the service at boot
# with no condition, and no other declaration of android.hardware.gnss anywhere (the example
# HAL's APEX is not installed). The image carries no assistance server: the sample
# gps_debug.conf has comments only.
GNSS_HAL_NAME = "android.hardware.gnss"
GNSS_SERVICE = "android.hardware.gnss-service.andarium"
GNSS_FRAGMENT = f"VENDOR/etc/vintf/manifest/{GNSS_SERVICE}.xml"
GNSS_INTERFACE = "android.hardware.gnss.IGnss/default"
GNSS_VERSION = "7"
GNSS_FILE_CONTEXT = re.compile(
    re.escape(rb"/(vendor|system/vendor)/bin/hw/android\.hardware\.gnss-service\.andarium")
    + rb"\s+u:object_r:hal_gnss_default_exec:s0"
)
GNSS_DEBUG_CONF = "SYSTEM/etc/gps_debug.conf"


def check_gnss_hal(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    for name, info in infos.items():
        path = PurePosixPath(name)
        if (
            info.is_dir()
            or path.suffix != ".xml"
            or path.parts[0] not in TARGET_PARTITIONS
            or path.parts[1:3] != ("etc", "vintf")
            or not (path.name.startswith("manifest") or "manifest" in path.parts)
            or name == GNSS_FRAGMENT
        ):
            continue
        try:
            root = ET.fromstring(read_small(archive, info))
        except ET.ParseError as error:
            fail(f"cannot parse VINTF manifest {name}: {error}")
        if any(hal_name == GNSS_HAL_NAME for hal_name, _, _ in declared_hals(root)):
            fail(f"{name} declares a GNSS HAL: only {GNSS_FRAGMENT} may")
    try:
        fragment = ET.fromstring(read_small(archive, infos[GNSS_FRAGMENT]))
    except ET.ParseError as error:
        fail(f"cannot parse {GNSS_FRAGMENT}: {error}")
    hals = declared_hals(fragment)
    if (
        len(hals) != 1
        or hals[0][0] != GNSS_HAL_NAME
        or hals[0][1] != GNSS_VERSION
        or hals[0][2] != ["IGnss/default"]
        or any(hal.get("format") != "aidl" for hal in fragment.iter("hal"))
    ):
        fail(
            f"{GNSS_FRAGMENT} must declare exactly the AIDL IGnss/default at version "
            f"{GNSS_VERSION}: {hals}"
        )
    script = read_small(archive, infos[f"VENDOR/etc/init/{GNSS_SERVICE}.rc"]).decode(
        "utf-8", errors="strict"
    )
    lines = [
        line.strip()
        for line in script.splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]
    service = [line for line in lines if line.startswith("service ")]
    if len(service) != 1 or not re.fullmatch(
        rf"service \S+ /vendor/bin/hw/{re.escape(GNSS_SERVICE)}", service[0]
    ):
        fail("the GNSS init script must define one service that runs the Andarium GNSS HAL")
    for required in (f"interface aidl {GNSS_INTERFACE}", "class hal", "user gps", "group gps"):
        if required not in lines:
            fail(f"the GNSS service must carry '{required}'")
    if "disabled" in lines or "oneshot" in lines:
        fail("the GNSS service starts at boot on every device: it is neither disabled nor oneshot")
    if any(line.startswith("on ") for line in lines):
        fail("the GNSS init script may have no trigger: the service starts with its class")
    if not GNSS_FILE_CONTEXT.search(
        read_small(archive, infos["VENDOR/etc/selinux/vendor_file_contexts"])
    ):
        fail("vendor_file_contexts does not give the GNSS HAL its hal_gnss_default_exec label")
    if GNSS_DEBUG_CONF in infos:
        active = [
            line.strip()
            for line in read_small(archive, infos[GNSS_DEBUG_CONF])
            .decode("utf-8", errors="replace")
            .splitlines()
            if line.strip() and not line.strip().startswith("#")
        ]
        if active:
            fail(f"{GNSS_DEBUG_CONF} configures an assistance server or a position: {active}")


# The thermal HAL (overlay/thermal) reports the host's thermal state, and every device has a host,
# so every device declares it: one vendor fragment, an init script that starts the service at boot
# with no condition, and no other declaration of android.hardware.thermal anywhere (the example
# HAL's APEX is not installed). system_server's thermal manager and CTS need a thermal HAL.
THERMAL_HAL_NAME = "android.hardware.thermal"
THERMAL_SERVICE = "android.hardware.thermal-service.andarium"
THERMAL_FRAGMENT = f"VENDOR/etc/vintf/manifest/{THERMAL_SERVICE}.xml"
THERMAL_INTERFACE = "android.hardware.thermal.IThermal/default"
THERMAL_VERSION = "3"
THERMAL_FILE_CONTEXT = re.compile(
    re.escape(rb"/(vendor|system/vendor)/bin/hw/android\.hardware\.thermal-service\.andarium")
    + rb"\s+u:object_r:hal_thermal_default_exec:s0"
)
# The default display configuration holds one point: the render rate is held to 30 Hz from the
# SEVERE status on, which the thermal HAL reports while the host is hot. The framework gives a
# display that has no refresh rate throttling map the default configuration's (the display topic of
# route p0007), and reads the first default.xml it finds in the product, vendor and system
# partitions, so a product copy would take the map away.
DISPLAY_CONFIG_DEFAULT = "VENDOR/etc/displayconfig/default.xml"
DISPLAY_CONFIG_SHADOW = "PRODUCT/etc/displayconfig/default.xml"
DISPLAY_CONFIG_POINTS = (("moderate", "0", "60"), ("severe", "0", "30"))


def check_single_hal_declaration(
    archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo], hal_name: str, allowed: str
) -> None:
    """No VINTF manifest but `allowed` declares the HAL."""
    for name, info in infos.items():
        path = PurePosixPath(name)
        if (
            info.is_dir()
            or path.suffix != ".xml"
            or path.parts[0] not in TARGET_PARTITIONS
            or path.parts[1:3] != ("etc", "vintf")
            or not (path.name.startswith("manifest") or "manifest" in path.parts)
            or name == allowed
        ):
            continue
        try:
            root = ET.fromstring(read_small(archive, info))
        except ET.ParseError as error:
            fail(f"cannot parse VINTF manifest {name}: {error}")
        if any(declared == hal_name for declared, _, _ in declared_hals(root)):
            fail(f"{name} declares {hal_name}: only {allowed} may")


def check_thermal_hal(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    check_single_hal_declaration(archive, infos, THERMAL_HAL_NAME, THERMAL_FRAGMENT)
    try:
        fragment = ET.fromstring(read_small(archive, infos[THERMAL_FRAGMENT]))
    except ET.ParseError as error:
        fail(f"cannot parse {THERMAL_FRAGMENT}: {error}")
    hals = declared_hals(fragment)
    if (
        len(hals) != 1
        or hals[0][0] != THERMAL_HAL_NAME
        or hals[0][1] != THERMAL_VERSION
        or hals[0][2] != ["IThermal/default"]
        or any(hal.get("format") != "aidl" for hal in fragment.iter("hal"))
    ):
        fail(
            f"{THERMAL_FRAGMENT} must declare exactly the AIDL IThermal/default at version "
            f"{THERMAL_VERSION}: {hals}"
        )
    script = read_small(archive, infos[f"VENDOR/etc/init/{THERMAL_SERVICE}.rc"]).decode(
        "utf-8", errors="strict"
    )
    lines = [
        line.strip()
        for line in script.splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]
    service = [line for line in lines if line.startswith("service ")]
    if len(service) != 1 or not re.fullmatch(
        rf"service \S+ /vendor/bin/hw/{re.escape(THERMAL_SERVICE)}", service[0]
    ):
        fail("the thermal init script must define one service that runs the Andarium thermal HAL")
    for required in (
        f"interface aidl {THERMAL_INTERFACE}",
        "class hal",
        "user nobody",
        "group system",
    ):
        if required not in lines:
            fail(f"the thermal service must carry '{required}'")
    if "disabled" in lines or "oneshot" in lines:
        fail(
            "the thermal service starts at boot on every device: it is neither disabled nor oneshot"
        )
    if any(line.startswith("on ") for line in lines):
        fail("the thermal init script may have no trigger: the service starts with its class")
    if not THERMAL_FILE_CONTEXT.search(
        read_small(archive, infos["VENDOR/etc/selinux/vendor_file_contexts"])
    ):
        fail(
            "vendor_file_contexts does not give the thermal HAL its hal_thermal_default_exec label"
        )
    check_default_display_config(archive, infos)


# Bluetooth (overlay/bluetooth) is offered only to a host that says so at boot
# (androidboot.kernarium.bluetooth=1, ro.boot.kernarium.bluetooth in the guest): then init starts the
# Bluetooth HAL, a platform rc sets the stack to Low Energy GATT alone, and SystemConfig (the p0007
# topic) reads the permission directory below, which holds the two features that make system_server
# start the Bluetooth service and which nothing else reads. Nothing else may declare either feature
# or take it away, since either would give a host without Bluetooth an adapter or a host with it
# none; the HAL's fragment declares IBluetoothHci/default on every boot (an AIDL service that is not
# declared cannot register) and no other Bluetooth HAL is declared. The launch alone sets the property.
BLUETOOTH_HAL_NAME = "android.hardware.bluetooth"
BLUETOOTH_SERVICE = "android.hardware.bluetooth-service.andarium"
BLUETOOTH_BINARY = f"VENDOR/bin/hw/{BLUETOOTH_SERVICE}"
BLUETOOTH_FRAGMENT = f"VENDOR/etc/vintf/manifest/{BLUETOOTH_SERVICE}.xml"
BLUETOOTH_INTERFACE = "android.hardware.bluetooth.IBluetoothHci/default"
BLUETOOTH_PROPERTY = "ro.boot.kernarium.bluetooth"
BLUETOOTH_FEATURES = ("android.hardware.bluetooth", "android.hardware.bluetooth_le")
BLUETOOTH_PERMISSION_DIRECTORY = "VENDOR/etc/permissions/kernarium_bluetooth"
BLUETOOTH_FEATURE_FILES = {
    f"{BLUETOOTH_PERMISSION_DIRECTORY}/{feature}.xml": feature for feature in BLUETOOTH_FEATURES
}
# The Settings pages that need Bluetooth are disabled in the application's manifest and enabled for a
# host that offers it by a component override in the same directory (SystemConfig applies it to the
# packages as they are scanned, so no component state is written and none outlives a boot).
BLUETOOTH_SETTINGS_FILE = f"{BLUETOOTH_PERMISSION_DIRECTORY}/kernarium_bluetooth_settings.xml"
BLUETOOTH_SETTINGS_PACKAGE = "com.android.settings"
BLUETOOTH_SETTINGS_COMPONENTS = frozenset(
    {
        "com.android.settings.Settings$ConnectedDeviceDashboardActivity",
        "com.android.settings.Settings$AdvancedConnectedDeviceActivity",
        "com.android.settings.Settings$BluetoothDashboardActivity",
        "com.android.settings.Settings$BluetoothDeviceDetailActivity",
        "com.android.settings.Settings$PreviouslyConnectedDeviceActivity",
        "com.android.settings.bluetooth.BluetoothSettings",
        "com.android.settings.Settings$BluetoothSettingsActivity",
    }
)
# An attribute of an XML start tag; a quoted value may hold a '>'. The patterns below read raw bytes, so
# they match the attributes of a tag in any order.
XML_ATTRIBUTE = rb"""\s+[^\s=/>]+\s*=\s*(?:"[^"]*"|'[^']*')"""
# A <component> of one of those pages, in the raw bytes of an XML file (a window of an APEX payload, a file that
# does not parse), spelt in full or, as SystemConfig also reads it, relative to the package (".Settings$X").
# A file that parses is read by its elements: overrides_bluetooth_settings.
BLUETOOTH_COMPONENT_OVERRIDE = re.compile(
    rb"<component(?:"
    + XML_ATTRIBUTE
    + rb")*?\s+class\s*=\s*[\"'](?:"
    + b"|".join(
        re.escape(spelling.encode())
        for name in sorted(BLUETOOTH_SETTINGS_COMPONENTS)
        for spelling in (name, name[len(BLUETOOTH_SETTINGS_PACKAGE) :])
    )
    + rb")[\"']"
)
BLUETOOTH_STACK_RC = "SYSTEM_EXT/etc/init/kernarium_bluetooth.rc"
BLUETOOTH_BOOT_TRIGGER = ["on", "boot", "&&", f"property:{BLUETOOTH_PROPERTY}=1"]
BLUETOOTH_STACK_TRIGGER = ["on", "early-init", "&&", f"property:{BLUETOOTH_PROPERTY}=1"]
# What the platform rc sets, for a host that offers Bluetooth, and nothing else: GATT on, every other
# profile of the inherited product off, and no vendor commands on the host's controller.
BLUETOOTH_PROFILES_OFF = (
    "a2dp.source",
    "asha.central",
    "avrcp.target",
    "bap.broadcast.assist",
    "bap.unicast.client",
    "bas.client",
    "ccp.server",
    "csip.set_coordinator",
    "hap.client",
    "hfp.ag",
    "hid.device",
    "hid.host",
    "map.server",
    "mcp.server",
    "opp",
    "pan.nap",
    "pan.panu",
    "pbap.server",
    "vcp.controller",
)
BLUETOOTH_STACK_PROPERTIES = (
    {"bluetooth.profile.gatt.enabled": "true"}
    | {f"bluetooth.profile.{profile}.enabled": "false" for profile in BLUETOOTH_PROFILES_OFF}
    | {
        "bluetooth.core.le.vendor_capabilities.enabled": "false",
        "bluetooth.ble.vnd.included": "false",
    }
)
# The options of the service block, and no others (init's order is free, a repeated one is a second option).
BLUETOOTH_SERVICE_OPTIONS = (
    ("class", "hal"),
    ("disabled",),
    ("group", "bluetooth"),
    ("interface", "aidl", BLUETOOTH_INTERFACE),
    ("user", "bluetooth"),
)
# A declaration of either Bluetooth feature, in the raw bytes of an XML file, whatever the order of its attributes.
BLUETOOTH_FEATURE_DECLARATION = re.compile(
    rb"<(?:unavailable-)?feature(?:"
    + XML_ATTRIBUTE
    + rb")*?\s+name\s*=\s*[\"']android\.hardware\.bluetooth(?:_le)?[\"']"
)
BLUETOOTH_MODE = 0o755
BLUETOOTH_FILE_CONTEXT = re.compile(
    re.escape(rb"/(vendor|system/vendor)/bin/hw/android\.hardware\.bluetooth-service\.andarium")
    + rb"\s+u:object_r:hal_bluetooth_default_exec:s0"
)


FILESYSTEM_CONFIG_NAME = re.compile(r"META/(\w+_)?filesystem_config\.txt")
# A listing shorter than this is a fixture's, not an image's: it says nothing of a file it lacks.
FILESYSTEM_CONFIG_COMPLETE = 100


def filesystem_config(
    archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]
) -> tuple[dict[str, tuple[int, int, int]], int]:
    """{path: (uid, gid, mode)} over every META/*filesystem_config.txt (the init_boot one is the ramdisk's;
    the first record of a path wins), and the number of records read."""
    records: dict[str, tuple[int, int, int]] = {}
    count = 0
    for name in sorted(infos):
        if (
            not FILESYSTEM_CONFIG_NAME.fullmatch(name)
            or "init_boot" in name
            or infos[name].is_dir()
        ):
            continue
        for line in (
            read_small(archive, infos[name], 32 << 20)
            .decode("utf-8", errors="replace")
            .splitlines()
        ):
            words = line.split()
            if len(words) < 4 or words[0].startswith("#"):
                continue
            try:
                record = (int(words[1]), int(words[2]), int(words[3], 8))
            except ValueError:
                continue
            count += 1
            records.setdefault(words[0], record)
    return records, count


def overrides_bluetooth_settings(raw: bytes) -> bool:
    """True when an XML file overrides the enabled state of a Settings page that needs Bluetooth: a
    <component-override> of the Settings package that has a <component> of one of them. A comment, another
    component of the package and an override of another package do not count. A file that does not parse is
    read as raw bytes, since SystemConfig applies what it has read before an error."""
    try:
        root = ET.fromstring(raw)
    except ET.ParseError:
        return BLUETOOTH_COMPONENT_OVERRIDE.search(raw) is not None
    # SystemConfig expands a class name that starts with a dot against the override's package.
    return any(
        (BLUETOOTH_SETTINGS_PACKAGE + name if name.startswith(".") else name)
        in BLUETOOTH_SETTINGS_COMPONENTS
        for override in root.iter("component-override")
        if override.get("package") == BLUETOOTH_SETTINGS_PACKAGE
        for component in override.iter("component")
        for name in [component.get("class") or ""]
    )


def check_bluetooth(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    # The HAL: one fragment, and no other Bluetooth HAL in any manifest (the Cuttlefish HAL's APEX
    # and the audio HAL's module are not installed).
    for name, info in infos.items():
        path = PurePosixPath(name)
        if (
            info.is_dir()
            or path.suffix != ".xml"
            or path.parts[0] not in TARGET_PARTITIONS
            or path.parts[1:3] != ("etc", "vintf")
            or not (path.name.startswith("manifest") or "manifest" in path.parts)
            or name == BLUETOOTH_FRAGMENT
        ):
            continue
        try:
            root = ET.fromstring(read_small(archive, info))
        except ET.ParseError as error:
            fail(f"cannot parse VINTF manifest {name}: {error}")
        for declared, _, _ in declared_hals(root):
            if declared is not None and declared.startswith(BLUETOOTH_HAL_NAME):
                fail(
                    f"{name} declares {declared}: only {BLUETOOTH_FRAGMENT} declares a Bluetooth HAL"
                )
    try:
        fragment = ET.fromstring(read_small(archive, infos[BLUETOOTH_FRAGMENT]))
    except ET.ParseError as error:
        fail(f"cannot parse {BLUETOOTH_FRAGMENT}: {error}")
    hals = declared_hals(fragment)
    if (
        len(hals) != 1
        or hals[0][0] != BLUETOOTH_HAL_NAME
        or hals[0][1] not in (None, "1")
        or hals[0][2] != ["IBluetoothHci/default"]
        or any(hal.get("format") != "aidl" for hal in fragment.iter("hal"))
    ):
        fail(
            f"{BLUETOOTH_FRAGMENT} must declare exactly the AIDL IBluetoothHci/default at version 1: {hals}"
        )

    # The service starts only under the launch's property, for no one else.
    script = read_small(archive, infos[f"VENDOR/etc/init/{BLUETOOTH_SERVICE}.rc"]).decode(
        "utf-8", errors="strict"
    )
    lines = [
        line.strip()
        for line in script.splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]
    service = [line for line in lines if line.startswith("service ")]
    if len(service) != 1 or not re.fullmatch(
        rf"service \S+ /vendor/bin/hw/{re.escape(BLUETOOTH_SERVICE)}", service[0]
    ):
        fail(
            "the Bluetooth init script must define one service that runs the Andarium Bluetooth HAL"
        )
    for required in (
        f"interface aidl {BLUETOOTH_INTERFACE}",
        "class hal",
        "user bluetooth",
        "group bluetooth",
        "disabled",
    ):
        if required not in lines:
            fail(
                f"the Bluetooth service must carry '{required}': it starts for a host that offers Bluetooth alone"
            )
    if "oneshot" in lines or "critical" in lines:
        fail(
            "the Bluetooth service is neither oneshot nor critical: init restarts it when it exits"
        )
    service_name = service[0].split()[1]
    commands = init_commands(script)
    # The service block is these options and no others: a second class, a seclabel, capabilities or another
    # user would give the HAL more than the policy and the design allow it.
    first = next(index for index, command in enumerate(commands) if command[:1] == ["service"])
    last = next(
        (
            index
            for index in range(first + 1, len(commands))
            if commands[index][:1] in (["service"], ["on"], ["import"])
        ),
        len(commands),
    )
    if sorted(tuple(command) for command in commands[first + 1 : last]) != sorted(
        BLUETOOTH_SERVICE_OPTIONS
    ):
        fail(
            f"the Bluetooth service must have exactly the options {[' '.join(option) for option in BLUETOOTH_SERVICE_OPTIONS]}: "
            f"{[' '.join(command) for command in commands[first + 1 : last]]}"
        )
    triggers = [index for index, command in enumerate(commands) if command[:1] == ["on"]]
    if len(triggers) != 1 or commands[triggers[0]] != BLUETOOTH_BOOT_TRIGGER:
        fail(f"the Bluetooth init script has no trigger but '{' '.join(BLUETOOTH_BOOT_TRIGGER)}'")
    if commands[triggers[0] + 1 :] != [["enable", service_name], ["start", service_name]]:
        fail(
            f"'{' '.join(BLUETOOTH_BOOT_TRIGGER)}' must enable and start {service_name}, and do nothing else"
        )
    if not BLUETOOTH_FILE_CONTEXT.search(
        read_small(archive, infos["VENDOR/etc/selinux/vendor_file_contexts"])
    ):
        fail(
            "vendor_file_contexts does not give the Bluetooth HAL its hal_bluetooth_default_exec label"
        )

    # The binary is a program: an AArch64 ELF with content, runnable by its mode in the image's own
    # filesystem configuration (a listing that is too short to be the image's says nothing of it).
    binary = infos[BLUETOOTH_BINARY]
    prefix = None if binary.is_dir() or binary.file_size == 0 else read_elf_prefix(archive, binary)
    if prefix is None:
        fail(f"{BLUETOOTH_BINARY} is empty or not an ELF file: the HAL would not start")
    elf_type, machine = struct.unpack_from("<HH", prefix, 16)
    if elf_type != ET_DYN or machine != android_image.EM_AARCH64:
        fail(f"{BLUETOOTH_BINARY} is not an AArch64 executable (ET_DYN)")
    records, listed = filesystem_config(archive, infos)
    record = records.get(f"vendor/bin/hw/{BLUETOOTH_SERVICE}")
    if record is None and listed >= FILESYSTEM_CONFIG_COMPLETE:
        fail(f"the filesystem configuration ({listed} records) has no record of {BLUETOOTH_BINARY}")
    if record is not None and record[2] != BLUETOOTH_MODE:
        fail(
            f"{BLUETOOTH_BINARY} has mode {record[2]:04o} in the filesystem configuration, not {BLUETOOTH_MODE:04o}"
        )

    # No other init file starts, enables or defines the service, or sets what the stack's own platform rc
    # sets: such a command would start the HAL, or turn a profile on, for a host that did not offer Bluetooth
    # (or after the early-init action did its work).
    hal_rc = f"VENDOR/etc/init/{BLUETOOTH_SERVICE}.rc"
    interface_trigger = ("ctl.start", "ctl.restart", "ctl.interface_start")
    for name in sorted(infos):
        if name in (hal_rc, BLUETOOTH_STACK_RC) or infos[name].is_dir() or not name.endswith(".rc"):
            continue
        for command in init_commands(
            read_small(archive, infos[name]).decode("utf-8", errors="replace")
        ):
            if command[:1] in (["start"], ["enable"], ["restart"]) and service_name in command[1:2]:
                fail(
                    f"{name} runs '{' '.join(command)}': only the Bluetooth HAL's own boot action starts it"
                )
            if command[:1] == ["service"] and (
                command[1:2] == [service_name]
                or f"/vendor/bin/hw/{BLUETOOTH_SERVICE}" in command[2:3]
            ):
                fail(f"{name} defines the Bluetooth HAL's service again: {' '.join(command)}")
            if (
                command[:1] == ["setprop"]
                and len(command) >= 3
                and (
                    (
                        command[1] in interface_trigger
                        and (service_name in command[2] or BLUETOOTH_INTERFACE in command[2])
                    )
                    or command[1] in BLUETOOTH_STACK_PROPERTIES
                    or command[1].startswith("bluetooth.profile.")
                )
            ):
                fail(
                    f"{name} sets {command[1]}: the stack's profiles are set by {BLUETOOTH_STACK_RC} alone"
                )

    # The stack's profile set: a platform rc (init sets any property from it), under the same property.
    text = read_small(archive, infos[BLUETOOTH_STACK_RC]).decode("utf-8", errors="strict")
    commands = init_commands(text)
    if not commands or commands[0] != BLUETOOTH_STACK_TRIGGER:
        fail(f"{BLUETOOTH_STACK_RC} must be one '{' '.join(BLUETOOTH_STACK_TRIGGER)}' action")
    properties: dict[str, str] = {}
    for command in commands[1:]:
        if len(command) != 3 or command[0] != "setprop" or command[1] in properties:
            fail(
                f"{BLUETOOTH_STACK_RC} has a command that is not one setprop of a property once: {command}"
            )
        properties[command[1]] = command[2]
    if properties != BLUETOOTH_STACK_PROPERTIES:
        fail(
            f"{BLUETOOTH_STACK_RC} must set exactly GATT on, every other profile off and no vendor "
            f"commands (differs: {sorted(set(properties.items()) ^ set(BLUETOOTH_STACK_PROPERTIES.items()))})"
        )

    # The features: one directory, two files, each declaring its feature alone.
    for feature_file, feature in BLUETOOTH_FEATURE_FILES.items():
        try:
            root = ET.fromstring(read_small(archive, infos[feature_file]))
        except ET.ParseError as error:
            fail(f"cannot parse {feature_file}: {error}")
        children = list(root)
        if (
            root.tag != "permissions"
            or len(children) != 1
            or children[0].tag != "feature"
            or children[0].attrib != {"name": feature}
            or any(
                element.tag.rsplit("}", 1)[-1] == "unavailable-feature" for element in root.iter()
            )
        ):
            fail(f'{feature_file} is not one <feature name="{feature}"/> in <permissions>')
    # The Settings pages: one override of the Settings package that enables exactly the pages that need
    # Bluetooth, read for a host that offers it alone.
    try:
        settings_root = ET.fromstring(read_small(archive, infos[BLUETOOTH_SETTINGS_FILE]))
    except ET.ParseError as error:
        fail(f"cannot parse {BLUETOOTH_SETTINGS_FILE}: {error}")
    overrides = list(settings_root)
    listed = (
        [(component.attrib, len(component)) for component in overrides[0]]
        if len(overrides) == 1 and overrides[0].tag == "component-override"
        else []
    )
    if (
        settings_root.tag != "permissions"
        or len(overrides) != 1
        or overrides[0].tag != "component-override"
        or overrides[0].attrib != {"package": BLUETOOTH_SETTINGS_PACKAGE}
        or any(component.tag != "component" for component in overrides[0])
        or any(
            attrib.keys() != {"class", "enabled"} or attrib["enabled"] != "true" or children
            for attrib, children in listed
        )
        or len(listed) != len(BLUETOOTH_SETTINGS_COMPONENTS)
        or {attrib["class"] for attrib, _ in listed} != BLUETOOTH_SETTINGS_COMPONENTS
    ):
        fail(
            f'{BLUETOOTH_SETTINGS_FILE} must be one <component-override package="{BLUETOOTH_SETTINGS_PACKAGE}"> '
            f"in <permissions> that enables exactly {sorted(BLUETOOTH_SETTINGS_COMPONENTS)}"
        )
    allowed_in_directory = set(BLUETOOTH_FEATURE_FILES) | {BLUETOOTH_SETTINGS_FILE}
    for name in sorted(infos):
        if (
            name.startswith(f"{BLUETOOTH_PERMISSION_DIRECTORY}/")
            and name not in allowed_in_directory
        ):
            fail(
                f"{name} is in {BLUETOOTH_PERMISSION_DIRECTORY}, which holds the two Bluetooth features "
                "and the Settings component override alone"
            )
        # Another file that overrides the Settings package would enable or disable those pages for every
        # launch: SystemConfig applies a component override from every directory it reads, whatever the flags.
        other_path = PurePosixPath(name)
        if (
            name != BLUETOOTH_SETTINGS_FILE
            and not infos[name].is_dir()
            and other_path.suffix == ".xml"
            and ("permissions" in other_path.parts or "sysconfig" in other_path.parts)
            and overrides_bluetooth_settings(read_small(archive, infos[name]))
        ):
            fail(
                f"{name} overrides a Settings page that needs Bluetooth: only "
                f"{BLUETOOTH_SETTINGS_FILE} does, for a host that offers Bluetooth"
            )
        # SystemConfig reads etc/sysconfig of every partition with the flags that allow features: a
        # declaration or an unavailable-feature there would be read for every launch.
        path = PurePosixPath(name)
        if infos[name].is_dir() or path.suffix != ".xml" or "sysconfig" not in path.parts:
            continue
        raw = read_small(archive, infos[name])
        try:
            other = ET.fromstring(raw)
        except ET.ParseError as error:
            # SystemConfig applies a feature as soon as its element is read and only logs a later error: a file
            # that does not parse may still declare one.
            if BLUETOOTH_FEATURE_DECLARATION.search(raw):
                fail(
                    f"the sysconfig file {name} does not parse ({error}) and declares a Bluetooth feature"
                )
            continue
        if any(
            element.tag.rsplit("}", 1)[-1] in ("feature", "unavailable-feature")
            and element.attrib.get("name") in BLUETOOTH_FEATURES
            for element in other.iter()
        ):
            fail(f"a Bluetooth feature is declared or taken away in the sysconfig file {name}")


# The host's cameras (overlay/camera; routes p0030 and p0031). The camera device gives the guest V4L2
# nodes, and the emulated camera HAL of hardware/google/camera takes the cameras from them: the lazy
# provider is started by the init file of a layout that has cameras whenever cameraserver starts (a
# restart finds no provider otherwise: cameraserver lists only a provider that has registered), runs
# while cameraserver lists the cameras and while an application holds a camera or the torch, and exits
# otherwise (init starts it again through its interface); its HWL library holds the V4L2 source of
# route p0030. The host composes one camera layout from its cameras and passes it as the vendor SKU:
# the permission directory of that name declares the camera features, an init trigger selects the
# media profiles that match its size caps and a second one starts the provider, all of them generated
# (camera_layouts.py).
# Nothing here fails loudly when it is missing: a stock library lists no camera, a missing declaration
# lists no feature, and a missing file leaves the default profiles.
CAMERA_HAL_NAME = "android.hardware.camera.provider"
CAMERA_HAL_INTERFACE = "ICameraProvider/internal/0"
CAMERA_PROVIDER = "android.hardware.camera.provider@2.7-service-google-lazy"
CAMERA_EAGER_PROVIDER = "android.hardware.camera.provider@2.7-service-google"
CAMERA_PROVIDER_RC_OPTIONS = (
    f"interface aidl {CAMERA_HAL_NAME}.{CAMERA_HAL_INTERFACE}",
    "oneshot",
    "disabled",
    "class hal",
    "user system",
)
CAMERA_PROVIDER_FILE_CONTEXT = re.compile(
    re.escape(rb"/vendor/bin/hw/android\.hardware\.camera\.provider@2\.7-service-google-lazy")
    + rb"\s+u:object_r:hal_camera_default_exec:s0"
)
CAMERA_HWL = "VENDOR/lib64/libgooglecamerahwl_impl.so"
CAMERA_HWL_LIMIT = 64 << 20
# What only route p0030 puts in the library: the bus name of the camera nodes, the template of the
# characteristics, and a message of the host-driven sensor. The library of the stock tree has none.
CAMERA_HWL_MARKERS = (
    b"virtio-camera:",
    b"emu_camera_v4l2.json",
    b"was not queued completely",
)
CAMERA_TEMPLATE = "VENDOR/etc/config/emu_camera_v4l2.json"
CAMERA_CONFIG_DIRECTORY = "VENDOR/etc/config/"
CAMERA_HARDWARE_TOGGLE = "config_supportsHardwareCamToggle"
CAMERA_LAZY_HAL_PROPERTY = ("PRODUCT/etc/build.prop", "ro.camera.enableLazyHal", "true")
CAMERA_CONFIG_PROPERTY = ("VENDOR/build.prop", "ro.vendor.camera.config", "v4l2")
CAMERA_EXTENSIONS_PROPERTY = "ro.camerax.extensions.enabled"


def camera_resources(
    archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo], entry: str, limit: int
) -> bytes:
    """The compiled resource table of an APK of the image."""
    info = infos.get(entry)
    if info is None or info.is_dir():
        fail(f"{entry} is missing")
    try:
        with zipfile.ZipFile(io.BytesIO(read_small(archive, info, limit))) as apk:
            return apk.read("resources.arsc")
    except (KeyError, OSError, ValueError, zipfile.BadZipFile) as error:
        fail(f"{entry} has no readable resource table: {error}")


def check_camera_layout_files(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The permission directories, the media profiles and the init file are the generator's, and
    nothing else uses the vendor SKU axis."""
    expected = camera_layouts.installed()
    for entry, payload in sorted(expected.items()):
        info = infos.get(entry)
        if info is None or info.is_dir():
            fail(f"{entry} is missing: the camera layouts are generated by tools/camera_layouts.py")
        if read_small(archive, info) != payload:
            fail(f"{entry} differs from what tools/camera_layouts.py generates")
    layout_manifests = {f"manifest_{name}.xml" for name in camera_layouts.by_name()}
    for entry in sorted(infos):
        path = PurePosixPath(entry)
        if path.parts[0] not in TARGET_PARTITIONS:
            continue
        # The vendor SKU axis belongs to the layouts: a directory they do not generate would
        # declare features or system configuration to a device of that name alone.
        if len(path.parts) > 3 and path.parts[3].startswith("sku_") and not infos[entry].is_dir():
            if path.parts[:3] == ("VENDOR", "etc", "permissions") and entry not in expected:
                fail(
                    f"{entry} is not a file of a camera layout: the vendor SKU axis is the layouts' alone"
                )
            if path.parts[:3] == ("VENDOR", "etc", "sysconfig"):
                fail(f"{entry} is a SKU configuration beside the camera layouts")
        if path.name.startswith("media_profiles_cam") and entry not in expected:
            fail(f"{entry} is a media profiles variant that no camera layout selects")
        # A VINTF manifest named after a layout would be read for a device of that layout alone,
        # and the camera provider is declared in the main manifest of every device.
        if "vintf" in path.parts and path.name in layout_manifests:
            fail(
                f"{entry} is a VINTF manifest of a camera layout: the layouts differ in features, not in HALs"
            )


def camera_init_commands(script: str, service: str) -> dict[str, list[str]]:
    """The init script's actions that start or restart the service: each trigger (the text after `on `) with
    those commands of its action. An action with no such command is not listed."""
    commands: dict[str, list[str]] = {}
    trigger = None
    for raw in script.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("on "):
            trigger = line[len("on ") :].strip()
        elif line in (f"start {service}", f"restart {service}") and trigger is not None:
            commands.setdefault(trigger, []).append(line)
    return commands


def check_camera_provider(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The lazy provider is installed alone, declared once, restarted by an action of each layout that has
    cameras when cameraserver is running and started by its interface afterwards, and loads the V4L2 HWL."""
    binary = f"VENDOR/bin/hw/{CAMERA_PROVIDER}"
    for entry in (binary, CAMERA_HWL):
        info = infos.get(entry)
        if info is None or info.is_dir():
            fail(f"{entry} is missing: the image has no camera provider")
        if read_small(archive, info, CAMERA_HWL_LIMIT)[:4] != b"\x7fELF":
            fail(f"{entry} is not an ELF file")
    for entry in (
        f"VENDOR/bin/hw/{CAMERA_EAGER_PROVIDER}",
        f"VENDOR/etc/init/{CAMERA_EAGER_PROVIDER}.rc",
    ):
        if entry in infos:
            fail(
                f"{entry} is installed: only the lazy camera provider runs, which exits when cameraserver "
                "holds no camera"
            )
    library = read_small(archive, infos[CAMERA_HWL], CAMERA_HWL_LIMIT)
    for marker in CAMERA_HWL_MARKERS:
        if marker not in library:
            fail(
                f"{CAMERA_HWL} lacks {marker.decode()!r}: route p0030 is missing from the build, so "
                "the camera HAL would list no camera of the host"
            )
    script = read_small(archive, infos[f"VENDOR/etc/init/{CAMERA_PROVIDER}.rc"]).decode(
        "utf-8", errors="strict"
    )
    lines = [
        line.strip()
        for line in script.splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]
    service = [line for line in lines if line.startswith("service ")]
    if len(service) != 1 or not re.fullmatch(
        rf"service \S+ /vendor/bin/hw/{re.escape(CAMERA_PROVIDER)}", service[0]
    ):
        fail("the camera provider init script must define one service that runs the lazy provider")
    for required in CAMERA_PROVIDER_RC_OPTIONS:
        if required not in lines:
            fail(f"the camera provider service must carry '{required}'")
    if any(line.startswith("on ") for line in lines):
        fail(
            "the camera provider init script may have no trigger: the layouts' provider init file starts the "
            "service and its interface line restarts it"
        )
    # cameraserver lists a lazy AIDL provider only if it registered when it looked or registers later, and
    # nothing but an init action starts it: not the first time, and not when cameraserver starts again
    # (a crash, a restart of the framework) after the provider has exited. So each layout that has cameras
    # has the action that restarts this service when cameraserver is running and the layout is the SKU
    # (restart, because start leaves a provider that has unregistered and is about to exit, and starts
    # nothing again), and no other action starts or restarts it (one in the early profile action, in a
    # layout without cameras, or on a property other than cameraserver's state would list no camera after
    # a restart).
    service_name = service[0].split()[1]
    if service_name != camera_layouts.PROVIDER_SERVICE:
        fail(
            f"the camera provider service is {service_name}, not {camera_layouts.PROVIDER_SERVICE}, "
            "which the init file of the camera layouts starts"
        )
    profile_info = infos.get(f"VENDOR/etc/init/{camera_layouts.INIT_FILE}")
    if profile_info is not None and camera_init_commands(
        read_small(archive, profile_info).decode("utf-8", errors="strict"), service_name
    ):
        fail(
            f"VENDOR/etc/init/{camera_layouts.INIT_FILE} starts the camera provider: init reads a vendor script "
            "in the vendor_init context and would drop the action on cameraserver's status, so the layouts' "
            f"SYSTEM_EXT/etc/init/{camera_layouts.PROVIDER_INIT_FILE} starts it"
        )
    init_info = infos.get(f"SYSTEM_EXT/etc/init/{camera_layouts.PROVIDER_INIT_FILE}")
    if init_info is None or init_info.is_dir():
        fail(
            f"SYSTEM_EXT/etc/init/{camera_layouts.PROVIDER_INIT_FILE} is missing: nothing starts the camera provider"
        )
    starts = camera_init_commands(
        read_small(archive, init_info).decode("utf-8", errors="strict"), service_name
    )
    wanted = {
        camera_layouts.provider_trigger(layout.name): [
            f"{camera_layouts.PROVIDER_COMMAND} {service_name}"
        ]
        for layout in camera_layouts.all_layouts()
        if layout.has_front
    }
    if starts != wanted:
        missing = sorted(set(wanted) - set(starts))
        extra = sorted(set(starts) - set(wanted))
        repeated = sorted(trigger for trigger, commands in starts.items() if len(commands) != 1)
        fail(
            "the init file of the camera provider must restart the camera provider in one action for each "
            "layout that has cameras, with the conditions cameraserver running and the layout's SKU, and nowhere else: "
            f"missing {missing[:3]}{' ...' if len(missing) > 3 else ''} ({len(missing)}), "
            f"extra {extra[:3]}{' ...' if len(extra) > 3 else ''} ({len(extra)}), repeated {repeated[:3]}"
        )
    declarations = []
    for entry, info in sorted(infos.items()):
        path = PurePosixPath(entry)
        if (
            info.is_dir()
            or path.suffix != ".xml"
            or path.parts[0] not in TARGET_PARTITIONS
            or path.parts[1:3] != ("etc", "vintf")
            or not (path.name.startswith("manifest") or "manifest" in path.parts)
        ):
            continue
        try:
            root = ET.fromstring(read_small(archive, info))
        except ET.ParseError as error:
            fail(f"cannot parse VINTF manifest {entry}: {error}")
        for hal in root.iter("hal"):
            if hal.findtext("name") == CAMERA_HAL_NAME:
                declarations.append((entry, hal.get("format"), declared_hals(hal)[0][2]))
    if len(declarations) != 1:
        fail(
            f"{CAMERA_HAL_NAME} must be declared exactly once: {[entry for entry, _, _ in declarations]}"
        )
    entry, hal_format, interfaces = declarations[0]
    if (
        not entry.startswith("VENDOR/")
        or hal_format != "aidl"
        or interfaces != [CAMERA_HAL_INTERFACE]
    ):
        fail(
            f"{entry} must declare the AIDL {CAMERA_HAL_INTERFACE} of {CAMERA_HAL_NAME} in the vendor: {interfaces}"
        )
    if not CAMERA_PROVIDER_FILE_CONTEXT.search(
        read_small(archive, infos["VENDOR/etc/selinux/vendor_file_contexts"])
    ):
        fail(
            "vendor_file_contexts does not give the lazy camera provider its hal_camera_default_exec label"
        )


def check_camera_configuration(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """One characteristics template, the properties that select it, and no vendor extensions."""
    info = infos.get(CAMERA_TEMPLATE)
    if info is None or info.is_dir():
        fail(
            f"{CAMERA_TEMPLATE} is missing: the camera HAL has no template for the cameras of the host"
        )
    try:
        template = json.loads(read_small(archive, info))
    except ValueError as error:
        fail(f"cannot parse {CAMERA_TEMPLATE}: {error}")
    if not isinstance(template, dict) or "android.lens.facing" not in template:
        fail(f"{CAMERA_TEMPLATE} is not a camera characteristics template")
    for entry in sorted(infos):
        if entry.startswith(CAMERA_CONFIG_DIRECTORY + "emu_camera_") and entry != CAMERA_TEMPLATE:
            fail(
                f"{entry} is a camera of the stock emulated HAL: the host's cameras are the only ones"
            )
        if PurePosixPath(entry).name.endswith("camera_extensions.xml") or PurePosixPath(
            entry
        ).name.startswith("androidx.camera.extensions.impl"):
            fail(f"{entry} is a vendor camera extension: the image has none")
    for entry, key, value in (CAMERA_LAZY_HAL_PROPERTY, CAMERA_CONFIG_PROPERTY):
        properties = parse_properties(
            read_small(archive, infos[entry]).decode("utf-8", errors="strict")
        )
        if properties.get(key) != value:
            fail(f"{entry} lacks {key}={value}: {properties.get(key)!r}")
    for entry, info in infos.items():
        if PurePosixPath(entry).name in {"build.prop", "default.prop"} and not info.is_dir():
            if CAMERA_EXTENSIONS_PROPERTY in parse_properties(
                read_small(archive, info).decode("utf-8", errors="strict")
            ):
                fail(
                    f"{entry} sets {CAMERA_EXTENSIONS_PROPERTY}: the image has no vendor camera extensions"
                )


def check_camera_toggle(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The sensor privacy service reads the camera switch."""
    try:
        toggle_table = camera_resources(archive, infos, FRAMEWORK_RESOURCES, APK_RESOURCES_LIMIT)
        toggle = resource_booleans(toggle_table)
        toggle_defaults = resource_default_names(toggle_table, "bool")
    except (ValueError, struct.error, IndexError) as error:
        fail(f"{FRAMEWORK_RESOURCES} has no readable resource table: {error}")
    if toggle.get(CAMERA_HARDWARE_TOGGLE) != [True]:
        fail(
            f"{FRAMEWORK_RESOURCES} must set {CAMERA_HARDWARE_TOGGLE} to true: {toggle.get(CAMERA_HARDWARE_TOGGLE)}; "
            "a session started with Camera off could not show the camera blocked"
        )
    if CAMERA_HARDWARE_TOGGLE not in toggle_defaults:
        fail(
            f"{FRAMEWORK_RESOURCES} defines {CAMERA_HARDWARE_TOGGLE} only under a resource configuration: "
            "it must be in the default configuration"
        )


# A session started with Camera off holds the camera's hardware toggle. The sensor privacy service
# would start the activity that config_sensorUseStartedActivity_hwToggle names (or post a notification)
# to offer an Unblock that writes the software toggle, which a hardware toggle outranks; the
# SensorPrivacyService topic of route p0007 withholds both for the camera (SERVICES_JAR_MARKERS) and
# keeps the microphone's reminder. A product string for either activity would also name the camera's
# and the microphone's, so framework-res holds the platform's two activities, SystemUI's by default
# and its television one under that qualifier, and no other value in any configuration.
SENSOR_USE_ACTIVITY_STRINGS = (
    "config_sensorUseStartedActivity",
    "config_sensorUseStartedActivity_hwToggle",
)
SENSOR_USE_ACTIVITY = (
    "com.android.systemui/com.android.systemui.sensorprivacy.SensorUseStartedActivity"
)
SENSOR_USE_ACTIVITIES = (
    SENSOR_USE_ACTIVITY,
    "com.android.systemui/com.android.systemui.tv.sensorprivacy.TvUnblockSensorActivity",
)


def resource_strings(table: bytes) -> dict[str, list[tuple[bool, str | None]]]:
    """Every string resource of a compiled resource table, by name: whether each definition is in the
    default configuration, and its text (None for a value that is not a string, such as a reference)."""
    strings: dict[str, list[tuple[bool, str | None]]] = {}
    values = resource_string_pool(table, struct.unpack_from("<H", table, 2)[0])
    for name, entry, flags, default in resource_entries(table, "string", configurations=True):
        if flags & 0x08:  # compact: the value type is the flags' high byte, the data follows
            data_type, data = flags >> 8, struct.unpack_from("<I", table, entry + 4)[0]
        elif flags & 0x01:
            continue
        else:
            size = struct.unpack_from("<H", table, entry)[0]
            _, _, data_type, data = struct.unpack_from("<HBBI", table, entry + size)
        strings.setdefault(name, []).append((default, values[data] if data_type == 3 else None))
    return strings


def check_camera_reminder(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The framework's resources keep the sensor privacy service's reminder activities at the
    platform's."""
    table = camera_resources(archive, infos, FRAMEWORK_RESOURCES, APK_RESOURCES_LIMIT)
    try:
        strings = resource_strings(table)
    except (ValueError, struct.error, IndexError) as error:
        fail(f"{FRAMEWORK_RESOURCES} has no readable resource table: {error}")
    for name in SENSOR_USE_ACTIVITY_STRINGS:
        for default, value in strings.get(name, []):
            if value not in SENSOR_USE_ACTIVITIES:
                fail(
                    f"{FRAMEWORK_RESOURCES} gives {name} "
                    f"{'a reference' if value is None else repr(value)} "
                    f"{'in the default configuration' if default else 'under a resource configuration'}: "
                    "the reminder of a camera under the hardware toggle is withheld by the framework, "
                    "and the platform's activity is the microphone's"
                )
        if (True, SENSOR_USE_ACTIVITY) not in strings.get(name, []):
            fail(f"{FRAMEWORK_RESOURCES} does not give {name} the platform's activity by default")


def check_camera(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    # The provider's contract first: its message names what a changed init file broke, where the layout files'
    # byte comparison only says that they differ.
    check_camera_provider(archive, infos)
    check_camera_layout_files(archive, infos)
    check_camera_configuration(archive, infos)
    check_camera_toggle(archive, infos)
    check_camera_reminder(archive, infos)


# The gamepad relay (overlay/gamepad) turns the host's game controllers into HID devices through
# /dev/uhid, and every device has a host, so every device runs it: a daemon that init starts with
# its class at boot, in a domain of its own (not a HAL, so no VINTF fragment) that may use the uhid
# node and vsock and nothing else the product grants.
GAMEPAD_SERVICE = ("kernarium_gamepad", "/vendor/bin/kernarium_gamepad")
GAMEPAD_RC = "VENDOR/etc/init/kernarium_gamepad.rc"
GAMEPAD_RC_OPTIONS = ("class main", "user nobody", "group uhid")
GAMEPAD_TRANSITION = re.compile(
    rb"^\(typetransition init(?:_[0-9]+)? kernarium_gamepad_exec process kernarium_gamepad\)$",
    re.MULTILINE,
)
GAMEPAD_UHID_RULE = re.compile(
    rb"^\(allow kernarium_gamepad uhid_device(?:_[0-9]+)? \(chr_file \(([^)]*)\)\)\)$", re.MULTILINE
)
GAMEPAD_UHID_PERMISSIONS = frozenset({"open", "read", "write"})
GAMEPAD_VSOCK_RULE = re.compile(
    rb"^\(allow kernarium_gamepad self \(vsock_socket \(([^)]*)\)\)\)$", re.MULTILINE
)
GAMEPAD_VSOCK_PERMISSIONS = frozenset(
    {"create", "bind", "listen", "accept", "read", "write", "shutdown"}
)


EDGES_PACKAGE = "android.kernarium.edges"
EDGES_POWER_SAVE_FILE = "SYSTEM_EXT/etc/sysconfig/power-save-android.kernarium.edges.xml"


def check_edges_power_save(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The display edges helper is exempt from battery saver, and from nothing else: its sysconfig file holds the one
    allow-in-power-save entry of its package. SystemConfig reads the partition's sysconfig directory with every flag."""
    info = infos.get(EDGES_POWER_SAVE_FILE)
    if info is None or info.is_dir():
        fail(
            f"{EDGES_POWER_SAVE_FILE} is missing: battery saver would hold the display edges helper's jobs"
        )
    try:
        root = ET.fromstring(read_small(archive, info))
    except ET.ParseError as error:
        fail(f"cannot parse {EDGES_POWER_SAVE_FILE}: {error}")
    if root.tag != "config":
        fail(f"{EDGES_POWER_SAVE_FILE} has the root element <{root.tag}>, not <config>")
    entries = [(element.tag, dict(element.attrib)) for element in root]
    if entries != [("allow-in-power-save", {"package": EDGES_PACKAGE})]:
        fail(
            f'{EDGES_POWER_SAVE_FILE} is not one <allow-in-power-save package="{EDGES_PACKAGE}"/>: {entries}'
        )


def check_gamepad_relay(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The init script runs the relay at boot as the user and group that may open /dev/uhid."""
    name, executable = GAMEPAD_SERVICE
    script = read_small(archive, infos[GAMEPAD_RC]).decode("utf-8", errors="strict")
    lines = [
        line.strip()
        for line in script.splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]
    service = [line for line in lines if line.startswith("service ")]
    if service != [f"service {name} {executable}"]:
        fail(
            f"the gamepad init script must define the one service {name} that runs {executable}: {service}"
        )
    for required in GAMEPAD_RC_OPTIONS:
        if required not in lines:
            fail(f"the gamepad service must carry '{required}'")
    if "disabled" in lines or "oneshot" in lines:
        fail(
            "the gamepad service starts at boot on every device: it is neither disabled nor oneshot"
        )
    if any(line.startswith("on ") for line in lines):
        fail("the gamepad init script may have no trigger: the service starts with its class")
    if any(line.startswith(("seclabel ", "capabilities ")) for line in lines):
        fail("the gamepad service takes its domain from its file label and holds no capability")


def check_gamepad_policy(vendor_policy: bytes, vendor_file_contexts: bytes) -> None:
    """The relay runs in its own domain, with the uhid node and vsock."""
    if (
        file_context_label(vendor_file_contexts, GAMEPAD_SERVICE[1])
        != "u:object_r:kernarium_gamepad_exec:s0"
    ):
        fail("vendor file contexts do not label /vendor/bin/kernarium_gamepad")
    if not GAMEPAD_TRANSITION.search(vendor_policy):
        fail("vendor policy does not move init into the gamepad relay domain")
    if not any(
        GAMEPAD_UHID_PERMISSIONS <= set(match.group(1).decode().split())
        for match in GAMEPAD_UHID_RULE.finditer(vendor_policy)
    ):
        fail("vendor policy does not let the gamepad relay open, read and write the uhid device")
    if not any(
        GAMEPAD_VSOCK_PERMISSIONS <= set(match.group(1).decode().split())
        for match in GAMEPAD_VSOCK_RULE.finditer(vendor_policy)
    ):
        fail("vendor policy does not give the gamepad relay vsock sockets to listen on")
    if "kernarium_gamepad" not in cil_attribute_members(
        vendor_policy, "unconstrained_vsock_violators"
    ):
        fail("vendor policy does not classify the gamepad relay as an unconstrained vsock user")


def check_default_display_config(
    archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]
) -> None:
    if DISPLAY_CONFIG_SHADOW in infos:
        fail(
            f"{DISPLAY_CONFIG_SHADOW} exists: the framework reads the first default display "
            f"configuration it finds, so it would hide {DISPLAY_CONFIG_DEFAULT}"
        )
    try:
        root = ET.fromstring(read_small(archive, infos[DISPLAY_CONFIG_DEFAULT]))
    except ET.ParseError as error:
        fail(f"cannot parse {DISPLAY_CONFIG_DEFAULT}: {error}")
    shape = [child.tag for child in root]
    throttling = root.find("thermalThrottling")
    if root.tag != "displayConfiguration" or shape != ["thermalThrottling"] or throttling is None:
        fail(
            f"{DISPLAY_CONFIG_DEFAULT} must hold a displayConfiguration with thermalThrottling and nothing else"
        )
    maps = list(throttling)
    if (
        len(maps) != 1
        or maps[0].tag != "refreshRateThrottlingMap"
        or maps[0].get("id") not in (None, "default")
    ):
        fail(f"{DISPLAY_CONFIG_DEFAULT} must hold the one default refreshRateThrottlingMap")
    points = list(maps[0])
    if len(points) != len(DISPLAY_CONFIG_POINTS) or any(
        point.tag != "refreshRateThrottlingPoint" for point in points
    ):
        fail(
            f"{DISPLAY_CONFIG_DEFAULT} must hold the {len(DISPLAY_CONFIG_POINTS)} refreshRateThrottlingPoints"
        )
    found_points = []
    for point in points:
        refresh_rates = point.find("refreshRateRange")
        if [child.tag for child in point] != ["thermalStatus", "refreshRateRange"]:
            fail(
                f"{DISPLAY_CONFIG_DEFAULT} holds a point that is not a thermalStatus and a refreshRateRange"
            )
        # Exactly one minimum and one maximum, in that order, so that no reader of the range can take a
        # value other than the one checked below.
        if refresh_rates is None or [child.tag for child in refresh_rates] != [
            "minimum",
            "maximum",
        ]:
            fail(
                f"{DISPLAY_CONFIG_DEFAULT} holds a refreshRateRange that is not one minimum and one maximum"
            )
        found = (
            (point.findtext("thermalStatus") or "").strip(),
            (refresh_rates.findtext("minimum") or "").strip(),
            (refresh_rates.findtext("maximum") or "").strip(),
        )
        found_points.append(found)
    if tuple(found_points) != DISPLAY_CONFIG_POINTS:
        fail(
            f"{DISPLAY_CONFIG_DEFAULT} must hold the moderate point with the refresh rate range "
            f"0 to 60 Hz and the severe point with 0 to 30 Hz: {found_points}"
        )


def check_fingerprint_sensor(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The host's biometrics are the one fingerprint HAL, and the framework mirrors its templates."""
    fragment_name = f"VENDOR/etc/vintf/manifest/{FINGERPRINT_SERVICE}.xml"
    try:
        fragment = ET.fromstring(read_small(archive, infos[fragment_name]))
    except ET.ParseError as error:
        fail(f"cannot parse {fragment_name}: {error}")
    declared = {
        (hal.findtext("name"), hal.findtext("fqname"))
        for hal in fragment.findall("hal")
        if hal.get("format") == "aidl"
    }
    for name, fqname in FINGERPRINT_INSTANCES:
        if (name, fqname) not in declared:
            fail(f"{fragment_name} does not declare {name} {fqname}")
    for name, info in infos.items():
        if (
            name == fragment_name
            or info.is_dir()
            or not name.endswith(".xml")
            or "vintf" not in PurePosixPath(name).parts
        ):
            continue
        if b"IFingerprint/" in read_small(archive, info):
            fail(f"{name} declares a second fingerprint HAL")
    script = read_small(archive, infos[f"VENDOR/etc/init/{FINGERPRINT_SERVICE}.rc"]).decode()
    if not re.search(
        rf"^service \S+ /vendor/bin/hw/{re.escape(FINGERPRINT_SERVICE)}$", script, re.M
    ):
        fail(f"the fingerprint HAL's init script does not start {FINGERPRINT_SERVICE}")
    framework = overlay_booleans(archive, infos, FRAMEWORK_RESOURCES)
    values = framework.get(FINGERPRINT_HAL_OWNS_ENROLLMENTS)
    if not values or not all(values):
        fail(
            f"{FRAMEWORK_RESOURCES} does not set {FINGERPRINT_HAL_OWNS_ENROLLMENTS} true in every "
            "definition: the framework would remove the host's template and offer enrollment"
        )


def check_hardware_features(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    declared: set[str] = set()
    deqp_levels: list[str | None] = []
    for name, info in infos.items():
        path = PurePosixPath(name)
        if info.is_dir() or path.suffix != ".xml" or "permissions" not in path.parts:
            continue
        try:
            root = ET.fromstring(read_small(archive, info))
        except ET.ParseError as error:
            fail(f"cannot parse hardware permission XML {name}: {error}")
        for element in root.iter():
            if (
                element.tag.rsplit("}", 1)[-1] == "unavailable-feature"
                and element.attrib.get("name") in BLUETOOTH_FEATURES
            ):
                fail(
                    f"{name} takes the Bluetooth feature {element.attrib.get('name')} away: it would "
                    "cancel the declaration that a host which offers Bluetooth reads"
                )
            if element.tag.rsplit("}", 1)[-1] != "feature":
                continue
            feature = element.attrib.get("name")
            if feature in FORBIDDEN_FEATURE_NAMES:
                fail(f"absent hardware feature is advertised in {name}: {feature}")
            if (
                feature
                and feature.startswith(CAMERA_FEATURE_PREFIX)
                and name not in camera_layout_files()
            ):
                fail(
                    f"a camera feature is declared outside the camera layouts in {name}: {feature}; "
                    "the host's cameras decide it, through the permission directory of the layout"
                )
            if feature in BLUETOOTH_FEATURES and BLUETOOTH_FEATURE_FILES.get(name) != feature:
                fail(
                    f"the Bluetooth feature {feature} is declared outside {BLUETOOTH_PERMISSION_DIRECTORY} "
                    f"in {name}: only a host that offers Bluetooth has an adapter, and SystemConfig reads "
                    "that directory for such a host alone"
                )
            if feature == COMPASS_FEATURE and name != COMPASS_FEATURE_FILE:
                fail(
                    f"the compass feature is declared outside {COMPASS_PERMISSION_DIRECTORY} in {name}: "
                    "only a host with a magnetometer has a compass, and SystemConfig reads that directory "
                    "for such a host alone"
                )
            if feature == "android.software.vulkan.deqp.level":
                fail(
                    f"a Vulkan dEQP level is declared in {name}: the Vulkan lists are not qualified"
                )
            if feature == OPENGLES_DEQP_LEVEL_FEATURE:
                deqp_levels.append(element.attrib.get("version"))
            if feature:
                declared.add(feature)
    for feature in sorted(REQUIRED_FEATURE_NAMES - declared):
        fail(f"required feature is not declared: {feature}")
    if deqp_levels != [str(OPENGLES_DEQP_LEVEL)]:
        fail(
            f"{OPENGLES_DEQP_LEVEL_FEATURE} must be declared once at the qualified "
            f"level {OPENGLES_DEQP_LEVEL}: {deqp_levels}"
        )


def app_preopt_paths(apk: str, isa: str = "arm64") -> tuple[str, str]:
    apk_path = PurePosixPath(apk)
    artifact_base = apk_path.parent / "oat" / isa / apk_path.stem
    return f"{artifact_base}.odex", f"{artifact_base}.vdex"


def check_app_dexpreopt(seen: set[str]) -> None:
    for apk in sorted(REQUIRED_PREOPT_APKS):
        if apk not in seen:
            fail(f"required preoptimized application is missing: {apk}")
        for artifact in app_preopt_paths(apk):
            if artifact not in seen:
                fail(f"required application dexpreopt artifact is missing: {artifact}")
    providers = [apk for apk in WEBVIEW_PROVIDER_APKS if apk in seen]
    if not providers:
        fail(f"no WebView provider: none of {', '.join(WEBVIEW_PROVIDER_APKS)}")
    if ABI.thirty_two_bit:
        # A provider carries libraries for both ABIs and runs in both, so ART Service would
        # compile its second ISA on the first boot.
        for apk in providers:
            for artifact in app_preopt_paths(apk, "arm"):
                if artifact not in seen:
                    fail(f"required 32-bit application dexpreopt artifact is missing: {artifact}")
    homes = [apk for apk in HOME_APKS if apk in seen]
    if not homes:
        fail(f"no home screen: none of {', '.join(HOME_APKS)}")
    for apk in homes:
        for artifact in app_preopt_paths(apk):
            if artifact not in seen:
                fail(f"home screen dexpreopt artifact is missing: {artifact}")

    for canonical in sorted(seen):
        path = PurePosixPath(canonical)
        if path.suffix not in {".odex", ".vdex"}:
            continue
        if len(path.parts) < 6 or path.parts[1] not in {"app", "priv-app"}:
            continue
        if path.parts[-3] != "oat":
            continue
        if path.parts[-2] not in ABI.app_isas:
            fail(
                f"application dexpreopt artifact is not for an ISA of the product "
                f"({', '.join(sorted(ABI.app_isas))}): {path}"
            )
        companion_suffix = ".vdex" if path.suffix == ".odex" else ".odex"
        companion = str(path.with_suffix(companion_suffix))
        if companion not in seen:
            fail(f"application dexpreopt artifact lacks its pair: {path}")
        if path.parts[-2] == "arm":
            # The second ISA only ever adds to the first.
            primary = path.parent.parent / "arm64" / path.name
            if str(primary) not in seen:
                fail(f"32-bit application dexpreopt artifact has no arm64 one: {path}")


# The compiler filter of each preoptimized application (overlay/lineage_andarium.mk), as its odex records it:
# the oat header's key-value store holds the key compiler-filter and its value, each ending in a NUL, near the
# start of the file. The applications that run heavy code of their own compile speed, and so do iDroid's home screen,
# the ones whose odex the release's AOT artifact rewrites (tools/aot/libraries.txt names them), the platform's own speed applications
# and its applications that run in the system server (PRODUCT_DEXPREOPT_SPEED_APPS and PRODUCT_SYSTEM_SERVER_APPS
# of the inherited products). Every other application of the system and system_ext partitions and of the APEXes compiles verify; one on
# the product partition compiles verify or speed, as an overlay of the product compiles its preloads speed (iDroid's
# does). The system server's jars compile speed.
SPEED_APPS = frozenset({"GmsCore", "MicrogCompanion", "MediaProvider", "IDroidLauncher"})
PLATFORM_SPEED_APPS = frozenset(
    {
        "CarSystemUI",
        "FusedLocation",
        "InputDevices",
        "KeyChain",
        "Launcher3QuickStep",
        "SettingsProvider",
        "SystemUI",
        "TelecomShim",
        "WallpaperBackup",
    }
)
AOT_LIBRARIES = Path(__file__).resolve().parents[3] / "tools/aot/libraries.txt"
AOT_APP_ODEX = re.compile(
    r"^library /[a-z_]+/(?:priv-)?app/([^/]+)/oat/arm64/\1\.odex$", re.MULTILINE
)
ODEX_FILTER_KEY = b"compiler-filter\x00"
ODEX_HEADER_LIMIT = 64 << 10
APP_ODEX = re.compile(
    r"(SYSTEM|SYSTEM_EXT|PRODUCT|VENDOR|ODM)/(?:priv-)?app/([^/]+)/oat/arm64/\2\.odex"
)
# An APK inside an APEX, compiled by tools/precompile-first-boot-apps.py; the APK's directory may hold an @.
APEX_APP_ODEX = re.compile(
    r"SYSTEM/framework/oat/arm64/apex@[^@]+@(?:priv-)?app@.+@([^@]+)\.apk@classes\.odex"
)
SYSTEM_SERVER_ODEX = "SYSTEM/framework/oat/arm64/services.odex"
# The modules' class listings (tools/class-profiles.py) and the dex files each names.
CLASS_LISTINGS = Path(__file__).resolve().parents[1] / "overlay/profiles"
BOOT_IMAGE_LISTING = "boot-image-profile.txt"
# The boot-run methods of the boot image's profile-only jars (tools/boot-image-methods.py), which
# also join the boot image's profile and name no module.
BOOT_IMAGE_METHODS = "boot-image-methods.txt"
CLASS_LISTING_DEX = re.compile(r"^# dex: (/\S+)$", re.MULTILINE)
APEX_SYSTEM_SERVER_ODEX = re.compile(
    r"SYSTEM/framework/oat/arm64/apex@[^@]+@javalib@[^@]+\.jar@classes\.odex"
)


@functools.cache
def aot_rewritten_apps() -> frozenset[str]:
    """The applications whose odex tools/aot/libraries.txt names."""
    try:
        names = frozenset(AOT_APP_ODEX.findall(AOT_LIBRARIES.read_text(encoding="utf-8")))
    except OSError as error:
        fail(f"cannot read {AOT_LIBRARIES}: {error}")
    if not names:
        fail(f"{AOT_LIBRARIES} names no application odex")
    return names


def odex_compiler_filter(payload: bytes) -> str | None:
    """The compiler filter an odex's header records, or None without one."""
    at = payload.find(ODEX_FILTER_KEY)
    if at < 0:
        return None
    start = at + len(ODEX_FILTER_KEY)
    end = payload.find(b"\x00", start)
    return payload[start:end].decode("ascii", errors="replace") if end > start else None


@functools.cache
def class_listings() -> dict[str, tuple[str, ...]]:
    """The dex files each module's class listing names, by module."""
    found = {}
    for path in sorted(CLASS_LISTINGS.glob("*.txt")):
        if path.name in (BOOT_IMAGE_LISTING, BOOT_IMAGE_METHODS):
            continue
        try:
            dex_files = tuple(CLASS_LISTING_DEX.findall(path.read_text(encoding="utf-8")))
        except OSError as error:
            fail(f"cannot read {path}: {error}")
        if not dex_files:
            fail(f"{path} names no dex file")
        found[path.stem] = dex_files
    return found


def preopt_odex(dex: str) -> str | None:
    """The target-files odex of a guest dex file the build preoptimizes, or None."""
    parts = dex.strip("/").split("/")
    if len(parts) == 4 and parts[0] == "apex" and parts[2] == "javalib":
        return f"SYSTEM/framework/oat/arm64/apex@{parts[1]}@javalib@{parts[3]}@classes.odex"
    if len(parts) == 3 and parts[1] == "framework" and parts[2].endswith(".jar"):
        return f"{parts[0].upper()}/framework/oat/arm64/{parts[2].removesuffix('.jar')}.odex"
    if len(parts) == 4 and parts[1] in ("app", "priv-app") and parts[3].endswith(".apk"):
        return f"{parts[0].upper()}/{parts[1]}/{parts[2]}/oat/arm64/{parts[3].removesuffix('.apk')}.odex"
    return None


def check_class_listings(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """Each module with a class listing has an app image beside its odex (route p0047)."""
    for module, dex_files in class_listings().items():
        for dex in dex_files:
            odex = preopt_odex(dex)
            if odex is None:
                fail(
                    f"the class listing of {module} names {dex}, which the build does not preoptimize"
                )
            if odex not in infos:
                fail(f"{odex} is missing, which the class listing of {module} names")
            image = odex.removesuffix(".odex") + ".art"
            if image not in infos:
                fail(
                    f"{image} is missing: the class listing of {module} made no app image "
                    "(route p0047)"
                )


def expected_app_filters(name: str, partition: str) -> frozenset[str]:
    """The filters an application of this name on this partition (APEX for one inside an APEX) may have.
    A listed application compiles speed-profile from its class listing."""
    if name in SPEED_APPS or name in PLATFORM_SPEED_APPS or name in aot_rewritten_apps():
        return frozenset({"speed"})
    listed = {"speed-profile"} if name in class_listings() else set()
    return (
        frozenset({"verify", "speed"} | listed)
        if partition == "PRODUCT"
        else frozenset({"verify"} | listed)
    )


def check_compiler_filters(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """Each preoptimized application and system server jar has the filter the product gives it."""

    def recorded(entry: str) -> str | None:
        with archive.open(infos[entry]) as odex:
            return odex_compiler_filter(odex.read(ODEX_HEADER_LIMIT))

    if SYSTEM_SERVER_ODEX not in infos:
        fail(f"{SYSTEM_SERVER_ODEX} is missing")
    for entry in sorted(infos):
        app, apex_app = APP_ODEX.fullmatch(entry), APEX_APP_ODEX.fullmatch(entry)
        if entry == SYSTEM_SERVER_ODEX or (
            APEX_SYSTEM_SERVER_ODEX.fullmatch(entry) and not apex_app
        ):
            allowed = frozenset({"speed"})
        elif app:
            allowed = expected_app_filters(app.group(2), app.group(1))
        elif apex_app:
            allowed = expected_app_filters(apex_app.group(1), "APEX")
        else:
            continue
        found = recorded(entry)
        if found is None:
            fail(f"{entry} records no compiler filter")
        if found not in allowed:
            fail(
                f"{entry} is compiled {found}, not {' or '.join(sorted(allowed))} "
                "(PRODUCT_DEXPREOPT_SPEED_APPS and the default filter, overlay/lineage_andarium.mk)"
            )


# The guest's network needs the kernel's host network (its mirror links and hostnet0) built in: a
# kernel without it leaves the framework no network at all.
HOST_NETWORK_KERNEL_OPTIONS = ("CONFIG_UML_DARWIN_HOST_NETWORK=y",)
# First-stage init mounts the five read-only partitions as compressed EROFS before any module
# could load, so the kernel needs the file system and the product's decompressor built in.
EROFS_KERNEL_OPTIONS = (
    "CONFIG_EROFS_FS=y",
    "CONFIG_EROFS_FS_ZIP=y",
    "CONFIG_EROFS_FS_ZIP_ZSTD=y",
)


def check_kernel_policy(
    archive: zipfile.ZipFile,
    infos: dict[str, zipfile.ZipInfo],
    kernel_config: Path,
    kernel_release_file: Path,
    build_variant: str,
    speech_profile: bool,
) -> None:
    packaged_config = read_small(archive, infos["META/kernel_configs.txt"])
    if packaged_config != kernel_config.read_bytes():
        fail("packaged kernel configuration differs from the UML build")
    packaged_options = {
        line.strip() for line in packaged_config.decode("utf-8", errors="replace").splitlines()
    }
    for option in HOST_NETWORK_KERNEL_OPTIONS:
        if option not in packaged_options:
            fail(
                f"packaged kernel configuration lacks {option}: the guest's network needs it, "
                "and without it apps have no network"
            )
    for option in EROFS_KERNEL_OPTIONS:
        if option not in packaged_options:
            fail(
                f"packaged kernel configuration lacks {option}: the read-only partitions "
                "are compressed EROFS, and first-stage init cannot mount them without it"
            )

    packaged_release = (
        read_small(archive, infos["META/kernel_version.txt"])
        .decode("utf-8", errors="strict")
        .strip()
    )
    kernel_release = kernel_release_file.read_text(encoding="utf-8", errors="strict").strip()
    if not kernel_release or packaged_release != kernel_release:
        fail("packaged kernel release differs from the UML build")

    check_selinux_policy(archive, infos, build_variant, speech_profile)


def check_selinux_policy(
    archive: zipfile.ZipFile,
    infos: dict[str, zipfile.ZipInfo],
    build_variant: str,
    speech_profile: bool,
) -> None:
    """Check built policy and contexts, and check vendor and ODM init triggers when supplied."""
    vendor_policy = read_small(archive, infos["VENDOR/etc/selinux/vendor_sepolicy.cil"])
    if b"(policycap memfd_class)" not in vendor_policy:
        fail("Android 17 vendor policy does not enable policycap memfd_class")
    # Applications must read the vendor patch level that LineageOS lets
    # system_server report to them (overlay/sepolicy/vendor/appdomain.te).
    if not VENDOR_SPL_APP_READ.search(vendor_policy):
        fail("vendor policy does not let applications read vendor_security_patch_level_prop")
    if not AUDIO_HAL_SELF_BINDER.search(vendor_policy):
        fail("vendor policy does not let the audio HAL processes call each other's binder")
    if not CAMERA_HAL_COMPOSER_FENCE.search(vendor_policy):
        fail(
            "vendor policy does not let the camera HAL use the display composer's file descriptors"
        )
    check_clearkey_memfd_policy(vendor_policy)
    check_network_setup_policy(
        vendor_policy, read_small(archive, infos["VENDOR/etc/selinux/vendor_file_contexts"])
    )
    check_gamepad_policy(
        vendor_policy, read_small(archive, infos["VENDOR/etc/selinux/vendor_file_contexts"])
    )
    platform_policy = read_small(
        archive, infos["SYSTEM/etc/selinux/plat_sepolicy.cil"], PLATFORM_POLICY_LIMIT
    )
    system_ext_policy = read_small(archive, infos["SYSTEM_EXT/etc/selinux/system_ext_sepolicy.cil"])
    check_misc_policy(
        (platform_policy, system_ext_policy, vendor_policy),
        read_small(archive, infos["SYSTEM_EXT/etc/selinux/system_ext_file_contexts"]),
    )
    check_reclaim_boot_apps_policy(
        system_ext_policy,
        read_small(archive, infos["SYSTEM_EXT/etc/selinux/system_ext_file_contexts"]),
        read_small(archive, infos["SYSTEM_EXT/etc/selinux/system_ext_property_contexts"]).decode(
            "utf-8", errors="strict"
        ),
    )
    check_time_zone_policy(
        system_ext_policy,
        read_small(archive, infos["SYSTEM_EXT/etc/selinux/system_ext_file_contexts"]),
        read_small(archive, infos["SYSTEM_EXT/etc/selinux/system_ext_property_contexts"]).decode(
            "utf-8", errors="strict"
        ),
    )
    for script in SETTINGS_DEFAULT_SCRIPTS:
        check_settings_default_policy(
            script,
            system_ext_policy,
            read_small(archive, infos["SYSTEM_EXT/etc/selinux/system_ext_file_contexts"]),
            read_small(
                archive, infos["SYSTEM_EXT/etc/selinux/system_ext_property_contexts"]
            ).decode("utf-8", errors="strict"),
        )
    check_property_writers(
        platform_policy,
        vendor_policy,
        system_ext_policy,
        read_small(archive, infos["SYSTEM_EXT/etc/selinux/system_ext_property_contexts"]).decode(
            "utf-8", errors="strict"
        ),
    )
    check_policy_relaxations((platform_policy, vendor_policy, system_ext_policy), build_variant)
    check_mediaserver_property_audit((platform_policy, vendor_policy, system_ext_policy))
    check_shell_density_property_audit((platform_policy, vendor_policy, system_ext_policy))
    contexts = [
        line
        for name in PROPERTY_CONTEXT_FILES
        if name in infos
        for line in read_small(archive, infos[name], PLATFORM_POLICY_LIMIT)
        .decode("utf-8", errors="strict")
        .splitlines()
    ]
    for entry in sorted(infos):
        if (
            PurePosixPath(entry).parts[0] in ("VENDOR", "ODM")
            and entry.endswith(".rc")
            and not infos[entry].is_dir()
        ):
            check_vendor_init_triggers(
                init_actions(read_small(archive, infos[entry]).decode("utf-8", errors="strict")),
                contexts,
                (platform_policy, vendor_policy, system_ext_policy),
                f"{entry}: ",
            )
    check_adbd_launch_policy(
        contexts,
        (platform_policy, vendor_policy, system_ext_policy)
        + tuple(read_small(archive, infos[name]) for name in APP_POLICY_CIL if name in infos),
    )
    check_lmkd_gpu_policy(
        contexts, (platform_policy, vendor_policy, system_ext_policy), vendor_policy
    )
    check_venus_option_policy(contexts, (platform_policy, vendor_policy, system_ext_policy))
    check_audio_ring_policy(contexts, (platform_policy, vendor_policy, system_ext_policy))
    check_dexopt_filter_policy(contexts, (platform_policy, vendor_policy, system_ext_policy))
    app_policies = (platform_policy, vendor_policy, system_ext_policy) + tuple(
        read_small(archive, infos[name]) for name in APP_POLICY_CIL if name in infos
    )
    seapp_files = [
        (
            name,
            read_small(archive, infos[name], PLATFORM_POLICY_LIMIT).decode(
                "utf-8", errors="strict"
            ),
        )
        for name in SEAPP_CONTEXT_FILES
        if name in infos
    ]
    check_vsock_policy(
        contexts,
        app_policies,
        read_small(archive, infos["SYSTEM_EXT/etc/selinux/system_ext_file_contexts"]),
        build_variant,
        speech_profile,
    )
    check_speech_policy(
        app_policies, seapp_files, check_speech_app(archive, infos, speech_profile), speech_profile
    )


def media_codec_limit(codec: ET.Element, name: str) -> ET.Element:
    limits = [limit for limit in codec.findall("Limit") if limit.get("name") == name]
    if len(limits) != 1:
        fail(f"media_codecs_c2.xml: {codec.get('name')} needs exactly one {name} limit")
    return limits[0]


def check_media_codecs_c2(payload: bytes) -> None:
    """The software VP9 decoder must be allowed 3840x2160."""
    try:
        root = ET.fromstring(payload)
    except ET.ParseError as error:
        fail(f"media_codecs_c2.xml is not well-formed: {error}")
    decoders = {codec.get("name"): codec for codec in root.findall("./Decoders/MediaCodec")}
    codec = decoders.get("c2.android.vp9.decoder")
    if codec is None or codec.get("update") != "true":
        fail("media_codecs_c2.xml does not update c2.android.vp9.decoder")

    def upper(limit: ET.Element) -> int:
        return int(limit.get("range", "0-0").split("-")[1])

    vp9 = decoders["c2.android.vp9.decoder"]
    width, height = (
        int(side) for side in media_codec_limit(vp9, "size").get("max", "0x0").split("x")
    )
    if width < MEDIA_C2_SIZE[0] or height < MEDIA_C2_SIZE[1]:
        fail(f"media_codecs_c2.xml limits the VP9 decoder to {width}x{height}, below 3840x2160")
    vp9_blocks = upper(media_codec_limit(vp9, "block-count"))
    if vp9_blocks < MEDIA_C2_VP9_BLOCK_COUNT:
        fail(
            f"media_codecs_c2.xml allows the VP9 decoder {vp9_blocks} blocks, below "
            f"{MEDIA_C2_VP9_BLOCK_COUNT} for 3840x2160"
        )


@functools.lru_cache(maxsize=64)
def _cil_attribute_members(policy: bytes, attribute: str) -> frozenset[str]:
    pattern = re.compile(
        rb"^\(typeattributeset " + re.escape(attribute.encode()) + rb" \(([^)]*)\)\)$",
        re.MULTILINE,
    )
    return frozenset(
        CIL_PLATFORM_VERSION_SUFFIX.sub("", name.decode())
        for match in pattern.finditer(policy)
        for name in match.group(1).split()
    )


def cil_attribute_members(policy: bytes, attribute: str) -> set[str]:
    """Types of a CIL attribute, platform version suffixes removed. A policy is scanned once for an
    attribute; each call returns a set of its own."""
    return set(_cil_attribute_members(policy, attribute))


def check_property_writers(
    platform_policy: bytes,
    vendor_policy: bytes,
    system_ext_policy: bytes,
    system_ext_contexts: str,
) -> None:
    """A core domain may set no vendor-owned property, and adbd reports its host.

    The first rule repeats the platform neverallow of private/property.te so a
    product rule that breaks it fails here and not only in the policy build.
    """
    core_domains = cil_attribute_members(platform_policy, "coredomain") - {"init"}
    vendor_properties = cil_attribute_members(
        vendor_policy, "vendor_property_type"
    ) | cil_attribute_members(system_ext_policy, "vendor_property_type")
    for label, policy in (("vendor", vendor_policy), ("system_ext", system_ext_policy)):
        for match in CIL_PROPERTY_SET_RULE.finditer(policy):
            source = CIL_PLATFORM_VERSION_SUFFIX.sub("", match.group(1).decode())
            target = CIL_PLATFORM_VERSION_SUFFIX.sub("", match.group(2).decode())
            if b"set" not in match.group(3).split():
                continue
            if source in core_domains and target in vendor_properties:
                fail(
                    f"{label} policy lets the core domain {source} set the vendor "
                    f"property type {target}; a core domain may set only a "
                    "system-owned property"
                )
    system_properties = cil_attribute_members(system_ext_policy, "system_property_type")
    if ADB_HOST_PROPERTY_TYPE not in system_properties:
        fail(f"system_ext policy does not define the system-owned {ADB_HOST_PROPERTY_TYPE}")
    allowed = False
    for match in CIL_PROPERTY_SET_RULE.finditer(system_ext_policy):
        if (
            match.group(1) == b"adbd"
            and match.group(2).decode() == ADB_HOST_PROPERTY_TYPE
            and b"set" in match.group(3).split()
        ):
            allowed = True
    if not allowed:
        fail(f"system_ext policy does not let adbd set {ADB_HOST_PROPERTY}")
    if not any(
        line.split()[:2] == [ADB_HOST_PROPERTY, f"u:object_r:{ADB_HOST_PROPERTY_TYPE}:s0"]
        for line in system_ext_contexts.splitlines()
        if line.strip() and not line.lstrip().startswith("#")
    ):
        fail(f"system_ext property contexts do not label {ADB_HOST_PROPERTY}")


def check_clearkey_memfd_policy(vendor_policy: bytes) -> None:
    """The ClearKey HAL may use the memfd files of application domains, not of isolated apps."""
    for match in CLEARKEY_MEMFD_RULE.finditer(vendor_policy):
        permissions = set(match.group(2).decode().split())
        if not CLEARKEY_MEMFD_PERMISSIONS <= permissions:
            continue
        target = match.group(1).decode()
        expression = re.search(
            rb"^\(typeattributeset "
            + re.escape(target.encode())
            + rb" \(and \(appdomain(?:_[0-9]+)? ?\) \(not \(([^)]*)\) ?\)\)\)$",
            vendor_policy,
            re.MULTILINE,
        )
        if expression is not None and "isolated_app_all" in {
            CIL_PLATFORM_VERSION_SUFFIX.sub("", name)
            for name in expression.group(1).decode().split()
        }:
            return
    fail(
        "vendor policy does not let the ClearKey DRM HAL read, write and map the memfd files "
        "of application domains other than isolated apps"
    )


def file_context_label(contexts: bytes, path: str) -> str | None:
    """The context of the last file_contexts line whose expression matches |path|."""
    label = None
    for line in contexts.decode("utf-8", errors="strict").splitlines():
        fields = line.split()
        if len(fields) < 2 or fields[0].startswith("#"):
            continue
        try:
            matched = re.fullmatch(fields[0], path)
        except re.error:
            continue
        if matched:
            label = fields[-1]
    return label


def check_network_setup_policy(vendor_policy: bytes, vendor_file_contexts: bytes) -> None:
    """The network setup tool runs in its own domain, not in init's."""
    if file_context_label(vendor_file_contexts, NET_SETUP_SERVICE[1]) != (
        "u:object_r:kernarium_net_setup_exec:s0"
    ):
        fail("vendor file contexts do not label /vendor/bin/kernarium_net_setup")
    if not NET_SETUP_TRANSITION.search(vendor_policy):
        fail("vendor policy does not move init into the network setup domain")


def check_no_odsign(rc_payload: str) -> None:
    """Init gets the odsign properties it waits for before it waits for them."""
    commands = init_actions(rc_payload).get(NO_ODSIGN_TRIGGER, [])
    for command in NO_ODSIGN_COMMANDS:
        if command not in commands:
            fail(f"{NO_ODSIGN_RC} does not run '{command}' on {NO_ODSIGN_TRIGGER}")


def check_prefetch(rc_payload: str, vendor_properties: dict[str, str]) -> None:
    """Boot readahead is on, replays at early-init and post-fs-data, and records nothing on /data."""
    if vendor_properties.get(PREFETCH_ENABLED) != "true":
        fail(f"the vendor properties do not set {PREFETCH_ENABLED}=true for boot readahead")
    services = init_services(rc_payload)
    for name in PREFETCH_SERVICES:
        service = services.get(name)
        if service is None or service[0] != "/system/bin/prefetch":
            fail(f"{PREFETCH_RC} does not declare the {name} service at /system/bin/prefetch")
        for option in ("oneshot", "disabled"):
            if option not in service[1]:
                fail(f"{PREFETCH_RC} does not declare {name} as {option}")
    for line in rc_payload.splitlines():
        fields = line.split()
        if fields[:1] == ["service"] and fields[2:4] == ["/system/bin/prefetch", "record"]:
            text = " ".join(fields)
            if (
                "--include-mount-prefix /apex" not in text
                and "--exclude-mount-prefix /data" not in text
            ):
                fail(f"{PREFETCH_RC}: {fields[1]} records the pages of /data")
    actions = init_actions(rc_payload)
    for trigger, commands in PREFETCH_ACTIONS.items():
        for command in commands:
            if command not in actions.get(trigger, []):
                fail(f"{PREFETCH_RC} does not run '{command}' on {trigger}")


def check_reclaim_boot_apps(rc_payload: str, script: bytes) -> None:
    """The reclaim script runs once after boot, kills only cached processes of the reviewed list."""
    name, executable = RECLAIM_SERVICE
    service = init_services(rc_payload).get(name)
    if service is None or service[0] != executable:
        fail(f"system_ext init policy does not declare the {name} service at {executable}")
    for option in ("oneshot", "disabled"):
        if option not in service[1]:
            fail(f"system_ext init policy does not declare {name} as {option}")
    actions = init_actions(rc_payload)
    for trigger, commands in actions.items():
        if f"start {name}" in commands and trigger != RECLAIM_TRIGGER:
            fail(f"system_ext init policy starts {name} under '{trigger}'")
    if f"start {name}" not in actions.get(RECLAIM_TRIGGER, []):
        fail(f"system_ext init policy does not start {name} when boot completes")
    now = init_services(rc_payload).get(RECLAIM_NOW_SERVICE)
    if now is None or not re.search(
        rf"^service {RECLAIM_NOW_SERVICE} {re.escape(executable)} now$", rc_payload, re.MULTILINE
    ):
        fail(
            f"system_ext init policy does not declare the {RECLAIM_NOW_SERVICE} service as {executable} now"
        )
    for option in ("oneshot", "disabled"):
        if option not in now[1]:
            fail(f"system_ext init policy does not declare {RECLAIM_NOW_SERVICE} as {option}")
    for trigger, commands in actions.items():
        if f"start {RECLAIM_NOW_SERVICE}" in commands and trigger != RECLAIM_NOW_TRIGGER:
            fail(f"system_ext init policy starts {RECLAIM_NOW_SERVICE} under '{trigger}'")
    if f"start {RECLAIM_NOW_SERVICE}" not in actions.get(RECLAIM_NOW_TRIGGER, []):
        fail(
            f"system_ext init policy does not start {RECLAIM_NOW_SERVICE} when {RECLAIM_NOW_PROPERTY} changes"
        )
    text = script.decode("utf-8", errors="strict")
    code = "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))
    for token in RECLAIM_SCRIPT_REQUIRED:
        if token not in code:
            fail(f"{executable} does not contain '{token}'")
    for token in RECLAIM_SCRIPT_FORBIDDEN:
        if token in code.replace(RECLAIM_SETTLE, "").replace(RECLAIM_INTERVAL, "").replace(
            RECLAIM_AGE, ""
        ):
            fail(
                f"{executable} contains '{token}': it may only kill the cached processes of "
                "the reviewed list, which keeps alarms, jobs and bindings"
            )
    kills = code.count(RECLAIM_KILL)
    if kills != 1:
        fail(f"{executable} holds the reviewed kill {kills} times, not once")
    other = RECLAIM_OTHER_KILL.search(code.replace(RECLAIM_KILL, "").replace(RECLAIM_SETTLE, ""))
    if other is not None:
        fail(
            f"{executable} contains '{other.group(0)}': it may only kill the cached processes of "
            "the reviewed list, with the one reviewed command"
        )
    listed = RECLAIM_LIST.search(text)
    if listed is None:
        fail(f"{executable} has no reclaim_list block")
    entries = tuple(
        (fields[0], tuple(fields[1:]))
        for fields in (line.split() for line in listed.group(1).splitlines())
        if fields
    )
    if entries != RECLAIM_APPS:
        fail(
            f"{executable} lists {entries}, not the reviewed packages {RECLAIM_APPS}: "
            "a change to the list is a reviewed change to this verifier too"
        )
    assignments = len(RECLAIM_LIST_ASSIGNMENT.findall(code))
    if assignments != 1:
        fail(
            f"{executable} assigns reclaim_list {assignments} times, not once: the list is the reviewed block"
        )


def check_reclaim_boot_apps_policy(
    system_ext_policy: bytes, system_ext_file_contexts: bytes, system_ext_property_contexts: str
) -> None:
    """The reclaim script runs in its own core domain and may only use the activity manager; the
    property that runs it at once is system-owned."""
    domain = RECLAIM_SERVICE[0]
    if file_context_label(system_ext_file_contexts, RECLAIM_SERVICE[1]) != (
        f"u:object_r:{domain}_exec:s0"
    ):
        fail(f"system_ext file contexts do not label {RECLAIM_SERVICE[1]}")
    if not RECLAIM_TRANSITION.search(system_ext_policy):
        fail("system_ext policy does not move init into the reclaim domain")

    def has(source: str, target: str, object_class: bytes, permission: bytes) -> bool:
        return any(
            CIL_PLATFORM_VERSION_SUFFIX.sub("", match.group(1).decode()) == source
            and CIL_PLATFORM_VERSION_SUFFIX.sub("", match.group(2).decode()) == target
            and match.group(3) == object_class
            and permission in match.group(4).split()
            for match in CIL_ALLOW_RULE.finditer(system_ext_policy)
        )

    for source, target, object_class, permission, why in (
        (
            domain,
            "activity_service",
            b"service_manager",
            b"find",
            "dumpsys and cmd find the activity manager",
        ),
        (
            domain,
            "system_server",
            b"binder",
            b"transfer",
            "cmd hands the activity manager the receiver of its result",
        ),
        ("system_server", domain, b"binder", b"call", "cmd waits for the receiver of its result"),
        (
            "system_server",
            domain,
            b"fd",
            b"use",
            "the activity manager writes to the descriptors the tools pass",
        ),
        (
            "system_server",
            domain,
            b"fifo_file",
            b"write",
            "dumpsys reads the process list from a pipe",
        ),
    ):
        if not has(source, target, object_class, permission):
            fail(
                f"system_ext policy does not allow {source} {target} {object_class.decode()} "
                f"{permission.decode()}: {why}"
            )
    if RECLAIM_NOW_PROPERTY_TYPE not in cil_attribute_members(
        system_ext_policy, "system_property_type"
    ):
        fail(f"system_ext policy does not define the system-owned {RECLAIM_NOW_PROPERTY_TYPE}")
    if not any(
        line.split()[:2] == [RECLAIM_NOW_PROPERTY, f"u:object_r:{RECLAIM_NOW_PROPERTY_TYPE}:s0"]
        for line in system_ext_property_contexts.splitlines()
        if line.strip() and not line.lstrip().startswith("#")
    ):
        fail(f"system_ext property contexts do not label {RECLAIM_NOW_PROPERTY}")


def check_time_zone(rc_payload: str, script: bytes) -> None:
    """The script that applies the host's time zone runs once after boot and never writes a setting."""
    name, executable = TIME_ZONE_SERVICE
    service = init_services(rc_payload).get(name)
    if service is None or service[0] != executable:
        fail(f"system_ext init policy does not declare the {name} service at {executable}")
    for option in ("oneshot", "disabled"):
        if option not in service[1]:
            fail(f"system_ext init policy does not declare {name} as {option}")
    actions = init_actions(rc_payload)
    for trigger, commands in actions.items():
        if f"start {name}" in commands and trigger != TIME_ZONE_TRIGGER:
            fail(f"system_ext init policy starts {name} under '{trigger}'")
    if f"start {name}" not in actions.get(TIME_ZONE_TRIGGER, []):
        fail(f"system_ext init policy does not start {name} when boot completes")
    code = "\n".join(
        line
        for line in script.decode("utf-8", errors="strict").splitlines()
        if not line.lstrip().startswith("#")
    )
    for token in TIME_ZONE_SCRIPT_REQUIRED:
        if token not in code:
            fail(f"{executable} does not contain '{token}'")
    for token in TIME_ZONE_SCRIPT_FORBIDDEN:
        if token in code:
            fail(
                f"{executable} contains '{token}': it may only read the user's automatic time "
                "zone setting and set the zone through the platform's setter"
            )


def check_time_zone_policy(
    system_ext_policy: bytes, system_ext_file_contexts: bytes, system_ext_property_contexts: str
) -> None:
    """The script runs in its own core domain, uses only the settings and alarm services, sets only its marker."""
    domain = TIME_ZONE_SERVICE[0]
    if file_context_label(system_ext_file_contexts, TIME_ZONE_SERVICE[1]) != (
        f"u:object_r:{domain}_exec:s0"
    ):
        fail(f"system_ext file contexts do not label {TIME_ZONE_SERVICE[1]}")
    if not TIME_ZONE_TRANSITION.search(system_ext_policy):
        fail("system_ext policy does not move init into the time zone domain")

    def has(source: str, target: str, object_class: bytes, permission: bytes) -> bool:
        return any(
            CIL_PLATFORM_VERSION_SUFFIX.sub("", match.group(1).decode()) == source
            and CIL_PLATFORM_VERSION_SUFFIX.sub("", match.group(2).decode()) == target
            and match.group(3) == object_class
            and permission in match.group(4).split()
            for match in CIL_ALLOW_RULE.finditer(system_ext_policy)
        )

    for source, target, object_class, permission, why in (
        (
            domain,
            "settings_service",
            b"service_manager",
            b"find",
            "cmd finds the settings service to read the automatic time zone setting",
        ),
        (
            domain,
            "alarm_service",
            b"service_manager",
            b"find",
            "cmd finds the alarm service, the platform's time zone setter",
        ),
        (
            domain,
            "system_server",
            b"binder",
            b"transfer",
            "cmd hands both services the receiver of its result",
        ),
        ("system_server", domain, b"binder", b"call", "cmd waits for the receiver of its result"),
        (
            "system_server",
            domain,
            b"fd",
            b"use",
            "the services write to the descriptors cmd passes",
        ),
        (
            "system_server",
            domain,
            b"fifo_file",
            b"write",
            "the settings service writes the setting it reads to a pipe",
        ),
    ):
        if not has(source, target, object_class, permission):
            fail(
                f"system_ext policy does not allow {source} {target} {object_class.decode()} "
                f"{permission.decode()}: {why}"
            )
    if TIME_ZONE_MARKER_TYPE not in cil_attribute_members(
        system_ext_policy, "system_property_type"
    ):
        fail(f"system_ext policy does not define the system-owned {TIME_ZONE_MARKER_TYPE}")
    settable = {
        CIL_PLATFORM_VERSION_SUFFIX.sub("", match.group(2).decode())
        for match in CIL_PROPERTY_SET_RULE.finditer(system_ext_policy)
        if CIL_PLATFORM_VERSION_SUFFIX.sub("", match.group(1).decode()) == domain
        and b"set" in match.group(3).split()
    }
    if TIME_ZONE_MARKER_TYPE not in settable:
        fail(f"system_ext policy does not let the time zone domain set {TIME_ZONE_MARKER}")
    if settable != {TIME_ZONE_MARKER_TYPE}:
        fail(
            f"system_ext policy lets the time zone domain set {sorted(settable)}, not only its "
            f"own marker {TIME_ZONE_MARKER_TYPE}: system_server writes persist.sys.timezone"
        )
    if not any(
        line.split()[:2] == [TIME_ZONE_MARKER, f"u:object_r:{TIME_ZONE_MARKER_TYPE}:s0"]
        for line in system_ext_property_contexts.splitlines()
        if line.strip() and not line.lstrip().startswith("#")
    ):
        fail(f"system_ext property contexts do not label {TIME_ZONE_MARKER}")


def check_settings_default(
    script_spec: SettingsDefaultScript, rc_payload: str, script: bytes
) -> None:
    """A script that moves an older guest to a product default runs once after boot, and does only that."""
    name, executable = script_spec.service, script_spec.executable
    service = init_services(rc_payload).get(name)
    if service is None or service[0] != executable:
        fail(f"system_ext init policy does not declare the {name} service at {executable}")
    for option in ("oneshot", "disabled"):
        if option not in service[1]:
            fail(f"system_ext init policy does not declare {name} as {option}")
    actions = init_actions(rc_payload)
    for trigger, commands in actions.items():
        if f"start {name}" in commands and trigger != KEYBOARD_DEFAULT_TRIGGER:
            fail(f"system_ext init policy starts {name} under '{trigger}'")
    if f"start {name}" not in actions.get(KEYBOARD_DEFAULT_TRIGGER, []):
        fail(f"system_ext init policy does not start {name} when boot completes")
    code = "\n".join(
        line
        for line in script.decode("utf-8", errors="strict").splitlines()
        if not line.lstrip().startswith("#")
    )
    for token in script_spec.required:
        if token not in code:
            fail(f"{executable} does not contain '{token}'")
    for token in script_spec.forbidden:
        if token in code:
            fail(f"{executable} contains '{token}': it may only {script_spec.allowed}")


def check_settings_default_policy(
    script_spec: SettingsDefaultScript,
    system_ext_policy: bytes,
    system_ext_file_contexts: bytes,
    system_ext_property_contexts: str,
) -> None:
    """The script runs in its own core domain, uses only the settings service, sets only its marker."""
    domain, label = script_spec.service, script_spec.label
    if file_context_label(system_ext_file_contexts, script_spec.executable) != (
        f"u:object_r:{domain}_exec:s0"
    ):
        fail(f"system_ext file contexts do not label {script_spec.executable}")
    if not script_spec.transition.search(system_ext_policy):
        fail(f"system_ext policy does not move init into the {label} domain")

    def has(source: str, target: str, object_class: bytes, permission: bytes) -> bool:
        return any(
            CIL_PLATFORM_VERSION_SUFFIX.sub("", match.group(1).decode()) == source
            and CIL_PLATFORM_VERSION_SUFFIX.sub("", match.group(2).decode()) == target
            and match.group(3) == object_class
            and permission in match.group(4).split()
            for match in CIL_ALLOW_RULE.finditer(system_ext_policy)
        )

    for source, target, object_class, permission, why in (
        (
            domain,
            "settings_service",
            b"service_manager",
            b"find",
            "cmd finds the settings service to read and write the setting",
        ),
        (
            domain,
            "system_server",
            b"binder",
            b"transfer",
            "cmd hands the service the receiver of its result",
        ),
        ("system_server", domain, b"binder", b"call", "cmd waits for the receiver of its result"),
        (
            "system_server",
            domain,
            b"fd",
            b"use",
            "the service writes to the descriptors cmd passes",
        ),
        (
            "system_server",
            domain,
            b"fifo_file",
            b"write",
            "the settings service writes the setting it reads to a pipe",
        ),
    ):
        if not has(source, target, object_class, permission):
            fail(
                f"system_ext policy does not allow {source} {target} {object_class.decode()} "
                f"{permission.decode()}: {why}"
            )
    marker, marker_type = script_spec.marker, script_spec.marker_type
    if marker_type not in cil_attribute_members(system_ext_policy, "system_property_type"):
        fail(f"system_ext policy does not define the system-owned {marker_type}")
    settable = {
        CIL_PLATFORM_VERSION_SUFFIX.sub("", match.group(2).decode())
        for match in CIL_PROPERTY_SET_RULE.finditer(system_ext_policy)
        if CIL_PLATFORM_VERSION_SUFFIX.sub("", match.group(1).decode()) == domain
        and b"set" in match.group(3).split()
    }
    if marker_type not in settable:
        fail(f"system_ext policy does not let the {label} domain set {marker}")
    if settable != {marker_type}:
        fail(
            f"system_ext policy lets the {label} domain set {sorted(settable)}, not only "
            f"its own marker {marker_type}"
        )
    if not any(
        line.split()[:2] == [marker, f"u:object_r:{marker_type}:s0"]
        for line in system_ext_property_contexts.splitlines()
        if line.strip() and not line.lstrip().startswith("#")
    ):
        fail(f"system_ext property contexts do not label {marker}")


def check_apps_command(wrapper: bytes, jar: bytes, packaged: set[str]) -> None:
    check_shell_java_tool(
        wrapper, jar, packaged, APPS_COMMAND, APPS_JAR, APPS_CLASS, APPS_WRAPPER_REQUIRED
    )


def filesystem_config_modes(config: str, path: str) -> list[int]:
    """The modes that a target-files filesystem config gives {path} (as installed, with no leading slash): one for each of
    its lines `path uid gid mode [capabilities=...]` that names it."""
    modes = []
    for line in config.splitlines():
        fields = line.split()
        if len(fields) >= 4 and fields[0] == path:
            try:
                modes.append(int(fields[3], 8))
            except ValueError:
                fail(
                    f"{SYSTEM_EXT_FILESYSTEM_CONFIG} gives {path} the mode {fields[3]}, which is not octal"
                )
    return modes


def check_media_command(wrapper: bytes, jar: bytes, packaged: set[str], config: str) -> None:
    """The media reader's wrapper and jar (see check_shell_java_tool), and the wrapper's mode in the image: the adb
    shell user is neither the owner nor in the group of a file in system_ext, so it can start the command only if
    everyone may read and run it, and the image takes that mode from the partition's filesystem config ({config},
    its text), where the build gives an installed command 755 whatever the staged file's mode is."""
    check_shell_java_tool(
        wrapper, jar, packaged, MEDIA_COMMAND, MEDIA_JAR, MEDIA_CLASS, MEDIA_WRAPPER_REQUIRED
    )
    modes = filesystem_config_modes(config, MEDIA_FILESYSTEM_PATH)
    if not modes:
        fail(
            f"{SYSTEM_EXT_FILESYSTEM_CONFIG} has no line for {MEDIA_FILESYSTEM_PATH}: the adb shell user could not run it"
        )
    for mode in modes:
        permissions = stat.S_IMODE(mode)
        if permissions & 0o005 != 0o005:
            fail(
                f"/system_ext/bin/{MEDIA_COMMAND} is mode {permissions:o} in {SYSTEM_EXT_FILESYSTEM_CONFIG}: "
                "the adb shell user could not run it"
            )


def check_shell_java_tool(
    wrapper: bytes,
    jar: bytes,
    packaged: set[str],
    command: str,
    jar_path: str,
    main_class: str,
    wrapper_required: tuple[str, ...],
) -> None:
    """The shell command is a wrapper script that starts the Java tool's class from its jar, and
    the image carries the tool's code: in the jar, or preoptimized beside it."""
    text = "\n".join(
        line
        for line in wrapper.decode("utf-8", errors="strict").splitlines()
        if not line.lstrip().startswith("#") or line.startswith("#!")
    )
    for token in wrapper_required:
        if token not in text:
            fail(f"/system_ext/bin/{command} does not contain '{token}'")
    try:
        with zipfile.ZipFile(io.BytesIO(jar)) as archive:
            names = archive.namelist()
            dex = archive.read("classes.dex") if "classes.dex" in names else None
    except (zipfile.BadZipFile, OSError, zlib.error) as problem:
        fail(f"{jar_path} is not a readable jar: {problem}")
    if dex is not None:
        if b"L" + main_class.replace(".", "/").encode() + b";" not in dex:
            fail(f"{jar_path} holds code without the class {main_class}")
        return
    # Dexpreopting may strip the code from the jar into the odex and vdex beside it: one such pair
    # must be packaged, or there is no code to start.
    stem = PurePosixPath(jar_path)
    for isa in sorted(APP_ISAS):
        pair = [f"{stem.parent}/oat/{isa}/{stem.stem}.{suffix}" for suffix in ("odex", "vdex")]
        if all(name in packaged for name in pair):
            return
    fail(
        f"{jar_path} has no classes.dex and no preoptimized odex and vdex of it is packaged "
        f"(framework/oat/<isa>/{stem.stem}.odex and .vdex): the command {command} has no code"
    )


# The icon renderer (overlay/app_icons): the application that draws the launcher applications' icons for
# kernarium_apps, so that no icon is drawn in the adb shell user's process. It is an ordinary application: in
# app/ and not priv-app/, signed with the default key and not a platform one (so its seinfo is default and it
# runs in untrusted_app), no sharedUserId, no permission asked, no activity, receiver or launcher entry, no
# backup, direct-boot aware, and in the manifest one provider that only the holders of
# ACCESS_CONTENT_PROVIDERS_EXTERNALLY (the shell user and the system) may use and one service that runs in an
# isolated process and is not exported. The product gives it no SELinux rule of its own: its package selects
# no seapp_contexts entry, and the platform's own entries put its two processes in an untrusted_app domain and
# isolated_app. usesNonSdkApi lets the isolated process add the application's resource files the way the framework does.
ICONS_PACKAGE = "com.kernarium.icons"
ICONS_APK = "SYSTEM_EXT/app/KernariumIcons/KernariumIcons.apk"
ICONS_APK_NAME = "KernariumIcons.apk"
ICONS_PERMISSION = "android.permission.ACCESS_CONTENT_PROVIDERS_EXTERNALLY"
APKCERTS = "META/apkcerts.txt"
# The keys an application is signed with when the build gives it no certificate of its own, before and after release signing.
DEFAULT_APP_KEYS = frozenset({"testkey", "releasekey"})
ORDINARY_APP_DOMAIN = re.compile(r"untrusted_app(_\d+)?")
ICONS_ABSENT_ATTRIBUTES = {
    "manifest": ("sharedUserId", "sharedUserLabel"),
    "application": (
        "debuggable",
        "persistent",
        "process",
        "sharedUserId",
        "testOnly",
        "backupAgent",
        "usesCleartextTraffic",
    ),
    "provider": (
        "readPermission",
        "writePermission",
        "grantUriPermissions",
        "multiprocess",
        "process",
        "enabled",
        "isolatedProcess",
    ),
    "service": (
        "permission",
        "process",
        "enabled",
        "externalService",
        "foregroundServiceType",
        "useAppZygote",
    ),
}


def manifest_tree(manifest: bytes) -> list[tuple[int, str, dict[str, str | int | bool | None]]]:
    """Every element of a compiled manifest in document order, as manifest_elements gives them, each
    after its depth (the root element's is 0)."""
    if len(manifest) < 8 or struct.unpack_from("<HH", manifest, 0)[0] != 0x0003:
        raise ValueError("not a compiled XML file")
    strings: list[str] = []
    elements: list[tuple[int, str, dict[str, str | int | bool | None]]] = []
    depth = 0
    offset = struct.unpack_from("<H", manifest, 2)[0]
    while offset + 8 <= len(manifest):
        kind, header, size = struct.unpack_from("<HHI", manifest, offset)
        if size < 8 or offset + size > len(manifest):
            raise ValueError("truncated compiled XML chunk")
        if kind == AXML_STRING_POOL:
            strings = axml_strings(manifest, offset)
        elif kind == AXML_END_ELEMENT:
            depth -= 1
            if depth < 0:
                raise ValueError("an element ends that never started")
        elif kind == AXML_START_ELEMENT:
            body = offset + header
            element = struct.unpack_from("<I", manifest, body + 4)[0]
            if element >= len(strings):
                raise ValueError("an element name outside the string pool")
            attribute_start, attribute_size, count = struct.unpack_from("<HHH", manifest, body + 8)
            attributes: dict[str, str | int | bool | None] = {}
            for index in range(count):
                position = body + attribute_start + index * attribute_size
                name, _, _, data_type, data = struct.unpack_from("<IIHxBI", manifest, position + 4)
                if name >= len(strings):
                    raise ValueError("an attribute name outside the string pool")
                if data_type == AXML_STRING_TYPE:
                    if data >= len(strings):
                        raise ValueError("an attribute value outside the string pool")
                    attributes[strings[name]] = strings[data]
                elif data_type in AXML_INTEGER_TYPES:
                    attributes[strings[name]] = data
                elif data_type == AXML_BOOLEAN_TYPE:
                    attributes[strings[name]] = data != 0
                else:
                    attributes[strings[name]] = None
            elements.append((depth, strings[element], attributes))
            depth += 1
        offset += size
    return elements


def manifest_nodes(manifest: bytes, *, nested: bool = False):
    """Compiled manifest elements in document order with their paths and typed attributes."""
    if len(manifest) < 8 or struct.unpack_from("<HH", manifest, 0)[0] != 0x0003:
        raise ValueError("not a compiled XML file")
    strings: list[str] = []
    path: list[str] = []
    offset = struct.unpack_from("<H", manifest, 2)[0]
    while offset + 8 <= len(manifest):
        kind, header, size = struct.unpack_from("<HHI", manifest, offset)
        if size < 8 or offset + size > len(manifest):
            raise ValueError("truncated compiled XML chunk")
        if kind == AXML_STRING_POOL:
            strings = axml_strings(manifest, offset)
        elif kind == AXML_START_ELEMENT:
            body = offset + header
            element = struct.unpack_from("<I", manifest, body + 4)[0]
            if element >= len(strings):
                raise ValueError("an element name outside the string pool")
            attribute_start, attribute_size, count = struct.unpack_from("<HHH", manifest, body + 8)
            attributes: dict[str, str | int | bool | None] = {}
            for index in range(count):
                position = body + attribute_start + index * attribute_size
                name, _, _, data_type, data = struct.unpack_from("<IIHxBI", manifest, position + 4)
                if name >= len(strings):
                    raise ValueError("an attribute name outside the string pool")
                if data_type == AXML_STRING_TYPE:
                    if data >= len(strings):
                        raise ValueError("an attribute value outside the string pool")
                    attributes[strings[name]] = strings[data]
                elif data_type in AXML_INTEGER_TYPES or (nested and data_type == 0x01):
                    attributes[strings[name]] = data
                elif data_type == AXML_BOOLEAN_TYPE:
                    attributes[strings[name]] = data != 0
                else:
                    attributes[strings[name]] = None
            if nested:
                path.append(strings[element])
            yield tuple(path) if nested else (strings[element],), attributes
        elif nested and kind == AXML_END_ELEMENT:
            element = struct.unpack_from("<I", manifest, offset + header + 4)[0]
            if not path or strings[element] != path.pop():
                raise ValueError("mismatched compiled XML end element")
        offset += size
    if path:
        raise ValueError("unclosed compiled XML element")


def manifest_elements(manifest: bytes) -> list[tuple[str, dict[str, str | int | bool | None]]]:
    """Every element of a compiled manifest in document order, with its attributes by name."""
    return [(path[-1], attributes) for path, attributes in manifest_nodes(manifest)]


def check_speech_app(
    archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo], speech_profile: bool
) -> int:
    try:
        package = read_small(archive, infos[SPEECH_APK], 4 << 20)
        with zipfile.ZipFile(io.BytesIO(package)) as apk:
            compiled = apk.read("AndroidManifest.xml")
            nodes = list(manifest_nodes(compiled, nested=True))
            target_sdk = manifest_target_sdk(compiled)
    except (KeyError, OSError, ValueError, struct.error, IndexError, zipfile.BadZipFile) as problem:
        fail(f"{SPEECH_APK} has no readable manifest: {problem}")

    def required(path: str) -> dict[str, str | int | bool | None]:
        matches = [attributes for node, attributes in nodes if node == tuple(path.split("/"))]
        if len(matches) != 1:
            fail(f"{SPEECH_APK}: expected one {path} element")
        return matches[0]

    manifest = required("manifest")
    application = required("manifest/application")
    service = required("manifest/application/service")
    intent = "manifest/application/service/intent-filter"
    metadata = required("manifest/application/service/meta-data")
    query_target = required("manifest/queries/package")
    query_action = required("manifest/queries/intent/action")
    if manifest.get("package") != SPEECH_PACKAGE or "sharedUserId" in manifest:
        fail(f"{SPEECH_APK}: expected package {SPEECH_PACKAGE} with its own UID")
    if (
        application.get("allowBackup") is not False
        or application.get("directBootAware") is not True
    ):
        fail(f"{SPEECH_APK}: expected Direct Boot with backups disabled")
    if application.get("label") != "iOS voices":
        fail(f"{SPEECH_APK}: expected the iOS voices application label")
    if any(attributes.get("enabled", True) is not True for attributes in (application, service)):
        fail(f"{SPEECH_APK}: expected the speech service to be enabled")
    if (
        manifest_component_class(SPEECH_PACKAGE, service.get("name"))
        != f"{SPEECH_PACKAGE}.SpeechService"
        or service.get("exported") is not True
        or service.get("directBootAware") is not True
    ):
        fail(f"{SPEECH_APK}: expected the exported Direct Boot speech service")
    for attributes in (application, service):
        for key in (
            "permission",
            "process",
            "isolatedProcess",
            "externalService",
            "useAppZygote",
            "backupAgent",
            "testOnly",
            "persistent",
        ):
            if key in attributes:
                fail(f"{SPEECH_APK}: unexpected {key} attribute")
    if (
        required(intent).get("priority") != 0xFFFFFFFF
        or required(f"{intent}/action").get("name") != "android.intent.action.TTS_SERVICE"
        or required(f"{intent}/category").get("name") != "android.intent.category.DEFAULT"
        or metadata.get("name") != "android.speech.tts"
        or type(metadata.get("resource")) is not int
        or not metadata["resource"]
    ):
        fail(f"{SPEECH_APK}: expected the speech-engine intent filter and metadata")
    if (
        query_target.get("name") != "com.reecedunn.espeak"
        or query_action.get("name") != "android.intent.action.TTS_SERVICE"
    ):
        fail(f"{SPEECH_APK}: expected the eSpeak NG package and TTS visibility queries")
    page_path = ("manifest", "application", "activity")
    for path, _ in nodes:
        if (
            path[-1]
            in (
                *PERMISSION_REQUEST_ELEMENTS,
                "permission",
                "activity-alias",
                "receiver",
                "provider",
            )
            or path[-1] == "activity"
            and not (speech_profile and path == page_path)
        ):
            fail(f"{SPEECH_APK}: unexpected {path[-1]} element")
    if speech_profile:
        check_speech_page(
            package, nodes, required("manifest/application/activity"), metadata["resource"]
        )
    certificates = []
    for line in read_small(archive, infos[APKCERTS]).decode("utf-8", errors="strict").splitlines():
        fields = dict(re.findall(r'(\w+)="([^"]*)"', line))
        if fields.get("name") == "KernariumSpeech.apk":
            certificates.append(fields)
    if (
        len(certificates) != 1
        or certificates[0].get("partition") != "system_ext"
        or PurePosixPath(certificates[0].get("certificate", "")).name != "platform.x509.pem"
    ):
        fail(f"{SPEECH_APK}: expected the system_ext platform certificate")
    if target_sdk is None or target_sdk < 1:
        fail(f"{SPEECH_APK}: expected an integer target SDK for seapp lookup")
    return target_sdk


def check_speech_page(package: bytes, nodes: list, page: dict, metadata_resource: int) -> None:
    """The engine's read-only description page, and the speech-engine metadata that names it."""
    if (
        manifest_component_class(SPEECH_PACKAGE, page.get("name")) != SPEECH_PAGE
        or page.get("exported") is not True
        or page.get("directBootAware") is not True
        or page.get("enabled", True) is not True
    ):
        fail(f"{SPEECH_APK}: expected the exported Direct Boot page {SPEECH_PAGE}")
    # A label of its own would replace the application label as the title.
    for key in ("permission", "process", "label"):
        if key in page:
            fail(f"{SPEECH_APK}: unexpected {key} attribute on the engine page")
    for path, _ in nodes:
        if len(path) > 3 and path[:3] == ("manifest", "application", "activity"):
            fail(f"{SPEECH_APK}: unexpected {path[-1]} element in the engine page")
    try:
        with zipfile.ZipFile(io.BytesIO(package)) as apk:
            member = resource_file(apk.read("resources.arsc"), metadata_resource, "xml")
            elements = list(manifest_nodes(apk.read(member), nested=True)) if member else []
    except (KeyError, OSError, ValueError, struct.error, IndexError, zipfile.BadZipFile) as problem:
        fail(f"{SPEECH_APK} has no readable speech-engine metadata: {problem}")
    # TtsEngines passes the name to Intent.setClassName, so it is the full class name.
    if [(path, attributes.get("settingsActivity")) for path, attributes in elements] != [
        (("tts-engine",), SPEECH_PAGE)
    ]:
        fail(
            f"{SPEECH_APK}: expected the speech-engine metadata to name {SPEECH_PAGE} as its settingsActivity"
        )


def seapp_entry_names(entry: dict[str, str], name: str) -> bool:
    """Whether an seapp_contexts entry's name field, a package or a prefix ending in * or :*, selects `name` (none selects all)."""
    wanted = entry.get("name")
    if wanted is None:
        return True
    if wanted.endswith("*"):
        return name.startswith(wanted[:-1])
    return wanted == name


def seapp_applies(
    entry: dict[str, str], seinfo: str, name: str, target_sdk: int
) -> tuple[int, int, int] | None:
    """How specifically an seapp_contexts entry applies to the process of an ordinary installed application (not
    privileged, not ephemeral, not started by run-as, not a system server, sdk sandbox or shared compute process) of this
    seinfo, package and target SDK, as the key of its precedence (seinfo stated, name stated, the highest
    minTargetSdkVersion), or None when a selector of the entry leaves it out."""
    if any(
        entry.get(key) not in (None, "false")
        for key in (
            "isSystemServer",
            "isEphemeralApp",
            "isPrivApp",
            "fromRunAs",
            "isIsolatedComputeApp",
            "isSdkSandboxNext",
            "isSdkSandboxAudit",
        )
    ):
        return None
    if entry.get("seinfo") not in (None, seinfo) or not seapp_entry_names(entry, name):
        return None
    minimum = int(entry.get("minTargetSdkVersion", "0"))
    if target_sdk < minimum or (
        "maxTargetSdkVersion" in entry and target_sdk > int(entry["maxTargetSdkVersion"])
    ):
        return None
    return (1 if "seinfo" in entry else 0, 1 if "name" in entry else 0, minimum)


def seapp_domain(
    entries: list[dict[str, str]], user: str, seinfo: str, name: str, target_sdk: int
) -> str | None:
    """The domain the platform picks for a process of this seapp user (_app or _isolated) of an application of this
    seinfo, package and target SDK: the applicable entry of highest precedence, the earlier one of equals."""
    best: tuple[tuple[int, int, int], dict[str, str]] | None = None
    for entry in entries:
        if entry.get("user") != user or "domain" not in entry:
            continue
        key = seapp_applies(entry, seinfo, name, target_sdk)
        if key is not None and (best is None or key > best[0]):
            best = (key, entry)
    return best[1]["domain"] if best else None


def seapp_app_domain(
    entries: list[dict[str, str]], seinfo: str, name: str, target_sdk: int
) -> str | None:
    """The domain of the process of an ordinary installed application (its own user id in the app range)."""
    return seapp_domain(entries, "_app", seinfo, name, target_sdk)


def seapp_isolated_domain(
    entries: list[dict[str, str]], seinfo: str, name: str, target_sdk: int
) -> str | None:
    """The domain of an isolated process of this application that does not share it with others."""
    return seapp_domain(entries, "_isolated", seinfo, name, target_sdk)


def manifest_component_class(package: str, name: object) -> str | None:
    """The class a manifest names for a component: a name that starts with a dot, or has none, is the package's."""
    if not isinstance(name, str) or not name:
        return None
    if name.startswith("."):
        return package + name
    return name if "." in name else f"{package}.{name}"


def check_icons_app(
    archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo], seapp_contexts: str
) -> None:
    """The icon renderer is the unprivileged, guarded application described above."""
    for entry in sorted(infos):
        parts = PurePosixPath(entry).parts
        if "KernariumIcons" in parts and "priv-app" in parts:
            fail(
                f"{entry}: the icon renderer is an ordinary application of app/, not a privileged one"
            )
    info = infos.get(ICONS_APK)
    if info is None:
        fail(f"{ICONS_APK} is missing: kernarium_apps has nothing to draw icons with")
    try:
        with zipfile.ZipFile(io.BytesIO(read_small(archive, info, 4 << 20))) as apk:
            elements = manifest_elements(apk.read("AndroidManifest.xml"))
    except (KeyError, OSError, ValueError, struct.error, IndexError, zipfile.BadZipFile) as problem:
        fail(f"{ICONS_APK} has no readable manifest: {problem}")
    names = [name for name, _ in elements]
    if names[:1] != ["manifest"]:
        fail(f"{ICONS_APK}: the manifest does not start with the manifest element")
    first = {name: attributes for name, attributes in reversed(elements)}
    if first["manifest"].get("package") != ICONS_PACKAGE:
        fail(f"{ICONS_APK} is the package {first['manifest'].get('package')}, not {ICONS_PACKAGE}")
    for kind in (
        *sorted(PERMISSION_REQUEST_ELEMENTS),
        "permission",
        "activity",
        "activity-alias",
        "receiver",
        "intent-filter",
        "uses-library",
        "uses-native-library",
        "meta-data",
        "grant-uri-permission",
        "path-permission",
    ):
        if kind in names:
            fail(
                f"{ICONS_APK} has {kind}: the renderer asks for no permission and has no activity, receiver, filter or launcher entry"
            )
    for kind, wanted in (("application", 1), ("provider", 1), ("service", 1)):
        if names.count(kind) != wanted:
            fail(f"{ICONS_APK} has {names.count(kind)} {kind} elements, not {wanted}")
    for kind, attributes in ICONS_ABSENT_ATTRIBUTES.items():
        for attribute in attributes:
            # By the key: a value that is a resource reference reads as no value, and is set all the same.
            if attribute in first[kind] and not (
                attribute == "enabled" and first[kind][attribute] is True
            ):
                fail(f"{ICONS_APK}: the {kind} sets {attribute}")
    application = first["application"]
    for attribute, value in (
        ("allowBackup", False),
        ("directBootAware", True),
        ("usesNonSdkApi", True),
    ):
        if application.get(attribute) is not value:
            fail(f"{ICONS_APK}: the application's {attribute} is not {str(value).lower()}")
    provider, service = first["provider"], first["service"]
    for attribute, value in (
        ("authorities", ICONS_PACKAGE),
        ("exported", True),
        ("permission", ICONS_PERMISSION),
        ("directBootAware", True),
    ):
        if provider.get(attribute) != value:
            fail(
                f"{ICONS_APK}: the provider's {attribute} is {provider.get(attribute)!r}, not {value!r}: it is open only "
                f"to the holders of {ICONS_PERMISSION}"
            )
    for attribute, value in (
        ("exported", False),
        ("isolatedProcess", True),
        ("directBootAware", True),
    ):
        if service.get(attribute) is not value:
            fail(
                f"{ICONS_APK}: the service's {attribute} is {service.get(attribute)!r}, not {value!r}: it runs in an isolated process and is not exported"
            )
    for kind, component, wanted in (
        ("provider", provider, "IconProvider"),
        ("service", service, "IconRenderService"),
    ):
        found = manifest_component_class(ICONS_PACKAGE, component.get("name"))
        if found != f"{ICONS_PACKAGE}.{wanted}":
            fail(f"{ICONS_APK}: the {kind} is {found}, not {ICONS_PACKAGE}.{wanted}")
    target = first.get("uses-sdk", {}).get("targetSdkVersion")
    if not isinstance(target, int) or isinstance(target, bool):
        fail(
            f"{ICONS_APK} has no integer targetSdkVersion: the domain of its process cannot be told"
        )
    if APKCERTS not in infos:
        fail(f"{APKCERTS} is missing: the key of the icon renderer cannot be checked")
    certificate = None
    for line in read_small(archive, infos[APKCERTS]).decode("utf-8", errors="strict").splitlines():
        fields = dict(re.findall(r'(\w+)="([^"]*)"', line))
        if fields.get("name") == ICONS_APK_NAME:
            certificate = fields
    if certificate is None:
        fail(f"{APKCERTS} has no line for {ICONS_APK_NAME}")
    key = PurePosixPath(certificate.get("certificate", "")).name.removesuffix(".x509.pem")
    if key not in DEFAULT_APP_KEYS or certificate.get("partition") != "system_ext":
        fail(
            f"{ICONS_APK_NAME} is signed with {certificate.get('certificate')!r} on {certificate.get('partition')!r}: the renderer "
            "takes the default key (never a platform key: its seinfo would be platform) and lives on system_ext"
        )
    entries = parse_seapp_contexts(seapp_contexts)
    for entry in entries:
        if "name" in entry and seapp_entry_names(entry, ICONS_PACKAGE) and entry["name"] != "":
            fail(
                f"seapp_contexts select {entry.get('domain')} for the icon renderer by name ({entry['name']}): it has no policy of its own"
            )
    domain = seapp_app_domain(entries, "default", ICONS_PACKAGE, target)
    if domain is None or ORDINARY_APP_DOMAIN.fullmatch(domain) is None:
        fail(
            f"seapp_contexts put the icon renderer's provider in {domain}, not an untrusted_app domain"
        )
    isolated = seapp_isolated_domain(entries, "default", ICONS_PACKAGE, target)
    if isolated != "isolated_app":
        fail(
            f"seapp_contexts put the icon renderer's isolated service in {isolated}, not isolated_app"
        )


# The host's keyboard and mouse are virtio-input devices that Android finds by vendor and product
# (overlay/input, the product makefile). The side-key keyboard (1af4:0002) carries Power, Volume Up
# and Down, Back and Home, and the Wakeup the host sends for a touch on a screen that is off, and its
# key layout holds those six keys alone: Android would otherwise
# give it Generic.kl, count it as a full keyboard that is always attached, and never hide its
# on-screen keyboard for a real one. The keyboard (0003) and the mouse (0004) are external, as a USB
# keyboard and mouse are, so that a key or a click wakes the screen; the absolute pointer (0005)
# follows the display's orientation and wakes it too. The three have no key layout or character map
# of their own: Android's keyboard layout choice belongs to the user.
INPUT_SIDE_KEY_LAYOUT = "VENDOR/usr/keylayout/Vendor_1af4_Product_0002.kl"
INPUT_SIDE_KEYS = {
    116: "POWER",
    143: "WAKEUP",
    115: "VOLUME_UP",
    114: "VOLUME_DOWN",
    158: "BACK",
    172: "HOME",
}
INPUT_DEVICE_CONFIGURATIONS = {
    "VENDOR/usr/idc/Vendor_1af4_Product_0003.idc": {"device.internal": "0"},
    "VENDOR/usr/idc/Vendor_1af4_Product_0004.idc": {"device.internal": "0"},
    "VENDOR/usr/idc/Vendor_1af4_Product_0005.idc": {
        "touch.orientationAware": "1",
        "touch.wake": "1",
    },
}
INPUT_HOST_DEVICE_LAYOUT = re.compile(
    r"^VENDOR/usr/(?:keylayout|keychars)/Vendor_1af4_Product_000[345](?:_Version_[0-9a-f]{4})?\.(?:kl|kcm)$"
)


def input_file_lines(payload: bytes, path: str) -> list[tuple[int, str]]:
    """The lines of an Android input configuration file that are not blank or comments."""
    try:
        text = payload.decode("utf-8", errors="strict")
    except UnicodeDecodeError as error:
        fail(f"{path} is not UTF-8: {error}")
    return [
        (number, line.strip())
        for number, line in enumerate(text.splitlines(), 1)
        if line.strip() and not line.lstrip().startswith("#")
    ]


def check_input_device_configuration(
    archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]
) -> None:
    keys: dict[int, str] = {}
    for number, line in input_file_lines(
        read_small(archive, infos[INPUT_SIDE_KEY_LAYOUT]), INPUT_SIDE_KEY_LAYOUT
    ):
        fields = line.split()
        if len(fields) != 3 or fields[0] != "key" or not fields[1].isdecimal():
            fail(
                f"{INPUT_SIDE_KEY_LAYOUT}:{number} must be a 'key <scan code> <label>' line: {line}"
            )
        if int(fields[1]) in keys:
            fail(f"{INPUT_SIDE_KEY_LAYOUT}:{number} maps scan code {fields[1]} twice")
        keys[int(fields[1])] = fields[2]
    if keys != INPUT_SIDE_KEYS:
        fail(
            f"{INPUT_SIDE_KEY_LAYOUT} must map the side keys alone ({INPUT_SIDE_KEYS}), so that "
            f"Android does not count the side-key keyboard as a full keyboard: {keys}"
        )
    for path, expected in INPUT_DEVICE_CONFIGURATIONS.items():
        found: dict[str, str] = {}
        for number, line in input_file_lines(read_small(archive, infos[path]), path):
            name, separator, value = line.partition("=")
            if not separator or not name.strip() or not value.strip():
                fail(f"{path}:{number} must be a 'name = value' line: {line}")
            if name.strip() in found:
                fail(f"{path}:{number} sets {name.strip()} twice")
            found[name.strip()] = value.strip()
        if found != expected:
            fail(f"{path} must set {expected} and nothing else: {found}")
    for name in sorted(infos):
        if INPUT_HOST_DEVICE_LAYOUT.match(name):
            fail(
                f"{name} gives a host input device a key layout or character map of its own: "
                "Android's keyboard layout choice is the user's"
            )


def check_policy_relaxations(policies: tuple[bytes, ...], build_variant: str) -> None:
    """The policy holds none of the LineageOS grants that Android's neverallow tests refuse.

    LineageOS serves an ext4 SD card and addon.d updates with rules that the
    platform build tolerates only because its fork relaxed the matching
    neverallows; the CTS carries AOSP's. This product has neither feature, and
    its tree restores the neverallows (the system/sepolicy route), so the rules
    are gone. This repeats the checks on the built policy.
    """
    mls_trusted = set()
    for policy in policies:
        mls_trusted |= cil_attribute_members(policy, "mlstrustedsubject")
    if "mediaprovider_app" in mls_trusted:
        fail(
            "policy makes mediaprovider_app an mlstrustedsubject; Android's neverallow "
            "tests refuse it to fork and to modify privapp_data_file"
        )
    groups: dict[str, set[str]] = {}
    for policy in policies:
        for match in CIL_ALLOW_RULE.finditer(policy):
            source, target, object_class, permissions = (
                CIL_PLATFORM_VERSION_SUFFIX.sub("", match.group(index).decode())
                for index in (1, 2, 3, 4)
            )
            perms = set(permissions.split())
            if source == "mediaprovider_app" and target == "privapp_data_file":
                fail("policy lets mediaprovider_app use privapp_data_file beyond the app rules")
            if (
                source == "fsck_untrusted"
                and object_class in ("capability", "cap_userns")
                and "sys_admin" in perms
            ):
                fail("policy gives fsck_untrusted sys_admin; Android's neverallow tests refuse it")
            if object_class == "filesystem" and "relabelto" in perms:
                if target not in groups:
                    groups[target] = cil_types_and_attributes(policies, target)
                if "fs_type" in groups[target] and "contextmount_type" not in groups[target]:
                    fail(
                        f"policy lets {source} relabel a filesystem to {target}; only a "
                        "contextmount_type may be a relabelto target"
                    )
        for match in CIL_PERMISSIVE_TYPE.finditer(policy):
            domain = CIL_PLATFORM_VERSION_SUFFIX.sub("", match.group(1).decode())
            if domain not in PERMISSIVE_DOMAINS[build_variant]:
                fail(
                    f"policy makes the domain {domain} permissive; in a {build_variant} build "
                    f"only {sorted(PERMISSIVE_DOMAINS[build_variant]) or 'no domain'} may be"
                )


def check_mediaserver_property_audit(policies: tuple[bytes, ...]) -> None:
    """mediaserver's read of a vendor property is silenced as it is for the other graphics clients.

    The vendor's gralloc mapper, which mediaserver loads to allocate decoder
    buffers, reads vendor.minigbm.debug when it initialises. That name is a
    vendor_default_prop, which a core domain may not read, and the lookup
    carries on without a value. Without this rule every first use logs an
    audit denial that nothing needs to act on.
    """
    for policy in policies:
        for match in CIL_DONTAUDIT_RULE.finditer(policy):
            source, target, object_class, permissions = (
                CIL_PLATFORM_VERSION_SUFFIX.sub("", match.group(index).decode())
                for index in (1, 2, 3, 4)
            )
            if (
                source == "mediaserver"
                and target == "vendor_default_prop"
                and object_class == "file"
                and "read" in permissions.split()
            ):
                return
    fail(
        "policy does not silence the denial of mediaserver reading vendor_default_prop "
        "(overlay/sepolicy/system_ext/private/mediaserver.te)"
    )


def check_shell_density_property_audit(policies: tuple[bytes, ...]) -> None:
    """The shell user's read of the emulator's density property is silenced, as mediaserver's property read is.

    kernarium_apps runs as the adb shell user. The resources code it uses reads
    qemu.sf.lcd_density in a static initialiser and carries on without a value
    when the shell domain may not read it. Without this rule every list and
    icons call logs an audit denial that nothing needs to act on.
    """
    for policy in policies:
        for match in CIL_DONTAUDIT_RULE.finditer(policy):
            source, target, object_class, permissions = (
                CIL_PLATFORM_VERSION_SUFFIX.sub("", match.group(index).decode())
                for index in (1, 2, 3, 4)
            )
            if (
                source == "shell"
                and target == "qemu_sf_lcd_density_prop"
                and object_class == "file"
                and "read" in permissions.split()
            ):
                return
    fail(
        "policy does not silence the denial of the shell domain reading qemu_sf_lcd_density_prop "
        "(overlay/sepolicy/system_ext/private/kernarium_apps.te)"
    )


def property_match_is_exact(fields: list[str]) -> bool:
    """Whether the fields of a property contexts line make it an exact entry. Android reads the match operation
    from the third field alone (libpropertyinfoserializer, ParsePropertyInfoLine): a later field that reads exact
    is a type, and the entry is a prefix."""
    return len(fields) >= 3 and fields[2] == "exact"


def property_label(name: str, contexts: list[str]) -> str | None:
    """The SELinux type that property_contexts give a property: an exact entry, else the longest prefix."""
    best: tuple[int, str] | None = None
    for line in contexts:
        fields = line.split()
        if not fields or fields[0].startswith("#") or len(fields) < 2:
            continue
        label = fields[1].split(":")[2] if fields[1].count(":") >= 3 else None
        if label is None:
            continue
        if property_match_is_exact(fields):
            if fields[0] == name:
                return label
        elif name.startswith(fields[0]) and (best is None or len(fields[0]) > best[0]):
            best = (len(fields[0]), label)
    return best[1] if best else None


def property_entry_is_exact(name: str, contexts: list[str]) -> bool:
    """Whether the property contexts have an entry for exactly this name that is marked exact: without the marker
    the entry is a prefix and labels every longer name too."""
    return any(
        fields[:1] == [name] and property_match_is_exact(fields)
        for fields in (line.split() for line in contexts if not line.lstrip().startswith("#"))
    )


@functools.lru_cache(maxsize=16)
def cil_attribute_sets(
    policy: bytes, exact: bool = False
) -> tuple[tuple[tuple[str, frozenset[str]], ...], tuple[tuple[str, list[object]], ...]]:
    """The attributes a policy defines, without version suffixes unless |exact|: those whose set is a list
    of names, with the names, and those whose set is an expression, as nested lists of names."""
    version = (
        (lambda name: name) if exact else (lambda name: CIL_PLATFORM_VERSION_SUFFIX.sub("", name))
    )
    lists = []
    expressions = []
    for match in CIL_TYPE_ATTRIBUTE_SET.finditer(policy):
        stack: list[list[object]] = [[]]
        for token in re.findall(r"[()]|[^\s()]+", match.group(2).decode()):
            if token == "(":
                stack.append([])
            elif token != ")":
                stack[-1].append(version(token))
            elif len(stack) > 1:
                closed = stack.pop()
                stack[-1].append(closed)
        if len(stack) != 1 or len(stack[0]) != 1 or not isinstance(stack[0][0], list):
            continue
        attribute = version(match.group(1).decode())
        members = stack[0][0]
        if all(isinstance(member, str) for member in members) and not (
            members and members[0] in CIL_SET_OPERATORS
        ):
            lists.append((attribute, frozenset(members)))
        else:
            expressions.append((attribute, members))
    return tuple(lists), tuple(expressions)


@functools.lru_cache(maxsize=32)
def cil_rules(
    policy: bytes, rule: re.Pattern[bytes]
) -> tuple[tuple[bytes, bytes, bytes, tuple[bytes, ...]], ...]:
    """The rules that |rule| matches in a policy, each as (source, target, object class,
    permissions) of raw bytes, the permissions split in the order they stand. A rule pattern with no
    object class group (CIL_FILE_ALLOW_RULE, CIL_PROPERTY_SET_RULE) yields an empty class. Nothing
    is decoded here: a caller decodes the names it compares (cil_type_name), when it compares them,
    so a line no query reaches is never decoded. A policy is scanned once for each pattern, not
    once for each query."""
    if rule.groups not in (3, 4):
        raise ValueError(
            f"a CIL rule pattern has a source, a target, optionally an object class, and permissions "
            f"as its groups; {rule.pattern!r} has {rule.groups}"
        )
    return tuple(
        (groups[0], groups[1], groups[2] if rule.groups == 4 else b"", tuple(groups[-1].split()))
        for groups in (match.groups() for match in rule.finditer(policy))
    )


@functools.lru_cache(maxsize=1 << 16)
def cil_type_name(raw: bytes) -> str:
    """A type name of a CIL rule, platform version suffix removed."""
    return CIL_PLATFORM_VERSION_SUFFIX.sub("", raw.decode())


@functools.lru_cache(maxsize=16)
def cil_statements(policy: bytes) -> tuple[tuple[tuple[str, ...], list[object]], ...]:
    """The statements of a policy that CIL_STATEMENTS names, in order, each with the keywords of the
    forms that enclose it. The forms themselves are read, so neither the column a statement starts
    in nor its spacing or lines matter."""
    stack: list[list[object]] = [[]]
    for token in CIL_TOKEN.findall(policy.decode(errors="replace")):
        if token == "(":
            stack.append([])
        elif token == ")":
            if len(stack) == 1:
                fail("a policy has an unbalanced CIL form")
            form = stack.pop()
            stack[-1].append(form)
        elif token[0] != ";":
            stack[-1].append(token)
    if len(stack) != 1:
        fail("a policy has an unbalanced CIL form")
    found: list[tuple[tuple[str, ...], list[object]]] = []

    def walk(forms: list[object], enclosing: tuple[str, ...]) -> None:
        for form in forms:
            if not isinstance(form, list):
                continue
            head = form[0] if form and isinstance(form[0], str) else ""
            if head in CIL_STATEMENTS:
                found.append((enclosing, form))
            else:
                walk(form, (*enclosing, head) if head else enclosing)

    walk(stack[0], ())
    return tuple(found)


def cil_text(form: object) -> str:
    """A CIL form on one line with single spaces."""
    return form if isinstance(form, str) else f"({' '.join(cil_text(item) for item in form)})"


def cil_set_contains(members: object, names: set[str]) -> bool:
    """Whether a CIL set includes a type whose own name and attributes are |names|."""
    if isinstance(members, str):
        return members in names
    assert isinstance(members, list)
    operator = members[0] if members and isinstance(members[0], str) else None
    if operator not in CIL_SET_OPERATORS:
        return any(cil_set_contains(member, names) for member in members)
    operands = [cil_set_contains(operand, names) for operand in members[1:]]
    if operator == "all":
        return True
    if operator == "not":
        return not any(operands)
    if operator == "and":
        return all(operands)
    if operator == "or":
        return any(operands)
    return operands.count(True) == 1


def cil_types_and_attributes(policies: tuple[bytes, ...], type_name: str) -> set[str]:
    """A type and every attribute that includes it, directly, through another attribute or
    through a set expression.

    Lists of names are closed first; set expressions, which may negate, are then evaluated
    against that closure, and the lists that name the attributes they add are closed again.
    """
    lists = [entry for policy in policies for entry in cil_attribute_sets(policy)[0]]
    expressions = [entry for policy in policies for entry in cil_attribute_sets(policy)[1]]

    def close(names: set[str]) -> None:
        changed = True
        while changed:
            changed = False
            for attribute, members in lists:
                if attribute not in names and not members.isdisjoint(names):
                    names.add(attribute)
                    changed = True

    names = {type_name}
    close(names)
    names |= {attribute for attribute, members in expressions if cil_set_contains(members, names)}
    close(names)
    return names


def cil_allows_file_read(policies: tuple[bytes, ...], domain: str, label: str) -> bool:
    """Whether a domain may read the properties of a label, directly or through attributes."""
    readers = cil_types_and_attributes(policies, domain)
    readable = cil_types_and_attributes(policies, label)
    return any(
        cil_type_name(source) in readers
        and cil_type_name(target) in readable
        and b"read" in permissions
        for policy in policies
        for source, target, _object_class, permissions in cil_rules(policy, CIL_FILE_ALLOW_RULE)
    )


# The relays the host reaches over vsock beside the reviewed daemons, each in a domain of its own: the clipboard's
# stream relay (kernarium_stream_relay, started by kernarium_clipboard.rc for a host that offers the clipboard),
# and the speech relay with the speech profile. What keeps an adb shell or an installed application from reaching
# the host through them is that none of them can make a vsock socket or listen on one, or reach a relay's sockets.
CLIP_RELAY = "kernarium_stream_relay"
CLIP_SERVICE = "kernarium_clipboard"
CLIP_BINARY = "/system_ext/bin/kernarium_stream_relay"
CLIP_SOCKET = "/dev/socket/kernarium_clipboard"
CLIP_SOCKET_TYPE = "kernarium_clipboard_socket"
CLIP_INIT_RC = "SYSTEM_EXT/etc/init/kernarium_clipboard.rc"
CLIP_BOOT_PROP = "ro.boot.kernarium.clipboard"
CLIP_VSOCK_REQUIRED = frozenset(
    {"create", "bind", "listen", "accept", "read", "write", "shutdown", "getopt"}
)
CLIP_VSOCK_ALLOWED = CLIP_VSOCK_REQUIRED | {"getattr", "setopt"}
# The platform's aiseal_use(system_server) grant in system/sepolicy/private/system_server.te.
CLIP_AISEAL_PLATFORM_VSOCK_GRANT = (
    b"system_server",
    b"aisealhostservice",
    frozenset({"read", "write", "getattr", "getopt"}),
)
# Inherited character-device grants from system/sepolicy/private/domain.te.
CLIP_PLATFORM_DOMAIN_DEVICES = {
    **dict.fromkeys(
        ("owntty_device", "null_device", "zero_device", "ptmx_device", "random_device"),
        frozenset(
            {
                "ioctl",
                "read",
                "write",
                "getattr",
                "lock",
                "append",
                "map",
                "open",
                "watch",
                "watch_reads",
            }
        ),
    ),
    **dict.fromkeys(
        ("ashmem_device", "ashmem_libcutils_device"),
        frozenset({"ioctl", "read", "write", "getattr", "lock", "append", "map"}),
    ),
    "pmsg_device": frozenset({"write", "lock", "append", "map", "open"}),
}
# The vsock relays (the clipboard's and the speech relay) are plain daemons: they hold no right in these
# classes, whatever attribute or set expression grants it, and the platform grants none of them to every domain.
SMS_DAEMON_NO_GRANT_CLASSES = frozenset(
    {
        "capability",
        "capability2",
        "blk_file",
        "tcp_socket",
        "udp_socket",
        "rawip_socket",
        "packet_socket",
        "netlink_socket",
        "netlink_route_socket",
        "hwservice_manager",
        "vndservice_manager",
    }
)
# What the platform grants every domain in the binder family and a relay therefore holds in effect (the rules
# over the attribute domain with its few exclusions): a binder call permission to system_server and the lookup of
# binder_stats_consumer_service. A relay's rights in these classes are these and no more (and on the binder device
# nodes, SMS_BINDER_DEVICES): it never opens a binder device, and without the call permission to the service
# manager, which no domain-wide rule gives, it can obtain no handle to call. A platform update that adds a grant
# fails the image build here until someone has looked at it.
SMS_PLATFORM_DOMAIN_GRANTS: dict[str, dict[str, frozenset[str]]] = {
    "binder": {"system_server": frozenset({"call"})},
    "service_manager": {"binder_stats_consumer_service": frozenset({"find"})},
}
# What the platform grants every domain on the binder device nodes, which a relay holds in effect
# (the rules over the attribute domain), and the vendor binder device, which is no one's but the vendor's. A platform
# update that adds a right fails the image build here until someone has looked at it.
SMS_BINDER_DEVICE_RIGHTS = frozenset(
    {
        "append",
        "getattr",
        "ioctl",
        "lock",
        "map",
        "open",
        "read",
        "watch",
        "watch_reads",
        "write",
    }
)
SMS_BINDER_DEVICES: dict[str, frozenset[str]] = {
    "binder_device": SMS_BINDER_DEVICE_RIGHTS,
    "hwbinder_device": SMS_BINDER_DEVICE_RIGHTS,
    "vndbinder_device": frozenset(),
}
# A debuggable build's platform policy lets every domain call and transfer through binder to the root shell (su): a
# relay holds exactly that pair on it there, and none in a user build.
SMS_DEBUGGABLE_SU_BINDER_RIGHTS = frozenset({"call", "transfer"})
# A relay is not the framework's client and owns no file: what it may not hold of its own, whatever the
# platform's grants through the attributes it carries.
SMS_HOLDER_FORBIDDEN_CLASSES = frozenset(
    {
        "binder",
        "service_manager",
        "hwservice_manager",
        "vndservice_manager",
        "capability",
        "capability2",
        "dir",
        "lnk_file",
        "blk_file",
        "chr_file",
        "fifo_file",
        "tcp_socket",
        "udp_socket",
        "rawip_socket",
        "packet_socket",
        "netlink_socket",
        "netlink_route_socket",
    }
)
# The one grant on a relay's sockets that is not the relay's: the platform's own rule
# (allow dumpstate domain (vsock_socket (getattr))), the vsock instance of its getattr rule for every socket
# class. getattr is the permission to stat a socket and to read its local and peer address from a descriptor
# already held: no read, write, connect, bind, listen or accept, and no data. Only that rule is accepted, as the
# policy writes it, and only from the platform's policy.
SMS_PLATFORM_VSOCK_GRANT = (b"dumpstate", b"domain", frozenset({"getattr"}))
# The ordinary application domains: what an application domain of the image holds beyond its reviewed list is
# only what every one of them holds.
SMS_ORDINARY_APP_DOMAINS = frozenset({"untrusted_app", "platform_app", "priv_app", "system_app"})
CIL_TYPE_TRANSITION_RULE = re.compile(
    rb"^\(typetransition (\S+) (\S+) process (\S+)\)$", re.MULTILINE
)
# The types the platform's policy lets create, bind or listen on a vsock socket, platform version suffixes
# removed (adbd and its compatibility type adbd_<version> are one). A platform update that adds a
# listener fails the image build here until someone has looked at it.
VSOCK_SOCKET_TYPES = frozenset(
    {
        "adbd",
        "adbd_tradeinmode",
        "aisealhostservice",
        "aisealhostservice_virtualizationmanager",
        "compos_fd_server",
        "compos_verify_virtualizationmanager",
        "composd_virtualizationmanager",
        "early_virtmgr_vendor",
        "hal_bluetooth_default",
        "hal_camera_default",
        "hal_graphics_composer_default",
        "hal_light_cuttlefish",
        "hal_sensors_default",
        "hal_thermal_default",
        "hal_vibrator_default",
        "kernarium_gamepad",
        "libcuttlefish_rild",
        "platform_app_all_virtualizationmanager",
        "priv_app_all_virtualizationmanager",
        "shell_virtualizationmanager",
        "socket_vsock_proxy",
        "storageproxyd_system",
        "tombstone_transmit",
        "traced",
        "trusty_security_vm_launcher_early_virtmgr",
        "untrusted_app_all_virtualizationmanager",
        "virtualizationmanager_vendor",
        "virtualizationservice",
        "virtualizationservice_virtualizationmanager",
        "vmlauncher_app",
    }
)
# The fork's own, each listening for the host alone: the fingerprint sensor (5565), iDroid's host services
# application (5567) and the AAC codec store (5563).
VSOCK_SOCKET_TYPES |= {"hal_fingerprint_default", "idroid_host_app", "mediacodec"}
# SurfaceFlinger listens for the host that draws parts of the display, for captures (5566).
VSOCK_SOCKET_TYPES |= {"surfaceflinger"}
# Of those, the ones whose rules have no listen: they connect.
VSOCK_TYPES_WITHOUT_LISTEN = frozenset(
    {
        "aisealhostservice",
        "hal_graphics_composer_default",
        "libcuttlefish_rild",
        "storageproxyd_system",
        "tombstone_transmit",
    }
)
# service.adb.listen_addrs moves adbd's own listener: only init and these domains set it, and no adb shell or
# installed application does.
ADB_LISTEN_ADDRS_PROPERTY = "service.adb.listen_addrs"
ADB_LISTEN_ADDRS_SETTERS = frozenset(
    {"charger", "init", "surfaceflinger", "system_app", "system_server"}
)
SEAPP_CONTEXT_FILES = (
    "SYSTEM/etc/selinux/plat_seapp_contexts",
    "SYSTEM_EXT/etc/selinux/system_ext_seapp_contexts",
    "PRODUCT/etc/selinux/product_seapp_contexts",
    "VENDOR/etc/selinux/vendor_seapp_contexts",
    "ODM/etc/selinux/odm_seapp_contexts",
)


class CilSets:
    """The members of the types and attributes of a set of policies, with every set expression expanded.
    The names have their platform version suffixes removed, except with |exact|: then a type that carries
    one is its own type, and a compatibility mapping gives membership only where a set lists it."""

    def __init__(self, policies: tuple[bytes, ...], exact: bool = False) -> None:
        self.definitions: dict[str, list[object]] = {}
        for policy in policies:
            lists, expressions = cil_attribute_sets(policy, exact)
            for attribute, members in lists:
                self.definitions.setdefault(attribute, []).append(sorted(members))
            for attribute, members in expressions:
                self.definitions.setdefault(attribute, []).append(members)
        self._members: dict[str, frozenset[str]] = {}
        self._universe: frozenset[str] | None = None

    @property
    def universe(self) -> frozenset[str]:
        """Every type the policies name: the leaves of the attribute sets and the declared types."""
        if self._universe is None:
            names: set[str] = set()
            for definition in self.definitions.values():
                for members in definition:
                    names |= self._leaves(members)
            self._universe = frozenset(n for n in names if n not in self.definitions)
        return self._universe

    def _leaves(self, expression: object) -> set[str]:
        if isinstance(expression, str):
            return set() if expression in CIL_SET_OPERATORS else {expression}
        assert isinstance(expression, list)
        return {leaf for member in expression for leaf in self._leaves(member)}

    def members(self, name: str) -> frozenset[str]:
        """The types a name stands for: itself for a type, the expanded set for an attribute."""
        known = self._members.get(name)
        if known is not None:
            return known
        if name not in self.definitions:
            self._members[name] = frozenset({name})
            return self._members[name]
        self._members[name] = frozenset()  # a cycle adds nothing
        found: set[str] = set()
        for definition in self.definitions[name]:
            found |= self.expand(definition)
        self._members[name] = frozenset(found)
        return self._members[name]

    def expand(self, expression: object) -> frozenset[str]:
        if isinstance(expression, str):
            return self.members(expression)
        assert isinstance(expression, list)
        operator = expression[0] if expression and isinstance(expression[0], str) else None
        if operator not in CIL_SET_OPERATORS:
            return frozenset().union(*(self.expand(member) for member in expression))
        operands = [self.expand(operand) for operand in expression[1:]]
        if operator == "all":
            return self.universe
        if operator == "not":
            return self.universe - frozenset().union(*operands)
        if operator == "and":
            return frozenset.intersection(*operands) if operands else frozenset()
        if operator == "or":
            return frozenset().union(*operands)
        return frozenset(
            member
            for member in frozenset().union(*operands)
            if sum(member in operand for operand in operands) == 1
        )


class EffectiveCilSets(CilSets):
    """The sets as the policies state them together: a versioned name that a statement defines is a name of
    its own, one that no statement defines stands for its current name, as the compatibility mapping gives
    it, and an attribute of |attributes| that no statement fills holds nothing."""

    def __init__(self, policies: tuple[bytes, ...], attributes: frozenset[str]) -> None:
        super().__init__(policies, exact=True)
        self.attributes = attributes

    def current(self, name: str) -> str:
        return name if name in self.definitions else CIL_PLATFORM_VERSION_SUFFIX.sub("", name)

    @functools.cached_property
    def universe(self) -> frozenset[str]:
        named = {self.current(name) for name in super().universe}
        return frozenset(named - self.definitions.keys() - self.attributes)

    def members(self, name: str) -> frozenset[str]:
        name = self.current(name)
        if name in self.attributes and name not in self.definitions:
            return frozenset()
        return super().members(name)


def parse_seapp_contexts(text: str) -> list[dict[str, str]]:
    """The entries of seapp_contexts files, in the order they stand: key=value fields."""
    entries = []
    for line in text.splitlines():
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        entry = dict(field.split("=", 1) for field in line.split() if "=" in field)
        if entry:
            entries.append(entry)
    return entries


def check_init_only_transition(
    domain: str, policies: tuple[bytes, ...], rules_of: Callable[[str], list[SmsRule]]
) -> None:
    transitions = {
        (cil_type_name(match[1]), cil_type_name(match[2]))
        for policy in policies
        for match in CIL_TYPE_TRANSITION_RULE.finditer(policy)
        if cil_type_name(match[3]) == domain
    }
    if transitions != {("init", f"{domain}_exec")}:
        fail(
            f"{domain} is entered by {sorted(transitions)}, not only by init through {domain}_exec"
        )
    for rule in rules_of("process"):
        if (
            rule.targets is not None
            and domain in rule.targets
            and "transition" in rule.permissions
            and rule.sources - {"init"}
        ):
            fail(f"{sorted(rule.sources - {'init'})} may transition into {domain}: only init does")


class SmsRule(NamedTuple):
    """An allow rule as the text-message check reads it: the types its source and target stand for (a target of
    None is the rule's own domain), its permissions, the source and target as the policy writes them, and
    which partition policy contains it."""

    sources: frozenset[str]
    targets: frozenset[str] | None
    permissions: frozenset[str]
    source: bytes
    target: bytes
    policy_index: int

    @property
    def from_platform(self) -> bool:
        return self.policy_index == 0

    @property
    def from_vendor(self) -> bool:
        return self.policy_index == 1


def speech_seapp_rank(
    entry: dict[str, str], platform: bool, target_sdk: int
) -> tuple[int, ...] | None:
    """Android seapp precedence for the ordinary, privileged speech app (android_seapp.c)."""
    if any(
        entry.get(key, "false") != "false"
        for key in (
            "issystemserver",
            "isephemeralapp",
            "fromrunas",
            "isisolatedcomputeapp",
            "issdksandboxaudit",
            "issdksandboxnext",
        )
    ):
        return None
    if entry.get("seinfo", "platform") != "platform" or entry.get("isprivapp", "true") != "true":
        return None

    def rank(value: str | None, wanted: str) -> tuple[int, int] | None:
        if value is None:
            return (0, 0)
        if value.endswith("*") and wanted.startswith(value[:-1]):
            return (1, len(value))
        return (2, 0) if value == wanted else None

    user = rank(entry.get("user"), "_app")
    name = rank(entry.get("name"), SPEECH_PACKAGE)
    minimum = int(entry.get("mintargetsdkversion", "0"))
    if user is None or name is None or minimum > target_sdk:
        return None
    return (
        "isephemeralapp" in entry,
        *user,
        "seinfo" in entry,
        *name,
        "isprivapp" in entry,
        minimum,
        platform,
    )


# The service lookups the speech domain is granted and the ones it is refused quietly. The PROFILE
# sets belong to the speech profile (ro.kernarium.speech=1), whose engine has the host voices and the
# settings page: a build with the profile has them, and a build without it must not.
SPEECH_ALLOWED_SERVICES = frozenset(
    {
        "activity_service",
        "package_service",
        "texttospeech_service",
        "audio_service",
        "audioserver_service",
    }
)
SPEECH_PROFILE_SERVICES = frozenset(
    {"accessibility_service", "activity_task_service", "uimode_service"}
)
SPEECH_SILENCED_SERVICES = frozenset(
    {
        "gpu_service",
        "netstats_service",
        "content_capture_service",
        "mediametrics_service",
        "app_function_service",
    }
)
SPEECH_PROFILE_SILENCED_SERVICES = frozenset(
    {
        "autofill_service",
        "protolog_configuration_service",
        "sensitive_content_protection_service",
        "voiceinteraction_service",
    }
)
# The labels the domain's own new objects get, as the builder emits them for an application domain:
# (target, class, object name, new type).
SPEECH_TYPE_TRANSITIONS = frozenset(
    {
        ("tmpfs", "file", None, "appdomain_tmpfs"),
        ("kernarium_speech", "anon_inode", '"[wrapfd]"', "kernarium_speech_wrapfd"),
        ("kernarium_speech", "anon_inode", '"[io_uring]"', "kernarium_speech_block_io_uring"),
        ("kernarium_speech", "anon_inode", '"[userfaultfd]"', "kernarium_speech_userfaultfd"),
    }
)


def check_speech_policy(
    policies: tuple[bytes, ...],
    seapp_files: list[tuple[str, str]],
    target_sdk: int,
    speech_profile: bool,
) -> None:
    """The packaged speech engine runs as a single named application without a vsock grant."""
    domain = "kernarium_speech"
    expected = {
        "user": "_app",
        "seinfo": "platform",
        "isprivapp": "true",
        "name": SPEECH_PACKAGE,
        "domain": domain,
        "type": "app_data_file",
        "levelfrom": "all",
    }
    defaults = {
        "issystemserver": "false",
        "fromrunas": "false",
        "isisolatedcomputeapp": "false",
        "issdksandboxaudit": "false",
        "issdksandboxnext": "false",
        "mintargetsdkversion": "0",
    }
    entries = [
        (
            path.split("/", 1)[0] in ("SYSTEM", "SYSTEM_EXT", "PRODUCT"),
            {
                key.lower(): value if key.lower() in ("domain", "type", "level") else value.lower()
                for key, value in entry.items()
            },
        )
        for path, text in seapp_files
        for entry in parse_seapp_contexts(text)
    ]
    declared = [
        {key: value for key, value in entry.items() if defaults.get(key) != value}
        for _, entry in entries
        if entry.get("domain") == domain
    ]
    if declared != [expected]:
        fail(f"seapp_contexts must select {domain} for {SPEECH_PACKAGE} exactly")
    applicable = [
        (rank, entry)
        for platform, entry in entries
        if (rank := speech_seapp_rank(entry, platform, target_sdk)) is not None
    ]
    # libselinux picks the first matching entry with the requested output field.
    for fields in (("domain", "levelfrom", "level"), ("type", "levelfrom", "level")):
        matches = [(rank, entry) for rank, entry in applicable if fields[0] in entry]
        highest = max(rank for rank, _ in matches)
        if any(
            entry.get(field) != expected.get(field)
            for rank, entry in matches
            if rank == highest
            for field in fields
        ):
            fail(f"seapp_contexts precedence changes the speech app's {fields[0]} mapping")
    statements = [cil_statements(policy) for policy in policies]
    attribute_sets = tuple(
        "".join(
            f"{cil_text(form)}\n" for _, form in found if form[0] == "typeattributeset"
        ).encode()
        for found in statements
    )
    attributes = frozenset(
        name.decode() for policy in policies for name in CIL_TYPE_ATTRIBUTE.findall(policy)
    )
    sets, effective = CilSets(attribute_sets), EffectiveCilSets(attribute_sets, attributes)
    for attribute in ("appdomain", "coredomain"):
        if domain not in effective.members(attribute):
            fail(f"{domain} is not in {attribute}")
    for attribute in ("mlstrustedsubject", "unconstrained_vsock_violators"):
        if domain in sets.members(attribute) | effective.members(attribute):
            fail(f"{domain} is in {attribute}")
    check_speech_rules(
        statements,
        sets,
        effective,
        EffectiveCilSets(attribute_sets[:1], attributes),
        speech_profile,
    )


class SpeechNamedRule(NamedTuple):
    kind: str
    target: str
    object_class: str
    permissions: frozenset[str]
    # "profile" (a build with the speech profile has it and no other may); "relay" (accepted with
    # the speech profile only); "inherited" (what app_domain, or a compiler spelling an attribute
    # rule out per domain, gives every application domain; accepted where it stands)
    presence: str


# The speech domain's own rules other than service_manager lookups, each on the literal target here.
SPEECH_NAMED_RULES = (
    SpeechNamedRule(
        "allow",
        "kernarium_speech_userfaultfd",
        "anon_inode",
        frozenset({"ioctl", "read", "create"}),
        "inherited",
    ),
    SpeechNamedRule(
        "allow",
        "appdomain_tmpfs",
        "file",
        frozenset({"read", "write", "getattr", "map", "execute"}),
        "inherited",
    ),
    SpeechNamedRule(
        "allow",
        "appdomain",
        "memfd_file",
        frozenset({"read", "write", "getattr", "map", "execute"}),
        "inherited",
    ),
    SpeechNamedRule("allow", SPEECH_SOCKET_TYPE, "sock_file", frozenset({"write"}), "relay"),
    SpeechNamedRule("allow", SPEECH_RELAY, "unix_stream_socket", frozenset({"connectto"}), "relay"),
    SpeechNamedRule("dontaudit", "graphics_device", "chr_file", frozenset({"getattr"}), "profile"),
)


def check_speech_rules(
    statements: list[tuple[tuple[tuple[str, ...], list[object]], ...]],
    sets: CilSets,
    effective: EffectiveCilSets,
    platform: EffectiveCilSets,
    speech_profile: bool,
) -> None:
    """The speech domain's own rules are the reviewed ones. |statements| are those of the policies,
    the platform's first, |sets| and |effective| hold the sets of all of them, without version suffixes
    and as they take effect, and |platform| holds those of the platform policy alone.

    A rule is the domain's own when its source reaches the domain in effect, whether it names the
    domain, an attribute that holds it or a set a compiler generates for several sources or a negation,
    unless the domain inherits it with other domains: a platform rule on a set that keeps, in effect,
    a member the platform policy gives it besides the domain, or a rule of another partition on
    domain, appdomain or coredomain by that very name. Pinned: the kind, literal target, class and
    permissions of each of the domain's own rules, its type transitions, that no such rule is
    conditional, and that the rules a build requires name the domain itself. Not pinned: what an
    inherited rule grants, and which shared attributes the domain joins. Two grants are refused
    through any source, inherited ones too: a vsock_socket allow other than the platform's to every
    ordinary application, and a find of a silenced service."""
    domain = "kernarium_speech"
    services, silenced = SPEECH_ALLOWED_SERVICES, SPEECH_SILENCED_SERVICES
    if speech_profile:
        services |= SPEECH_PROFILE_SERVICES
        silenced |= SPEECH_PROFILE_SILENCED_SERVICES
    refused = SPEECH_SILENCED_SERVICES | SPEECH_PROFILE_SILENCED_SERVICES
    reviewed = {
        (rule.kind, rule.target, rule.object_class): rule
        for rule in SPEECH_NAMED_RULES
        if speech_profile or rule.presence == "inherited"
    }
    named = set()  # (kind, target, class) of the unconditional rules that name the domain
    for index, policy in enumerate(statements):
        for enclosing, form in policy:
            kind = form[0]
            if kind == "typeattributeset":
                continue
            if kind in ("typealiasactual", "typepermissive"):
                if domain in form[1:]:
                    fail(f"policy has a {kind} statement for {domain}")
                continue
            if len(form) < 4 or not isinstance(form[1], str):
                fail(f"policy has a {kind} rule whose source is not a name: {cil_text(form)[:120]}")
            source, target = form[1], form[2]
            reached = effective.members(source)
            if domain not in reached:
                continue
            # The class and permissions of an access rule written as one: (class (permission ...)).
            object_class, permissions = None, frozenset()
            listed = (
                form[3] if len(form) == 4 and kind in ("allow", "dontaudit", "auditallow") else None
            )
            if (
                isinstance(target, str)
                and isinstance(listed, list)
                and len(listed) == 2
                and isinstance(listed[0], str)
                and isinstance(listed[1], list)
                and all(isinstance(item, str) for item in listed[1])
            ):
                object_class, permissions = listed[0], frozenset(listed[1])
            if kind == "allow" and object_class == "vsock_socket":
                if index == 0 and reached >= SMS_ORDINARY_APP_DOMAINS | {domain}:
                    continue  # A platform grant inherited by the ordinary app domains.
                fail(f"{domain} has a dedicated vsock_socket allow rule: {cil_text(form)[:120]}")
            if (
                kind == "allow"
                and object_class == "service_manager"
                and "find" in permissions
                and (
                    sets.members(CIL_PLATFORM_VERSION_SUFFIX.sub("", target))
                    | effective.members(target)
                )
                & refused
            ):
                fail(
                    f"policy grants {domain} an optional service_manager find: {cil_text(form)[:120]}"
                )
            if source != domain and (
                source in platform.definitions and reached & (platform.members(source) - {domain})
                if index == 0
                else source in ("domain", "appdomain", "coredomain")
            ):
                continue  # Inherited with other domains.
            if enclosing:
                fail(
                    f"policy has a conditional {kind} rule for {domain} inside {' '.join(enclosing)}: "
                    f"{cil_text(form)[:120]}"
                )
            if kind == "typetransition":
                transition = (target, form[3], form[4] if len(form) == 6 else None, form[-1])
                if len(form) not in (5, 6) or transition not in SPEECH_TYPE_TRANSITIONS:
                    fail(
                        f"policy has an unreviewed typetransition rule for {domain}: {cil_text(form)[:120]}"
                    )
                continue
            if object_class is None or kind == "auditallow":
                fail(f"policy has an unreviewed {kind} rule for {domain}: {cil_text(form)[:120]}")
            label = CIL_PLATFORM_VERSION_SUFFIX.sub("", target)
            if object_class == "service_manager":
                wanted = services if kind == "allow" else silenced
                single = target in wanted and effective.members(target) == {target}
                if kind == "dontaudit" and not (single and permissions == {"find"}):
                    fail(
                        f"policy has an unreviewed service_manager dontaudit for {domain} on {label}: "
                        f"{cil_text(form)[:120]}"
                    )
                if kind == "allow" and "find" in permissions and not single:
                    fail(
                        f"policy grants {domain} an unreviewed service_manager find on {label}: "
                        f"{cil_text(form)[:120]}"
                    )
                accepted = permissions == {"find"}
            else:
                rule = reviewed.get((kind, target, object_class))
                accepted = rule is not None and permissions == rule.permissions
            if not accepted:
                fail(
                    f"policy has an unreviewed {kind} {object_class} rule for {domain} on {label} "
                    f"with permissions {sorted(permissions)}: {cil_text(form)[:120]}"
                )
            if source == domain:
                named.add((kind, target, object_class))
    for label in sorted(services):
        if ("allow", label, "service_manager") not in named:
            fail(f"policy does not allow {domain} {label} service_manager find by named type")
    for label in sorted(silenced):
        if ("dontaudit", label, "service_manager") not in named:
            fail(f"policy does not silence {domain} {label} service_manager find by named type")
    for key, rule in reviewed.items():
        if rule.presence == "profile" and key not in named:
            fail(
                f"policy does not {'silence' if rule.kind == 'dontaudit' else 'allow'} {domain} "
                f"{rule.target} {rule.object_class} {' '.join(sorted(rule.permissions))} by named type"
            )


def check_vsock_policy(
    contexts: list[str],
    policies: tuple[bytes, ...],
    file_contexts: bytes,
    build_variant: str,
    speech_profile: bool,
) -> None:
    """Of the types that may create, bind or listen on a vsock socket exactly the reviewed ones and the relays
    of the image's profile (the clipboard's, and the speech relay with the speech profile) may, whatever
    attribute grants it, and exactly those listen; no adb shell or ordinary application domain makes one; the
    shell cannot move adbd's own listener; and the clipboard and speech relays hold what their own checks
    review. Every grant counts, through attributes and set expressions. The policies start with platform and
    vendor, in that order."""
    sets = CilSets(policies)
    if not sets.members("appdomain") or not sets.members("coredomain"):
        fail(
            "the policy lists no type for appdomain or coredomain: the check could not tell who runs applications"
        )

    def rules_of(object_class: str) -> list[SmsRule]:
        """The allow rules of a class, in the order of the policies, the platform's first."""
        wanted = object_class.encode()
        return [
            SmsRule(
                sets.members(cil_type_name(source)),
                None if target == b"self" else sets.members(cil_type_name(target)),
                frozenset(permission.decode() for permission in permissions),
                source,
                target,
                index,
            )
            for index, policy in enumerate(policies)
            for source, target, rule_class, permissions in cil_rules(policy, CIL_ALLOW_RULE)
            if rule_class == wanted
        ]

    profile_relays = {CLIP_RELAY}
    if speech_profile:
        profile_relays.add(SPEECH_RELAY)
    elif (
        any(
            re.search(
                rb"(?<![a-zA-Z0-9_])kernarium_speech_(?:relay(?:_exec)?|socket)(?![a-zA-Z0-9_])",
                policy,
            )
            for policy in policies
        )
        or file_context_label(file_contexts, SPEECH_RELAY_BINARY)
        == f"u:object_r:{SPEECH_RELAY}_exec:s0"
        or file_context_label(file_contexts, SPEECH_SOCKET) == f"u:object_r:{SPEECH_SOCKET_TYPE}:s0"
    ):
        fail("speech relay policy is present without the speech relay profile")

    def holders(wanted: set[str]) -> set[str]:
        found: set[str] = set()
        for policy in policies:
            for source, target, rule_class, permissions in cil_rules(policy, CIL_ALLOW_RULE):
                if rule_class != b"vsock_socket" or not wanted & {
                    permission.decode() for permission in permissions
                }:
                    continue
                sources = sets.members(cil_type_name(source))
                found |= (
                    sources if target == b"self" else sources & sets.members(cil_type_name(target))
                )
        return found

    creators = holders({"create", "bind", "listen"})
    reviewed = VSOCK_SOCKET_TYPES | profile_relays
    if creators != reviewed:
        fail(
            "the types that may create, bind or listen on a vsock socket are not the reviewed ones "
            f"(unreviewed: {sorted(creators - reviewed)}; reviewed and missing: {sorted(reviewed - creators)})"
        )
    listeners = holders({"listen"})
    reviewed_listeners = (VSOCK_SOCKET_TYPES - VSOCK_TYPES_WITHOUT_LISTEN) | profile_relays
    if listeners != reviewed_listeners:
        fail(
            "the types that may listen on a vsock socket are not the reviewed ones "
            f"(unreviewed: {sorted(listeners - reviewed_listeners)}; "
            f"reviewed and missing: {sorted(reviewed_listeners - listeners)})"
        )
    shut_out = {"shell", "system_app", "platform_app", "priv_app"} | set(
        sets.members("untrusted_app_all")
    )
    if creators & shut_out:
        fail(f"{sorted(creators & shut_out)} may create, bind or listen on a vsock socket")

    # service.adb.listen_addrs: who may set it.
    label = property_label(ADB_LISTEN_ADDRS_PROPERTY, contexts)
    if label is None:
        fail(f"the property contexts do not label {ADB_LISTEN_ADDRS_PROPERTY}")
    setters: set[str] = set()
    for policy in policies:
        for source, target, _object_class, permissions in cil_rules(policy, CIL_PROPERTY_SET_RULE):
            if b"set" in permissions and label in sets.members(cil_type_name(target)):
                setters |= sets.members(cil_type_name(source))
    if setters - ADB_LISTEN_ADDRS_SETTERS:
        fail(
            f"{sorted(setters - ADB_LISTEN_ADDRS_SETTERS)} may set {ADB_LISTEN_ADDRS_PROPERTY}, labelled {label}: "
            "that moves adbd's own listener"
        )
    if setters & ((set(sets.members("appdomain")) | {"shell"}) - {"system_app"}):
        fail(f"an adb shell or an application may set {ADB_LISTEN_ADDRS_PROPERTY}")

    check_clipboard_policy(contexts, policies, sets, rules_of, file_contexts, build_variant)
    if speech_profile:
        check_speech_relay_policy(policies, sets, rules_of, file_contexts, build_variant)


def check_clipboard_policy(
    contexts: list[str],
    policies: tuple[bytes, ...],
    sets: CilSets,
    rules_of: Callable[[str], list[SmsRule]],
    file_contexts: bytes,
    build_variant: str,
) -> None:
    """SP11. Check effective socket grants, including grants through attributes."""
    for path, label in ((CLIP_BINARY, CLIP_RELAY + "_exec"), (CLIP_SOCKET, CLIP_SOCKET_TYPE)):
        if file_context_label(file_contexts, path) != f"u:object_r:{label}:s0":
            fail(f"clipboard file contexts must label {path} as {label}")
    if (
        CLIP_RELAY not in sets.members("coredomain")
        or CLIP_RELAY not in sets.members("unconstrained_vsock_violators")
        or CLIP_RELAY in sets.members("appdomain")
    ):
        fail("clipboard relay must be a plain core domain with direct vsock access")
    if property_label(CLIP_BOOT_PROP, contexts) != "bootloader_prop":
        fail("clipboard boot property lacks its platform-readable label")
    for key in (
        f"ctl.{CLIP_SERVICE}",
        *(
            f"ctl.{action}${CLIP_SERVICE}"
            for action in ("start", "stop", "restart", "oneshot_on", "oneshot_off")
        ),
    ):
        label = "ctl_kernarium_clipboard_prop"
        if property_label(key, contexts) != label or not property_entry_is_exact(key, contexts):
            fail(f"clipboard service control lacks its exact label for {key}")
        for rule in rules_of("property_service"):
            if (
                rule.targets
                and label in rule.targets
                and "set" in rule.permissions
                and rule.sources - {"init"}
            ):
                fail(f"only init may control the clipboard relay through {key}")

    required = set()
    for rule in rules_of("vsock_socket"):
        targets = rule.targets
        if "system_server" in rule.sources and not (
            rule.from_platform
            and rule.sources == {"system_server"}
            and (
                (
                    targets == {"priv_app_all_virtualizationmanager"}
                    and rule.permissions <= {"getopt", "read", "write"}
                )
                or (
                    targets == {"aisealhostservice"}
                    and (rule.source, rule.target, rule.permissions)
                    == CLIP_AISEAL_PLATFORM_VSOCK_GRANT
                )
            )
        ):
            fail("system_server holds an unexpected vsock right")
        if CLIP_RELAY in rule.sources:
            if (
                targets is not None and targets != {CLIP_RELAY}
            ) or rule.permissions - CLIP_VSOCK_ALLOWED:
                fail("clipboard relay holds unexpected vsock rights")
            required.update(rule.permissions)
        if (
            targets
            and CLIP_RELAY in targets
            and rule.sources - {CLIP_RELAY}
            and not (
                rule.from_platform
                and (rule.source, rule.target, rule.permissions) == SMS_PLATFORM_VSOCK_GRANT
            )
        ):
            fail("another domain holds rights on the clipboard relay's vsock socket")
    if CLIP_VSOCK_REQUIRED - required:
        fail("clipboard relay lacks required vsock rights")
    for object_class in ("sock_file", "unix_stream_socket"):
        target, permissions = (
            (CLIP_SOCKET_TYPE, {"write", "append"})
            if object_class == "sock_file"
            else (CLIP_RELAY, {"connectto"})
        )
        sources = set().union(
            *(
                rule.sources
                for rule in rules_of(object_class)
                if rule.targets and target in rule.targets and rule.permissions & permissions
            )
        )
        if sources != {"system_server"}:
            fail(
                f"clipboard relay {object_class} client must be only system_server: {sorted(sources)}"
            )

    check_relay_grants(CLIP_RELAY, "clipboard", rules_of, build_variant)


def check_relay_grants(
    relay: str, description: str, rules_of: Callable[[str], list[SmsRule]], build_variant: str
) -> None:
    # Check the relay's framework, network and file grants, including inherited rights.
    forbidden = SMS_HOLDER_FORBIDDEN_CLASSES | {"file"}
    for object_class in forbidden:
        for rule in rules_of(object_class):
            if relay not in rule.sources:
                continue
            if object_class == "file" and rule.targets == {relay + "_exec"}:
                continue  # init_daemon_domain's entry point
            if (
                object_class == "file"
                and rule.from_vendor
                and rule.source == b"domain"
                and rule.target == b"vendor_camera_config"
                and rule.targets == {"vendor_camera_config"}
                and rule.permissions == {"read", "getattr", "map", "open"}
            ):
                continue  # Cuttlefish's domain-wide camera property read
            if not rule.from_platform or object_class in SMS_DAEMON_NO_GRANT_CLASSES:
                fail(f"{description} relay holds a forbidden {object_class} grant")
            reviewed = SMS_PLATFORM_DOMAIN_GRANTS.get(object_class)
            if object_class == "binder" and build_variant != "user":
                reviewed = {**(reviewed or {}), "su": SMS_DEBUGGABLE_SU_BINDER_RIGHTS}
            if object_class == "chr_file":
                device = rule.target.decode()
                if (
                    rule.source == b"domain"
                    and rule.targets == {device}
                    and rule.permissions == CLIP_PLATFORM_DOMAIN_DEVICES.get(device)
                ):
                    continue
                reviewed = SMS_BINDER_DEVICES
            if reviewed is not None and (
                rule.targets is None
                or any(
                    rule.permissions - reviewed.get(target, frozenset()) for target in rule.targets
                )
            ):
                fail(f"{description} relay holds an unreviewed {object_class} grant")


def cil_class_permissions(platform: bytes, object_class: bytes) -> set[bytes]:
    """Expand the class and the common permission set named by classcommon."""
    name = re.escape(object_class)
    declared = re.search(rb"^\(class " + name + rb" \(([^)]*)\)\)$", platform, re.MULTILINE)
    if declared is None:
        fail(f"platform policy does not declare the {object_class.decode()} class")
    permissions = set(declared[1].split())
    shared = re.search(rb"^\(classcommon " + name + rb" (\w+)\)$", platform, re.MULTILINE)
    if shared is not None:
        definition = re.search(
            rb"^\(common " + re.escape(shared[1]) + rb" \(([^)]*)\)\)$", platform, re.MULTILINE
        )
        if definition is None:
            fail(f"platform policy does not declare common permissions for {object_class.decode()}")
        permissions.update(definition[1].split())
    if not permissions:
        fail(f"platform policy has no permissions for the {object_class.decode()} class")
    return permissions


def check_speech_relay_policy(
    policies: tuple[bytes, ...],
    sets: CilSets,
    rules_of: Callable[[str], list[SmsRule]],
    file_contexts: bytes,
    build_variant: str,
) -> None:
    engine = "kernarium_speech"
    for path, label in (
        (SPEECH_RELAY_BINARY, SPEECH_RELAY + "_exec"),
        (SPEECH_SOCKET, SPEECH_SOCKET_TYPE),
    ):
        if file_context_label(file_contexts, path) != f"u:object_r:{label}:s0":
            fail(f"speech relay file contexts must label {path} as {label}")
    check_init_only_transition(SPEECH_RELAY, policies, rules_of)
    for rule in rules_of("process"):
        if rule.targets and SPEECH_RELAY in rule.targets and "dyntransition" in rule.permissions:
            fail(f"{sorted(rule.sources)} may transition into {SPEECH_RELAY} without exec")
    if (
        SPEECH_RELAY not in sets.members("coredomain")
        or SPEECH_RELAY not in sets.members("mlstrustedsubject")
        or SPEECH_RELAY not in sets.members("unconstrained_vsock_violators")
        or SPEECH_RELAY in sets.members("appdomain")
    ):
        fail("speech relay must be a plain MLS-trusted core domain with direct vsock access")
    for name, attributes in (
        (SPEECH_RELAY + "_exec", ("exec_type", "system_file_type", "file_type")),
        (SPEECH_SOCKET_TYPE, ("coredomain_socket", "file_type", "mlstrustedobject")),
    ):
        if any(name not in sets.members(attribute) for attribute in attributes):
            fail(f"speech relay is missing required attributes for {name}")
    permissions = set()
    allowed = {"create", "bind", "listen", "accept", "read", "write"}
    for rule in rules_of("vsock_socket"):
        if SPEECH_RELAY in rule.sources:
            if (
                rule.targets is not None and rule.targets != {SPEECH_RELAY}
            ) or rule.permissions - allowed:
                fail("speech relay holds unexpected vsock rights")
            permissions.update(rule.permissions)
        if (
            rule.targets
            and SPEECH_RELAY in rule.targets
            and rule.sources - {SPEECH_RELAY}
            and not (
                rule.from_platform
                and (rule.source, rule.target, rule.permissions) == SMS_PLATFORM_VSOCK_GRANT
            )
        ):
            fail("another domain holds rights on the speech relay's vsock socket")
    if permissions != allowed:
        fail("speech relay lacks required vsock rights")

    unix_permissions = set()
    unix_allowed = {"listen", "accept", "read", "write", "getattr", "getopt"}
    for rule in rules_of("unix_stream_socket"):
        if rule.source != SPEECH_RELAY.encode():
            continue
        if (
            rule.targets is not None and rule.targets != {SPEECH_RELAY}
        ) or rule.permissions - unix_allowed:
            fail("speech relay holds unexpected dedicated UNIX stream rights")
        unix_permissions.update(rule.permissions)
    if unix_permissions != unix_allowed:
        fail("speech relay lacks required UNIX stream rights")

    for target, object_class, watched, required in (
        (SPEECH_SOCKET_TYPE, "sock_file", {"write", "append"}, "write"),
        (SPEECH_RELAY, "unix_stream_socket", {"connectto"}, "connectto"),
    ):
        clients = set()
        usable = False
        for rule in rules_of(object_class):
            if rule.targets and target in rule.targets and rule.permissions & watched:
                clients.update(rule.sources)
                usable |= engine in rule.sources and required in rule.permissions
        if clients != {engine}:
            fail(f"speech relay {object_class} client must be only {engine}: {sorted(clients)}")
        if not usable:
            fail(f"speech engine lacks {required} on the speech relay {object_class}")

    neverallows = [
        (
            sets.members(cil_type_name(source)),
            sets.members(cil_type_name(target)),
            object_class,
            permissions,
        )
        for policy in policies
        for source, target, object_class, permissions in cil_rules(policy, CIL_NEVERALLOW_RULE)
        if target in (SPEECH_SOCKET_TYPE.encode(), SPEECH_RELAY.encode())
    ]
    for sources, target, object_class, required in (
        (
            sets.members("domain") - {engine},
            SPEECH_SOCKET_TYPE,
            b"sock_file",
            {b"write", b"append"},
        ),
        (
            sets.members("domain") - {engine, SPEECH_RELAY},
            SPEECH_RELAY,
            b"unix_stream_socket",
            {b"connectto"},
        ),
        (
            sets.members("appdomain") | {"shell", "system_server"},
            SPEECH_RELAY,
            b"vsock_socket",
            cil_class_permissions(policies[0], b"vsock_socket"),
        ),
    ):
        # A source set can compile to separate rules. Check each source-permission
        # pair so a permission denied to one domain cannot stand in for another.
        uncovered = {(source, permission) for source in sources for permission in required}
        for left, right, kind, denied in neverallows:
            if target in right and object_class == kind:
                permissions = required if denied == (b"all",) else required.intersection(denied)
                uncovered.difference_update(
                    (source, permission) for source in sources & left for permission in permissions
                )
        if uncovered:
            fail(f"speech relay lacks the {object_class.decode()} neverallow")
    check_relay_grants(SPEECH_RELAY, "speech", rules_of, build_variant)


def check_speech_relay_init(
    archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo], speech_profile: bool
) -> None:
    engine = "kernarium_speech"
    expected = [
        [
            "service",
            engine,
            SPEECH_RELAY_BINARY,
            "5564",
            engine,
            "KSPH",
            "1",
            "24",
            "16384",
            f"--peer-type={engine}",
            "--peer-app",
            "--peer-user-zero",
            "--hold-host",
        ],
        ["class", "main"],
        ["user", "nobody"],
        ["group", "nobody"],
        ["socket", engine, "stream", "0666", "system", "system", f"u:r:{SPEECH_RELAY}:s0"],
    ]
    for name, info in infos.items():
        if "/etc/init/" not in name or not name.endswith(".rc"):
            continue
        commands = init_commands(read_small(archive, info).decode("utf-8", errors="strict"))
        if name == SPEECH_INIT_ENTRY and speech_profile:
            if commands != expected:
                fail("speech relay init service differs from the reviewed profile")
        elif any(
            SPEECH_RELAY_BINARY in fields
            or fields[:2] == ["service", engine]
            or (
                fields[0] in {"start", "exec_start", "restart", "enable"} and fields[1:] == [engine]
            )
            or (
                len(fields) == 3
                and fields[0] == "setprop"
                and fields[1] in {"ctl.start", "ctl.restart"}
                and fields[2] == engine
            )
            for fields in commands
        ):
            fail(f"{name} declares a second speech relay")


def check_clipboard_init(payload: str) -> None:
    """Section 3.6. Pin the listener profile, its socket and its only startup action."""
    lines = [" ".join(line.split("#", 1)[0].split()) for line in payload.splitlines()]
    lines = [line for line in lines if line]
    expected = [
        f"service {CLIP_SERVICE} {CLIP_BINARY} 5562 {CLIP_SERVICE} - 1 44 393264",
        "class main",
        "user nobody",
        "group nobody",
        "disabled",
        f"socket {CLIP_SERVICE} stream 0660 system system u:r:{CLIP_RELAY}:s0",
        f"on property:{CLIP_BOOT_PROP}=1",
        f"start {CLIP_SERVICE}",
    ]
    if lines != expected:
        fail("clipboard relay init service or boot trigger differs from the reviewed block")


def check_clipboard_service_files(
    archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]
) -> None:
    for name, info in infos.items():
        if "/etc/init/" not in name or not name.endswith(".rc"):
            continue
        payload = read_small(archive, info).decode("utf-8", errors="strict")
        if name == CLIP_INIT_RC:
            check_clipboard_init(payload)
            continue
        for fields in init_commands(payload):
            direct = fields[0] in {"start", "exec_start", "restart", "enable"} and fields[1:] == [
                CLIP_SERVICE
            ]
            control = (
                len(fields) == 3
                and fields[0] == "setprop"
                and fields[1] in {"ctl.start", "ctl.restart", "ctl.interface_start"}
                and fields[2] == CLIP_SERVICE
            )
            if CLIP_BINARY in fields or direct or control:
                fail(f"{name} starts a second clipboard relay or bypasses its boot trigger")


def check_adbd_launch_policy(contexts: list[str], policies: tuple[bytes, ...]) -> None:
    """adbd may read the launch properties and the debugging setting it acts on, and no
    application may read the installation's adb key."""
    key_label = property_label(ADB_KEY_PROPERTY, contexts) or "default_prop"
    if key_label != ADB_KEY_PROPERTY_TYPE:
        fail(
            f"{ADB_KEY_PROPERTY} is labelled {key_label}, not {ADB_KEY_PROPERTY_TYPE} "
            "(overlay/sepolicy/system_ext/private/property_contexts): every application could read "
            "the key that the host makes for the installation"
        )
    members = {
        member
        for policy in policies
        for attribute in ADB_KEY_APP_ATTRIBUTES
        for member in cil_attribute_members(policy, attribute)
    }
    if not any(cil_attribute_members(policy, "appdomain") for policy in policies):
        fail(
            "the policy lists no type for appdomain: the check could not tell who runs applications"
        )
    for domain in (*ADB_KEY_APP_DOMAINS, *sorted(members - set(ADB_KEY_APP_DOMAINS))):
        if cil_allows_file_read(policies, domain, key_label):
            fail(
                f"{domain} may read {ADB_KEY_PROPERTY}, labelled {key_label}: an application could "
                "read the key that the host makes for the installation"
            )
    for name in ADBD_LAUNCH_PROPERTIES + ADBD_DEBUGGING_PROPERTIES:
        label = property_label(name, contexts) or "default_prop"
        if not cil_allows_file_read(policies, "adbd", label):
            fail(f"adbd may not read {name}, labelled {label}: it would ignore it")


# The prefixes that init accepts in a vendor script without asking the policy
# (system/core/init/action_parser.cpp, IsActionableProperty).
INIT_PARTNER_PREFIXES = (
    "init.svc.vendor.",
    "ro.vendor.",
    "persist.vendor.",
    "vendor.",
    "init.svc.odm.",
    "ro.odm.",
    "persist.odm.",
    "odm.",
    "ro.boot.",
)


def check_vendor_init_triggers(
    actions: dict[str, list[str]], contexts: list[str], policies: tuple[bytes, ...], where: str = ""
) -> None:
    """Every property that an init trigger of a vendor or odm script names is readable by vendor_init.

    Init parses such a script in the vendor_init subcontext and drops a trigger
    whose property that domain may not read ("unexported property trigger"), so a
    service that only such a trigger starts never runs. The platform's
    neverallow keeps vendor_init off system_internal_prop types, and init.svc.<name>
    is one of them for every service but a few.
    """
    for trigger in actions:
        for name in INIT_PROPERTY_TRIGGER.findall(trigger):
            if name.startswith(INIT_PARTNER_PREFIXES):
                continue
            label = property_label(name, contexts) or "default_prop"
            if not cil_allows_file_read(policies, "vendor_init", label):
                fail(
                    f"{where}the trigger 'on {trigger}' names {name}, labelled {label}, which "
                    "vendor_init may not read; init drops the trigger"
                )


def cil_allows_property_set(policies: tuple[bytes, ...], domain: str, label: str) -> bool:
    """Whether a domain may set the properties of a label, directly or through attributes."""
    setters = cil_types_and_attributes(policies, domain)
    settable = cil_types_and_attributes(policies, label)
    return any(
        cil_type_name(source) in setters
        and cil_type_name(target) in settable
        and b"set" in permissions
        for policy in policies
        for source, target, _object_class, permissions in cil_rules(policy, CIL_PROPERTY_SET_RULE)
    )


def check_venus_option_policy(contexts: list[str], policies: tuple[bytes, ...]) -> None:
    """vendor_init may set the Venus driver option, and every domain that loads the driver may read it."""
    label = property_label(VENUS_PERF_PROPERTY, contexts) or "default_prop"
    if not cil_allows_property_set(policies, "vendor_init", label):
        fail(
            f"vendor_init may not set {VENUS_PERF_PROPERTY}, labelled {label}: Venus would "
            "allocate asynchronously"
        )
    for domain in VENUS_DRIVER_DOMAINS:
        if not cil_allows_file_read(policies, domain, label):
            fail(
                f"{domain} may not read {VENUS_PERF_PROPERTY}, labelled {label}: Venus would "
                "allocate asynchronously there"
            )


# lmkd's GPU-aware reclaim (route p0027): while the virtio-gpu driver reports host graphics memory
# pressure in this sysfs file, lmkd ends the cached app that holds the most of it. The product turns
# it on with a property; the binary, the property's label and lmkd's access to the file's type are
# what make that work, and none of them fails loudly when it is missing.
LMKD_BINARY = "SYSTEM/bin/lmkd"
LMKD_GPU_RECLAIM_PROPERTY = "ro.lmk.gpu_reclaim"
LMKD_GPU_REPORT_PATH = "/sys/class/drm/card0/gpu_memory_report"
LMKD_GPU_REPORT_GENFS_PATH = "/devices/virtio-uml-cmdline/virtio-uml.0/drm/card0/gpu_memory_report"
LMKD_GPU_REPORT_TYPE = "sysfs_gpu_memory"
# The directories on the way to the file carry the virtio-gpu device's own type.
LMKD_GPU_DEVICE_TYPE = "sysfs_gpu"
# What only the p0027 topic puts in lmkd.
LMKD_GPU_MARKERS = (
    LMKD_GPU_RECLAIM_PROPERTY.encode(),
    LMKD_GPU_REPORT_PATH.encode(),
    b"graphics memory pressure",
)
CIL_GENFS_RULE = re.compile(rb'^\(genfscon sysfs "([^"]*)" (?:\w+ )?\(\S+ \S+ (\S+) ', re.MULTILINE)


# Boot receivers the product disables by default (config/kernarium_boot_components.xml): each runs
# at every boot, most in a process of its own, for nothing this machine needs then. Each entry is a
# package and the receiver's class as the file writes it.
BOOT_COMPONENTS_FILE = "SYSTEM_EXT/etc/sysconfig/kernarium_boot_components.xml"
BOOT_COMPONENTS = (
    ("com.android.rkpdapp", ".BootReceiver"),
    ("android.ext.services", "com.android.adservices.service.common.AdExtBootCompletedReceiver"),
    ("com.android.managedprovisioning", ".BootReminder"),
    (
        "com.android.healthconnect.controller",
        "com.android.healthconnect.controller.safetycenter.SafetySourceBroadcastReceiver",
    ),
    ("com.android.settings", "com.android.settings.development.Enable16KBootReceiver"),
    ("com.android.settings", "com.android.settings.fuelgauge.batteryusage.BootBroadcastReceiver"),
    ("com.android.settings", "com.android.settings.dream.BootBroadcastReceiver"),
    ("com.android.settings", "com.android.settings.sim.receivers.SimCompleteBootReceiver"),
    ("com.android.settings", "com.android.settings.safetycenter.IdentityCheckSafetySource"),
    (
        "com.android.settings",
        "com.android.settings.network.telephony.satellite.quicksettings.SatelliteTileStateReceiver",
    ),
    ("com.android.settings", "com.android.settings.fuelgauge.BatterySettingsMigrateChecker"),
    ("com.android.settings", "com.android.settings.safetycenter.SafetySourceBroadcastReceiver"),
    ("com.android.settings", "com.android.settings.privatespace.PrivateSpaceBroadcastReceiver"),
    ("com.android.settings", "com.android.settings.shortcut.ShortcutsUpdateReceiver"),
    (
        "com.android.settings",
        "com.android.settings.fuelgauge.batteryusage.BatteryUsageBroadcastReceiver",
    ),
    ("com.android.providers.calendar", ".CalendarReceiver"),
    ("com.android.statementservice", "com.android.statementservice.domain.BootCompletedReceiver"),
    ("org.lineageos.lineageparts", "org.lineageos.lineageparts.BootReceiver"),
    ("com.android.shell", "com.android.shell.HeapDumpReceiver"),
    ("com.android.packageinstaller", "com.android.packageinstaller.common.TemporaryFileManager"),
    (
        "com.android.permissioncontroller",
        "com.android.permissioncontroller.permission.service.LocationAccessCheck"
        "$SetupPeriodicBackgroundLocationAccessCheck",
    ),
    (
        "com.android.permissioncontroller",
        "com.android.permissioncontroller.privacysources.SetupPeriodicNotificationListenerCheck",
    ),
    (
        "com.android.permissioncontroller",
        "com.android.permissioncontroller.privacysources.SafetyCenterReceiver",
    ),
    (
        "com.android.permissioncontroller",
        "com.android.permissioncontroller.safetycenter.service.SafetyCenterBackgroundRefreshJobService"
        "$SetupSafetyCenterBackgroundRefreshReceiver",
    ),
    (
        "com.android.permissioncontroller",
        "com.android.permissioncontroller.permission.service.v34.SafetyLabelChangesJobService$Receiver",
    ),
    (
        "com.android.permissioncontroller",
        "com.android.permissioncontroller.privacysources.AccessibilityOnBootReceiver",
    ),
)
# The 4 GiB phone heap values, which replace the inherited 2 GiB ones.
# ART's JIT is off, the zygote maps the boot image where dex2oat built it rather than relocating it
# (-Xnorelocate, which AndroidRuntime passes on from dalvik.vm.extra-opts), and ART reads no odex or
# vdex file ahead as it opens one: the vendor values replace the system ones, and no partition
# loaded after the vendor's sets them again.
DALVIK_JIT_PROPERTY = "dalvik.vm.usejit"
DALVIK_EXTRA_OPTIONS_PROPERTY = "dalvik.vm.extra-opts"
DALVIK_VENDOR_PROPERTIES = (
    (DALVIK_JIT_PROPERTY, "false"),
    (DALVIK_EXTRA_OPTIONS_PROPERTY, "-Xnorelocate"),
    ("dalvik.vm.madvise.odexfile.size", "0"),
    ("dalvik.vm.madvise.vdexfile.size", "0"),
)
# The boot image's files hold the image uncompressed (PRODUCT_DEX_PREOPT_BOOT_FLAGS), so the zygote maps
# them: each file is at least as long as the image its header describes (ImageHeader::image_size_, after
# the magic, the version and three other 32-bit fields).
BOOT_IMAGE_FILE = re.compile(r"^SYSTEM/framework/arm64/boot[^/]*\.art$")
# With 32-bit applications the arm boot image, which the secondary zygote maps, too.
MULTILIB_BOOT_IMAGE_FILE = re.compile(r"^SYSTEM/framework/arm(?:64)?/boot[^/]*\.art$")
BOOT_IMAGE_MAGIC = b"art\n"
BOOT_IMAGE_SIZE_OFFSET = 20
DALVIK_JIT_LATER_PROPERTIES = ("ODM/etc/build.prop", "PRODUCT/etc/build.prop")
# Every reason ART Service compiles for, with the filter the product gives it: verify at first boot, after an
# update and in idle maintenance, which leave the system's verify applications as they are, and for every
# installation, which the system server compiles speed afterwards in the background (after-install, route
# p0007); speed for the others.
DEXOPT_FILTERS = {
    "post-boot": "speed",
    "first-boot": "verify",
    "boot-after-ota": "verify",
    "boot-after-mainline-update": "verify",
    "install": "verify",
    "install-fast": "verify",
    "install-bulk": "verify",
    "install-bulk-secondary": "verify",
    "install-bulk-downgraded": "verify",
    "install-bulk-secondary-downgraded": "verify",
    "after-install": "speed",
    "bg-dexopt": "verify",
    "ab-ota": "speed",
    "inactive": "speed",
    "cmdline": "speed",
    "shared": "speed",
}
DALVIK_HEAP_PROPERTIES = {
    "dalvik.vm.heaptargetutilization": "0.6",
    "dalvik.vm.heapminfree": "8m",
    "dalvik.vm.heapmaxfree": "16m",
}


def disabled_components(
    archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo], name: str
) -> tuple[tuple[str | None, str | None], ...]:
    """The package and class of each component a sysconfig file disables, in its order; the file does
    nothing else."""
    try:
        root = ET.fromstring(read_small(archive, infos[name]))
    except ET.ParseError as parse_error:
        fail(f"{name} is not XML: {parse_error}")
    found = []
    for override in root:
        if override.tag != "component-override":
            fail(f"{name} holds <{override.tag}>, not only component overrides")
        for component in override:
            if component.tag != "component" or component.get("enabled") != "false":
                fail(f"{name} does more than disable a component")
            found.append((override.get("package"), component.get("class")))
    return tuple(found)


def check_boot_components(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The reviewed boot receivers are disabled by default, and nothing else is overridden."""
    found = disabled_components(archive, infos, BOOT_COMPONENTS_FILE)
    if found != BOOT_COMPONENTS:
        fail(
            f"{BOOT_COMPONENTS_FILE} disables {found}, not the reviewed receivers "
            f"{BOOT_COMPONENTS}: a change to the list is a reviewed change to this verifier too"
        )


# The product's sounds (overlay/lineage_andarium.mk): of the ringtones, notification and alarm sounds only the
# defaults stay, and every UI sound. init loads the build properties of the partitions in this order, and a
# later file replaces an earlier one's value.
SOUND_PROPERTY_FILES = (
    "SYSTEM/build.prop",
    "SYSTEM_EXT/etc/build.prop",
    "VENDOR/build.prop",
    "ODM/etc/build.prop",
    "PRODUCT/etc/build.prop",
)
SOUND_DIRECTORY = "PRODUCT/media/audio/"
SOUND_DEFAULTS = {
    "alarms": "ro.config.alarm_alert",
    "notifications": "ro.config.notification_sound",
    "ringtones": "ro.config.ringtone",
}


def check_sound_library(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The ringtone, notification and alarm directories hold their default sound alone, and UI sounds remain."""
    properties: dict[str, str] = {}
    for name in SOUND_PROPERTY_FILES:
        if name in infos:
            properties.update(
                parse_properties(read_small(archive, infos[name]).decode("utf-8", errors="strict"))
            )
    for directory, key in SOUND_DEFAULTS.items():
        prefix = f"{SOUND_DIRECTORY}{directory}/"
        found = sorted(
            name[len(prefix) :]
            for name, info in infos.items()
            if name.startswith(prefix) and not info.is_dir()
        )
        default = properties.get(key)
        if not default:
            fail(f"no build property file sets {key}")
        if found != [default]:
            fail(f"{prefix} holds {found}, not the default {key}={default} alone")
    if not any(
        name.startswith(f"{SOUND_DIRECTORY}ui/") and not info.is_dir()
        for name, info in infos.items()
    ):
        fail(f"{SOUND_DIRECTORY}ui/ holds no sound: the platform's UI sounds are missing")


def check_dalvik_heap(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The vendor properties carry the product's heap values once each."""
    lines = (
        read_small(archive, infos["VENDOR/build.prop"])
        .decode("utf-8", errors="strict")
        .splitlines()
    )
    for name, expected in DALVIK_HEAP_PROPERTIES.items():
        values = [
            line.partition("=")[2].strip() for line in lines if line.partition("=")[0] == name
        ]
        if values != [expected]:
            fail(f"unexpected vendor heap property {name}: {values}, expected {expected!r}")


def check_dalvik_jit(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The vendor properties turn ART's JIT and the boot image's relocation off, and nothing loaded
    later turns them on."""

    def values(name: str, key: str) -> list[str]:
        if name not in infos:
            return []
        lines = read_small(archive, infos[name]).decode("utf-8", errors="strict").splitlines()
        return [line.partition("=")[2].strip() for line in lines if line.partition("=")[0] == key]

    for key, expected in DALVIK_VENDOR_PROPERTIES:
        if values("VENDOR/build.prop", key) != [expected]:
            fail(
                f"unexpected vendor {key}: {values('VENDOR/build.prop', key)}, expected {expected!r}"
            )
        for name in DALVIK_JIT_LATER_PROPERTIES:
            if values(name, key):
                fail(f"{name} sets {key} after the vendor's: {values(name, key)}")


def check_boot_image_storage(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """Every file of the boot image holds its image uncompressed."""
    boot_image_file = MULTILIB_BOOT_IMAGE_FILE if ABI.thirty_two_bit else BOOT_IMAGE_FILE
    for name, info in sorted(infos.items()):
        if not boot_image_file.match(name):
            continue
        with archive.open(info) as stream:
            header = stream.read(BOOT_IMAGE_SIZE_OFFSET + 4)
        if len(header) < BOOT_IMAGE_SIZE_OFFSET + 4 or header[:4] != BOOT_IMAGE_MAGIC:
            fail(f"{name} is not an ART image")
        image_size = int.from_bytes(header[BOOT_IMAGE_SIZE_OFFSET:][:4], "little")
        if info.file_size < image_size:
            fail(
                f"{name} holds a compressed image: {info.file_size} bytes for an image of {image_size}"
            )


def check_dexopt_filters(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The vendor properties give every dexopt reason the product's filter, and nothing loaded later
    changes one."""

    def values(name: str) -> dict[str, list[str]]:
        found: dict[str, list[str]] = {}
        if name not in infos:
            return found
        for line in read_small(archive, infos[name]).decode("utf-8", errors="strict").splitlines():
            key, _, value = line.partition("=")
            if key.startswith("pm.dexopt."):
                found.setdefault(key, []).append(value.strip())
        return found

    vendor = values("VENDOR/build.prop")
    for reason, expected in DEXOPT_FILTERS.items():
        key = f"pm.dexopt.{reason}"
        if vendor.get(key) != [expected]:
            fail(f"unexpected vendor {key}: {vendor.get(key, [])}, expected {expected!r}")
    for name in DALVIK_JIT_LATER_PROPERTIES:
        later = sorted(key for key in values(name) if key[len("pm.dexopt.") :] in DEXOPT_FILTERS)
        if later:
            fail(f"{name} sets {', '.join(later)} after the vendor's")


def check_lmkd_gpu_reclaim(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """lmkd holds the GPU reclaim of route p0027, and the product turns it on."""
    info = infos.get(LMKD_BINARY)
    if info is None or info.is_dir():
        fail(f"{LMKD_BINARY} is missing")
    payload = read_small(archive, info, 64 << 20)
    for marker in LMKD_GPU_MARKERS:
        if marker not in payload:
            fail(
                f"{LMKD_BINARY} lacks {marker.decode()!r}: the p0027 topic is missing from the "
                "build, so lmkd would never end the app that holds the host's graphics memory"
            )
    values = [
        line.partition("=")[2].strip()
        for line in read_small(archive, infos["PRODUCT/etc/build.prop"])
        .decode("utf-8", errors="strict")
        .splitlines()
        if line.partition("=")[0] == LMKD_GPU_RECLAIM_PROPERTY
    ]
    if values != ["true"]:
        fail(f"unexpected product property {LMKD_GPU_RECLAIM_PROPERTY}: {values}")


def cil_allows(
    policies: tuple[bytes, ...], domain: str, label: str, object_class: str, permissions: set[str]
) -> bool:
    """Whether a domain holds every one of the permissions of an object class on a label, summed
    over the allow rules that reach it directly or through attributes."""
    subjects = cil_types_and_attributes(policies, domain)
    objects = cil_types_and_attributes(policies, label)
    granted: set[str] = set()
    # The pattern's class group is \w+ over bytes: ASCII, so equal bytes are equal names.
    wanted = object_class.encode()
    for policy in policies:
        for source, target, rule_class, rule_permissions in cil_rules(policy, CIL_ALLOW_RULE):
            if (
                rule_class == wanted
                and cil_type_name(source) in subjects
                and cil_type_name(target) in objects
            ):
                granted.update(permission.decode() for permission in rule_permissions)
    return permissions <= granted


def check_lmkd_gpu_policy(
    contexts: list[str], policies: tuple[bytes, ...], vendor_policy: bytes
) -> None:
    """lmkd may read the setting, the report file has its own sysfs type that the vendor's
    genfs_contexts gives it, and lmkd may walk to the file and read and write it."""
    label = property_label(LMKD_GPU_RECLAIM_PROPERTY, contexts) or "default_prop"
    if not cil_allows_file_read(policies, "lmkd", label):
        fail(
            f"lmkd may not read {LMKD_GPU_RECLAIM_PROPERTY}, labelled {label}: it would keep the "
            "GPU reclaim off"
        )
    if "sysfs_type" not in cil_types_and_attributes(policies, LMKD_GPU_REPORT_TYPE):
        fail(
            f"{LMKD_GPU_REPORT_TYPE} is not a sysfs type of the policy: the report file cannot "
            "be labelled"
        )
    genfs = {
        match.group(1).decode(): CIL_PLATFORM_VERSION_SUFFIX.sub("", match.group(2).decode())
        for match in CIL_GENFS_RULE.finditer(vendor_policy)
    }
    if genfs.get(LMKD_GPU_REPORT_GENFS_PATH) != LMKD_GPU_REPORT_TYPE:
        fail(
            f"the vendor policy does not label {LMKD_GPU_REPORT_GENFS_PATH} {LMKD_GPU_REPORT_TYPE} "
            f"(it has {genfs.get(LMKD_GPU_REPORT_GENFS_PATH)}): lmkd could not open the report"
        )
    if not cil_allows(policies, "lmkd", LMKD_GPU_REPORT_TYPE, "file", {"open", "read", "write"}):
        fail(f"lmkd may not open, read and write {LMKD_GPU_REPORT_TYPE}: the GPU reclaim stays off")
    if not cil_allows(policies, "lmkd", LMKD_GPU_DEVICE_TYPE, "dir", {"search"}):
        fail(
            f"lmkd may not search {LMKD_GPU_DEVICE_TYPE} directories: it could not reach the "
            "report file under the virtio-gpu device"
        )


# The virtio-gpu device paces the display with a vblank timer, so the present fences of
# drm_hwcomposer are reliable. The inherited Cuttlefish property marks them unreliable, which
# keeps SurfaceFlinger from taking present timestamps from them (service.sf.present_timestamp)
# and the Vulkan loader from exposing VK_GOOGLE_display_timing.
PRESENT_FENCE_PROPERTY = "ro.vendor.hwc.drm.present_fence_not_reliable"
FALSE_PROPERTY_VALUES = {"0", "n", "no", "off", "false"}
# The inherited Cuttlefish configuration adds ro.adb.secure=0 to the product partition of a user
# build, and the product build.prop is read after system's and system_ext's ro.adb.secure=1, so
# the guest reads 0. adbd takes its policy from ro.boot.kernarium.adb_auth, but Settings hides
# "Revoke USB debugging authorizations" when the property is false: the user could no longer
# revoke the computers they allowed. The Cuttlefish topic (route p0001) drops the entry when the
# product sets UML_ANDROID_KEEP_ADB_SECURE.
ADB_SECURE_PROPERTY = "ro.adb.secure"
# Incremental installs (adb install --incremental, the Incremental FS service) need this
# vendor property and the kernel's incfs.
INCREMENTAL_PROPERTY = "ro.incremental.enable"


def property_assignments(payload: str) -> list[tuple[str, str]]:
    """Every assignment of a property file, as init reads one: blanks around a line, a key and a value
    are dropped, a line that starts with # is a comment, and a line without = is nothing."""
    assignments: list[tuple[str, str]] = []
    for line in payload.splitlines():
        line = line.strip()
        key, separator, value = line.partition("=")
        if separator and not line.startswith("#"):
            assignments.append((key.strip(), value.strip()))
    return assignments


def parse_properties(payload: str) -> dict[str, str]:
    """The properties of a file by name, the last assignment of a name winning."""
    return dict(property_assignments(payload))


def check_property_file(archive: zipfile.ZipFile, info: zipfile.ZipInfo) -> None:
    if info.file_size > 1 << 20:
        fail(f"property file is unexpectedly large: {info.filename}")
    payload = archive.read(info).decode("utf-8", errors="strict")
    # Every assignment counts, not only the one that wins: a file that ends with the pinned value
    # still defines the property another way above it, and which definition a loader keeps depends on
    # the order of the files.
    for key, value in property_assignments(payload):
        if key in COMPILER_PROPERTIES and value != ABI.vendor_properties.get(key, ""):
            fail(
                f"{info.filename} sets {key}={value!r}, not "
                f"{ABI.vendor_properties.get(key, '')!r}: the compiler's variant and features are "
                "the vendor partition's alone, and another property file would override or "
                "contradict it"
            )
    for key, value in parse_properties(payload).items():
        if key.startswith("ro.virtual_ab."):
            fail(f"Virtual A/B property is forbidden in {info.filename}: {key}")
        if key == "ro.build.ab_update" and value == "true":
            fail(f"A/B update property is enabled in {info.filename}")
        abi_property = ABI_PROPERTY.fullmatch(key)
        if abi_property is not None:
            expected = ABI.expected_abis[abi_property.group(1)]
            if value != expected:
                fail(f"unexpected ABI in {info.filename}: {key}={value!r}, not {expected!r}")
        if key == "ro.zygote" and value != ABI.vendor_properties["ro.zygote"]:
            fail(f"unexpected zygote in {info.filename}: {value}")
        # Only a track that asks for the deep buffer reaches it: the property would also send
        # flagless media to it (including a game's music), and with it the game's latency.
        if key.strip() == AUDIO_DEEP_BUFFER_MEDIA:
            fail(
                f"{AUDIO_DEEP_BUFFER_MEDIA} is set in {info.filename}: media would no longer "
                "keep the primary output unless it asks for the deep buffer"
            )
        if key == OVERLAY_THEME_PROPERTY and (
            info.filename != NAVIGATION_DEFAULT_FILE or value != NAVIGATION_GESTURAL_OVERLAY
        ):
            fail(
                f"{info.filename} sets {key}={value}: only {NAVIGATION_DEFAULT_FILE} names a default "
                f"overlay, and only {NAVIGATION_GESTURAL_OVERLAY}, the gesture navigation default"
            )
        if key == SAFE_MODE_PROPERTY:
            fail(
                f"{info.filename} sets {key}={value}: only the host's one-shot safe-mode argument sets it, "
                "and an image that set it always would start in Android's safe mode at every boot"
            )
        if key == MOTION_ORIENTATION_PROPERTY:
            fail(
                f"{info.filename} sets {key}={value}: the launch alone states whether the host feeds the "
                "device-orientation sensor"
            )
        if key == MOTION_COMPASS_PROPERTY:
            fail(
                f"{info.filename} sets {key}={value}: the launch alone states whether the host has a "
                "magnetometer, which lists the sensor and declares the compass feature"
            )
        if key == DISPLAY_CUTOUT_PROPERTY:
            fail(
                f"{info.filename} sets {key}: the launch alone states the shape of the host's screens"
            )
        if key == BLUETOOTH_PROPERTY:
            fail(
                f"{info.filename} sets {key}={value}: the launch alone states whether the host offers "
                "Bluetooth; a property file that set it would start the HAL and declare the features at "
                "every boot"
            )
        if (
            key.startswith("bluetooth.profile.")
            and key.endswith(".enabled")
            and key not in BLUETOOTH_STACK_PROPERTIES
            and value.lower() not in FALSE_PROPERTY_VALUES
        ):
            fail(
                f"{info.filename} enables {key}: the stack's profile set is GATT alone, and "
                f"{BLUETOOTH_STACK_RC} turns off only the profiles it names, so another enabled profile "
                "would run for a host that offers Bluetooth"
            )
        if key == "persist.sys.usb.config":
            fail(
                f"{info.filename} sets {key}={value}: USB debugging is off on a fresh data "
                "partition, and AdbService records the user's choice there"
            )
        if key == ADB_SECURE_PROPERTY and value.lower() in FALSE_PROPERTY_VALUES:
            fail(
                f"{info.filename} sets {key}={value}: adb authorization is the stock one, and "
                "Settings hides the revocation of allowed computers when the property is false; "
                "the Cuttlefish topic (route p0001) drops the inherited Cuttlefish value at its source"
            )
        if key == PRESENT_FENCE_PROPERTY and value.lower() not in FALSE_PROPERTY_VALUES:
            fail(
                f"{info.filename} marks the present fences unreliable: {key}={value}; "
                "the virtio-gpu display is paced by a vblank timer"
            )


def thirty_two_bit_apps(archive: zipfile.ZipFile) -> bool:
    """Whether the iDroid build configuration the image records chooses 32-bit
    applications. An image without the record, or whose record predates the
    option, is the 64-bit-only product."""
    try:
        info = archive.getinfo(IDROID_BUILD_CONFIG)
    except KeyError:
        return False
    lines = read_small(archive, info).decode("utf-8", errors="strict").splitlines()
    on, off = f"{THIRTY_TWO_BIT_OPTION}=y", f"# {THIRTY_TWO_BIT_OPTION} is not set"
    if on in lines and off in lines:
        fail(f"{IDROID_BUILD_CONFIG} both sets and leaves out {THIRTY_TWO_BIT_OPTION}")
    return on in lines


def check_abi_properties(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The partitions state the product's ABIs. On the 64-bit-only product the
    32-bit list is empty, the vendor describes the 64-bit zygote and no second
    architecture, and no part of a 32-bit runtime is present. With 32-bit
    applications the vendor describes both zygotes and the second architecture,
    the 32-bit runtime is present and the secondary zygote does not start at
    boot (check_secondary_zygote)."""
    for name, partition in ABI_LIST_PROPERTY_FILES.items():
        properties = parse_properties(
            read_small(archive, infos[name]).decode("utf-8", errors="strict")
        )
        for suffix in ("abilist", "abilist32", "abilist64"):
            key = f"ro.{partition}.product.cpu.{suffix}"
            if properties.get(key) != ABI.expected_abis[suffix]:
                fail(f"{name} lacks {key}={ABI.expected_abis[suffix]}: {properties.get(key)!r}")
    vendor = parse_properties(
        read_small(archive, infos["VENDOR/build.prop"]).decode("utf-8", errors="strict")
    )
    for key, expected in ABI.vendor_properties.items():
        if vendor.get(key) != expected:
            fail(f"VENDOR/build.prop lacks {key}={expected}: {vendor.get(key)!r}")
    if not ABI.thirty_two_bit:
        for key in sorted(vendor):
            if key.startswith(SECOND_ARCH_PROPERTY_PREFIXES) and vendor[key]:
                fail(f"VENDOR/build.prop describes a second architecture: {key}={vendor[key]}")
    if vendor.get(INCREMENTAL_PROPERTY) != "1":
        fail(
            f"VENDOR/build.prop lacks {INCREMENTAL_PROPERTY}=1: {vendor.get(INCREMENTAL_PROPERTY)!r}"
        )
    system = parse_properties(
        read_small(archive, infos["SYSTEM/build.prop"]).decode("utf-8", errors="strict")
    )
    if system.get("ro.product.cpu.abi") != ABI.expected_abis["abi"]:
        fail(
            f"SYSTEM/build.prop lacks ro.product.cpu.abi=arm64-v8a: {system.get('ro.product.cpu.abi')!r}"
        )
    if ABI.thirty_two_bit:
        missing = sorted(MULTILIB_REQUIRED_ENTRIES - set(infos))
        if missing:
            fail(
                f"32-bit runtime entries are missing with 32-bit applications: {', '.join(missing)}"
            )
    else:
        for entry in sorted(infos):
            if entry in THIRTY_TWO_BIT_RUNTIME_ENTRIES or entry.startswith(
                THIRTY_TWO_BIT_RUNTIME_DIRECTORIES
            ):
                fail(f"32-bit runtime entry in a 64-bit-only product: {entry}")
    check_secondary_zygote(archive, infos)


def check_secondary_zygote(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """No product starts the 32-bit secondary zygote at boot. init.rc starts it only for zygote32_64,
    whose secondary zygote is the 64-bit one; with 32-bit applications the multilib script defines it
    disabled and starts it on each request of the system server."""
    init_actions_by_trigger: list[tuple[str, list[str]]] = []
    for line in read_small(archive, infos[INIT_RC]).decode("utf-8", errors="strict").splitlines():
        words = line.split("#", 1)[0].split()
        if not words:
            continue
        if words[0] in ("on", "service", "import"):
            init_actions_by_trigger.append((" ".join(words), []))
        elif init_actions_by_trigger:
            init_actions_by_trigger[-1][1].append(" ".join(words))
    for header, commands in init_actions_by_trigger:
        for command in commands:
            words = command.split()
            if (
                words[:1] in (["start"], ["restart"])
                and "zygote_secondary" in words[1:]
                and header != SECONDARY_ZYGOTE_INIT_RC_TRIGGER
            ):
                fail(f"{INIT_RC} starts the secondary zygote under '{header}': {command}")
    if not ABI.thirty_two_bit:
        return
    sections: list[tuple[str, list[str]]] = []
    for line in (
        read_small(archive, infos[MULTILIB_ZYGOTE_RC]).decode("utf-8", errors="strict").splitlines()
    ):
        words = line.split("#", 1)[0].split()
        if not words:
            continue
        if words[0] in ("on", "service", "import"):
            sections.append((" ".join(words), []))
        elif sections:
            sections[-1][1].append(" ".join(words))
    services = [
        options
        for header, options in sections
        if header.startswith(SECONDARY_ZYGOTE_SERVICE_PREFIX.rstrip())
    ]
    if len(services) != 1:
        fail(f"{MULTILIB_ZYGOTE_RC} defines the secondary zygote {len(services)} times")
    if "disabled" not in services[0]:
        fail(
            f"{MULTILIB_ZYGOTE_RC} does not define the secondary zygote disabled: class main would start "
            "it at boot"
        )
    for header, commands in sections:
        if not header.startswith("on ") or header == SECONDARY_ZYGOTE_REQUEST_TRIGGER:
            continue
        for command in commands:
            words = command.split()
            if words[:1] in (["start"], ["restart"]) and "zygote_secondary" in words[1:]:
                fail(
                    f"{MULTILIB_ZYGOTE_RC} starts the secondary zygote under '{header}': {command}"
                )
    requests = [
        commands for header, commands in sections if header == SECONDARY_ZYGOTE_REQUEST_TRIGGER
    ]
    if not any("start zygote_secondary" in commands for commands in requests):
        fail(
            f"{MULTILIB_ZYGOTE_RC} has no '{SECONDARY_ZYGOTE_REQUEST_TRIGGER}' action that starts the "
            "secondary zygote: the system server's request would start nothing"
        )


def oat_header_features(name: str, payload: bytes) -> tuple[int, int]:
    """The instruction set and the feature bitmap that the OAT header of an ART file records.

    dex2oat writes the features it compiled for into the header (the key-value store of these
    images keeps an empty command line). The header is where the ELF's oatdata symbol points."""
    elf = android_image.elf_format(name, payload, error)
    table = struct.unpack_from(elf.program_offset_format, payload, elf.section_offset_at)[0]
    entry_size, count = struct.unpack_from("<HH", payload, elf.section_entry_at)
    if (
        not table
        or not count
        or entry_size < struct.calcsize(elf.section_header_format)
        or table + entry_size * count > len(payload)
    ):
        fail(f"{name} has no readable section headers, so its OAT header cannot be found")
    sections = [
        struct.unpack_from(elf.section_header_format, payload, table + index * entry_size)
        for index in range(count)
    ]
    symbol_size = struct.calcsize(elf.symbol_format)
    for _, kind, _, _, offset, size, link, _, _, entry in sections:
        if kind != android_image.SHT_DYNSYM:
            continue
        if (
            link >= count
            or entry != symbol_size
            or size % symbol_size
            or offset + size > len(payload)
        ):
            fail(f"{name} has a malformed dynamic symbol table")
        _, _, _, _, string_offset, string_size, _, _, _, _ = sections[link]
        if string_offset + string_size > len(payload):
            fail(f"{name} has a dynamic string table outside the file")
        strings = payload[string_offset : string_offset + string_size]
        for position in range(offset, offset + size, symbol_size):
            fields = struct.unpack_from(elf.symbol_format, payload, position)
            if elf.elf_class == android_image.ELFCLASS32:
                symbol, value, _, _, _, section = fields
            else:
                symbol, _, _, section, value, _ = fields
            end = strings.find(b"\0", symbol)
            if section == android_image.SHN_UNDEF or end < 0 or strings[symbol:end] != b"oatdata":
                continue
            for segment in android_image.program_headers(payload):
                if (
                    segment.kind == android_image.PT_LOAD
                    and segment.address <= value < segment.address + segment.file_size
                ):
                    header = segment.offset + value - segment.address
                    if header + OAT_HEADER_SIZE > min(
                        segment.offset + segment.file_size, len(payload)
                    ):
                        fail(
                            f"{name}: the OAT header does not lie inside the file-backed part of its segment"
                        )
                    if payload[header : header + 4] != OAT_MAGIC:
                        fail(f"{name}: the oatdata symbol does not point at an OAT header")
                    version = payload[header + OAT_VERSION_OFFSET : header + OAT_VERSION_OFFSET + 4]
                    if version != OAT_VERSION:
                        fail(
                            f"{name}: the OAT version is {version!r}, not {OAT_VERSION!r}: the "
                            "layout of the header the verifier reads is that version's"
                        )
                    return struct.unpack_from("<II", payload, header + OAT_INSTRUCTION_SET_OFFSET)
    fail(f"{name} has no oatdata symbol: it is not an ART compiled file")


def atomic_instruction_counts(name: str, payload: bytes) -> tuple[int, int]:
    """The LSE atomic instructions and the load/store-exclusives among the instruction words of the
    executable segments of an AArch64 ELF.

    Compiled C++ takes its atomics from the target: with LSE the compiler emits compare-and-swap and
    the atomic read-modify-write instructions, without it a load-exclusive and store-exclusive pair.
    The masks are the encodings of CAS and CASP, of LD<op> (o3 = 0) and of SWP (o3 = 1, opc = 0), and
    of LDXR, LDAXR, STXR, STLXR and the pair forms (CASP is tested first: its top bits are the
    exclusive pair's). The rest of the atomic memory operation class is not LSE: LDAPR (FEAT_LRCPC)
    and the 64-byte loads and stores (FEAT_LS64) have o3 = 1 and another opc, and load-acquire and
    store-release are neither."""
    elf = android_image.elf_format(name, payload, error)
    android_image.check_aarch64_elf_header(name, payload, error)
    program_offset, entry_size, entry_count = android_image.program_table(elf, payload)
    atomics = exclusives = 0
    for index in range(entry_count):
        kind, flags, offset, _, _, file_size, _, _ = struct.unpack_from(
            elf.program_header_format, payload, program_offset + index * entry_size
        )
        if kind != android_image.PT_LOAD or not flags & PF_EXECUTE:
            continue
        if offset + file_size > len(payload):
            fail(f"{name} has an executable segment outside the file")
        words = array.array("I")
        words.frombytes(payload[offset : offset + file_size - file_size % 4])
        if sys.byteorder != "little":
            words.byteswap()
        for word in words:
            if word & 0xBFA07C00 == 0x08207C00:
                atomics += 1  # CASP, which shares the exclusive pair's top bits
            elif word & 0x3F800000 == 0x08000000:
                exclusives += 1
            elif (
                word & 0x3F208C00 == 0x38200000  # LD<op>
                or word & 0x3F20FC00 == 0x38208000  # SWP
                or word & 0x3FA07C00 == 0x08A07C00  # CAS
            ):
                atomics += 1
    return atomics, exclusives


def check_compiler_targets(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The vendor properties describe the compiler of the code the image packages.

    The vendor partition and the system partition come from one build only when the code says so: a
    current vendor partition beside an older boot image or native libraries would carry properties
    that no code agrees with."""
    features = ABI.vendor_properties["dalvik.vm.isa.arm64.features"].split(",")
    arm64_bitmap = OAT_ARM64_VARIANT_FEATURES
    for feature in features:
        arm64_bitmap |= OAT_ARM64_FEATURE_BITS[feature]
    boot_images = [
        (BOOT_OAT_ARM64, OAT_INSTRUCTION_SET_ARM64, arm64_bitmap, "dalvik.vm.isa.arm64.features")
    ]
    if ABI.thirty_two_bit:
        boot_images.append(
            (
                BOOT_OAT_ARM,
                OAT_INSTRUCTION_SET_THUMB2,
                OAT_ARM_DEFAULT_FEATURES,
                "dalvik.vm.isa.arm.features",
            )
        )
    for entry, instruction_set, bitmap, property_name in boot_images:
        recorded = oat_header_features(entry, read_small(archive, infos[entry], BOOT_OAT_LIMIT))
        if recorded != (instruction_set, bitmap):
            fail(
                f"{entry} was compiled for instruction set {recorded[0]} with the feature bitmap "
                f"{recorded[1]:#x}, not {instruction_set} with {bitmap:#x}: the vendor property "
                f"{property_name}={ABI.vendor_properties[property_name]} describes another "
                "build's compiler"
            )
    atomics, exclusives = atomic_instruction_counts(
        NATIVE_TARGET_LIBRARY,
        read_small(archive, infos[NATIVE_TARGET_LIBRARY], NATIVE_LIBRARY_LIMIT),
    )
    if atomics <= exclusives:
        fail(
            f"{NATIVE_TARGET_LIBRARY} has {atomics} LSE atomic instructions and {exclusives} "
            "load/store-exclusives: the native code was not compiled for ARMv8.2-A, which the "
            "image's compiler properties describe"
        )


def check_erofs_policy(
    archive: zipfile.ZipFile,
    infos: dict[str, zipfile.ZipInfo],
    misc_info: dict[str, str],
) -> None:
    """The images were built with the product's one compressor and cluster size."""
    compressor, pcluster_size = erofs_parameters()
    if misc_info.get("erofs_default_compressor") != compressor:
        fail(
            f"erofs_default_compressor must be {compressor}: "
            f"{misc_info.get('erofs_default_compressor')!r}"
        )
    if misc_info.get("erofs_pcluster_size") != pcluster_size:
        fail(
            f"erofs_pcluster_size must be {pcluster_size}: {misc_info.get('erofs_pcluster_size')!r}"
        )
    for key in sorted(misc_info):
        if key in EROFS_FORBIDDEN_POLICY or EROFS_PARTITION_POLICY.match(key):
            fail(f"EROFS policy beyond the product's two parameters is set: {key}")
    hints = infos.get(EROFS_COMPRESS_HINTS_ENTRY)
    if hints is None:
        fail(f"{EROFS_COMPRESS_HINTS_ENTRY} is missing: the .apex files would be compressed")
    tracked_hints = (
        android_image.ANDROID_ROOT / "overlay/config/erofs_compress_hints.txt"
    ).read_bytes()
    if read_small(archive, hints) != tracked_hints:
        fail("EROFS compress hints differ from the tracked product file")
    if misc_info.get("erofs_default_compress_hints") is None:
        fail("erofs_default_compress_hints is not set")
    for partition in READ_ONLY_PARTITIONS:
        name = f"IMAGES/{partition}.img"
        with archive.open(infos[name]) as source:
            prefix = android_image.read_image_prefix(
                source,
                android_image.EROFS_SUPERBLOCK_OFFSET + android_image.EROFS_SUPERBLOCK_SIZE,
                error,
            )
        check_erofs_superblock(name, prefix)


@functools.cache
def erofs_parameters() -> tuple[str, str]:
    return android_image.tracked_erofs_parameters(error)


def check_erofs_superblock(name: str, prefix: bytes) -> None:
    """The image is EROFS on 4 KiB blocks, compressed with the product's algorithm alone and
    with clusters larger than a block, and uses none of the extended layout options."""
    compressor = erofs_parameters()[0]
    superblock = android_image.erofs_superblock(prefix, name, error)
    if superblock.block_size_bits != 12:
        fail(f"{name} does not use 4 KiB blocks")
    if superblock.compression_algorithms != 1 << android_image.EROFS_ALGORITHM_ZSTD:
        fail(
            f"{name} is not compressed with {compressor.partition(',')[0]} alone: "
            f"algorithms {superblock.compression_algorithms:#x}"
        )
    if not superblock.feature_incompat & android_image.EROFS_FEATURE_INCOMPAT_BIG_PCLUSTER:
        fail(f"{name} has no physical cluster larger than a block")
    if superblock.feature_incompat & (
        android_image.EROFS_FEATURE_INCOMPAT_ZTAILPACKING
        | android_image.EROFS_FEATURE_INCOMPAT_FRAGMENTS
    ):
        fail(f"{name} uses an extended option (ztailpacking, fragments or dedupe)")


def check_video_encoders(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The codec list names the host's video and audio codecs, and only the video ones are enabled
    by property."""
    try:
        codecs = ET.fromstring(read_small(archive, infos["VENDOR/etc/media_codecs_c2.xml"]))
    except ET.ParseError as error:
        fail(f"VENDOR/etc/media_codecs_c2.xml is not valid XML: {error}")
    encoders = {
        codec.get("name"): codec.get("type") for codec in codecs.iterfind("./Encoders/MediaCodec")
    }
    if encoders != VIDEO_ENCODER_CODECS | AUDIO_ENCODER_CODECS:
        fail(f"the Codec2 list must name exactly the host's encoders: {encoders}")
    video_encoders = [
        codec
        for codec in codecs.iterfind("./Encoders/MediaCodec")
        if codec.get("name") in VIDEO_ENCODER_CODECS
    ]
    for codec in video_encoders:
        limits = {limit.get("name"): limit for limit in codec.iterfind("./Limit")}
        size = limits.get("size")
        if size is None or size.get("min") != VIDEO_ENCODER_MINIMUM_SIZE:
            fail(
                f"{codec.get('name')} must start at {VIDEO_ENCODER_MINIMUM_SIZE} pixels: "
                "the host lists no smaller picture"
            )
        bitrate = limits.get("bitrate")
        if (
            bitrate is None
            or (bitrate.get("range") or "").split("-")[0] != VIDEO_ENCODER_MINIMUM_BITRATE
        ):
            fail(
                f"{codec.get('name')} must start at {VIDEO_ENCODER_MINIMUM_BITRATE} bit/s: "
                "the host lists no lower bit rate"
            )
    # A decoder is one of the hardware decoders, or an update to a software decoder's limits.
    hardware_decoders = {
        codec.get("name"): codec.get("type")
        for codec in codecs.iterfind("./Decoders/MediaCodec")
        if (codec.get("name") or "").startswith("c2.v4l2.")
    }
    if hardware_decoders != VIDEO_DECODER_CODECS:
        fail(f"the Codec2 list must name the hardware decoders: {hardware_decoders}")
    audio_decoders = {
        codec.get("name"): codec.get("type")
        for codec in codecs.iterfind("./Decoders/MediaCodec")
        if codec.get("name") in AUDIO_DECODER_CODECS
    }
    if audio_decoders != AUDIO_DECODER_CODECS:
        fail(f"the Codec2 list must name the host's audio decoders: {audio_decoders}")
    decoders = list(codecs.iterfind("./Decoders/MediaCodec"))
    if any(
        (codec.get("name") or "") not in VIDEO_DECODER_CODECS
        and (codec.get("name") or "") not in AUDIO_DECODER_CODECS
        and (
            not (codec.get("name") or "").startswith("c2.android.") or codec.get("update") != "true"
        )
        for codec in decoders
    ) or len(list(codecs.iter("MediaCodec"))) != len(encoders) + len(decoders):
        fail("the Codec2 list names a codec outside the hardware codecs and the software updates")
    for codec in decoders:
        if codec.get("name") not in VIDEO_DECODER_CODECS:
            continue
        # CTS wants a decoder's width and height ranges to match, and the adaptive playback and
        # dynamic colour aspects features it implements to be published.
        limits = {limit.get("name"): limit for limit in codec.iterfind("./Limit")}
        size = limits.get("size")
        if size is None or "x" not in (size.get("min") or "") or "x" not in (size.get("max") or ""):
            fail(f"{codec.get('name')} publishes no size limit")
        features = {feature.get("name") for feature in codec.iterfind("./Feature")}
        for feature in ("adaptive-playback", "dynamic-color-aspects"):
            if feature not in features:
                fail(f"{codec.get('name')} does not publish {feature}")
    # CTS requires a hardware codec to publish what it sustains: the performance points that
    # the claims test reads and the measured frame rates that the performance tests check
    # against what they measure.
    hardware_codecs = video_encoders + [
        codec for codec in decoders if codec.get("name") in VIDEO_DECODER_CODECS
    ]
    for codec in hardware_codecs:
        limits = [limit.get("name", "") for limit in codec.iterfind("./Limit")]
        for prefix in ("performance-point-", "measured-frame-rate-"):
            if not any(name.startswith(prefix) for name in limits):
                fail(
                    f"{codec.get('name')} publishes no {prefix}* limit: "
                    "a hardware codec states its performance"
                )

    vendor = parse_properties(
        read_small(archive, infos["VENDOR/build.prop"]).decode("utf-8", errors="strict")
    )
    for key, expected in VIDEO_ENCODER_PROPERTIES.items():
        if vendor.get(key) != expected:
            fail(f"VENDOR/build.prop lacks {key}={expected}: {vendor.get(key)!r}")
    for key, expected in VIDEO_DECODER_PROPERTIES.items():
        if vendor.get(key) != expected:
            fail(f"VENDOR/build.prop lacks {key}={expected}: {vendor.get(key)!r}")
    # A codec cannot publish more than the device sustains: the service reports the pixel rate
    # as the capacity that real-time streams of its direction are counted against, and the
    # largest point must use a good share of it.
    for direction, group, key in (
        ("pixel rate", video_encoders, "ro.vendor.v4l2_codec2.video_pixel_rate"),
        (
            "decode pixel rate",
            [codec for codec in decoders if codec.get("name") in VIDEO_DECODER_CODECS],
            "ro.vendor.v4l2_codec2.video_decode_pixel_rate",
        ),
    ):
        capacity = int(vendor[key])
        largest = 0
        for codec in group:
            for limit in codec.iterfind("./Limit"):
                name = limit.get("name", "")
                if not name.startswith("performance-point-"):
                    continue
                try:
                    width, height = (int(side) for side in name.rpartition("-")[2].split("x"))
                    frame_rate = int((limit.get("range") or "").partition("-")[2])
                except ValueError:
                    fail(
                        f"{codec.get('name')} publishes a malformed {name}: {limit.get('range')!r}"
                    )
                if width * height * frame_rate > capacity:
                    fail(
                        f"{codec.get('name')} publishes {name} above the {direction} capacity "
                        f"{capacity}: {width * height * frame_rate}"
                    )
                largest = max(largest, width * height * frame_rate)
        if largest < capacity * VIDEO_MIN_CAPACITY_SHARE:
            fail(
                f"the largest performance point of the {direction} group uses {largest}, "
                f"below {VIDEO_MIN_CAPACITY_SHARE:.0%} of the capacity {capacity}"
            )
    for key, value in vendor.items():
        if (
            key.startswith(VIDEO_DECODER_PROPERTY_PREFIX)
            and key not in VIDEO_DECODER_PROPERTIES
            and value != "false"
        ):
            fail(f"VENDOR/build.prop enables a hardware decoder outside the approved set: {key}")

    ueventd = {
        line.strip()
        for line in read_small(archive, infos["VENDOR/etc/ueventd.rc"])
        .decode("utf-8", errors="strict")
        .splitlines()
    }
    if VIDEO_ENCODER_UEVENTD not in ueventd:
        fail(f"UML ueventd policy lacks the video nodes' group: {VIDEO_ENCODER_UEVENTD}")

    service_rc = read_small(archive, infos[f"VENDOR/etc/init/{VIDEO_ENCODER_SERVICE}.rc"])
    groups = {
        group
        for line in service_rc.decode("utf-8", errors="strict").splitlines()
        if line.split()[:1] == ["group"]
        for group in line.split()[1:]
    }
    if "camera" not in groups:
        fail("the video encoder service does not join the group that owns the video nodes")

    policy = read_small(
        archive, infos[f"VENDOR/etc/seccomp_policy/{VIDEO_ENCODER_SECCOMP_EXTENDED}"]
    ).decode("utf-8", errors="strict")
    allowed = {
        line.partition(":")[0].strip()
        for line in policy.splitlines()
        if not line.lstrip().startswith("#")
    }
    for call in VIDEO_ENCODER_SECCOMP_CALLS + VIDEO_CRASH_HANDLER_SECCOMP_CALLS:
        if call not in allowed:
            fail(f"the video codec seccomp policy does not allow {call}")

    contexts = read_small(archive, infos["VENDOR/etc/selinux/vendor_file_contexts"]).decode(
        "utf-8", errors="strict"
    )
    if not any(
        "c2-service-v4l2" in line and line.split()[-1:] == ["u:object_r:mediacodec_exec:s0"]
        for line in contexts.splitlines()
        if not line.lstrip().startswith("#")
    ):
        fail("the video encoder service is not labeled mediacodec_exec")


def check_audio_codecs(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    """The host's AAC store runs as mediacodec, may listen on vsock, registers its instance, and
    the media module holds no software AAC, H.264 or HEVC."""
    service_rc = read_small(archive, infos[f"VENDOR/etc/init/{AUDIO_CODEC_SERVICE}.rc"])
    if f"/vendor/bin/hw/{AUDIO_CODEC_SERVICE}".encode() not in service_rc:
        fail("the audio codec service's init script does not start it")
    fragment = read_small(archive, infos[f"VENDOR/etc/vintf/manifest/{AUDIO_CODEC_SERVICE}.xml"])
    if AUDIO_CODEC_INSTANCE not in fragment:
        fail(f"the audio codec service does not declare {AUDIO_CODEC_INSTANCE.decode()}")
    policy = read_small(archive, infos[f"VENDOR/etc/seccomp_policy/{AUDIO_CODEC_SECCOMP}"]).decode(
        "utf-8", errors="strict"
    )
    rules = [line.strip() for line in policy.splitlines() if not line.lstrip().startswith("#")]
    allowed = {rule.partition(":")[0].strip() for rule in rules}
    for call in AUDIO_CODEC_SECCOMP_CALLS + VIDEO_CRASH_HANDLER_SECCOMP_CALLS:
        if call not in allowed:
            fail(f"the audio codec seccomp policy does not allow {call}")
    if AUDIO_CODEC_SOCKET_RULE not in rules:
        fail(
            f"the audio codec seccomp policy must limit socket to vsock: {AUDIO_CODEC_SOCKET_RULE}"
        )
    contexts = read_small(archive, infos["VENDOR/etc/selinux/vendor_file_contexts"]).decode(
        "utf-8", errors="strict"
    )
    if not any(
        "c2-service-andarium" in line and line.split()[-1:] == ["u:object_r:mediacodec_exec:s0"]
        for line in contexts.splitlines()
        if not line.lstrip().startswith("#")
    ):
        fail("the audio codec service is not labeled mediacodec_exec")

    payload = read_apex_payload(
        archive, infos, SWCODEC_APEX, "the platform's software codecs", SWCODEC_APEX_LIMIT
    )
    check_payload_regular_file(payload, SWCODEC_KEPT_LIBRARY, SWCODEC_APEX, "the MP3 decoder")
    for directory in ("lib64", "lib"):
        for library in SWCODEC_ABSENT_LIBRARIES:
            path = f"{directory}/{library}"
            try:
                present = android_image.erofs_file_type(payload, path, SWCODEC_APEX, error)
            except (struct.error, ValueError) as parse_error:
                fail(f"cannot read the directories of {SWCODEC_APEX}: {parse_error}")
            if present is not None:
                fail(f"{SWCODEC_APEX} holds {path}: the host's codecs serve that format")


# The primary audio HAL (alsa_utils) sizes its ALSA streams from these vendor properties: four
# periods of one HAL buffer each. Without them it asks for periods of a quarter buffer, shorter
# than the Virtio sound driver's minimum, and the primary output does not open.
AUDIO_RING_PROPERTIES = {
    "ro.hardware.audio.tinyalsa.period_count": "4",
    "ro.hardware.audio.tinyalsa.period_size_multiplier": "4",
}
AUDIO_HAL_DOMAIN = "hal_audio_default"
# The mixer outputs of the primary audio policy, in order: name -> flags.
AUDIO_OUTPUT_PORTS = {
    "primary output": "AUDIO_OUTPUT_FLAG_PRIMARY",
    "deep_buffer": "AUDIO_OUTPUT_FLAG_DEEP_BUFFER",
}
AUDIO_DEEP_BUFFER_MEDIA = "audio.deep_buffer.media"
XINCLUDE_NAMESPACE = "http://www.w3.org/2001/XInclude"


def check_dexopt_filter_policy(contexts: list[str], policies: tuple[bytes, ...]) -> None:
    """init may load every dexopt filter from the vendor build.prop, and the system server, which compiles
    with them, may read each. A pm.dexopt. property the platform does not list is future_pm_prop, which
    init refuses to set."""
    for reason in DEXOPT_FILTERS:
        name = f"pm.dexopt.{reason}"
        label = property_label(name, contexts) or "default_prop"
        if not cil_allows_property_set(policies, "vendor_init", label):
            fail(
                f"vendor_init may not set {name}, labelled {label}: init skips it in the vendor "
                "build.prop"
            )
        if not cil_allows_file_read(policies, "system_server", label):
            fail(
                f"system_server may not read {name}, labelled {label}: it would not compile with it"
            )


def check_audio_ring_policy(contexts: list[str], policies: tuple[bytes, ...]) -> None:
    """init may load the ALSA ring properties from the vendor build.prop, and the audio HAL may
    read them."""
    for name in AUDIO_RING_PROPERTIES:
        label = property_label(name, contexts) or "default_prop"
        if not cil_allows_property_set(policies, "vendor_init", label):
            fail(
                f"vendor_init may not set {name}, labelled {label}: init skips it in the "
                "vendor build.prop"
            )
        if not cil_allows_file_read(policies, AUDIO_HAL_DOMAIN, label):
            fail(
                f"{AUDIO_HAL_DOMAIN} may not read {name}, labelled {label}: the primary "
                "output would not open"
            )


def check_audio_policy(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    main_name = "VENDOR/etc/audio_policy_configuration.xml"
    primary_name = "VENDOR/etc/primary_audio_policy_configuration.xml"
    try:
        main_root = ET.fromstring(read_small(archive, infos[main_name]))
        primary_payload = read_small(archive, infos[primary_name])
        primary_root = ET.fromstring(primary_payload)
    except ET.ParseError as error:
        fail(f"cannot parse UML audio policy: {error}")

    # The checks below read the primary policy as written. The overlay's file uses no XInclude,
    # and one would put a module the checks never see (a board's primary-only module chosen
    # over the two-output one left in its fallback, or the reverse) behind the ports they count.
    if any(
        element.tag.startswith("{" + XINCLUDE_NAMESPACE + "}") for element in primary_root.iter()
    ):
        fail(
            "UML primary audio policy contains an XInclude: the verifier does not resolve "
            "includes, so the module the framework loads would go unchecked"
        )

    includes = {element.attrib["href"] for element in main_root.iter() if "href" in element.attrib}
    expected_includes = {
        "audio_policy_volumes.xml",
        "default_volume_tables.xml",
        "primary_audio_policy_configuration.xml",
        "r_submix_audio_policy_configuration.xml",
    }
    if includes != expected_includes:
        fail("UML audio policy does not select only primary PCM and remote submix")

    def elements(name: str) -> list[ET.Element]:
        return [
            element for element in primary_root.iter() if element.tag.rsplit("}", 1)[-1] == name
        ]

    mix_ports = elements("mixPort")
    profiles = elements("profile")
    device_ports = elements("devicePort")
    routes = elements("route")
    # The outputs are exactly these two: the primary output (a fast mixer, the path of games and
    # voice) and a deep-buffer output that only a track asking for a deep buffer reaches. The
    # primary audio HAL declares the same two ports (route p0005): a policy port without one
    # cannot be opened, and a third output has no substream of the Virtio sound device to use.
    outputs = {
        port.attrib.get("name"): port.attrib.get("flags")
        for port in mix_ports
        if port.attrib.get("role") == "source"
    }
    if outputs != AUDIO_OUTPUT_PORTS or [
        port.attrib.get("name") for port in mix_ports if port.attrib.get("role") == "source"
    ] != list(AUDIO_OUTPUT_PORTS):
        fail(
            "UML primary audio policy must declare exactly the two outputs "
            f"{AUDIO_OUTPUT_PORTS}: {outputs}"
        )
    if [port.attrib for port in mix_ports] != [
        {
            "name": "primary output",
            "role": "source",
            "flags": "AUDIO_OUTPUT_FLAG_PRIMARY",
        },
        {
            "name": "deep_buffer",
            "role": "source",
            "flags": "AUDIO_OUTPUT_FLAG_DEEP_BUFFER",
        },
        {"name": "primary input", "role": "sink"},
    ]:
        fail(
            "UML primary audio policy must expose its primary and deep-buffer mixer "
            "outputs and one ordinary mixer input"
        )
    if [profile.attrib for profile in profiles] != [
        {
            "name": "",
            "format": "AUDIO_FORMAT_PCM_16_BIT",
            "samplingRates": "48000",
            "channelMasks": "AUDIO_CHANNEL_OUT_STEREO",
        },
        {
            "name": "",
            "format": "AUDIO_FORMAT_PCM_16_BIT",
            "samplingRates": "48000",
            "channelMasks": "AUDIO_CHANNEL_OUT_STEREO",
        },
        {
            "name": "",
            "format": "AUDIO_FORMAT_PCM_16_BIT",
            "samplingRates": "48000",
            "channelMasks": "AUDIO_CHANNEL_IN_STEREO AUDIO_CHANNEL_IN_MONO",
        },
    ]:
        fail("UML primary audio profiles must match the 48 kHz Virtio playback and capture streams")
    if [port.attrib for port in device_ports] != [
        {
            "tagName": "Speaker",
            "type": "AUDIO_DEVICE_OUT_SPEAKER",
            "role": "sink",
        },
        {
            "tagName": "Built-In Mic",
            "type": "AUDIO_DEVICE_IN_BUILTIN_MIC",
            "address": "bottom",
            "role": "source",
        },
    ]:
        fail("UML primary audio policy must expose only its speaker and built-in microphone")
    # A route's sources are the names in a comma-separated list, each looked up by tag name
    # (Serializer.cpp's RouteTraits deserializer, which adds the route to every one): their
    # order is no part of the route, a repeated name and one led by a space are.
    if [
        (
            {name: value for name, value in route.attrib.items() if name != "sources"},
            collections.Counter(
                source for source in route.attrib.get("sources", "").split(",") if source
            ),
        )
        for route in routes
    ] != [
        ({"type": "mix", "sink": "Speaker"}, collections.Counter(AUDIO_OUTPUT_PORTS.keys())),
        ({"type": "mix", "sink": "primary input"}, collections.Counter(["Built-In Mic"])),
    ]:
        fail(
            "UML primary audio routes do not connect the primary and deep-buffer mixers to "
            "the speaker and the built-in microphone to the input mixer"
        )
    if [item.text for item in elements("item")] != ["Speaker", "Built-In Mic"]:
        fail("UML primary audio policy must attach only its speaker and built-in microphone")
    if set(re.findall(rb"AUDIO_DEVICE_IN_[A-Z0-9_]+", primary_payload)) != {
        b"AUDIO_DEVICE_IN_BUILTIN_MIC"
    }:
        fail("UML primary audio policy must name no input device but its built-in microphone")

    for forbidden in (
        b"AUDIO_OUTPUT_FLAG_COMPRESS_OFFLOAD",
        b"AUDIO_OUTPUT_FLAG_DIRECT",
        b"AUDIO_OUTPUT_FLAG_MMAP_NOIRQ",
    ):
        if forbidden in primary_payload:
            fail(f"unsupported primary audio path remains enabled: {forbidden.decode()}")

    product_properties = (
        read_small(archive, infos["PRODUCT/etc/build.prop"])
        .decode("utf-8", errors="strict")
        .splitlines()
    )
    expected_properties = {
        "aaudio.mmap_policy": "1",
        "aaudio.mmap_exclusive_policy": "1",
        "ro.config.vc_call_vol_steps": "15",
        "ro.config.vc_call_vol_default": "15",
        "ro.config.media_vol_default": "15",
        "ro.config.alarm_vol_default": "7",
        "ro.config.system_vol_default": "7",
        "ro.config.assistant_vol_default": "15",
        # The default LockSettingsService stores when it creates its database; the
        # framework overlay keeps the lock screen off whatever is stored (check_lock_screen).
        "ro.lockscreen.disable.default": "true",
        # /data is a directory the host shares, with no block device beneath it for apexd's
        # pinned APEX images (a dm-linear table), so apexd stages through /data/app-staging.
        "apexd.config.use_fiemap": "false",
        # The host verifies the partitions it serves, so apexd mounts preinstalled EROFS
        # APEXes from their files without dm-verity or a loop device (route p0046).
        "apexd.config.erofs_file_backed_mount": "true",
        # Only preinstalled APEXes: one mount namespace and one round of APEX mounts
        # (routes p0037 and p0046).
        "apexd.config.preinstalled_only": "true",
    }
    for property_name, expected in expected_properties.items():
        values = [
            line.partition("=")[2].strip()
            for line in product_properties
            if line.partition("=")[0] == property_name
        ]
        if values != [expected]:
            fail(f"unexpected product property {property_name}: {values}")
    vendor_properties = (
        read_small(archive, infos["VENDOR/build.prop"])
        .decode("utf-8", errors="strict")
        .splitlines()
    )
    for property_name, expected in AUDIO_RING_PROPERTIES.items():
        values = [
            line.partition("=")[2].strip()
            for line in vendor_properties
            if line.partition("=")[0] == property_name
        ]
        if values != [expected]:
            fail(f"unexpected vendor audio property {property_name}: {values}")


def read_elf_prefix(archive: zipfile.ZipFile, info: zipfile.ZipInfo) -> bytes | None:
    """Return an ELF file's header and program-header table, or None for any
    other file."""
    try:
        return read_elf_prefix_unchecked(archive, info)
    except (zipfile.BadZipFile, zlib.error, OSError) as problem:
        fail(f"cannot read {info.filename} from the archive: {problem}")


def read_elf_prefix_unchecked(archive: zipfile.ZipFile, info: zipfile.ZipInfo) -> bytes | None:
    if info.file_size < android_image.ELF32_HEADER_SIZE:
        return None
    with archive.open(info) as source:
        header = source.read(android_image.ELF64_HEADER_SIZE)
        if header[:4] != android_image.ELF_MAGIC:
            return None
        elf = android_image.elf_format(info.filename, header, error)
        program_offset, entry_size, entry_count = android_image.program_table(elf, header)
        program_end = program_offset + entry_size * entry_count
        if program_end > info.file_size or program_end > MAX_PROGRAM_HEADERS_SIZE:
            fail(f"malformed ELF program headers: {info.filename}")
        prefix = header
        if program_end > len(prefix):
            prefix += source.read(program_end - len(prefix))
        if len(prefix) < program_end:
            fail(f"truncated ELF program headers: {info.filename}")
        return prefix


def elf_directories(path: PurePosixPath) -> set[tuple[str, str]]:
    return set(zip(path.parts, path.parts[1:]))


# The one 32-bit executable that does not carry the 32 stem suffix of a binary
# built for both ABIs: the bootstrap linker that starts the first processes.
ELF32_BIN_EXCEPTIONS = {"SYSTEM/bin/bootstrap/linker"}


def elf32_placement_ok(path: PurePosixPath) -> bool:
    """Whether a 32-bit ELF may sit at this target-files path, with 32-bit
    applications.

    The ABI directories hold the libraries: lib in a partition, and lib/arm
    beside an application's own. ART writes its images and compiled code under
    arm directories. An executable built for both ABIs takes the stem suffix
    32, and the bootstrap linker is the one 32-bit executable without it.
    Anything else is a 32-bit daemon, which the product does not have
    (IGNORE_PREFER32_ON_DEVICE).
    """
    parts = path.parts
    directories = elf_directories(path)
    if len(parts) > 1 and parts[1] == "lib":
        return True
    if ("lib", "arm") in directories or ("oat", "arm") in directories:
        return True
    if parts[1:3] == ("framework", "arm"):
        return True
    if len(parts) > 2 and parts[1] == "bin":
        return path.name.endswith("32") or str(path) in ELF32_BIN_EXCEPTIONS
    return False


def elf64_placement_ok(path: PurePosixPath) -> bool:
    """Whether a 64-bit ELF may sit at this target-files path: not in a lib
    directory, which only a 32-bit ABI uses."""
    return not (
        (len(path.parts) > 1 and path.parts[1] == "lib") or ("lib", "arm") in elf_directories(path)
    )


def check_target_elf(info: zipfile.ZipInfo, payload: bytes) -> None:
    elf = android_image.elf_format(info.filename, payload, error)
    if struct.unpack_from("<H", payload, 16)[0] not in (ET_EXEC, ET_DYN):
        return
    path = PurePosixPath(info.filename)
    if elf is android_image.ELF32:
        if not ABI.thirty_two_bit:
            fail(f"32-bit ELF in a 64-bit-only product: {info.filename}")
        android_image.check_arm_elf_header(info.filename, payload, error)
        if not elf32_placement_ok(path):
            fail(f"32-bit ELF outside the 32-bit library and runtime paths: {info.filename}")
    else:
        android_image.check_aarch64_elf_header(info.filename, payload, error)
        if not elf64_placement_ok(path):
            fail(f"64-bit ELF in a lib directory, which only a 32-bit ABI uses: {info.filename}")
    android_image.check_load_alignment(info.filename, payload, error)


# A 32-bit library of the graphics stack must be built with -D_FILE_OFFSET_BITS=64,
# or its mmap of a DRM offset above 4 GiB (the Venus renderer's, the buffer
# allocator's) passes a 32-bit off_t and fails with EINVAL. Bionic's headers
# then rename these calls to their 64 suffix. The rule covers this stack alone:
# the platform's own 32-bit libraries import plain mmap and lseek for offsets
# that never leave 32 bits.
LARGE_FILE_FUNCTIONS = ("mmap", "lseek")


def check_large_file_imports(
    archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo], entry: str
) -> None:
    """Refuse a 32-bit stack library that imports mmap or lseek without the 64
    suffix."""
    if PurePosixPath(entry).parts[1] != "lib":
        return
    info = infos[entry]
    plain = sorted(
        set(LARGE_FILE_FUNCTIONS)
        & android_image.elf_imports(info.filename, archive.read(info), error)
    )
    if plain:
        fail(
            f"32-bit {entry} imports {', '.join(plain)} instead of "
            f"{', '.join(name + '64' for name in plain)}: it was built without "
            "-D_FILE_OFFSET_BITS=64"
        )


def check_mesa_gles_stack(archive: zipfile.ZipFile, infos: dict[str, zipfile.ZipInfo]) -> None:
    abis = ABI.mesa_abi_directories
    for entry in sorted(mesa_elf_entries(abis) | mesa_hal_entries(abis)):
        if entry not in infos:
            fail(f"Mesa component is missing: {entry}")
        info = infos[entry]
        payload = read_elf_prefix(archive, info)
        if payload is None:
            fail(f"Mesa component is not an ELF file: {entry}")
        elf_type, machine = struct.unpack_from("<HH", payload, 16)
        expected_machine = abis[PurePosixPath(entry).parts[1]]
        if elf_type != ET_DYN or machine != expected_machine:
            fail(
                "Mesa component is not "
                f"{'AArch64' if expected_machine == android_image.EM_AARCH64 else 'Arm'}"
                f" ET_DYN: {entry}"
            )
        check_target_elf(info, payload)
        check_large_file_imports(archive, infos, entry)
        if entry in mesa_egl_entries(abis):
            needed = android_image.elf_needed(info.filename, archive.read(info), error)
            if MESA_GALLIUM_DRIVER not in needed:
                fail(f"Mesa GLES component does not link the gallium driver: {entry}")

    for name in infos:
        if name in RETIRED_EGL_ENTRIES:
            fail(f"retired AOSP Mesa EGL or GLES library is forbidden: {name}")
        if name.startswith(RETIRED_DRI_DIRECTORIES):
            fail(f"retired DRI driver payload is forbidden: {name}")

    vendor_properties = {
        line.partition("=")[0].strip()
        for line in read_small(archive, infos["VENDOR/build.prop"])
        .decode("utf-8", errors="strict")
        .splitlines()
    }
    for name in sorted(BOOT_HAL_SELECTIONS):
        if f"ro.hardware.{name}" in vendor_properties:
            fail(f"VENDOR/build.prop sets ro.hardware.{name}, which the boot command line owns")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--target-files", type=Path, required=True)
    parser.add_argument("--kernel-elf", type=Path, required=True)
    parser.add_argument("--kernel-config", type=Path, required=True)
    parser.add_argument("--kernel-release-file", type=Path, required=True)
    parser.add_argument(
        "--build-variant",
        choices=sorted(BUILD_VARIANTS),
        help="build variant the target files must carry (default: tracked metadata)",
    )
    parser.add_argument(
        "--signed",
        action="store_true",
        help="the target files are the signed archive of a release: check that they trust the "
        "release certificate alone",
    )
    args = parser.parse_args()
    build_variant = args.build_variant or configured_build_variant(
        Path(__file__).resolve().parents[1]
    )

    kernel_config = args.kernel_config
    kernel_release_file = args.kernel_release_file

    if not args.target_files.is_file():
        fail(f"target-files archive does not exist: {args.target_files}")
    if not args.kernel_elf.is_file():
        fail(f"kernel ELF does not exist: {args.kernel_elf}")
    if not kernel_config.is_file():
        fail(f"kernel configuration does not exist: {kernel_config}")
    if not kernel_release_file.is_file():
        fail(f"kernel release file does not exist: {kernel_release_file}")

    seen: set[str] = set()
    infos: dict[str, zipfile.ZipInfo] = {}
    elf_count = 0
    apex_count = 0
    try:
        archive = zipfile.ZipFile(args.target_files)
    except (OSError, zipfile.BadZipFile) as error:
        fail(f"cannot open target-files archive: {error}")

    with archive:
        global ABI
        ABI = AbiContract(thirty_two_bit_apps(archive))
        for info in archive.infolist():
            path = safe_name(info.filename.rstrip("/"))
            canonical = str(path)
            if canonical in seen:
                fail(f"duplicate archive entry: {canonical}")
            seen.add(canonical)
            infos[canonical] = info
            reject_module_payload(path)
            reject_nonstatic_payload(path)
            if info.is_dir():
                continue
            if len(path.parts) >= 3 and path.parts[1] == "apex":
                if path.suffix == ".capex":
                    fail(f"compressed APEX is forbidden: {path}")
                if path.suffix == ".apex":
                    check_apex_payload_filesystem(archive, info)
                    apex_count += 1
            if path.name in {"build.prop", "default.prop", "prop.default"}:
                check_property_file(archive, info)
            if path.parts[0] not in TARGET_PARTITIONS:
                continue
            payload = read_elf_prefix(archive, info)
            if payload is not None:
                elf_count += 1
                check_target_elf(info, payload)

        missing = sorted(REQUIRED_ENTRIES - seen)
        if missing:
            fail(f"required entries are missing: {', '.join(missing)}")
        if apex_count == 0:
            fail("target files do not contain an APEX payload")
        check_app_dexpreopt(seen)
        check_compiler_filters(archive, infos)
        check_hardware_features(archive, infos)
        check_motion_sensors(archive, infos)
        check_fingerprint_sensor(archive, infos)
        check_haptics_vibrator(archive, infos)
        check_gnss_hal(archive, infos)
        check_discrete_ops(archive, infos)
        check_default_wallpaper(archive, infos)
        check_no_statistics_uploader(archive, infos)
        check_first_boot_provisioning(infos)
        check_navigation_mode(archive, infos)
        check_slim_apexes(archive, infos)
        check_launcher_workspace(archive, infos)
        check_network_time(archive, infos)
        check_flip_to_screen_off(archive, infos)
        check_lock_screen(archive, infos)
        check_boot_wallpaper_wait(archive, infos)
        check_input_device_configuration(archive, infos)
        check_home_pin(archive, infos)
        speech_profile = speech_version(archive) is not None
        check_application_manifests(archive, infos, build_variant)
        check_thermal_hal(archive, infos)
        check_bluetooth(archive, infos)
        check_camera(archive, infos)
        check_gamepad_relay(archive, infos)
        check_edges_power_save(archive, infos)
        check_clipboard_service_files(archive, infos)
        check_speech_relay_init(archive, infos, speech_profile)
        check_cas_hal(archive, infos)
        check_audio_hal(archive, infos)
        check_adbd_launch_properties(archive, infos)
        check_adb_root_service(archive, infos)
        check_lmkd_gpu_reclaim(archive, infos)
        check_boot_components(archive, infos)
        check_dalvik_heap(archive, infos)
        check_dalvik_jit(archive, infos)
        check_boot_image_storage(archive, infos)
        check_class_listings(archive, infos)
        check_excluded_features(archive, infos)
        check_left_out_services(archive, infos)
        check_left_out_settings(archive, infos)
        check_quick_settings_tiles(archive, infos)
        check_notification_cooldown(archive, infos)
        check_dexopt_filters(archive, infos)
        check_services_jar(archive, infos)
        check_host_network(archive, infos)
        check_input_flinger(archive, infos)
        check_network_stack(archive, infos)
        check_wifi_tracker_users(archive, infos)
        check_audio_policy(archive, infos)
        check_sound_library(archive, infos)
        check_abi_properties(archive, infos)
        check_compiler_targets(archive, infos)
        check_video_encoders(archive, infos)
        check_audio_codecs(archive, infos)
        check_mesa_gles_stack(archive, infos)
        check_boot_policy(archive, infos, build_variant)
        check_kernel_policy(
            archive, infos, kernel_config, kernel_release_file, build_variant, speech_profile
        )
        check_ota_certificates(archive, infos, build_variant, args.signed)
        if sha256_member(archive, infos["BOOT/kernel"]) != sha256_path(args.kernel_elf):
            fail("BOOT/kernel does not match the verified UML ELF")

    print(
        f"verified AOSP 17 target files: {len(seen)} entries, "
        f"{elf_count} target executables, {apex_count} APEX payloads, "
        f"{'with' if ABI.thirty_two_bit else 'without'} 32-bit applications"
    )


if __name__ == "__main__":
    main()
