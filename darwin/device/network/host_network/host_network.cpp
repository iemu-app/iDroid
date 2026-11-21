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
#include <unistd.h>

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
		bytes_equal(a.addresses, b.addresses);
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
		publish(build_snapshot(list, path));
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
		      unsigned int address_capacity) noexcept
{
	if (state == nullptr ||
	    (interfaces == nullptr && interface_capacity != 0) ||
	    (addresses == nullptr && address_capacity != 0))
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
	if (unread_) {
		char drained[16];
		while (::read(notify_read_.get(), drained, sizeof(drained)) > 0)
			;
		unread_ = false;
	}
	return 0;
}

} // namespace uml::network
