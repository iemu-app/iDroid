// SPDX-License-Identifier: GPL-2.0-or-later

#include "cpu/arm64/aot/aot_runtime.hpp"

#include "cpu/arm64/jit/jit_host_routines.hpp"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <thread>

namespace uml::cpu::arm64::aot {
namespace {

/* Lookups and the blocks they found (pack_statistics()), which a process
 * with UML_AOT_PACK reports as it runs and when it exits. */
std::atomic<std::uint64_t> lookups{};
std::atomic<std::uint64_t> hits{};

void report() noexcept
{
    std::fprintf(stderr, "uml: translation pack: %llu of %llu lookups found a block\n",
                 static_cast<unsigned long long>(hits.load()),
                 static_cast<unsigned long long>(lookups.load()));
}

} // namespace

namespace {

/* HostCapabilities' flags, in PackProfile::flags' order. */
constexpr bool ::uml::cpu::HostCapabilities::*profile_flags[] = {
    &::uml::cpu::HostCapabilities::floating_point, &::uml::cpu::HostCapabilities::advanced_simd,
    &::uml::cpu::HostCapabilities::fp16,           &::uml::cpu::HostCapabilities::cssc,
    &::uml::cpu::HostCapabilities::aes,            &::uml::cpu::HostCapabilities::pmull,
    &::uml::cpu::HostCapabilities::sha1,           &::uml::cpu::HostCapabilities::sha2,
    &::uml::cpu::HostCapabilities::crc32,          &::uml::cpu::HostCapabilities::sha3,
    &::uml::cpu::HostCapabilities::sha512,         &::uml::cpu::HostCapabilities::jscvt_subnormal_flags_correct,
    &::uml::cpu::HostCapabilities::sme_hardware,
};
static_assert(::uml::platform::arm_feature_count <= sizeof(PackProfile::features) * 8);

} // namespace

PackProfile pack_profile(const ::uml::cpu::HostCapabilities &profile) noexcept
{
    PackProfile packed{};
    for (std::size_t feature = 0; feature < profile.supported.size(); ++feature)
        if (profile.supported.test(feature))
            packed.features[feature / 64] |= std::uint64_t{1} << (feature % 64);
    for (std::size_t flag = 0; flag < std::size(profile_flags); ++flag)
        if (profile.*profile_flags[flag])
            packed.flags |= 1U << flag;
    packed.sme_svl_bytes = profile.sme_svl_bytes;
    return packed;
}

::uml::cpu::HostCapabilities profile_capabilities(const PackProfile &packed) noexcept
{
    ::uml::cpu::HostCapabilities profile{};
    for (std::size_t feature = 0; feature < profile.supported.size(); ++feature)
        profile.supported.set(feature, (packed.features[feature / 64] >> (feature % 64) & 1U) != 0);
    for (std::size_t flag = 0; flag < std::size(profile_flags); ++flag)
        profile.*profile_flags[flag] = (packed.flags >> flag & 1U) != 0;
    profile.sme_svl_bytes = static_cast<std::uint16_t>(packed.sme_svl_bytes);
    return profile;
}

bool profile_within(const ::uml::cpu::HostCapabilities &profile,
                    const ::uml::cpu::HostCapabilities &host) noexcept
{
    if ((profile.supported & ~host.supported).any())
        return false;
    for (const auto flag : profile_flags)
        if (profile.*flag && !(host.*flag))
            return false;
    return profile.sme_svl_bytes == 0 || profile.sme_svl_bytes == host.sme_svl_bytes;
}

::uml::cpu::HostCapabilities Pack::capabilities() const noexcept
{
    return profile_capabilities(header_->capabilities);
}

PackStatistics pack_statistics() noexcept
{
    return {lookups.load(), hits.load()};
}

std::uint64_t profile_fingerprint(const ::uml::cpu::HostCapabilities &profile) noexcept
{
    /* Every member of the profile: one more would leave equal fingerprints
     * for profiles that differ. */
    static_assert(sizeof(::uml::cpu::HostCapabilities) == sizeof(::uml::cpu::ArmFeatureSet) + 16);
    std::uint64_t hash = 0xcbf2'9ce4'8422'2325ULL;
    const auto mix = [&](std::uint64_t value) {
        for (unsigned byte = 0; byte < 8; ++byte) {
            hash ^= (value >> (8U * byte)) & 0xffU;
            hash *= 0x100'0000'01b3ULL;
        }
    };
    for (std::size_t feature = 0; feature < profile.supported.size(); ++feature)
        if (profile.supported.test(feature))
            mix(feature);
    mix(profile.supported.size());
    for (const bool flag : {profile.floating_point, profile.advanced_simd, profile.fp16, profile.cssc, profile.aes,
                            profile.pmull, profile.sha1, profile.sha2, profile.crc32, profile.sha3, profile.sha512,
                            profile.jscvt_subnormal_flags_correct, profile.sme_hardware})
        mix(flag ? 1U : 2U);
    mix(profile.sme_svl_bytes);
    return hash;
}

std::optional<Pack> Pack::open(const void *header) noexcept
{
    if (header == nullptr)
        return std::nullopt;
    const auto *pack = static_cast<const PackHeader *>(header);
    if (pack->magic != pack_magic || pack->version != pack_version ||
        pack->host_routines > jit::host_routine_count ||
        pack->entries % alignof(PackEntry) != 0 ||
        pack->entries + std::uint64_t{pack->entry_count} * sizeof(PackEntry) > pack->size ||
        pack->enter >= pack->size || pack->enter % 4 != 0 || pack->bucket_bits == 0 ||
        pack->bucket_bits > maximum_bucket_bits || pack->buckets % 4 != 0 ||
        pack->buckets + ((std::uint64_t{1} << pack->bucket_bits) + 1) * 4 > pack->size ||
        profile_fingerprint(profile_capabilities(pack->capabilities)) != pack->profile)
        return std::nullopt;
    const auto *base = static_cast<const std::byte *>(header);
    const std::span<const std::uint32_t> buckets{reinterpret_cast<const std::uint32_t *>(base + pack->buckets),
                                                 (std::size_t{1} << pack->bucket_bits) + 1};
    if (buckets.back() != pack->entry_count)
        return std::nullopt;
    return Pack{pack, {reinterpret_cast<const PackEntry *>(base + pack->entries), pack->entry_count}, buckets};
}

std::span<const std::uint32_t> Pack::guest_words(const PackEntry &entry) const noexcept
{
    return {reinterpret_cast<const std::uint32_t *>(base_ + entry.guest_words), entry.guest_word_count};
}

std::optional<Pack::Block> Pack::find(std::uint64_t pc, bool tbi,
                                      std::span<const std::uint32_t> words) const noexcept
{
    lookups.fetch_add(1, std::memory_order_relaxed);
    if (words.empty())
        return std::nullopt;
    const auto where = placement(pc, tbi);
    /* A block of at least maximum_key_words words is keyed by that many, a
     * shorter one by all of its own: the longest key the fetch allows finds
     * the longest blocks, and a shorter one those its recording cut short. */
    const PackEntry *best = nullptr;
    for (auto hashed = key_words(static_cast<std::uint32_t>(std::min<std::size_t>(words.size(), maximum_key_words)));
         hashed != 0 && best == nullptr; --hashed) {
        const auto key = block_key(words.data(), hashed, where);
        const auto bucket = static_cast<std::size_t>(key >> (64U - header_->bucket_bits));
        for (auto index = buckets_[bucket]; index < buckets_[bucket + 1]; ++index) {
            const auto &entry = entries_[index];
            if (entry.key != key || entry.placement != where || entry.guest_word_count > words.size() ||
                key_words(entry.guest_word_count) != hashed ||
                (best != nullptr && entry.guest_word_count <= best->guest_word_count))
                continue;
            const auto guest = guest_words(entry);
            if (std::equal(guest.begin(), guest.end(), words.begin()))
                best = &entry;
        }
    }
    if (best == nullptr)
        return std::nullopt;
    hits.fetch_add(1, std::memory_order_relaxed);
    return Block{best, reinterpret_cast<std::uintptr_t>(base_ + best->code)};
}

const Pack *installed_pack() noexcept
{
    static const std::optional<Pack> pack = []() -> std::optional<Pack> {
        /* A pack linked into the process, or the framework an application
         * embeds (Kernarium/scripts/package-ios-translation-pack.sh), or
         * the image UML_AOT_PACK names. */
        std::optional<Pack> opened;
        if (const void *linked = dlsym(RTLD_DEFAULT, "uml_aot_pack"))
            opened = Pack::open(linked);
        else if (void *image = dlopen("@executable_path/Frameworks/TranslationPack.framework/TranslationPack",
                                      RTLD_NOW | RTLD_LOCAL))
            opened = Pack::open(dlsym(image, "uml_aot_pack"));
        else if (const char *path = std::getenv("UML_AOT_PACK"); path != nullptr && *path != '\0') {
            void *named = dlopen(path, RTLD_NOW | RTLD_LOCAL);
            opened = Pack::open(named == nullptr ? nullptr : dlsym(named, "uml_aot_pack"));
            if (!opened)
                std::fprintf(stderr, "uml: UML_AOT_PACK names no translation pack this runtime runs\n");
        }
        if (!opened)
            return opened;
        std::atexit(report);
        /* A run that ends by a signal reports too, every half minute. */
        std::thread{[] {
            std::uint64_t reported = 0;
            for (;;) {
                std::this_thread::sleep_for(std::chrono::seconds{30});
                if (const auto now = lookups.load(); now != reported) {
                    reported = now;
                    report();
                }
            }
        }}.detach();
        return opened;
    }();
    return pack ? &*pack : nullptr;
}

} // namespace uml::cpu::arm64::aot
