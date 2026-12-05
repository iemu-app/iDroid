// SPDX-License-Identifier: GPL-2.0-or-later
#include "forwarder.hpp"

#include "guest_sockets.hpp"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>

#include <charconv>
#include <chrono>
#include <cstdio>
#include <stdexcept>

namespace uml::network {
namespace {

constexpr auto connect_timeout = std::chrono::seconds{30};

template <typename Number>
[[nodiscard]] bool number(std::string_view text, Number &value) noexcept
{
	const auto *end = text.data() + text.size();
	const auto parsed = std::from_chars(text.data(), end, value);
	return !text.empty() && parsed.ec == std::errc{} && parsed.ptr == end;
}

} // namespace

std::optional<GuestSocketForward> parse_guest_socket_forward(
	std::string_view text, std::string &error)
{
	std::vector<std::string_view> fields;
	for (std::size_t start = 0;;) {
		const auto comma = text.find(',', start);
		fields.push_back(text.substr(start, comma == std::string_view::npos ?
						     std::string_view::npos :
						     comma - start));
		if (comma == std::string_view::npos)
			break;
		start = comma + 1;
	}
	GuestSocketForward forward;
	std::uint32_t port = 0;
	if (fields.size() != 4 || !number(fields[0], forward.host_port) ||
	    forward.host_port == 0 || !number(fields[1], forward.uid) ||
	    !number(fields[3], port) || port == 0 || port > 65535) {
		error = "--guest-socket-forward takes HOSTPORT,UID,ADDRESS,PORT";
		return std::nullopt;
	}
	const std::string address{fields[2]};
	forward.peer.port = htons(static_cast<std::uint16_t>(port));
	if (inet_pton(AF_INET, address.c_str(), forward.peer.address) == 1) {
		forward.peer.family = DARWIN_UML_HSOCK_INET;
	} else if (inet_pton(AF_INET6, address.c_str(), forward.peer.address) == 1) {
		forward.peer.family = DARWIN_UML_HSOCK_INET6;
	} else {
		error = "--guest-socket-forward names no IPv4 or IPv6 address";
		return std::nullopt;
	}
	return forward;
}

GuestSocketForwarder::GuestSocketForwarder(
	std::vector<GuestSocketForward> forwards)
	: forwards_{std::move(forwards)}
{
	for (const auto &forward : forwards_) {
		uml::platform::UniqueDescriptor listener{
			::socket(AF_INET, SOCK_STREAM, 0)};
		const int on = 1;
		sockaddr_in address{.sin_len = sizeof(sockaddr_in),
				    .sin_family = AF_INET,
				    .sin_port = htons(forward.host_port)};
		address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
		if (listener.get() < 0 ||
		    !uml::platform::configureDescriptor(listener.get(),
			    {.closeOnExec = true, .nonblocking = true}) ||
		    ::setsockopt(listener.get(), SOL_SOCKET, SO_REUSEADDR, &on,
				 sizeof(on)) != 0 ||
		    ::bind(listener.get(), reinterpret_cast<sockaddr *>(&address),
			   sizeof(address)) != 0 ||
		    ::listen(listener.get(), 16) != 0)
			throw std::runtime_error(
				"cannot listen on the guest socket forward's port " +
				std::to_string(forward.host_port));
		listeners_.push_back(std::move(listener));
	}
	for (std::size_t index = 0; index < forwards_.size(); ++index)
		threads_.emplace_back([this, index] { accept_loop(index); });
}

GuestSocketForwarder::~GuestSocketForwarder()
{
	stopping_ = true;
	for (auto &thread : threads_)
		if (thread.joinable())
			thread.join();
}

void GuestSocketForwarder::accept_loop(std::size_t index) noexcept
{
	const auto forward = forwards_[index];
	while (!stopping_) {
		/* Darwin wakes no accept for a shutdown of its listener, so the
		 * thread looks at the stop four times a second. */
		pollfd ready{.fd = listeners_[index].get(), .events = POLLIN};
		if (::poll(&ready, 1, 250) <= 0)
			continue;
		const int taken = ::accept(listeners_[index].get(), nullptr, nullptr);
		if (taken < 0)
			continue;
		uml::platform::UniqueDescriptor connection{taken};
		const auto sockets = GuestSockets::active();
		if (sockets == nullptr)
			continue;
		try {
			/* The connect blocks; the connection's own thread waits. */
			std::thread{[sockets, forward,
				     connection = std::move(connection)]() mutable {
				const int result = sockets->connect(
					std::move(connection), forward.uid,
					DARWIN_UML_HSOCK_STREAM, forward.peer,
					connect_timeout);
				if (result != 0)
					std::fprintf(stderr,
						"guest socket forward of port %u as "
						"user %u: error %d\n",
						static_cast<unsigned>(forward.host_port),
						static_cast<unsigned>(forward.uid),
						-result);
			}}.detach();
		} catch (...) {
		}
	}
}

} // namespace uml::network
