// SPDX-License-Identifier: GPL-2.0-or-later
#include "host_network.hpp"

#include "host_sockets/translation.hpp"

#include <Network/Network.h>
#include <dispatch/dispatch.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <unistd.h>
#if __has_include(<net/route.h>)
#include <net/route.h>
#endif

#include <algorithm>
#include <bit>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <string_view>
#include <utility>

namespace uml::network {
namespace {

using host_sockets::linux_errno::efault;
using host_sockets::linux_errno::eio;

constexpr auto refresh_interval = std::chrono::seconds{30};
constexpr auto first_path_wait = std::chrono::seconds{2};

/*
 * The routing socket's messages, which the iOS SDK does not declare: Darwin's
 * rt_msghdr and the values of <net/route.h> that a NET_RT_DUMP reply uses.
 * Each message's addresses follow its header, in the order of their RTA_
 * bits, each padded to four bytes.
 */
namespace darwin_route {

struct Metrics final {
	std::uint32_t locks;
	std::uint32_t mtu;
	std::uint32_t hopcount;
	std::int32_t expire;
	std::uint32_t recvpipe;
	std::uint32_t sendpipe;
	std::uint32_t ssthresh;
	std::uint32_t rtt;
	std::uint32_t rttvar;
	std::uint32_t pksent;
	std::uint32_t state;
	std::uint32_t filler[3];
};

struct Header final {
	std::uint16_t length;
	std::uint8_t version;
	std::uint8_t type;
	std::uint16_t index;
	std::int32_t flags;
	std::int32_t addresses;
	std::int32_t pid;
	std::int32_t sequence;
	std::int32_t error;
	std::int32_t use;
	std::uint32_t inits;
	Metrics metrics;
};

constexpr int dump = 1;
constexpr std::uint8_t message_version = 5;
// Checked against <net/route.h> where the SDK has it (macOS), unused otherwise.
[[maybe_unused]] constexpr std::uint8_t message_get = 4;

constexpr std::int32_t up = 0x1;
constexpr std::int32_t gateway = 0x2;
constexpr std::int32_t host = 0x4;
constexpr std::int32_t reject = 0x8;
constexpr std::int32_t neighbour = 0x400;
constexpr std::int32_t blackhole = 0x1000;
constexpr std::int32_t cloned = 0x20000;
constexpr std::int32_t local = 0x200000;
constexpr std::int32_t broadcast = 0x400000;
constexpr std::int32_t multicast = 0x800000;
constexpr std::int32_t scoped = 0x1000000;
constexpr std::int32_t condemned = 0x2000000;
constexpr std::int32_t dead = 0x20000000;
constexpr std::int32_t skipped = reject | neighbour | blackhole | cloned |
	local | broadcast | multicast | scoped | condemned | dead;

[[maybe_unused]] constexpr std::int32_t address_destination = 0x1;
[[maybe_unused]] constexpr std::int32_t address_gateway = 0x2;
[[maybe_unused]] constexpr std::int32_t address_netmask = 0x4;
constexpr unsigned int address_kinds = 8;

#if __has_include(<net/route.h>)
static_assert(sizeof(Header) == sizeof(rt_msghdr));
static_assert(offsetof(Header, index) == offsetof(rt_msghdr, rtm_index));
static_assert(offsetof(Header, flags) == offsetof(rt_msghdr, rtm_flags));
static_assert(offsetof(Header, addresses) == offsetof(rt_msghdr, rtm_addrs));
static_assert(offsetof(Header, metrics) == offsetof(rt_msghdr, rtm_rmx));
static_assert(dump == NET_RT_DUMP && message_version == RTM_VERSION &&
	      message_get == RTM_GET);
static_assert(up == RTF_UP && gateway == RTF_GATEWAY && host == RTF_HOST &&
	      reject == RTF_REJECT && neighbour == RTF_LLINFO &&
	      blackhole == RTF_BLACKHOLE && cloned == RTF_WASCLONED &&
	      local == RTF_LOCAL && broadcast == RTF_BROADCAST &&
	      multicast == RTF_MULTICAST && scoped == RTF_IFSCOPE &&
	      condemned == RTF_CONDEMNED && dead == RTF_DEAD);
static_assert(address_destination == RTA_DST &&
	      address_gateway == RTA_GATEWAY &&
	      address_netmask == RTA_NETMASK && address_kinds == RTAX_MAX);
#endif

[[nodiscard]] constexpr std::size_t padded(std::size_t length) noexcept
{
	return length == 0 ? sizeof(std::uint32_t) :
		1 + ((length - 1) | (sizeof(std::uint32_t) - 1));
}

} // namespace darwin_route
[[nodiscard]] bool starts_with(const char *name, std::string_view prefix)
{
	return std::string_view{name}.starts_with(prefix);
}

[[nodiscard]] std::uint8_t prefix_length(const std::uint8_t *mask,
					 std::size_t size) noexcept
{
	unsigned int bits = 0;
	for (std::size_t index = 0; index < size; ++index) {
		bits += static_cast<unsigned int>(std::popcount(mask[index]));
		if (mask[index] != 0xff)
			break;
	}
	return static_cast<std::uint8_t>(bits);
}

[[nodiscard]] std::uint32_t path_kind(nw_interface_type_t type,
				      const char *name) noexcept
{
	switch (type) {
	case nw_interface_type_wifi:
		return DARWIN_UML_HNET_KIND_WIFI;
	case nw_interface_type_cellular:
		return DARWIN_UML_HNET_KIND_CELLULAR;
	case nw_interface_type_wired:
		return DARWIN_UML_HNET_KIND_ETHERNET;
	case nw_interface_type_loopback:
		return DARWIN_UML_HNET_KIND_LOOPBACK;
	default:
		return interface_kind(name);
	}
}

[[nodiscard]] bool physical(std::uint32_t kind) noexcept
{
	return kind == DARWIN_UML_HNET_KIND_WIFI ||
		kind == DARWIN_UML_HNET_KIND_ETHERNET ||
		kind == DARWIN_UML_HNET_KIND_CELLULAR;
}

[[nodiscard]] HostPath read_path(nw_path_t path)
{
	__block HostPath result;
	result.satisfied = nw_path_get_status(path) == nw_path_status_satisfied;
	result.expensive = nw_path_is_expensive(path);
	result.constrained = nw_path_is_constrained(path);
	nw_path_enumerate_interfaces(path, ^bool(nw_interface_t interface) {
		const char *name = nw_interface_get_name(interface);
		result.interfaces.push_back(
			{nw_interface_get_index(interface),
			 path_kind(nw_interface_get_type(interface),
				   name == nullptr ? "" : name)});
		return true;
	});
	__block bool found = false;
	nw_path_enumerate_gateways(path, ^bool(nw_endpoint_t gateway) {
		const sockaddr *address = nw_endpoint_get_address(gateway);
		if (address != nullptr && address->sa_family == AF_INET) {
			const auto *inet =
				reinterpret_cast<const sockaddr_in *>(address);
			std::memcpy(result.gateway.data(), &inet->sin_addr, 4);
			found = true;
		}
		return !found;
	});
	return result;
}

} // namespace

/* The path monitor, its queue and the refresh timer. */
struct HostNetwork::Monitor final {
	dispatch_queue_t queue{};
	nw_path_monitor_t monitor{};
	dispatch_source_t timer{};
	std::mutex mutex;
	std::condition_variable first;
	bool has_path{};
};

bool same_network(const HostNetworkSnapshot &a,
		  const HostNetworkSnapshot &b) noexcept
{
	auto left = a.state;
	auto right = b.state;
	left.generation = right.generation = 0;
	const auto bytes_equal = [](const auto &x, const auto &y) {
		return x.size() == y.size() &&
			(x.empty() || std::memcmp(x.data(), y.data(),
				x.size() * sizeof(x.front())) == 0);
	};
	return std::memcmp(&left, &right, sizeof(left)) == 0 &&
		bytes_equal(a.interfaces, b.interfaces) &&
		bytes_equal(a.addresses, b.addresses) &&
		bytes_equal(a.routes, b.routes);
}

std::uint32_t interface_kind(const char *name) noexcept
{
	if (starts_with(name, "lo"))
		return DARWIN_UML_HNET_KIND_LOOPBACK;
	if (starts_with(name, "pdp_ip"))
		return DARWIN_UML_HNET_KIND_CELLULAR;
	if (starts_with(name, "utun") || starts_with(name, "ipsec") ||
	    starts_with(name, "gif") || starts_with(name, "stf") ||
	    starts_with(name, "ppp"))
		return DARWIN_UML_HNET_KIND_TUNNEL;
	if (starts_with(name, "en"))
		return DARWIN_UML_HNET_KIND_ETHERNET;
	return DARWIN_UML_HNET_KIND_OTHER;
}

HostNetworkSnapshot build_snapshot(const ifaddrs *list, const HostPath &path)
{
	HostNetworkSnapshot snapshot;
	const auto listed_kind = [&](std::uint32_t index) -> std::uint32_t {
		for (const auto &[listed, kind] : path.interfaces)
			if (listed == index)
				return kind;
		return UINT32_MAX;
	};
	for (const ifaddrs *entry = list; entry != nullptr;
	     entry = entry->ifa_next) {
		if (entry->ifa_addr == nullptr || entry->ifa_name == nullptr)
			continue;
		const unsigned int index = if_nametoindex(entry->ifa_name);
		if (index == 0)
			continue;
		if (entry->ifa_addr->sa_family == AF_LINK) {
			darwin_uml_hnet_interface interface{};
			interface.index = index;
			const auto flags = entry->ifa_flags;
			interface.flags =
				((flags & IFF_UP) ? DARWIN_UML_HNET_UP : 0) |
				((flags & IFF_RUNNING) ? DARWIN_UML_HNET_RUNNING : 0) |
				((flags & IFF_POINTOPOINT) ?
					 DARWIN_UML_HNET_POINTOPOINT : 0) |
				((flags & IFF_MULTICAST) ?
					 DARWIN_UML_HNET_MULTICAST : 0) |
				((flags & IFF_BROADCAST) ?
					 DARWIN_UML_HNET_BROADCAST : 0);
			const auto kind = listed_kind(index);
			interface.kind = kind != UINT32_MAX ? kind :
				interface_kind(entry->ifa_name);
			if (entry->ifa_data != nullptr)
				interface.mtu = static_cast<const if_data *>(
					entry->ifa_data)->ifi_mtu;
			std::strncpy(interface.name, entry->ifa_name,
				     sizeof(interface.name) - 1);
			snapshot.interfaces.push_back(interface);
			continue;
		}
		const int family = entry->ifa_addr->sa_family;
		if (family != AF_INET && family != AF_INET6)
			continue;
		darwin_uml_hnet_address address{};
		address.interface = index;
		if (family == AF_INET) {
			const auto *inet =
				reinterpret_cast<const sockaddr_in *>(entry->ifa_addr);
			address.family = DARWIN_UML_HSOCK_INET;
			std::memcpy(address.address, &inet->sin_addr, 4);
			address.prefix = 32;
			if (entry->ifa_netmask != nullptr) {
				const auto *mask = reinterpret_cast<const sockaddr_in *>(
					entry->ifa_netmask);
				address.prefix = prefix_length(
					reinterpret_cast<const std::uint8_t *>(
						&mask->sin_addr), 4);
			}
		} else {
			const auto *inet6 =
				reinterpret_cast<const sockaddr_in6 *>(entry->ifa_addr);
			address.family = DARWIN_UML_HSOCK_INET6;
			std::memcpy(address.address, &inet6->sin6_addr, 16);
			/* Darwin embeds a link-local address's scope in its
			 * second 16-bit word. */
			if (address.address[0] == 0xfe &&
			    (address.address[1] & 0xc0) == 0x80) {
				address.address[2] = 0;
				address.address[3] = 0;
			}
			address.prefix = 128;
			if (entry->ifa_netmask != nullptr) {
				const auto *mask = reinterpret_cast<const sockaddr_in6 *>(
					entry->ifa_netmask);
				address.prefix = prefix_length(
					reinterpret_cast<const std::uint8_t *>(
						&mask->sin6_addr), 16);
			}
		}
		snapshot.addresses.push_back(address);
	}
	std::ranges::sort(snapshot.interfaces, {},
			  &darwin_uml_hnet_interface::index);

	auto &state = snapshot.state;
	if (path.satisfied)
		state.path |= DARWIN_UML_HNET_PATH_SATISFIED;
	if (path.expensive)
		state.path |= DARWIN_UML_HNET_PATH_EXPENSIVE;
	if (path.constrained)
		state.path |= DARWIN_UML_HNET_PATH_CONSTRAINED;
	for (const auto &[index, kind] : path.interfaces)
		if (physical(kind)) {
			state.primary = index;
			break;
		}
	std::memcpy(state.gateway, path.gateway.data(), 4);
	state.interfaces = static_cast<std::uint32_t>(snapshot.interfaces.size());
	state.addresses = static_cast<std::uint32_t>(snapshot.addresses.size());
	return snapshot;
}

namespace {

/* Bits set in a netmask's address bytes, from `offset` within the
 * sockaddr, which a routing message may shorten. */
[[nodiscard]] std::uint8_t mask_bits(const std::uint8_t *mask,
				     std::size_t length, std::size_t offset,
				     std::size_t size) noexcept
{
	if (length <= offset)
		return 0;
	return prefix_length(mask + offset, std::min(length - offset, size));
}

/* A link-local IPv6 address without the scope Darwin embeds. */
void drop_scope(std::uint8_t *address) noexcept
{
	if (address[0] == 0xfe && (address[1] & 0xc0) == 0x80) {
		address[2] = 0;
		address[3] = 0;
	}
}

void mask_destination(darwin_uml_hnet_route &route) noexcept
{
	const unsigned int size = route.family == DARWIN_UML_HSOCK_INET ? 4 : 16;
	for (unsigned int byte = 0; byte < size; ++byte) {
		const unsigned int bits = byte * 8U;
		if (route.prefix >= bits + 8U)
			continue;
		route.destination[byte] &= route.prefix <= bits ? 0 :
			static_cast<std::uint8_t>(0xffU << (8U - (route.prefix - bits)));
	}
}

} // namespace

std::vector<darwin_uml_hnet_route> parse_routes(
	std::span<const std::uint8_t> dump)
{
	std::vector<darwin_uml_hnet_route> routes;
	std::size_t offset = 0;
	while (offset + sizeof(darwin_route::Header) <= dump.size()) {
		darwin_route::Header header;
		std::memcpy(&header, dump.data() + offset, sizeof(header));
		if (header.length < sizeof(header) ||
		    offset + header.length > dump.size())
			break;
		const std::uint8_t *message = dump.data() + offset;
		const std::size_t end = header.length;
		offset += header.length;
		if (header.version != darwin_route::message_version ||
		    !(header.flags & darwin_route::up) ||
		    (header.flags & darwin_route::skipped) || header.index == 0)
			continue;

		const std::uint8_t *addresses[darwin_route::address_kinds]{};
		std::size_t lengths[darwin_route::address_kinds]{};
		std::size_t cursor = sizeof(header);
		bool whole = true;
		for (unsigned int kind = 0; kind < darwin_route::address_kinds;
		     ++kind) {
			if (!(header.addresses & (1 << kind)))
				continue;
			if (cursor >= end) {
				whole = false;
				break;
			}
			const std::size_t length = message[cursor];
			if (cursor + length > end) {
				whole = false;
				break;
			}
			addresses[kind] = message + cursor;
			lengths[kind] = length;
			cursor += darwin_route::padded(length);
		}
		const std::uint8_t *destination = addresses[0];
		if (!whole || destination == nullptr || lengths[0] < 2)
			continue;

		darwin_uml_hnet_route route{};
		route.interface = header.index;
		const std::uint8_t *gateway = addresses[1];
		const std::uint8_t *mask = addresses[2];
		if (destination[1] == AF_INET &&
		    lengths[0] >= sizeof(sockaddr_in)) {
			route.family = DARWIN_UML_HSOCK_INET;
			std::memcpy(route.destination,
				    destination + offsetof(sockaddr_in, sin_addr), 4);
			route.prefix = (header.flags & darwin_route::host) ? 32 :
				mask == nullptr ? 0 :
				mask_bits(mask, lengths[2],
					  offsetof(sockaddr_in, sin_addr), 4);
			if ((header.flags & darwin_route::gateway) &&
			    gateway != nullptr && gateway[1] == AF_INET &&
			    lengths[1] >= sizeof(sockaddr_in)) {
				std::memcpy(route.gateway,
					    gateway + offsetof(sockaddr_in, sin_addr),
					    4);
				route.flags |= DARWIN_UML_HNET_ROUTE_GATEWAY;
			}
		} else if (destination[1] == AF_INET6 &&
			   lengths[0] >= sizeof(sockaddr_in6)) {
			route.family = DARWIN_UML_HSOCK_INET6;
			std::memcpy(route.destination,
				    destination + offsetof(sockaddr_in6, sin6_addr),
				    16);
			drop_scope(route.destination);
			route.prefix = (header.flags & darwin_route::host) ? 128 :
				mask == nullptr ? 0 :
				mask_bits(mask, lengths[2],
					  offsetof(sockaddr_in6, sin6_addr), 16);
			if ((header.flags & darwin_route::gateway) &&
			    gateway != nullptr && gateway[1] == AF_INET6 &&
			    lengths[1] >= sizeof(sockaddr_in6)) {
				std::memcpy(route.gateway,
					    gateway + offsetof(sockaddr_in6, sin6_addr),
					    16);
				drop_scope(route.gateway);
				route.flags |= DARWIN_UML_HNET_ROUTE_GATEWAY;
			}
		} else {
			continue;
		}
		mask_destination(route);
		routes.push_back(route);
	}
	return routes;
}

std::optional<std::vector<darwin_uml_hnet_route>> read_routes()
{
	int mib[6]{CTL_NET, PF_ROUTE, 0, 0, darwin_route::dump, 0};
	/* The table can grow between the size and the dump. */
	for (int attempt = 0; attempt < 3; ++attempt) {
		std::size_t size = 0;
		if (::sysctl(mib, 6, nullptr, &size, nullptr, 0) != 0)
			return std::nullopt;
		std::vector<std::uint8_t> dump(size + size / 4 + 1024);
		size = dump.size();
		if (::sysctl(mib, 6, dump.data(), &size, nullptr, 0) == 0)
			return parse_routes({dump.data(), size});
		if (errno != ENOMEM)
			return std::nullopt;
	}
	return std::nullopt;
}

std::vector<darwin_uml_hnet_route> implied_routes(
	const HostNetworkSnapshot &snapshot)
{
	std::vector<darwin_uml_hnet_route> routes;
	for (const auto &address : snapshot.addresses) {
		const bool inet = address.family == DARWIN_UML_HSOCK_INET;
		if (address.prefix == 0 || address.prefix >= (inet ? 32 : 128))
			continue;
		darwin_uml_hnet_route route{};
		route.interface = address.interface;
		route.family = address.family;
		route.prefix = address.prefix;
		std::memcpy(route.destination, address.address, inet ? 4 : 16);
		mask_destination(route);
		routes.push_back(route);
	}
	const auto &state = snapshot.state;
	if (state.primary != 0 &&
	    std::ranges::any_of(state.gateway, [](auto b) { return b != 0; })) {
		darwin_uml_hnet_route route{};
		route.interface = state.primary;
		route.family = DARWIN_UML_HSOCK_INET;
		route.flags = DARWIN_UML_HNET_ROUTE_GATEWAY;
		std::memcpy(route.gateway, state.gateway, 4);
		routes.push_back(route);
	}
	return routes;
}

HostNetwork::HostNetwork(Options options) noexcept : options_{options} {}

HostNetwork::~HostNetwork()
{
	stop();
}

int HostNetwork::start()
{
	if (notify_read_.get() >= 0)
		return -EBUSY;
	int pipe[2]{-1, -1};
	if (::pipe(pipe) != 0)
		return -errno;
	notify_read_.reset(pipe[0]);
	notify_write_.reset(pipe[1]);
	for (const int descriptor : pipe)
		if (!uml::platform::configureDescriptor(descriptor,
				{.closeOnExec = true, .nonblocking = true}))
			return -errno;
	publish({});
	if (!options_.monitor)
		return 0;

	auto *monitor = new (std::nothrow) Monitor;
	if (monitor == nullptr)
		return -ENOMEM;
	monitor_ = monitor;
	monitor->queue = dispatch_queue_create("kernarium.host-network",
					       DISPATCH_QUEUE_SERIAL);
	monitor->monitor = nw_path_monitor_create();
	if (monitor->queue == nullptr || monitor->monitor == nullptr) {
		stop();
		return -ENOMEM;
	}
	nw_path_monitor_set_queue(monitor->monitor, monitor->queue);
	nw_path_monitor_set_update_handler(monitor->monitor, ^(nw_path_t path) {
		try {
			auto read = read_path(path);
			{
				const std::lock_guard lock{mutex_};
				path_ = std::move(read);
			}
		} catch (...) {
		}
		refresh();
		{
			const std::lock_guard lock{monitor->mutex};
			monitor->has_path = true;
		}
		monitor->first.notify_all();
	});
	monitor->timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0,
						0, monitor->queue);
	if (monitor->timer != nullptr) {
		const auto interval = static_cast<std::uint64_t>(
			std::chrono::nanoseconds{refresh_interval}.count());
		dispatch_source_set_timer(monitor->timer,
			dispatch_time(DISPATCH_TIME_NOW,
				      static_cast<std::int64_t>(interval)),
			interval, interval / 10);
		dispatch_source_set_event_handler(monitor->timer, ^{
			refresh();
		});
		dispatch_resume(monitor->timer);
	}
	nw_path_monitor_start(monitor->monitor);
	std::unique_lock lock{monitor->mutex};
	if (!monitor->first.wait_for(lock, first_path_wait,
				     [&] { return monitor->has_path; }))
		std::fputs("Darwin host network: no path from the system yet\n",
			   stderr);
	return 0;
}

void HostNetwork::stop() noexcept
{
	if (auto *monitor = std::exchange(monitor_, nullptr);
	    monitor != nullptr) {
		if (monitor->monitor != nullptr) {
			nw_path_monitor_cancel(monitor->monitor);
			nw_release(monitor->monitor);
		}
		if (monitor->timer != nullptr) {
			dispatch_source_cancel(monitor->timer);
			dispatch_release(monitor->timer);
		}
		if (monitor->queue != nullptr) {
			/* Every handler already queued runs before this. */
			dispatch_sync(monitor->queue, ^{
			});
			dispatch_release(monitor->queue);
		}
		delete monitor;
	}
	notify_write_.reset();
	notify_read_.reset();
}

int HostNetwork::irq_fd() const noexcept
{
	return notify_read_.get();
}

void HostNetwork::refresh() noexcept
{
	ifaddrs *list = nullptr;
	if (::getifaddrs(&list) != 0)
		return;
	try {
		HostPath path;
		{
			const std::lock_guard lock{mutex_};
			path = path_;
		}
		auto snapshot = build_snapshot(list, path);
		/* iOS may refuse the routing table to an application. */
		auto routes = read_routes();
		snapshot.routes = routes ? std::move(*routes) :
			implied_routes(snapshot);
		publish(std::move(snapshot));
	} catch (...) {
	}
	::freeifaddrs(list);
}

void HostNetwork::publish(HostNetworkSnapshot snapshot) noexcept
{
	std::memcpy(snapshot.state.name_server, options_.name_server.data(), 4);
	std::memcpy(snapshot.state.name_server6, options_.name_server6.data(),
		    16);
	snapshot.state.interfaces =
		static_cast<std::uint32_t>(snapshot.interfaces.size());
	snapshot.state.addresses =
		static_cast<std::uint32_t>(snapshot.addresses.size());
	snapshot.state.routes = static_cast<std::uint32_t>(snapshot.routes.size());
	const std::lock_guard lock{mutex_};
	if (generation_ != 0 && same_network(snapshot, snapshot_))
		return;
	snapshot.state.generation = ++generation_;
	snapshot_ = std::move(snapshot);
	if (!unread_ && notify_write_.get() >= 0) {
		const char signal = 1;
		if (::write(notify_write_.get(), &signal, 1) == 1)
			unread_ = true;
	}
}

int HostNetwork::read(darwin_uml_hnet_state *state,
		      darwin_uml_hnet_interface *interfaces,
		      unsigned int interface_capacity,
		      darwin_uml_hnet_address *addresses,
		      unsigned int address_capacity,
		      darwin_uml_hnet_route *routes,
		      unsigned int route_capacity) noexcept
{
	if (state == nullptr ||
	    (interfaces == nullptr && interface_capacity != 0) ||
	    (addresses == nullptr && address_capacity != 0) ||
	    (routes == nullptr && route_capacity != 0))
		return -efault;
	const std::lock_guard lock{mutex_};
	if (notify_read_.get() < 0)
		return -eio;
	*state = snapshot_.state;
	std::copy_n(snapshot_.interfaces.begin(),
		    std::min<std::size_t>(interface_capacity,
					  snapshot_.interfaces.size()),
		    interfaces);
	std::copy_n(snapshot_.addresses.begin(),
		    std::min<std::size_t>(address_capacity,
					  snapshot_.addresses.size()),
		    addresses);
	std::copy_n(snapshot_.routes.begin(),
		    std::min<std::size_t>(route_capacity,
					  snapshot_.routes.size()),
		    routes);
	if (unread_) {
		char drained[16];
		while (::read(notify_read_.get(), drained, sizeof(drained)) > 0)
			;
		unread_ = false;
	}
	return 0;
}

} // namespace uml::network
