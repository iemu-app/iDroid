// SPDX-License-Identifier: GPL-2.0-or-later

#include "KernariumAndroidRoot.hpp"
#include "named_tests.hpp"
#include "require.hpp"

#include <cstddef>
#include <cstdint>
#include <string_view>

namespace {

using namespace kernarium::androidroot;
using uml::android::RootMode;
using uml::testing::require;

/* A request of the current layout that states `root`. */
kernarium_runtime_boot request(std::uint32_t root)
{
    kernarium_runtime_boot boot {};
    boot.struct_size = static_cast<std::uint32_t>(sizeof(boot));
    boot.android_root = root;
    return boot;
}

void aRequestThatStatesNothingBootsTheReleasesOwnRamdisk()
{
    require(rootMode(request(0U)) == RootMode::off);
    /* A zeroed request, as Kernarium makes one, is today's launch. */
    kernarium_runtime_boot zeroed {};
    zeroed.struct_size = static_cast<std::uint32_t>(sizeof(zeroed));
    require(rootMode(zeroed) == RootMode::off);
}

void anyNonzeroWordAsksForTheRootBoot()
{
    require(rootMode(request(1U)) == RootMode::on);
    require(rootMode(request(2U)) == RootMode::on);
    require(rootMode(request(0xffffffffU)) == RootMode::on);
}

void aRequestThatEndsBeforeTheWordNeverStatesIt()
{
    /* An older application's request is shorter than the word, and the bytes
     * past its struct_size are not its own: whatever they hold is not read. */
    kernarium_runtime_boot boot = request(1U);
    boot.struct_size = static_cast<std::uint32_t>(bootSizeBeforeRoot);
    require(rootMode(boot) == RootMode::off);
    boot.struct_size = static_cast<std::uint32_t>(
        bootSizeBeforeRoot + sizeof(boot.android_root) - 1U);
    require(rootMode(boot) == RootMode::off);
    boot.struct_size = static_cast<std::uint32_t>(
        bootSizeBeforeRoot + sizeof(boot.android_root));
    require(rootMode(boot) == RootMode::on);
}

void theWordComesBeforeTheLaterApisFields()
{
    /* A later field is a later API: what follows the word is runtime API
     * 66's, beginning with host_sockets, so every request that reaches a
     * later field states the word too, and one that ends before the word
     * states neither. */
    require(bootSizeBeforeRoot + sizeof(std::uint32_t) ==
            offsetof(kernarium_runtime_boot, host_sockets));
    require(KERNARIUM_RUNTIME_API_VERSION >= 47U);
}

/* A request of the current layout that states the KernelSU word `word`, and
 * the Magisk word `root`. */
kernarium_runtime_boot kernelSURequest(std::uint32_t word, std::uint32_t root = 0U)
{
    kernarium_runtime_boot boot = request(root);
    boot.android_kernelsu = word;
    return boot;
}

void eachKernelSUWordIsItsSwitchAndItsEmulatorArgument()
{
    struct Case {
        std::uint32_t word;
        KernelSU switch_;
        std::string_view argument;
    };
    for (const Case& item : {
             Case {KERNARIUM_RUNTIME_ANDROID_KERNELSU_UNSTATED, KernelSU::unstated, ""},
             Case {KERNARIUM_RUNTIME_ANDROID_KERNELSU_OFF, KernelSU::off, "--root=off"},
             Case {KERNARIUM_RUNTIME_ANDROID_KERNELSU_ON, KernelSU::on, "--root=on"},
             Case {KERNARIUM_RUNTIME_ANDROID_KERNELSU_SAFE, KernelSU::safe, "--root=safe"},
         }) {
        const auto switch_ = kernelSU(kernelSURequest(item.word));
        require(switch_ && *switch_ == item.switch_);
        require(emulatorArgument(*switch_) == item.argument);
    }
    /* A zeroed request, as Kernarium makes one, states none. */
    kernarium_runtime_boot zeroed {};
    zeroed.struct_size = static_cast<std::uint32_t>(sizeof(zeroed));
    require(kernelSU(zeroed) == KernelSU::unstated);
}

void aWordThatIsNoSwitchOrTwoRootsCannotBeRun()
{
    require(!kernelSU(kernelSURequest(4U)));
    require(!kernelSU(kernelSURequest(0xffffffffU)));
    /* KernelSU on, or in safe mode, beside the Magisk ramdisk is two roots;
     * off beside it states only that the kernel's is off. */
    require(!kernelSU(kernelSURequest(KERNARIUM_RUNTIME_ANDROID_KERNELSU_ON, 1U)));
    require(!kernelSU(kernelSURequest(KERNARIUM_RUNTIME_ANDROID_KERNELSU_SAFE, 1U)));
    require(kernelSU(kernelSURequest(KERNARIUM_RUNTIME_ANDROID_KERNELSU_OFF, 1U)) ==
            KernelSU::off);
}

void aRequestThatEndsBeforeTheKernelSUWordNeverStatesIt()
{
    kernarium_runtime_boot boot = kernelSURequest(KERNARIUM_RUNTIME_ANDROID_KERNELSU_ON);
    boot.struct_size = static_cast<std::uint32_t>(bootSizeBeforeKernelSU);
    require(kernelSU(boot) == KernelSU::unstated);
    boot.struct_size = static_cast<std::uint32_t>(
        bootSizeBeforeKernelSU + sizeof(boot.android_kernelsu) - 1U);
    require(kernelSU(boot) == KernelSU::unstated);
    /* Bytes past an older request are not read, whatever they hold. */
    boot.android_kernelsu = 0xffffffffU;
    require(kernelSU(boot) == KernelSU::unstated);
    boot = kernelSURequest(KERNARIUM_RUNTIME_ANDROID_KERNELSU_ON);
    boot.struct_size = static_cast<std::uint32_t>(
        bootSizeBeforeKernelSU + sizeof(boot.android_kernelsu));
    require(kernelSU(boot) == KernelSU::on);
    require(KERNARIUM_RUNTIME_API_VERSION >= 52U);
}

/* A request of the current layout that states `safe`. */
kernarium_runtime_boot safeRequest(std::uint32_t safe)
{
    kernarium_runtime_boot boot {};
    boot.struct_size = static_cast<std::uint32_t>(sizeof(boot));
    boot.android_safe_mode = safe;
    return boot;
}

void aRequestThatStatesNothingStartsNormally()
{
    require(!safeMode(safeRequest(0U)));
    kernarium_runtime_boot zeroed {};
    zeroed.struct_size = static_cast<std::uint32_t>(sizeof(zeroed));
    require(!safeMode(zeroed));
    /* The word is its own: the root word does not ask for the safe start. */
    require(!safeMode(request(1U)));
    require(rootMode(safeRequest(1U)) == RootMode::off);
}

void anyNonzeroSafeWordAsksForTheSafeStart()
{
    require(safeMode(safeRequest(1U)));
    require(safeMode(safeRequest(2U)));
    require(safeMode(safeRequest(0xffffffffU)));
}

void aRequestThatEndsBeforeTheSafeWordNeverStatesIt()
{
    /* A request that ends at or inside the word: whatever the bytes past its
     * struct_size hold is not its own. */
    kernarium_runtime_boot boot = safeRequest(1U);
    boot.struct_size = static_cast<std::uint32_t>(bootSizeBeforeSafeMode);
    require(!safeMode(boot));
    boot.struct_size = static_cast<std::uint32_t>(
        bootSizeBeforeSafeMode + sizeof(boot.android_safe_mode) - 1U);
    require(!safeMode(boot));
    boot.struct_size = static_cast<std::uint32_t>(
        bootSizeBeforeSafeMode + sizeof(boot.android_safe_mode));
    require(safeMode(boot));
}

void theSafeWordIsFollowedOnlyByTheDisplayEdgesPointerAndTheApiIsTheOneThatAddedIt()
{
    /* Nothing but the display edges pointer (runtime API 53, in its own test)
     * may follow the safe word unnoticed. */
    require(bootSizeBeforeSafeMode + sizeof(std::uint32_t) <=
            sizeof(kernarium_runtime_boot));
    require(offsetof(kernarium_runtime_boot, android_display_edges) >=
            bootSizeBeforeSafeMode + sizeof(std::uint32_t));
    require(offsetof(kernarium_runtime_boot, android_display_edges) -
                bootSizeBeforeSafeMode <=
            sizeof(void*));
    require(KERNARIUM_RUNTIME_API_VERSION >= 47U);
}

} // namespace

int main()
{
    static constexpr uml::testing::NamedTest tests[] = {
        {"a-request-that-states-nothing-boots-the-releases-own-ramdisk",
         aRequestThatStatesNothingBootsTheReleasesOwnRamdisk},
        {"any-nonzero-word-asks-for-the-root-boot",
         anyNonzeroWordAsksForTheRootBoot},
        {"a-request-that-ends-before-the-word-never-states-it",
         aRequestThatEndsBeforeTheWordNeverStatesIt},
        {"the-word-comes-before-the-later-apis-fields",
         theWordComesBeforeTheLaterApisFields},
        {"each-kernelsu-word-is-its-switch-and-its-emulator-argument",
         eachKernelSUWordIsItsSwitchAndItsEmulatorArgument},
        {"a-word-that-is-no-switch-or-two-roots-cannot-be-run",
         aWordThatIsNoSwitchOrTwoRootsCannotBeRun},
        {"a-request-that-ends-before-the-kernelsu-word-never-states-it",
         aRequestThatEndsBeforeTheKernelSUWordNeverStatesIt},
        {"a-request-that-states-nothing-starts-normally",
         aRequestThatStatesNothingStartsNormally},
        {"any-nonzero-safe-word-asks-for-the-safe-start",
         anyNonzeroSafeWordAsksForTheSafeStart},
        {"a-request-that-ends-before-the-safe-word-never-states-it",
         aRequestThatEndsBeforeTheSafeWordNeverStatesIt},
        {"the-safe-word-is-followed-only-by-the-display-edges-pointer-and-the-api-is-the-one-that-added-it",
         theSafeWordIsFollowedOnlyByTheDisplayEdgesPointerAndTheApiIsTheOneThatAddedIt},
    };
    return uml::testing::runNamedTests(tests);
}
