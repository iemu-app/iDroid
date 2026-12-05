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
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <net/route.h>
#include <vector>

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
	inet.sin_addr.s_addr = htonl(0xc0000205); /* 192.0.2.5 */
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
	path.gateway = {192, 0, 2, 1};
	snapshot = uml::network::build_snapshot(&link_entry, path);
	require(snapshot.state.primary == index,
		"the primary is the path's first physical interface");
	require(snapshot.interfaces.front().kind == DARWIN_UML_HNET_KIND_CELLULAR,
		"the path's kind wins over the name's");
	require((snapshot.state.path & DARWIN_UML_HNET_PATH_EXPENSIVE) != 0 &&
			snapshot.state.gateway[3] == 1,
		"the path's cost and gateway");
}

/* Appends one routing message: the header, then each address padded to
 * four bytes. */
void appendRoute(std::vector<std::uint8_t> &dump, unsigned short index,
		 int flags, const std::vector<std::vector<std::uint8_t>> &addresses,
		 int which)
{
	rt_msghdr header{};
	header.rtm_version = RTM_VERSION;
	header.rtm_type = RTM_GET;
	header.rtm_index = index;
	header.rtm_flags = flags;
	header.rtm_addrs = which;
	std::vector<std::uint8_t> message(sizeof(header));
	for (const auto &address : addresses) {
		message.insert(message.end(), address.begin(), address.end());
		message.resize((message.size() + 3) & ~std::size_t{3});
	}
	header.rtm_msglen = static_cast<unsigned short>(message.size());
	std::memcpy(message.data(), &header, sizeof(header));
	dump.insert(dump.end(), message.begin(), message.end());
}

std::vector<std::uint8_t> inet(std::uint32_t address)
{
	sockaddr_in in{.sin_len = sizeof(sockaddr_in), .sin_family = AF_INET};
	in.sin_addr.s_addr = htonl(address);
	const auto *bytes = reinterpret_cast<const std::uint8_t *>(&in);
	return {bytes, bytes + sizeof(in)};
}

std::vector<std::uint8_t> inet6(std::array<std::uint8_t, 16> address)
{
	sockaddr_in6 in6{.sin6_len = sizeof(sockaddr_in6),
			 .sin6_family = AF_INET6};
	std::memcpy(in6.sin6_addr.s6_addr, address.data(), 16);
	const auto *bytes = reinterpret_cast<const std::uint8_t *>(&in6);
	return {bytes, bytes + sizeof(in6)};
}

void routesComeFromTheTable()
{
	std::vector<std::uint8_t> dump;
	/* default via 192.0.2.1 on 4: the mask is the empty sockaddr Darwin
	 * gives a default route. */
	appendRoute(dump, 4, RTF_UP | RTF_GATEWAY | RTF_STATIC,
		    {inet(0), inet(0xc0000201), {0, 0}},
		    RTA_DST | RTA_GATEWAY | RTA_NETMASK);
	/* 192.0.2.0/24 on link: a shortened mask, a link-layer gateway. */
	sockaddr_dl link{};
	link.sdl_len = 20;
	link.sdl_family = AF_LINK;
	link.sdl_index = 4;
	const auto *link_bytes = reinterpret_cast<const std::uint8_t *>(&link);
	appendRoute(dump, 4, RTF_UP | RTF_CLONING,
		    {inet(0xc0000207), {link_bytes, link_bytes + 20},
		     {7, 0, 0, 0, 255, 255, 255}},
		    RTA_DST | RTA_GATEWAY | RTA_NETMASK);
	/* What the guest never sees: a neighbour, a clone, a scoped default,
	 * a local address, an interface the message does not name. */
	appendRoute(dump, 4, RTF_UP | RTF_HOST | RTF_LLINFO, {inet(0xc0000209)},
		    RTA_DST);
	appendRoute(dump, 4, RTF_UP | RTF_HOST | RTF_WASCLONED,
		    {inet(0x08080808)}, RTA_DST);
	appendRoute(dump, 5, RTF_UP | RTF_GATEWAY | RTF_IFSCOPE,
		    {inet(0), inet(0x0a000001), {0, 0}},
		    RTA_DST | RTA_GATEWAY | RTA_NETMASK);
	appendRoute(dump, 4, RTF_UP | RTF_HOST | RTF_LOCAL,
		    {inet(0xc0000205)}, RTA_DST);
	appendRoute(dump, 0, RTF_UP, {inet(0x0a000000), {5, 0, 0, 0, 255}},
		    RTA_DST | RTA_NETMASK);
	/* A VPN's host route stays. */
	appendRoute(dump, 6, RTF_UP | RTF_HOST | RTF_STATIC,
		    {inet(0xcb007105)}, RTA_DST);
	/* ::/0 via fe80::1%4, whose scope Darwin embeds. */
	std::array<std::uint8_t, 16> router{0xfe, 0x80, 0, 4};
	router[15] = 1;
	appendRoute(dump, 4, RTF_UP | RTF_GATEWAY,
		    {inet6({}), inet6(router), {0, 0}},
		    RTA_DST | RTA_GATEWAY | RTA_NETMASK);

	const auto routes = uml::network::parse_routes(dump);
	require(routes.size() == 4, "four routes of the table remain");
	require(routes[0].family == DARWIN_UML_HSOCK_INET &&
			routes[0].prefix == 0 && routes[0].interface == 4 &&
			routes[0].flags == DARWIN_UML_HNET_ROUTE_GATEWAY &&
			routes[0].gateway[0] == 192 && routes[0].gateway[3] == 1,
		"the default route and its gateway");
	require(routes[1].prefix == 24 && routes[1].flags == 0 &&
			routes[1].destination[3] == 0 &&
			routes[1].destination[2] == 2,
		"the subnet on link, its destination masked");
	require(routes[2].interface == 6 && routes[2].prefix == 32 &&
			routes[2].destination[0] == 203,
		"a host route");
	require(routes[3].family == DARWIN_UML_HSOCK_INET6 &&
			routes[3].prefix == 0 &&
			routes[3].gateway[0] == 0xfe &&
			routes[3].gateway[3] == 0 && routes[3].gateway[15] == 1,
		"the IPv6 default route loses the gateway's embedded scope");

	dump.resize(dump.size() - 3);
	require(uml::network::parse_routes(dump).size() == 3,
		"a cut message is not read");

	HostNetworkSnapshot snapshot;
	snapshot.state.primary = 4;
	const std::uint8_t gateway[4]{192, 0, 2, 1};
	std::memcpy(snapshot.state.gateway, gateway, sizeof(gateway));
	darwin_uml_hnet_address address{.interface = 4,
					.family = DARWIN_UML_HSOCK_INET,
					.prefix = 24};
	address.address[0] = 192;
	address.address[3] = 5;
	snapshot.addresses.push_back(address);
	const auto implied = uml::network::implied_routes(snapshot);
	require(implied.size() == 2 && implied[0].prefix == 24 &&
			implied[0].destination[3] == 0 &&
			implied[1].prefix == 0 && implied[1].gateway[3] == 1,
		"a refused table leaves the subnets and the path's gateway");

	const auto table = uml::network::read_routes();
	require(table.has_value(), "this host dumps its routing table");
	char name[] = "lo0";
	const unsigned int loopback = if_nametoindex(name);
	bool found = false;
	for (const auto &route : *table)
		found |= route.interface == loopback;
	require(found, "the table routes through lo0");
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
	snapshot.routes.resize(4);
	snapshot.routes[1].prefix = 8;
	network.publish(snapshot);
	require(readable(network.irq_fd()), "a new snapshot waits");
	std::array<darwin_uml_hnet_interface, 2> interfaces{};
	std::array<darwin_uml_hnet_address, 2> addresses{};
	std::array<darwin_uml_hnet_route, 2> routes{};
	require(network.read(&state, interfaces.data(), interfaces.size(),
			     addresses.data(), addresses.size(), routes.data(),
			     routes.size()) == 0,
		"read into small lists");
	require(state.generation == first + 1 && state.primary == 7 &&
			state.interfaces == 3 && state.addresses == 5 &&
			state.routes == 4 && routes[1].prefix == 8,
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
	routesComeFromTheTable();
	readsFollowPublishedChanges();
	theSystemPathArrives();
	return 0;
}
