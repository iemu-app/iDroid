// SPDX-License-Identifier: GPL-2.0-or-later

/* uml-aot-translate: compiles the A64 blocks of a guest coverage recording
 * (DARWIN_UML_GUEST_COVERAGE, cpu/arm64/gadgets/guest_coverage.hpp) ahead of
 * time into a translation pack (aot_pack.hpp) for the application's link.
 * Each distinct block is compiled once for every low 12 bits of PC it ran
 * at, position independent and with table links, in the translation mode of
 * an Android guest (top-byte ignore, no SME), for the virtual CPU an engine
 * of the host it runs on presents (--profile: the JIT's, the gadget
 * engine's, what both implement, which is the default, or the host's
 * whole). A block the JIT refuses or whose code would still hold a
 * host address stays out. The blocks share one external prologue, the pack's
 * enter routine.
 *
 * usage: uml-aot-translate COVERAGE OUTPUT [--symbol NAME] [--no-tbi]
 *                          [--limit BLOCKS] [--profile jit|gadgets|common|host]
 * writes the pack to OUTPUT.kaot and the assembly that links it, under
 * NAME, to OUTPUT.S. OUTPUT "-" writes neither and reports where the
 * code's words go.
 */

#include "cpu/arm64/aot/aot_pack.hpp"
#include "cpu/arm64/aot/aot_runtime.hpp"
#include "cpu/arm64/jit/jit_compiler.hpp"
#include "cpu/arm64/jit/jit_host_routines.hpp"
#include "cpu/arm64/jit/jit_linking.hpp"
#include "cpu/arm64/jit/jit_runtime_contract.hpp"
#include "cpu/engine_factory.hpp"
#include "platform/apple/host_features.hpp"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iterator>
#include <map>
#include <set>
#include <span>
#include <string>
#include <vector>

namespace {

namespace arm64 = uml::cpu::arm64;
namespace aot = uml::cpu::arm64::aot;

constexpr std::uint32_t coverage_magic = 0x5643474bU; // "KGCV"
/* Any page-aligned base: only a PC's low bits reach the code. */
constexpr std::uint64_t canonical_base = 0x0000'1000'0000'0000ULL;

struct Coverage final {
    std::vector<std::vector<std::uint32_t>> blocks;
    /* The low 12 bits of PC each block ran at. */
    std::vector<std::set<std::uint32_t>> placements;
};

[[noreturn]] void fail(const std::string &message) {
    std::fprintf(stderr, "uml-aot-translate: %s\n", message.c_str());
    std::exit(1);
}

Coverage read_coverage(const char *path) {
    std::ifstream file(path, std::ios::binary);
    const std::vector<char> data{std::istreambuf_iterator<char>(file), {}};
    std::size_t offset = 0;
    const auto take = [&](void *out, std::size_t size) {
        if (data.size() - offset < size)
            fail(std::string(path) + ": truncated coverage recording");
        std::memcpy(out, data.data() + offset, size);
        offset += size;
    };
    std::uint32_t magic = 0, version = 0, count = 0;
    take(&magic, 4);
    take(&version, 4);
    if (magic != coverage_magic || version != 2)
        fail(std::string(path) + ": not a guest coverage recording of version 2");
    take(&count, 4);
    Coverage coverage;
    coverage.blocks.resize(count);
    coverage.placements.resize(count);
    for (auto &block : coverage.blocks) {
        std::uint32_t words = 0;
        take(&words, 4);
        block.resize(words);
        take(block.data(), std::size_t{words} * 4);
    }
    std::uint64_t places = 0;
    take(&places, 8);
    for (std::uint64_t place = 0; place < places; ++place) {
        std::uint64_t generation = 0, pc = 0;
        std::uint32_t block = 0;
        take(&generation, 8);
        take(&pc, 8);
        take(&block, 4);
        if (block >= count)
            fail(std::string(path) + ": a place names no block");
        coverage.placements[block].insert(static_cast<std::uint32_t>(pc & 0xfffU));
    }
    return coverage;
}

struct Translated final {
    aot::PackEntry entry{};
    std::vector<std::uint32_t> guest;
    std::vector<std::uint32_t> code;
};

} // namespace

int main(int argc, char **argv) {
    if (argc < 3)
        fail("usage: uml-aot-translate COVERAGE OUTPUT [--symbol NAME] [--no-tbi] [--limit BLOCKS] "
             "[--profile jit|gadgets|common|host]");
    std::string symbol = "uml_aot_pack";
    bool tbi = true;
    std::size_t limit = SIZE_MAX;
    std::string profile_name = "common";
    for (int index = 3; index < argc; ++index) {
        if (std::strcmp(argv[index], "--symbol") == 0 && index + 1 < argc)
            symbol = argv[++index];
        else if (std::strcmp(argv[index], "--no-tbi") == 0)
            tbi = false;
        else if (std::strcmp(argv[index], "--limit") == 0 && index + 1 < argc)
            limit = std::strtoull(argv[++index], nullptr, 10);
        else if (std::strcmp(argv[index], "--profile") == 0 && index + 1 < argc)
            profile_name = argv[++index];
        else
            fail(std::string("unknown option ") + argv[index]);
    }
    const auto coverage = read_coverage(argv[1]);
    /* The virtual CPU the host's runtime presents, which the lowering
     * follows (runtime/context.hpp, guest_host_capabilities). */
    using uml::cpu::EngineKind;
    using uml::cpu::engine_host_capabilities;
    const auto &host = uml::platform::apple::probed_host_capabilities();
    uml::cpu::HostCapabilities profile;
    if (profile_name == "jit")
        profile = engine_host_capabilities(EngineKind::jit, host);
    else if (profile_name == "gadgets")
        profile = engine_host_capabilities(EngineKind::gadgets, host);
    else if (profile_name == "common")
        profile = engine_host_capabilities(EngineKind::gadgets,
                                           engine_host_capabilities(EngineKind::jit, host));
    else if (profile_name == "host")
        profile = host;
    else
        fail("unknown profile " + profile_name);
    const uml::cpu::HostCapabilitiesScope profile_scope{profile};

    std::vector<Translated> translated;
    std::map<std::string, std::size_t> refused;
    std::size_t considered = 0;
    std::size_t hot_words = 0, executable_words = 0, all_words = 0;
    std::vector<std::uint32_t> prologue;
    for (std::size_t block = 0; block < std::min(limit, coverage.blocks.size()); ++block) {
        const auto &words = coverage.blocks[block];
        for (const auto low : coverage.placements[block]) {
            ++considered;
            arm64::JitCompiler compiler{};
            compiler.set_translation_mode(tbi ? arm64::translation_mode_tbi : 0U);
            compiler.set_position_independent(true);
            compiler.set_table_links(true);
            const auto compiled = compiler.compile(canonical_base | low, words);
            const char *reason = nullptr;
            if (compiled.words.empty() || compiled.guest_instructions == 0)
                reason = "not compiled";
            else if (compiled.guest_illegal)
                reason = "illegal";
            else if (compiled.holds_host_address)
                reason = "holds a host address";
            else if (!arm64::valid_link_state_metadata(compiled.accesses_fp_state, compiled.native_fp))
                reason = "has invalid link state";
            const std::span<const std::uint32_t> head{compiled.words.data(),
                                                      compiled.internal_entry_word};
            if (reason == nullptr && prologue.empty())
                prologue.assign(head.begin(), head.end());
            else if (reason == nullptr && !std::ranges::equal(head, prologue))
                reason = "has another prologue";
            if (reason != nullptr) {
                ++refused[reason];
                continue;
            }
            hot_words += compiled.hot_words - head.size();
            executable_words += compiled.executable_words - head.size();
            all_words += compiled.words.size() - head.size();
            Translated out;
            out.guest.assign(words.begin(),
                             words.begin() + static_cast<std::ptrdiff_t>(compiled.guest_instructions));
            out.code.assign(compiled.words.begin() + static_cast<std::ptrdiff_t>(head.size()),
                            compiled.words.end());
            out.entry.placement = aot::placement(low, tbi);
            out.entry.memory_write_mask = compiled.memory_write_mask;
            out.entry.direct_memory_write_mask = compiled.direct_memory_write_mask;
            out.entry.flags = (compiled.accesses_fp_state ? aot::entry_accesses_fp_state : 0U) |
                              (compiled.native_fp ? aot::entry_native_fp : 0U) |
                              (compiled.link_target_safe ? aot::entry_link_target_safe : 0U);
            out.entry.guest_word_count = static_cast<std::uint32_t>(out.guest.size());
            out.entry.key = aot::block_key(out.guest.data(),
                                           aot::key_words(out.entry.guest_word_count),
                                           out.entry.placement);
            translated.push_back(std::move(out));
        }
    }
    std::sort(translated.begin(), translated.end(), [](const auto &a, const auto &b) {
        return a.entry.key < b.entry.key;
    });
    if (std::strcmp(argv[2], "-") == 0) {
        std::size_t guest_words = 0;
        for (const auto &block : translated)
            guest_words += block.guest.size();
        const auto per = [&](std::size_t words) {
            return translated.empty() ? 0.0 : static_cast<double>(words) / translated.size();
        };
        std::fprintf(stderr, "uml-aot-translate: %zu blocks; per block: %.1f guest words, %.1f code words "
                             "(%.1f hot, %.1f cold, %.1f literal pool)\n",
                     translated.size(), per(guest_words), per(all_words), per(hot_words),
                     per(executable_words - hot_words), per(all_words - executable_words));
        return 0;
    }

    /* The pack's bytes, every offset resolved: it holds no relocation. */
    std::vector<std::uint8_t> pack(sizeof(aot::PackHeader));
    const auto align = [&](std::size_t alignment) {
        pack.resize((pack.size() + alignment - 1) / alignment * alignment);
    };
    const auto append = [&](const void *data, std::size_t size) {
        const auto *bytes = static_cast<const std::uint8_t *>(data);
        pack.insert(pack.end(), bytes, bytes + size);
    };
    aot::PackHeader header{};
    header.magic = aot::pack_magic;
    header.version = aot::pack_version;
    header.host_routines = static_cast<std::uint32_t>(uml::cpu::arm64::jit::host_routine_count);
    header.entry_count = static_cast<std::uint32_t>(translated.size());
    header.profile = aot::profile_fingerprint(profile);
    align(8);
    header.entries = static_cast<std::uint32_t>(pack.size());
    pack.resize(pack.size() + translated.size() * sizeof(aot::PackEntry));
    header.guest_words = static_cast<std::uint32_t>(pack.size());
    std::size_t guest_bytes = 0;
    for (auto &block : translated) {
        block.entry.guest_words = static_cast<std::uint32_t>(pack.size());
        append(block.guest.data(), block.guest.size() * 4);
        guest_bytes += block.guest.size() * 4;
    }
    /* The prologue, which leaves the chain state in x19, then the block:
     * ldr x16, [x19, #entry]; br x16. */
    align(16);
    header.enter = static_cast<std::uint32_t>(pack.size());
    static_assert(offsetof(arm64::JitChainState, entry) % 8 == 0 &&
                  offsetof(arm64::JitChainState, entry) / 8 < 4096);
    prologue.push_back(0xf940'0270U | (offsetof(arm64::JitChainState, entry) / 8) << 10);
    prologue.push_back(0xd61f'0200U);
    append(prologue.data(), prologue.size() * 4);
    prologue.resize(prologue.size() - 2);
    align(16);
    header.code = static_cast<std::uint32_t>(pack.size());
    std::size_t code_bytes = 0;
    for (auto &block : translated) {
        /* Each block keeps the alignment the JIT's arena gives it, 16 bytes
         * at the prologue it no longer has. */
        align(16);
        pack.resize(pack.size() + prologue.size() * 4 % 16);
        if (pack.size() > UINT32_MAX)
            fail("the pack outgrew 4 GiB");
        block.entry.code = static_cast<std::uint32_t>(pack.size());
        append(block.code.data(), block.code.size() * 4);
        code_bytes += block.code.size() * 4;
    }
    align(16);
    if (pack.size() > UINT32_MAX)
        fail("the pack outgrew 4 GiB");
    header.size = static_cast<std::uint32_t>(pack.size());
    std::memcpy(pack.data(), &header, sizeof(header));
    for (std::size_t index = 0; index < translated.size(); ++index)
        std::memcpy(pack.data() + header.entries + index * sizeof(aot::PackEntry),
                    &translated[index].entry, sizeof(aot::PackEntry));

    const std::string binary = std::string(argv[2]) + ".kaot";
    if (std::FILE *out = std::fopen(binary.c_str(), "wb");
        out == nullptr || std::fwrite(pack.data(), 1, pack.size(), out) != pack.size() ||
        std::fclose(out) != 0)
        fail("cannot write " + binary);
    /* The application's link takes the pack through this source. */
    const std::string source = std::string(argv[2]) + ".S";
    std::FILE *out = std::fopen(source.c_str(), "w");
    if (out == nullptr)
        fail("cannot write " + source);
    std::fprintf(out, "/* Generated by uml-aot-translate from a guest coverage recording. */\n"
                      "\t.section __TEXT,__text,regular,pure_instructions\n"
                      "\t.globl _%1$s\n\t.p2align 4\n_%1$s:\n\t.incbin \"%2$s\"\n",
                 symbol.c_str(), binary.c_str());
    if (std::fclose(out) != 0)
        fail("cannot write " + source);

    std::fprintf(stderr, "uml-aot-translate: %zu blocks at %zu placements; %zu translated, "
                         "%zu KiB of guest code into %zu KiB\n",
                 coverage.blocks.size(), considered, translated.size(), guest_bytes / 1024,
                 code_bytes / 1024);
    for (const auto &[reason, count] : refused)
        std::fprintf(stderr, "uml-aot-translate: %zu refused: %s\n", count, reason.c_str());
    return 0;
}
