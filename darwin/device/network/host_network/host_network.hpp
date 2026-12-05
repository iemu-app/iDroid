// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "uml_darwin_network.h"
#include "platform/descriptor.hpp"

#include <array>
#include <cstdint>
#include <mutex>
#include <optional>
#include <span>
#include <vector>

struct ifaddrs;

namespace uml::network {

/*
 * The host's network as the guest sees it (darwin_uml_hnet_*): the
 * interfaces getifaddrs lists, their addresses, the routing table the
 * routing socket's sysctl dumps, and which interface the system's path
 * uses, from Network.framework's path monitor. A snapshot is taken when the
 * path changes and every 30 seconds, since an address can change while the
 * path does not; the notification descriptor is readable while a snapshot
 * that differs from the last one read waits.
 */

/* What the system's path says. */
struct HostPath final {
	bool satisfied{};
	bool expensive{};
	bool constrained{};
	/* The path's interfaces, most preferred first: index and
	 * DARWIN_UML_HNET_KIND_*. */
	std::vector<std::array<std::uint32_t, 2>> interfaces;
	/* The path's first IPv4 gateway, or zero. */
	std::array<std::uint8_t, 4> gateway{};
};

struct HostNetworkSnapshot final {
	darwin_uml_hnet_state state{};
	std::vector<darwin_uml_hnet_interface> interfaces;
	std::vector<darwin_uml_hnet_address> addresses;
	std::vector<darwin_uml_hnet_route> routes;
};

/* Whether two snapshots describe the same network, generation aside. */
[[nodiscard]] bool same_network(const HostNetworkSnapshot &a,
				const HostNetworkSnapshot &b) noexcept;

/* The kind of an interface the path does not list, from its name. */
[[nodiscard]] std::uint32_t interface_kind(const char *name) noexcept;

/* A snapshot of getifaddrs' list under `path`, without routes. The primary
 * is the path's first Wi-Fi, Ethernet or cellular interface. */
[[nodiscard]] HostNetworkSnapshot build_snapshot(const ifaddrs *list,
						 const HostPath &path);

/* The routes of a NET_RT_DUMP reply the guest sees: those that are up and
 * neither scoped to an interface, cloned for one destination, a
 * neighbour's, local, broadcast, multicast nor a reject. */
[[nodiscard]] std::vector<darwin_uml_hnet_route> parse_routes(
	std::span<const std::uint8_t> dump);

/* The host's routing table, or nothing where the system refuses to dump
 * it. */
[[nodiscard]] std::optional<std::vector<darwin_uml_hnet_route>> read_routes();

/* The routes a snapshot's addresses and the path imply, for a host that
 * refuses its table: each address's subnet on its interface, and a default
 * route through the path's IPv4 gateway on the primary. */
[[nodiscard]] std::vector<darwin_uml_hnet_route> implied_routes(
	const HostNetworkSnapshot &snapshot);

class HostNetwork final {
public:
	struct Options final {
		/* The addresses the run's host sockets answer DNS on. */
		std::array<std::uint8_t, 4> name_server{};
		std::array<std::uint8_t, 16> name_server6{};
		/* Takes snapshots from the system; off, only publish() does. */
		bool monitor{true};
	};

	explicit HostNetwork(Options options) noexcept;
	~HostNetwork();

	HostNetwork(const HostNetwork &) = delete;
	HostNetwork &operator=(const HostNetwork &) = delete;

	/* Creates the notification pipe, starts the path monitor and waits
	 * briefly for its first path, so the first snapshot is the network's
	 * before the guest reads it. */
	int start();
	void stop() noexcept;

	[[nodiscard]] int irq_fd() const noexcept;
	/* darwin_uml_hnet_read(): returns 0 or a negated Linux errno. */
	int read(darwin_uml_hnet_state *state,
		 darwin_uml_hnet_interface *interfaces,
		 unsigned int interface_capacity,
		 darwin_uml_hnet_address *addresses,
		 unsigned int address_capacity,
		 darwin_uml_hnet_route *routes = nullptr,
		 unsigned int route_capacity = 0) noexcept;

	/* Replaces the snapshot when it differs, naming the run's name
	 * servers in it. */
	void publish(HostNetworkSnapshot snapshot) noexcept;

private:
	struct Monitor;

	void refresh() noexcept;

	Options options_;
	mutable std::mutex mutex_;
	HostNetworkSnapshot snapshot_;
	std::uint32_t generation_{};
	bool unread_{};
	HostPath path_;
	uml::platform::UniqueDescriptor notify_read_;
	uml::platform::UniqueDescriptor notify_write_;
	Monitor *monitor_{};
};

} // namespace uml::network
