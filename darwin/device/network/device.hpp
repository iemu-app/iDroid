// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <cstddef>

namespace uml::network {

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

private:
	Provider provider_;
	HostSockets *host_sockets_{};
};

[[nodiscard]] HostSockets *resolve_host_sockets() noexcept;

} // namespace uml::network
