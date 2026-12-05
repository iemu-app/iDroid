// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "uml_darwin_network.h"
#include "platform/descriptor.hpp"

#include <atomic>
#include <cstring>
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

namespace uml::network {

/* --guest-socket-forward=HOSTPORT,UID,ADDRESS,PORT: each connection to
 * 127.0.0.1:HOSTPORT becomes a guest TCP socket of Linux user UID connected
 * to ADDRESS (an IPv4 or IPv6 literal) and PORT. */
struct GuestSocketForward final {
	std::uint16_t host_port{};
	std::uint32_t uid{};
	darwin_uml_hsock_address peer{};

	[[nodiscard]] friend bool operator==(const GuestSocketForward &left,
					     const GuestSocketForward &right) noexcept
	{
		return left.host_port == right.host_port && left.uid == right.uid &&
			left.peer.family == right.peer.family &&
			left.peer.port == right.peer.port &&
			std::memcmp(left.peer.address, right.peer.address,
				    sizeof(left.peer.address)) == 0;
	}
};

[[nodiscard]] std::optional<GuestSocketForward> parse_guest_socket_forward(
	std::string_view text, std::string &error);

/* Listens on the forwards' loopback ports and hands each connection to the
 * run's guest sockets (GuestSockets::active()); a connection made between
 * runs, or one the guest refuses, is closed. */
class GuestSocketForwarder final {
public:
	/* Throws when a port cannot be listened on. */
	explicit GuestSocketForwarder(std::vector<GuestSocketForward> forwards);
	~GuestSocketForwarder();

	GuestSocketForwarder(const GuestSocketForwarder &) = delete;
	GuestSocketForwarder &operator=(const GuestSocketForwarder &) = delete;

private:
	void accept_loop(std::size_t index) noexcept;

	std::vector<GuestSocketForward> forwards_;
	std::vector<uml::platform::UniqueDescriptor> listeners_;
	std::vector<std::thread> threads_;
	std::atomic<bool> stopping_{};
};

} // namespace uml::network
