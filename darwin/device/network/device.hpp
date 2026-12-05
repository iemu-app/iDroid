// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <cstddef>

namespace uml::network {

class GuestSockets;
class HostNetwork;
class HostSockets;

struct Provider final {
	void *context{};
	int (*open)(void *, unsigned char[6], unsigned int *){};
	int (*irq_fd)(void *){};
	int (*read)(void *, void *, std::size_t){};
	int (*write)(void *, const void *, std::size_t){};
};

[[nodiscard]] Provider resolve_active_provider() noexcept;

class ProviderContext final {
public:
	explicit ProviderContext(Provider provider) noexcept : provider_{provider} {}

	[[nodiscard]] Provider provider() const noexcept { return provider_; }

	/* The run's host sockets, or none. Set before the run publishes its
	 * route and cleared after it ends. */
	void set_host_sockets(HostSockets *sockets) noexcept
	{
		host_sockets_ = sockets;
	}
	[[nodiscard]] HostSockets *host_sockets() const noexcept
	{
		return host_sockets_;
	}
	/* The host network the run mirrors instead of a user network, or
	 * none. Set and cleared with the host sockets. */
	void set_host_network(HostNetwork *network) noexcept
	{
		host_network_ = network;
	}
	[[nodiscard]] HostNetwork *host_network() const noexcept
	{
		return host_network_;
	}
	/* The sockets the host opens in the guest's own network, or none.
	 * Set and cleared with the host sockets. */
	void set_guest_sockets(GuestSockets *sockets) noexcept
	{
		guest_sockets_ = sockets;
	}
	[[nodiscard]] GuestSockets *guest_sockets() const noexcept
	{
		return guest_sockets_;
	}
	/* The run's host directories (darwin/device/files), opaque here: the
	 * run's host services ride its one device route. */
	void set_host_directories(void *directories) noexcept
	{
		host_directories_ = directories;
	}
	[[nodiscard]] void *host_directories() const noexcept
	{
		return host_directories_;
	}

private:
	Provider provider_;
	HostSockets *host_sockets_{};
	HostNetwork *host_network_{};
	GuestSockets *guest_sockets_{};
	void *host_directories_{};
};

/* The run's host directories, or null. */
[[nodiscard]] void *resolve_host_directories() noexcept;

[[nodiscard]] HostSockets *resolve_host_sockets() noexcept;

[[nodiscard]] HostNetwork *resolve_host_network() noexcept;

[[nodiscard]] GuestSockets *resolve_guest_sockets() noexcept;

} // namespace uml::network
