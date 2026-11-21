// SPDX-License-Identifier: GPL-2.0-or-later
//
// The host network a guest mirrors: snapshots built from getifaddrs-shaped
// lists and the system's path, and the notification and read contract the
// guest kernel drives.

#include "host_network/host_network.hpp"
#include "require.hpp"

#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <netinet/in.h>
#include <poll.h>

#include <array>
#include <cstdint>
#include <cstring>

namespace {

using uml::network::HostNetwork;
using uml::network::HostNetworkSnapshot;
using uml::network::HostPath;
using uml::testing::require;

bool readable(int descriptor)
{
	pollfd entry{.fd = descriptor, .events = POLLIN, .revents = 0};
	return ::poll(&entry, 1, 0) == 1 && (entry.revents & POLLIN) != 0;
}

void kindsComeFromNames()
{
	require(uml::network::interface_kind("lo0") ==
			DARWIN_UML_HNET_KIND_LOOPBACK, "lo0 is loopback");
	require(uml::network::interface_kind("pdp_ip0") ==
			DARWIN_UML_HNET_KIND_CELLULAR, "pdp_ip0 is cellular");
	require(uml::network::interface_kind("utun3") ==
			DARWIN_UML_HNET_KIND_TUNNEL, "utun3 is a tunnel");
	require(uml::network::interface_kind("en1") ==
			DARWIN_UML_HNET_KIND_ETHERNET, "en1 is Ethernet");
	require(uml::network::interface_kind("awdl0") ==
			DARWIN_UML_HNET_KIND_OTHER, "awdl0 is other");
}

void snapshotsDescribeTheList()
{
	/* lo0 exists on every Darwin host, which if_nametoindex needs. */
	char name[] = "lo0";
	const unsigned int index = if_nametoindex(name);
	require(index != 0, "lo0 has an index");

	sockaddr_dl link{};
	link.sdl_len = sizeof(link);
	link.sdl_family = AF_LINK;
	if_data data{};
	data.ifi_mtu = 16384;
	ifaddrs link_entry{};
	link_entry.ifa_name = name;
	link_entry.ifa_flags = IFF_UP | IFF_RUNNING | IFF_MULTICAST;
	link_entry.ifa_addr = reinterpret_cast<sockaddr *>(&link);
	link_entry.ifa_data = &data;

	sockaddr_in inet{.sin_len = sizeof(sockaddr_in), .sin_family = AF_INET};
	inet.sin_addr.s_addr = htonl(0xc0a80105); /* 192.168.1.5 */
	sockaddr_in inet_mask{.sin_len = sizeof(sockaddr_in),
			      .sin_family = AF_INET};
	inet_mask.sin_addr.s_addr = htonl(0xffffff00);
	ifaddrs inet_entry{};
	inet_entry.ifa_name = name;
	inet_entry.ifa_addr = reinterpret_cast<sockaddr *>(&inet);
	inet_entry.ifa_netmask = reinterpret_cast<sockaddr *>(&inet_mask);

	/* Darwin's own form of fe80::1%lo0: the scope in the second word. */
	sockaddr_in6 inet6{.sin6_len = sizeof(sockaddr_in6),
			   .sin6_family = AF_INET6};
	inet6.sin6_addr.s6_addr[0] = 0xfe;
	inet6.sin6_addr.s6_addr[1] = 0x80;
	inet6.sin6_addr.s6_addr[3] = static_cast<std::uint8_t>(index);
	inet6.sin6_addr.s6_addr[15] = 1;
	sockaddr_in6 inet6_mask{.sin6_len = sizeof(sockaddr_in6),
				.sin6_family = AF_INET6};
	std::memset(inet6_mask.sin6_addr.s6_addr, 0xff, 8);
	ifaddrs inet6_entry{};
	inet6_entry.ifa_name = name;
	inet6_entry.ifa_addr = reinterpret_cast<sockaddr *>(&inet6);
	inet6_entry.ifa_netmask = reinterpret_cast<sockaddr *>(&inet6_mask);

	link_entry.ifa_next = &inet_entry;
	inet_entry.ifa_next = &inet6_entry;

	HostPath path;
	path.satisfied = true;
	path.interfaces.push_back({index, DARWIN_UML_HNET_KIND_LOOPBACK});
	auto snapshot = uml::network::build_snapshot(&link_entry, path);
	require(snapshot.interfaces.size() == 1, "one interface");
	const auto &interface = snapshot.interfaces.front();
	require(interface.index == index && interface.mtu == 16384 &&
			std::strcmp(interface.name, "lo0") == 0,
		"the interface's index, MTU and name");
	require(interface.flags == (DARWIN_UML_HNET_UP | DARWIN_UML_HNET_RUNNING |
				    DARWIN_UML_HNET_MULTICAST),
		"the interface's flags");
	require(snapshot.addresses.size() == 2, "two addresses");
	const auto &v4 = snapshot.addresses[0];
	require(v4.family == DARWIN_UML_HSOCK_INET && v4.prefix == 24 &&
			v4.interface == index && v4.address[0] == 192 &&
			v4.address[3] == 5,
		"the IPv4 address and its prefix");
	const auto &v6 = snapshot.addresses[1];
	require(v6.family == DARWIN_UML_HSOCK_INET6 && v6.prefix == 64 &&
			v6.address[3] == 0 && v6.address[15] == 1,
		"a link-local address loses Darwin's embedded scope");
	require(snapshot.state.primary == 0 &&
			(snapshot.state.path & DARWIN_UML_HNET_PATH_SATISFIED) != 0,
		"loopback is never the primary");

	path.expensive = true;
	path.interfaces.insert(path.interfaces.begin(),
			       {index + 1000, DARWIN_UML_HNET_KIND_TUNNEL});
	path.interfaces.back()[1] = DARWIN_UML_HNET_KIND_CELLULAR;
	path.gateway = {192, 168, 1, 1};
	snapshot = uml::network::build_snapshot(&link_entry, path);
	require(snapshot.state.primary == index,
		"the primary is the path's first physical interface");
	require(snapshot.interfaces.front().kind == DARWIN_UML_HNET_KIND_CELLULAR,
		"the path's kind wins over the name's");
	require((snapshot.state.path & DARWIN_UML_HNET_PATH_EXPENSIVE) != 0 &&
			snapshot.state.gateway[3] == 1,
		"the path's cost and gateway");
}

void readsFollowPublishedChanges()
{
	HostNetwork network{{.name_server = {10, 255, 255, 254},
			     .monitor = false}};
	require(network.start() == 0, "start without a monitor");
	require(readable(network.irq_fd()), "the first snapshot waits");
	darwin_uml_hnet_state state{};
	require(network.read(&state, nullptr, 0, nullptr, 0) == 0, "read");
	require(!readable(network.irq_fd()), "a read quiets the descriptor");
	require(state.name_server[0] == 10 && state.name_server[3] == 254,
		"the snapshot names the name server");
	const auto first = state.generation;

	HostNetworkSnapshot snapshot;
	snapshot.state.primary = 7;
	snapshot.interfaces.resize(3);
	snapshot.addresses.resize(5);
	network.publish(snapshot);
	require(readable(network.irq_fd()), "a new snapshot waits");
	std::array<darwin_uml_hnet_interface, 2> interfaces{};
	std::array<darwin_uml_hnet_address, 2> addresses{};
	require(network.read(&state, interfaces.data(), interfaces.size(),
			     addresses.data(), addresses.size()) == 0,
		"read into small lists");
	require(state.generation == first + 1 && state.primary == 7 &&
			state.interfaces == 3 && state.addresses == 5,
		"the state counts the whole snapshot");
	network.publish(snapshot);
	require(!readable(network.irq_fd()), "the same network is no news");
	require(network.read(nullptr, nullptr, 0, nullptr, 0) == -14,
		"a read needs a state");
	network.stop();
}

void theSystemPathArrives()
{
	HostNetwork network{{}};
	require(network.start() == 0, "start with the system's monitor");
	darwin_uml_hnet_state state{};
	std::array<darwin_uml_hnet_interface, 64> interfaces{};
	require(network.read(&state, interfaces.data(), interfaces.size(),
			     nullptr, 0) == 0, "read the system's snapshot");
	bool loopback = false;
	for (std::uint32_t index = 0;
	     index < std::min<std::uint32_t>(state.interfaces, interfaces.size());
	     ++index)
		loopback |= interfaces[index].kind == DARWIN_UML_HNET_KIND_LOOPBACK;
	require(loopback, "the host's loopback interface is listed");
	network.stop();
}

} // namespace

int main()
{
	kindsComeFromNames();
	snapshotsDescribeTheList();
	readsFollowPublishedChanges();
	theSystemPathArrives();
	return 0;
}
