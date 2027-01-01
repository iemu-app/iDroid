// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <algorithm>
#include <array>
#include <cstddef>
#include <stdexcept>
#include <string>
#include <string_view>
#include <vector>

namespace kernarium::adb {

/* The kernel arguments through which the runtime tells an Android guest how
 * its adbd is reached. The launcher owns them: the release's command-line
 * file cannot set them (they are launcher prefixes). They become
 * ro.boot.kernarium.adb_key, ro.boot.kernarium.adb_tcp and
 * ro.boot.kernarium.adb_port, which the guest's adbd and init read.
 * android/lineage-24/README.md owns what the guest does with them. */
inline constexpr std::string_view keyPrefix {"androidboot.kernarium.adb_key="};
inline constexpr std::string_view tcpPrefix {"androidboot.kernarium.adb_tcp="};
inline constexpr std::string_view portPrefix {"androidboot.kernarium.adb_port="};

/* What a launch may ask of adbd's TCP listener: the port it listens on, which
 * the guest's host sockets put on the same port of this device's loopback.
 * Without it adbd listens on vsock alone. Only a runtime that reads
 * environment knobs reads it. */
inline constexpr std::string_view tcpVariable {"KERNARIUM_ANDROID_ADB_TCP"};

/* The longest adb public key the boot request may carry. adb's own 2048-bit
 * key is 700 characters. */
inline constexpr std::size_t maximumKeyLength = 1024;

/* Whether `key` is 1 through 1024 characters of the base64 alphabet. Anything
 * else could not be told apart from another kernel argument, or would not be a
 * key. */
[[nodiscard]] inline bool validPublicKey(std::string_view key) noexcept
{
    if (key.empty() || key.size() > maximumKeyLength)
        return false;
    for (const char character : key) {
        const bool allowed = (character >= 'A' && character <= 'Z') ||
            (character >= 'a' && character <= 'z') ||
            (character >= '0' && character <= '9') || character == '+' ||
            character == '/' || character == '=';
        if (!allowed)
            return false;
    }
    return true;
}

/* The TCP port a KERNARIUM_ANDROID_ADB_TCP setting asks adbd to listen on:
 * 0, no TCP listener, when it is unset or empty. Anything but a port number
 * from 1 to 65535 is refused rather than guessed at. */
[[nodiscard]] inline unsigned tcpPort(const char* setting)
{
    const std::string_view value {setting != nullptr ? setting : ""};
    if (value.empty())
        return 0;
    unsigned port = 0;
    for (const char character : value) {
        if (character < '0' || character > '9' || port > 6553U)
            throw std::invalid_argument(
                "KERNARIUM_ANDROID_ADB_TCP must be a port from 1 to 65535");
        port = port * 10U + static_cast<unsigned>(character - '0');
    }
    if (port == 0 || port > 65535U || value.front() == '0')
        throw std::invalid_argument(
            "KERNARIUM_ANDROID_ADB_TCP must be a port from 1 to 65535");
    return port;
}

/* UML's COMMAND_LINE_SIZE (arch/um/include/asm/setup.h): the kernel joins its
 * arguments with spaces into a buffer this size, terminator included, and
 * exits the process when they do not fit. */
inline constexpr std::size_t kernelCommandLineSize = 4096;

/* What the kernel takes from its arguments before it makes the line (the
 * __uml_setup handlers that clear `add`), the long paths of the ramdisk and of the
 * windows behind the guest's memory among them. */
inline constexpr std::array<std::string_view, 9> keptOffCommandLine {
    "mem=", "ncpus=", "uml_dir=", "umid=", "initrd", "dtb=",
    "image_window=", "unpacked_window=", "files_window="};

/* The length of the kernel command line made of `arguments`: what the kernel
 * puts on it of those after the program name, one space between each. */
[[nodiscard]] inline std::size_t kernelCommandLineLength(
    const std::vector<std::string>& arguments) noexcept
{
    std::size_t length = 0;
    for (std::size_t index = 1; index < arguments.size(); ++index) {
        const std::string_view argument {arguments[index]};
        if (std::any_of(keptOffCommandLine.begin(), keptOffCommandLine.end(),
                [argument](auto prefix) { return argument.starts_with(prefix); }))
            continue;
        length += argument.size() + (length > 0 ? 1U : 0U);
    }
    return length;
}

/* Whether a command line of `length` bytes fits with its terminator. */
[[nodiscard]] inline bool fitsKernelCommandLine(std::size_t length) noexcept
{
    return length < kernelCommandLineSize;
}

/* The message for a command line that does not. */
[[nodiscard]] inline std::string commandLineTooLong(std::size_t length)
{
    return "the kernel command line is " + std::to_string(length) +
        " bytes and the kernel holds " +
        std::to_string(kernelCommandLineSize - 1U) +
        "; the adb key, the release's command line file and the launch's own "
        "arguments share it";
}

} // namespace kernarium::adb
