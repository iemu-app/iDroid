// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "cpu/arm64/aot/aot_pack.hpp"
#include "cpu/host_capabilities.hpp"

#include <cstddef>
#include <cstdint>
#include <optional>
#include <span>

namespace uml::cpu::arm64::aot {

/* A translation pack (aot_pack.hpp) as the JIT's executor runs it: it finds
 * the block of guest words at a PC, and enters a block through the pack's
 * enter routine. A lookup reads one bucket and the few entries in it. */
class Pack final {
public:
    /* The pack whose header is at `header`, or none when it is not a pack
     * this runtime can run: another format, or a host routine table longer
     * than the runtime's own. */
    [[nodiscard]] static std::optional<Pack> open(const void *header) noexcept;

    struct Block final {
        const PackEntry *entry;
        /* Its code's first word, the internal entry. */
        std::uintptr_t code;
    };

    /* The longest block whose words begin `words`, what the caller fetched
     * at `pc`, compiled for the PC's low bits and the translation mode's
     * top-byte ignore. */
    [[nodiscard]] std::optional<Block> find(std::uint64_t pc, bool tbi,
                                            std::span<const std::uint32_t> words) const noexcept;

    [[nodiscard]] std::span<const std::uint32_t> guest_words(const PackEntry &entry) const noexcept;

    /* A JitFunction that enters the block at JitChainState::entry. */
    [[nodiscard]] const void *enter() const noexcept { return base_ + header_->enter; }

    [[nodiscard]] std::size_t blocks() const noexcept { return entries_.size(); }
    [[nodiscard]] std::uint64_t profile() const noexcept { return header_->profile; }
    /* The virtual CPU the pack was compiled for. */
    [[nodiscard]] ::uml::cpu::HostCapabilities capabilities() const noexcept;

private:
    Pack(const PackHeader *header, std::span<const PackEntry> entries,
         std::span<const std::uint32_t> buckets) noexcept
        : header_{header}, base_{reinterpret_cast<const std::byte *>(header)}, entries_{entries},
          buckets_{buckets}
    {
    }

    const PackHeader *header_;
    const std::byte *base_;
    std::span<const PackEntry> entries_;
    /* One more than there are buckets: the last is the entry count. */
    std::span<const std::uint32_t> buckets_;
};

/* What a virtual CPU's profile gives the JIT's code: equal profiles
 * (HostCapabilities::operator==) have equal fingerprints. */
[[nodiscard]] std::uint64_t profile_fingerprint(const ::uml::cpu::HostCapabilities &profile) noexcept;

/* A profile as a pack records it, and back. */
[[nodiscard]] PackProfile pack_profile(const ::uml::cpu::HostCapabilities &profile) noexcept;
[[nodiscard]] ::uml::cpu::HostCapabilities profile_capabilities(const PackProfile &profile) noexcept;

/* Whether a host of `host`'s profile can present `profile`: it has every
 * feature and flag `profile` has, and its streaming vector length if any. */
[[nodiscard]] bool profile_within(const ::uml::cpu::HostCapabilities &profile,
                                  const ::uml::cpu::HostCapabilities &host) noexcept;

struct PackStatistics final {
    std::uint64_t lookups;
    std::uint64_t hits;
};

/* The lookups of every pack of the process so far, and the blocks they
 * found. */
[[nodiscard]] PackStatistics pack_statistics() noexcept;

/* The pack this process runs, or null: the uml_aot_pack symbol linked into
 * the process, or else that of the application's TranslationPack framework,
 * or else that of the image UML_AOT_PACK names, loaded on first use. It
 * reports its lookups every half minute and when the process exits. */
[[nodiscard]] const Pack *installed_pack() noexcept;

} // namespace uml::cpu::arm64::aot
