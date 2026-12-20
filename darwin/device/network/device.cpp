// SPDX-License-Identifier: GPL-2.0-or-later
#include "device.hpp"

#include "guest_sockets/guest_sockets.hpp"
#include "host_network/host_network.hpp"
#include "host_sockets/host_sockets.hpp"

#include "run_routing.hpp"
#include "uml_darwin_network.h"

#include <cerrno>
#include <utility>
namespace uml::network {

Provider resolve_active_provider() noexcept
{
	const auto route = ::uml::routing::current_route();
	const auto *context = static_cast<const ProviderContext *>(route.network);
	return context == nullptr ? Provider{} : context->provider();
}

} // namespace uml::network

extern "C" int darwin_uml_net_open(unsigned char mac[6], unsigned int *mtu)
{
	if (mac == nullptr || mtu == nullptr)
		return -EINVAL;
	try {
		const auto provider = uml::network::resolve_active_provider();
		return provider.open == nullptr ? -ENETDOWN :
			provider.open(provider.context, mac, mtu);
	} catch (...) {
		return -EIO;
	}
}

extern "C" int darwin_uml_net_irq_fd(void)
{
	try {
		const auto provider = uml::network::resolve_active_provider();
		return provider.irq_fd == nullptr ? -1 :
			provider.irq_fd(provider.context);
	} catch (...) {
		return -1;
	}
}

extern "C" int darwin_uml_net_read(void *buffer, unsigned long capacity)
{
	if (buffer == nullptr && capacity != 0)
		return -EINVAL;
	try {
		const auto provider = uml::network::resolve_active_provider();
		return provider.read == nullptr ? -ENETDOWN :
			provider.read(provider.context, buffer, capacity);
	} catch (...) {
		return -EIO;
	}
}

extern "C" int darwin_uml_net_write(const void *buffer, unsigned long length)
{
	if (buffer == nullptr && length != 0)
		return -EINVAL;
	try {
		const auto provider = uml::network::resolve_active_provider();
		return provider.write == nullptr ? -ENETDOWN :
			provider.write(provider.context, buffer, length);
	} catch (...) {
		return -EIO;
	}
}

/* Host sockets. Every result is a non-negative value or a negated Linux
 * errno, which the kernel hands to the guest unchanged. */
namespace uml::network {

void *resolve_host_directories() noexcept
{
	const auto route = ::uml::routing::current_route();
	const auto *context = static_cast<const ProviderContext *>(route.network);
	return context == nullptr ? nullptr : context->host_directories();
}

HostNetwork *resolve_host_network() noexcept
{
	const auto route = ::uml::routing::current_route();
	const auto *context = static_cast<const ProviderContext *>(route.network);
	return context == nullptr ? nullptr : context->host_network();
}

GuestSockets *resolve_guest_sockets() noexcept
{
	const auto route = ::uml::routing::current_route();
	const auto *context = static_cast<const ProviderContext *>(route.network);
	return context == nullptr ? nullptr : context->guest_sockets();
}

HostSockets *resolve_host_sockets() noexcept
{
	const auto route = ::uml::routing::current_route();
	const auto *context = static_cast<const ProviderContext *>(route.network);
	return context == nullptr ? nullptr : context->host_sockets();
}

} // namespace uml::network

namespace {

constexpr int linux_enosys = 38;
constexpr int linux_efault = 14;

template <typename Call>
[[nodiscard]] auto with_host_sockets(Call &&call) noexcept
	-> decltype(call(std::declval<uml::network::HostSockets &>()))
{
	auto *sockets = uml::network::resolve_host_sockets();
	if (sockets == nullptr)
		return -linux_enosys;
	return call(*sockets);
}

} // namespace

extern "C" int darwin_uml_hsock_irq_fd(void)
{
	return with_host_sockets([](auto &sockets) { return sockets.irq_fd(); });
}

extern "C" int darwin_uml_hsock_events(struct darwin_uml_hsock_event *events,
				       unsigned int capacity)
{
	return with_host_sockets([&](auto &sockets) {
		return sockets.events(events, capacity);
	});
}

extern "C" int darwin_uml_hsock_open(int family, int type)
{
	return with_host_sockets([&](auto &sockets) {
		return sockets.open(family, type);
	});
}

extern "C" int darwin_uml_hsock_close(int socket)
{
	return with_host_sockets([&](auto &sockets) {
		return sockets.close(socket);
	});
}

extern "C" int darwin_uml_hsock_bind(int socket,
				     const struct darwin_uml_hsock_address *address)
{
	if (address == nullptr)
		return -linux_efault;
	return with_host_sockets([&](auto &sockets) {
		return sockets.bind(socket, *address);
	});
}

extern "C" int darwin_uml_hsock_connect(
	int socket, const struct darwin_uml_hsock_address *address)
{
	if (address == nullptr)
		return -linux_efault;
	return with_host_sockets([&](auto &sockets) {
		return sockets.connect(socket, *address);
	});
}

extern "C" int darwin_uml_hsock_listen(int socket, int backlog)
{
	return with_host_sockets([&](auto &sockets) {
		return sockets.listen(socket, backlog);
	});
}

extern "C" int darwin_uml_hsock_accept(int socket,
				       struct darwin_uml_hsock_address *peer)
{
	return with_host_sockets([&](auto &sockets) {
		return sockets.accept(socket, peer);
	});
}

extern "C" long darwin_uml_hsock_send(int socket, const void *buffer,
				      unsigned long length, unsigned int flags,
				      const struct darwin_uml_hsock_address *to)
{
	if (buffer == nullptr && length != 0)
		return -linux_efault;
	return with_host_sockets([&](auto &sockets) {
		return sockets.send(socket, buffer, length, flags, to);
	});
}

extern "C" long darwin_uml_hsock_receive(int socket, void *buffer,
					 unsigned long capacity,
					 unsigned int flags,
					 struct darwin_uml_hsock_address *from,
					 unsigned int *flags_out,
					 unsigned long *length_out)
{
	if (buffer == nullptr && capacity != 0)
		return -linux_efault;
	return with_host_sockets([&](auto &sockets) {
		return sockets.receive(socket, buffer, capacity, flags, from,
				       flags_out, length_out);
	});
}

extern "C" int darwin_uml_hsock_shutdown(int socket, int how)
{
	return with_host_sockets([&](auto &sockets) {
		return sockets.shutdown(socket, how);
	});
}

extern "C" int darwin_uml_hsock_name(int socket, int peer,
				     struct darwin_uml_hsock_address *address)
{
	if (address == nullptr)
		return -linux_efault;
	return with_host_sockets([&](auto &sockets) {
		return sockets.name(socket, peer != 0, *address);
	});
}

extern "C" int darwin_uml_hsock_set_option(int socket, int option,
					   const void *value,
					   unsigned int length)
{
	return with_host_sockets([&](auto &sockets) {
		return sockets.set_option(socket, option, value, length);
	});
}

extern "C" int darwin_uml_hsock_get_option(int socket, int option,
					   void *value, unsigned int *length)
{
	return with_host_sockets([&](auto &sockets) {
		return sockets.get_option(socket, option, value, length);
	});
}

extern "C" int darwin_uml_hsock_pending(int socket)
{
	return with_host_sockets([&](auto &sockets) {
		return sockets.pending(socket);
	});
}

extern "C" int darwin_uml_hsock_poll(int socket)
{
	return with_host_sockets([&](auto &sockets) {
		return sockets.poll(socket);
	});
}

extern "C" int darwin_uml_hsock_arm(int socket, unsigned int ready)
{
	return with_host_sockets([&](auto &sockets) {
		return sockets.arm(socket, ready);
	});
}

extern "C" int darwin_uml_hsock_inbound(struct darwin_uml_hsock_inbound *inbound,
					unsigned int capacity)
{
	return with_host_sockets([&](auto &sockets) {
		return sockets.take_inbound(inbound, capacity);
	});
}

extern "C" long darwin_uml_hsock_receive_error(
	int socket, struct darwin_uml_hsock_error *error, void *buffer,
	unsigned long capacity)
{
	if (error == nullptr)
		return -linux_efault;
	return with_host_sockets([&](auto &sockets) {
		return sockets.receive_error(socket, *error, buffer, capacity);
	});
}

/* The host network a run mirrors. */
namespace {

constexpr int linux_enodev = 19;

} // namespace

extern "C" int darwin_uml_hnet_irq_fd(void)
{
	auto *network = uml::network::resolve_host_network();
	return network == nullptr ? -linux_enodev : network->irq_fd();
}

extern "C" int darwin_uml_hnet_read(struct darwin_uml_hnet_state *state,
				    struct darwin_uml_hnet_interface *interfaces,
				    unsigned int interface_capacity,
				    struct darwin_uml_hnet_address *addresses,
				    unsigned int address_capacity,
				    struct darwin_uml_hnet_route *routes,
				    unsigned int route_capacity)
{
	auto *network = uml::network::resolve_host_network();
	if (network == nullptr)
		return -linux_enodev;
	return network->read(state, interfaces, interface_capacity, addresses,
			     address_capacity, routes, route_capacity);
}

/* Guest sockets: the host's sockets in the guest's own network. */
namespace {

template <typename Call>
[[nodiscard]] auto with_guest_sockets(Call &&call) noexcept
	-> decltype(call(std::declval<uml::network::GuestSockets &>()))
{
	auto *sockets = uml::network::resolve_guest_sockets();
	if (sockets == nullptr)
		return -linux_enosys;
	return call(*sockets);
}

} // namespace

extern "C" int darwin_uml_gsock_irq_fd(void)
{
	return with_guest_sockets([](auto &sockets) { return sockets.irq_fd(); });
}

extern "C" int darwin_uml_gsock_events(struct darwin_uml_hsock_event *events,
				       unsigned int capacity)
{
	return with_guest_sockets([&](auto &sockets) {
		return sockets.events(events, capacity);
	});
}

extern "C" int darwin_uml_gsock_request(int socket,
					struct darwin_uml_gsock_request *request)
{
	return with_guest_sockets([&](auto &sockets) {
		return sockets.request(socket, request);
	});
}

extern "C" int darwin_uml_gsock_connected(int socket, int result)
{
	return with_guest_sockets([&](auto &sockets) {
		return sockets.connected(socket, result);
	});
}

extern "C" long darwin_uml_gsock_read(int socket, void *buffer,
				      unsigned long capacity)
{
	return with_guest_sockets([&](auto &sockets) -> long {
		return sockets.read(socket, buffer, capacity);
	});
}

extern "C" long darwin_uml_gsock_write(int socket, const void *buffer,
				       unsigned long length)
{
	return with_guest_sockets([&](auto &sockets) -> long {
		return sockets.write(socket, buffer, length);
	});
}

extern "C" int darwin_uml_gsock_shutdown(int socket)
{
	return with_guest_sockets([&](auto &sockets) {
		return sockets.shutdown(socket);
	});
}

extern "C" int darwin_uml_gsock_end(int socket, int error)
{
	return with_guest_sockets([&](auto &sockets) {
		return sockets.end(socket, error);
	});
}
