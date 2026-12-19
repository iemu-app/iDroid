// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "KernariumRuntime.h"
#include "block/android_boot.hpp"

#include <cstddef>
#include <cstdint>
#include <optional>
#include <string_view>

namespace kernarium::androidroot {

/* Whether an Android launch asks for the root boot (runtime API 46): the
 * release's Magisk-patched ramdisk in place of its own. The ramdisk is the
 * release's file and nothing a request names, so a request carries one word.
 * KernelSU, a kernel's root, has its own word (runtime API 66). */

/* What a request states before the word was added to it. */
inline constexpr std::size_t bootSizeBeforeRoot =
    offsetof(kernarium_runtime_boot, android_root);

/* The mode `boot` asks for: root when its struct_size covers the word and the
 * word is not zero. An older caller, whose request ends before the word, and
 * one that states zero get the release's own ramdisk. */
[[nodiscard]] inline uml::android::RootMode rootMode(
    const kernarium_runtime_boot& boot) noexcept
{
    return boot.struct_size >= bootSizeBeforeRoot + sizeof(boot.android_root) &&
                   boot.android_root != 0U
               ? uml::android::RootMode::on
               : uml::android::RootMode::off;
}

/* What a launch asks of KernelSU (runtime API 66, android_kernelsu): a word
 * for a kernel built with it, which the emulator takes as --root=. */
enum class KernelSU : std::uint32_t {
    unstated = KERNARIUM_RUNTIME_ANDROID_KERNELSU_UNSTATED,
    off = KERNARIUM_RUNTIME_ANDROID_KERNELSU_OFF,
    on = KERNARIUM_RUNTIME_ANDROID_KERNELSU_ON,
    safe = KERNARIUM_RUNTIME_ANDROID_KERNELSU_SAFE,
};

/* What a request states before the KernelSU word was added to it. */
inline constexpr std::size_t bootSizeBeforeKernelSU =
    offsetof(kernarium_runtime_boot, android_kernelsu);

/* The switch `boot` states: unstated for an older caller, whose request ends
 * before the word, and for zero; nullopt for a value that is none of the
 * switch's words, or for on or safe beside the Magisk root boot, which fail
 * the run. */
[[nodiscard]] inline std::optional<KernelSU> kernelSU(
    const kernarium_runtime_boot& boot) noexcept
{
    if (boot.struct_size < bootSizeBeforeKernelSU + sizeof(boot.android_kernelsu))
        return KernelSU::unstated;
    switch (boot.android_kernelsu) {
    case KERNARIUM_RUNTIME_ANDROID_KERNELSU_UNSTATED:
        return KernelSU::unstated;
    case KERNARIUM_RUNTIME_ANDROID_KERNELSU_OFF:
        return KernelSU::off;
    case KERNARIUM_RUNTIME_ANDROID_KERNELSU_ON:
    case KERNARIUM_RUNTIME_ANDROID_KERNELSU_SAFE:
        if (rootMode(boot) == uml::android::RootMode::on)
            return std::nullopt;
        return static_cast<KernelSU>(boot.android_kernelsu);
    default:
        return std::nullopt;
    }
}

/* The emulator argument that states `switch_`, empty for none. */
[[nodiscard]] inline std::string_view emulatorArgument(KernelSU switch_) noexcept
{
    switch (switch_) {
    case KernelSU::off:
        return "--root=off";
    case KernelSU::on:
        return "--root=on";
    case KernelSU::safe:
        return "--root=safe";
    case KernelSU::unstated:
        break;
    }
    return {};
}

/* Whether an Android launch asks for the safe start (runtime API 47): the
 * run's first boot carries the one-shot argument that Android's safe mode
 * follows (uml::android::safeModeArgument says which boots carry it). A
 * request carries one word for the whole run. */

/* What a request states before the word was added to it. */
inline constexpr std::size_t bootSizeBeforeSafeMode =
    offsetof(kernarium_runtime_boot, android_safe_mode);

/* Whether `boot` asks for the safe start: its struct_size covers the word and
 * the word is not zero. An older caller, whose request ends before the word,
 * and one that states zero ask for nothing. */
[[nodiscard]] inline bool safeMode(const kernarium_runtime_boot& boot) noexcept
{
    return boot.struct_size >=
               bootSizeBeforeSafeMode + sizeof(boot.android_safe_mode) &&
           boot.android_safe_mode != 0U;
}

} // namespace kernarium::androidroot
