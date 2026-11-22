// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <cstdint>

namespace uml::cpu::arm64::aot {

/* An ahead-of-time translation pack: A64 blocks compiled on the Mac,
 * position independent (cpu/arm64/jit), and linked into the application as
 * one run of words in __TEXT, so that the pack holds no relocation. It
 * starts with this header; every offset is in bytes from the header's
 * first byte.
 *
 * A block is known by its guest instruction words and the low 12 bits of
 * its PC: a position-independent translation is right wherever the same
 * words lie at a PC with the same low bits, since the two PCs then differ by
 * whole pages. A lookup hashes the first key_words() words at a PC
 * (block_key()), and an entry it finds is the block only if all of the
 * block's words match. The entries are sorted by key, and the bucket table
 * holds, for each value of a key's top bucket_bits bits, the index of the
 * first entry whose key has it or a greater one, and then the entry count.
 * The code is laid out in the order the coverage recording first saw the
 * blocks, so that blocks that run together lie together.
 *
 * The blocks are compiled with table links (JitCompilerFamilies::
 * set_table_links) and record their direct stores as a tracked translation
 * of the JIT's does, so they link with one another, and with the JIT's
 * position-independent translations, through the executor's link targets.
 * Every block has the same external prologue, so a block's code starts at
 * its internal entry, and the pack's enter routine, which is that prologue,
 * enters it: a JitFunction (jit_runtime_contract.hpp) that branches to the
 * chain state's entry, the block's code. */
/* A virtual CPU as a pack records it (aot_runtime.hpp): the features by
 * their ArmFeature numbers, and HostCapabilities' flags in their order. */
struct PackProfile final {
    std::uint64_t features[4];
    std::uint32_t flags;
    std::uint32_t sme_svl_bytes;
};
static_assert(sizeof(PackProfile) == 40);

struct PackHeader final {
    /* "KAOT". */
    std::uint32_t magic;
    std::uint32_t version;
    /* The host routine table the code indexes (jit::host_routines), by its
     * length when the pack was made: a runtime's table must be at least as
     * long, since the order only grows. */
    std::uint32_t host_routines;
    std::uint32_t entry_count;
    std::uint32_t entries;
    std::uint32_t guest_words;
    std::uint32_t code;
    std::uint32_t enter;
    std::uint32_t size;
    std::uint32_t buckets;
    std::uint32_t bucket_bits;
    std::uint32_t reserved;
    /* The virtual CPU the code was compiled for (profile_fingerprint() in
     * aot_runtime.hpp): the JIT's lowering depends on it, so only an
     * executor of the same profile runs the pack, and a runtime on a host
     * that has all of it presents it to the guest. */
    std::uint64_t profile;
    PackProfile capabilities;
};

struct PackEntry final {
    std::uint64_t key;
    /* The PC's low 12 bits, and in bit 16 the translation mode's top-byte
     * ignore. */
    std::uint32_t placement;
    std::uint32_t guest_word_count;
    /* Of the block's guest words, and of its code. */
    std::uint32_t guest_words;
    std::uint32_t code;
    /* What the JIT's compiler says of the block and its executor needs to
     * run it (JitCompiler::Result): the instructions that may write memory,
     * those that write it directly, and entry_* flags. */
    std::uint64_t memory_write_mask;
    std::uint64_t direct_memory_write_mask;
    std::uint32_t flags;
    std::uint32_t reserved;
};

static_assert(sizeof(PackHeader) == 96);
static_assert(sizeof(PackEntry) == 48);

inline constexpr std::uint32_t pack_magic = 0x544f414bU;
inline constexpr std::uint32_t pack_version = 4;
inline constexpr std::uint32_t placement_tbi = 1U << 16;
inline constexpr std::uint32_t entry_accesses_fp_state = 1U << 0;
inline constexpr std::uint32_t entry_native_fp = 1U << 1;
inline constexpr std::uint32_t entry_link_target_safe = 1U << 2;
/* The words a key hashes: a block of fewer is keyed by all of its own. */
inline constexpr std::uint32_t maximum_key_words = 4;
inline constexpr std::uint32_t maximum_bucket_bits = 24;

[[nodiscard]] constexpr std::uint32_t
placement(std::uint64_t pc, bool tbi) noexcept {
    return static_cast<std::uint32_t>(pc & 0xfffU) | (tbi ? placement_tbi : 0U);
}

[[nodiscard]] constexpr std::uint32_t
key_words(std::uint32_t guest_word_count) noexcept {
    return guest_word_count < maximum_key_words ? guest_word_count
                                                : maximum_key_words;
}

/* FNV-1a over a word's bytes. */
[[nodiscard]] constexpr std::uint64_t
key_mix(std::uint64_t hash, std::uint32_t value) noexcept {
    for (unsigned byte = 0; byte < 4; ++byte) {
        hash ^= (value >> (8U * byte)) & 0xffU;
        hash *= 0x100'0000'01b3ULL;
    }
    return hash;
}

/* FNV-1a over the placement, the count and the words. */
[[nodiscard]] constexpr std::uint64_t
block_key(const std::uint32_t *words, std::uint32_t count,
          std::uint32_t placement) noexcept {
    std::uint64_t hash = key_mix(key_mix(0xcbf2'9ce4'8422'2325ULL, placement), count);
    for (std::uint32_t index = 0; index < count; ++index)
        hash = key_mix(hash, words[index]);
    return hash;
}

} // namespace uml::cpu::arm64::aot
