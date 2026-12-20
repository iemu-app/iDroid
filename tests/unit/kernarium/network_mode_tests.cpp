// SPDX-License-Identifier: GPL-2.0-or-later

#include "KernariumNetworkMode.hpp"
#include "kernarium_net_mode.h"
#include "named_tests.hpp"
#include "require.hpp"

#include <string>

namespace {

using kernarium_net::NetMode;
using uml::testing::require;

void everyRuntimeModeIsAGuestMode()
{
    const struct {
        std::uint32_t runtime;
        NetMode guest;
    } modes[] = {
        {KERNARIUM_RUNTIME_NETWORK_HOST, NetMode::kHost},
        {KERNARIUM_RUNTIME_NETWORK_TPROXY, NetMode::kTproxy},
        {KERNARIUM_RUNTIME_NETWORK_NONE, NetMode::kNull},
    };
    for (const auto& mode : modes) {
        const std::string_view word = kernarium::network::modeName(mode.runtime);
        require(!word.empty());
        const auto parsed = kernarium_net::ParseNetMode(word);
        require(parsed.has_value() && *parsed == mode.guest, std::string {word});
        require(kernarium_net::NetModeName(mode.guest) == word, std::string {word});
    }
    require(KERNARIUM_RUNTIME_NETWORK_HOST == 0U,
        "a request without the field is a host-network request");
}

void anUnknownModeHasNoWord()
{
    require(kernarium::network::modeName(3U).empty());
    require(kernarium::network::modeName(0xffffffffU).empty());
}

void theArgumentsCarryTheWord()
{
    require(kernarium::network::optionArgument(KERNARIUM_RUNTIME_NETWORK_TPROXY) ==
        "--network-mode=tproxy");
    require(kernarium::network::bootArgument(KERNARIUM_RUNTIME_NETWORK_NONE) ==
        "androidboot.kernarium.net_mode=null");
    /* init makes the boot argument the property the guest reads. */
    const std::string_view boot = kernarium::network::bootPrefix;
    require(boot.starts_with("androidboot."));
    require(std::string {"ro.boot."} +
            std::string {boot.substr(12, boot.size() - 13)} ==
        kernarium_net::kNetModeProperty);
}

void onlyTheVirtualNetworkTurnsTheProxyListenersOff()
{
    using kernarium::network::kernelArguments;
    const auto tproxy = kernelArguments(KERNARIUM_RUNTIME_NETWORK_TPROXY);
    require(tproxy.size() == 1U && tproxy.front() == "darwin_net.proxy_listeners=0");
    require(kernelArguments(KERNARIUM_RUNTIME_NETWORK_HOST).empty());
    require(kernelArguments(KERNARIUM_RUNTIME_NETWORK_NONE).empty());
}

void aBootThatNamesNoKnownModeIsHost()
{
    using kernarium_net::ResolveNetMode;
    require(ResolveNetMode("tproxy") == NetMode::kTproxy);
    require(ResolveNetMode("null") == NetMode::kNull);
    require(ResolveNetMode("") == NetMode::kHost);
    require(ResolveNetMode("bridge") == NetMode::kHost);
    require(ResolveNetMode("TPROXY") == NetMode::kHost);
    require(ResolveNetMode("tproxy ") == NetMode::kHost);
}

} // namespace

int main()
{
    static constexpr uml::testing::NamedTest tests[] = {
        {"every-runtime-mode-is-a-guest-mode", everyRuntimeModeIsAGuestMode},
        {"an-unknown-mode-has-no-word", anUnknownModeHasNoWord},
        {"the-arguments-carry-the-word", theArgumentsCarryTheWord},
        {"only-the-virtual-network-turns-the-proxy-listeners-off",
         onlyTheVirtualNetworkTurnsTheProxyListenersOff},
        {"a-boot-that-names-no-known-mode-is-host",
         aBootThatNamesNoKnownModeIsHost},
    };
    return uml::testing::runNamedTests(tests);
}
