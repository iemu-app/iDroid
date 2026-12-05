// SPDX-License-Identifier: Apache-2.0
/*
 * Copyright 2026 The Android Open Source Project
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

/*
 * The guest's network mode, as the host chose it for this boot.
 *
 * Every launcher passes it as androidboot.kernarium.net_mode, which init makes
 * ro.boot.kernarium.net_mode; a boot without it, or with a word this image
 * does not know, is host. The host network service of the system server reads
 * the same property (route p0007).
 *
 *   host    the host's interfaces are mirrored; wlan0 is a mirror of the
 *           host's primary path that answers DHCP;
 *   tproxy  the guest's own network stack on the kernel's hostnet0, which the
 *           tool names wlan0;
 *   null    only loopback: no wlan0.
 *
 * tests/unit/kernarium/network_mode_tests.cpp ties these words to the ones
 * the host's runtime writes (Kernarium/Runtime/KernariumNetworkMode.hpp).
 */

#ifndef KERNARIUM_NET_MODE_H_
#define KERNARIUM_NET_MODE_H_

#include <optional>
#include <string_view>

namespace kernarium_net {

enum class NetMode { kHost, kTproxy, kNull };

inline constexpr std::string_view kNetModeProperty = "ro.boot.kernarium.net_mode";

constexpr std::optional<NetMode> ParseNetMode(std::string_view word) {
  if (word == "host") return NetMode::kHost;
  if (word == "tproxy") return NetMode::kTproxy;
  if (word == "null") return NetMode::kNull;
  return std::nullopt;
}

constexpr std::string_view NetModeName(NetMode mode) {
  switch (mode) {
    case NetMode::kHost:
      return "host";
    case NetMode::kTproxy:
      return "tproxy";
    case NetMode::kNull:
      return "null";
  }
  return "host";
}

// The mode of this boot from the property's value: host when it names none.
constexpr NetMode ResolveNetMode(std::string_view property) {
  return ParseNetMode(property).value_or(NetMode::kHost);
}

}  // namespace kernarium_net

#endif  // KERNARIUM_NET_MODE_H_
