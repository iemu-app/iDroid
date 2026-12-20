// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <chrono>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

namespace uml::network {

/*
 * The application's port forwards (runtime API 63) for a guest whose network
 * is its own Linux stack: a TCP connection or a UDP datagram that reaches
 * host_port of this device (its loopback, or every interface when external)
 * is handed to the run's host sockets (host_sockets.hpp) for the kernel's
 * proxy, which carries it into the guest through hostnet0 to guest_port of
 * the guest's address from the peer's own address, as the network's packets
 * enter. A caller above the device layer uses it, so it names no type of the
 * bridge.
 */
struct GuestPortForward final {
	std::uint64_t id{};
	std::uint16_t host_port{};
	std::uint16_t guest_port{};
	/* GuestPortForwards::tcp and ::udp. */
	std::uint8_t protocols{};
	std::uint8_t enabled{};
	std::uint8_t external{};

	[[nodiscard]] friend bool operator==(const GuestPortForward &,
					     const GuestPortForward &) = default;
};

struct GuestPortForwardState final {
	GuestPortForward forward;
	/* A positive Darwin errno of the last bind, or zero. */
	int error{};
	/* The protocol `error` belongs to. */
	std::uint8_t failed_protocol{};
	/* Every protocol of the forward has its socket. */
	std::uint8_t listening{};
};

/*
 * The forwards are saved whether or not they are served. They are served
 * while serve(true) holds (a run whose guest has its own network), the switch
 * for all is on and the forward's own is on. Each served forward holds one
 * TCP listener and one UDP socket per protocol. macOS (not iOS) binds a
 * port below 1024 on the loopback only for a privileged process, so there a
 * forward for this device alone on such a port holds the wildcard instead
 * and resets the connections, and drops the datagrams, of peers off the
 * loopback. One
 * thread waits in a kqueue on them and wakes for nothing else. A TCP
 * connection is handed whole to the run's host sockets, so it outlives a
 * change of its forward; one that comes between runs is closed. A UDP peer
 * gets a datagram socket pair of its own, whose other end the run's host
 * sockets take; it ends after `datagram_idle` with no traffic, at a change of
 * its forward, when serving ends and when the guest's side has gone.
 *
 * Every method returns zero or a negated Darwin errno and never waits for the
 * guest.
 */
class GuestPortForwards final {
public:
	static constexpr std::uint8_t tcp = 1;
	static constexpr std::uint8_t udp = 2;
	static constexpr std::size_t limit = 16;
	/* The application's ADB over network listens on this TCP port. */
	static constexpr std::uint16_t adb_port = 5555;

	struct Options final {
		std::chrono::seconds datagram_idle{90};
		/* UDP peers of one forward; a new one past it replaces the
		 * one quiet the longest. */
		std::size_t datagram_peers{64};
		/* A TCP host port no forward may take, or zero. */
		std::uint16_t reserved_port{adb_port};
		/* Called before each connection or peer is handed in, to wake
		 * a guest that is paused. It must not wait: the forwards'
		 * lock is held. */
		void (*wake)() noexcept{};
	};

	GuestPortForwards();
	explicit GuestPortForwards(Options options);
	~GuestPortForwards();

	GuestPortForwards(const GuestPortForwards &) = delete;
	GuestPortForwards &operator=(const GuestPortForwards &) = delete;

	/* Changes one saved forward: a null `before` adds `after`, a null
	 * `after` deletes `before`, which must be the saved one (-ESTALE).
	 * While forwards are served, a forward that is on binds before the
	 * change commits; a bind refused leaves the old one, unless the change
	 * only turns the forward on, which commits it with the refusal.
	 * `detail` gets the forward's state. -EINVAL, -ENOSPC (limit),
	 * -EEXIST, -EADDRINUSE (another forward's port, or for UDP its guest
	 * port) or the bind's error. */
	int change(const GuestPortForward *before, const GuestPortForward *after,
		   GuestPortForwardState *detail);
	/* The switch for all. */
	int enable(bool enabled);
	/* The saved forwards, in no order, and the switch for all. */
	[[nodiscard]] std::vector<GuestPortForwardState> states(
		bool *enabled = nullptr) const;
	/* Rebuilds a socket iOS took back and binds a forward that is on and
	 * has no sockets. */
	int check();
	/* Whether a run serves the forwards: binds or closes every socket. */
	void serve(bool serving);

private:
	struct Impl;
	std::unique_ptr<Impl> impl_;
};

/* --port-forward=PROTOCOLS:HOSTPORT:GUESTPORT of the macOS launchers, where
 * PROTOCOLS is tcp, udp or tcp+udp: a forward for this device alone, on and
 * numbered `id`. */
[[nodiscard]] std::optional<GuestPortForward> parse_port_forward(
	std::string_view text, std::uint64_t id, std::string &error);

} // namespace uml::network
