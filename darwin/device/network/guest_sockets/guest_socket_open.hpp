// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "platform/descriptor.hpp"

#include <chrono>
#include <cstdint>

namespace uml::network {

/*
 * Guest sockets (guest_sockets.hpp) for a caller above the device layer,
 * which names the peer by its numeric address and never sees the bridge's
 * types.
 */

/* Whether a run under way has published its guest sockets. */
[[nodiscard]] bool guest_sockets_running() noexcept;

/* Opens a TCP (`stream`) or UDP guest socket as Linux user `uid`, connected
 * to `port` of the numeric IPv4 or IPv6 `address`, and carries it on
 * `descriptor`, which it takes (GuestSockets::connect). Returns 0, or a
 * negated Linux errno: -EINVAL for an address that is not numeric, -ENODEV
 * when no run is under way, or what the open itself returns. */
int connect_guest_socket(uml::platform::UniqueDescriptor descriptor,
			 std::uint32_t uid, bool stream, const char *address,
			 std::uint16_t port,
			 std::chrono::milliseconds timeout) noexcept;

} // namespace uml::network
