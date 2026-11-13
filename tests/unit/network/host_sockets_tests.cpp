// SPDX-License-Identifier: GPL-2.0-or-later
//
// The host side of guest host sockets: the neutral-to-Darwin translations,
// and a socket table driven over the host's loopback the way the guest
// kernel drives it: non-blocking calls, one-shot arms and the notification
// descriptor.

#include "host_sockets/host_sockets.hpp"
#include "host_sockets/translation.hpp"
#include "require.hpp"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <poll.h>

#include <array>
#include <cerrno>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <string_view>

namespace {

using uml::testing::require;
using uml::network::HostSockets;
namespace host = uml::network::host_sockets;
namespace l = host::linux_errno;

constexpr std::chrono::milliseconds deadline{5'000};

darwin_uml_hsock_address loopback4(std::uint16_t port = 0)
{
	darwin_uml_hsock_address address{};
	address.family = DARWIN_UML_HSOCK_INET;
	address.port = htons(port);
	const std::uint32_t value = htonl(INADDR_LOOPBACK);
	std::memcpy(address.address, &value, 4);
	return address;
}

darwin_uml_hsock_address wildcard4()
{
	darwin_uml_hsock_address address{};
	address.family = DARWIN_UML_HSOCK_INET;
	return address;
}

/* Waits for the notification descriptor, then returns the readiness the
 * table reported for `socket`, or 0 at the deadline. */
std::uint32_t wait_for(HostSockets &sockets, int socket)
{
	const auto end = std::chrono::steady_clock::now() + deadline;
	std::uint32_t ready = 0;
	while (ready == 0 && std::chrono::steady_clock::now() < end) {
		pollfd entry{.fd = sockets.irq_fd(), .events = POLLIN, .revents = 0};
		if (::poll(&entry, 1, 100) <= 0)
			continue;
		std::array<darwin_uml_hsock_event, 16> events{};
		const int count = sockets.events(events.data(), events.size());
		require(count >= 0, "events drain");
		for (int index = 0; index < count; ++index)
			if (events[static_cast<std::size_t>(index)].socket == socket)
				ready |= events[static_cast<std::size_t>(index)].ready;
	}
	return ready;
}

void errnosAreLinuxs()
{
	require(host::linux_errno_from_darwin(EAGAIN) == l::eagain, "EAGAIN");
	require(host::linux_errno_from_darwin(EINPROGRESS) == l::einprogress,
		"EINPROGRESS");
	require(host::linux_errno_from_darwin(ECONNREFUSED) == l::econnrefused,
		"ECONNREFUSED");
	require(host::linux_errno_from_darwin(EADDRINUSE) == l::eaddrinuse,
		"EADDRINUSE");
	require(host::linux_errno_from_darwin(EOPNOTSUPP) == l::eopnotsupp,
		"EOPNOTSUPP");
	require(host::linux_errno_from_darwin(ENOTSUP) == l::eopnotsupp,
		"ENOTSUP");
	require(host::linux_errno_from_darwin(EAUTH) == l::eio,
		"an errno Linux lacks is EIO");
}

void addressesRoundTrip()
{
	auto inet6 = darwin_uml_hsock_address{};
	inet6.family = DARWIN_UML_HSOCK_INET6;
	inet6.port = htons(443);
	inet6.flowinfo = htonl(7);
	inet6.scope_id = 3;
	inet6.address[15] = 1;
	for (const auto &address : {loopback4(80), inet6}) {
		sockaddr_storage storage{};
		socklen_t length = 0;
		require(host::darwin_address(address, storage, length),
			"a known family converts");
		const auto back = host::neutral_address(
			reinterpret_cast<const sockaddr *>(&storage), length);
		require(std::memcmp(&back, &address, sizeof(address)) == 0,
			"the address round-trips");
	}
	darwin_uml_hsock_address unknown{};
	unknown.family = 9;
	sockaddr_storage storage{};
	socklen_t length = 0;
	require(!host::darwin_address(unknown, storage, length),
		"an unknown family is refused");
	require(host::is_wildcard(wildcard4()) && !host::is_wildcard(loopback4()),
		"wildcards are recognised");
	require(!host::darwin_message_flags(0x100u), "unknown flags are refused");
}

void streamsConnectAcceptAndCarryData()
{
	HostSockets sockets;
	require(sockets.start() == 0, "start");
	require(sockets.open(5, DARWIN_UML_HSOCK_STREAM) == -l::eafnosupport,
		"an unknown family");

	const int listener = sockets.open(DARWIN_UML_HSOCK_INET,
					  DARWIN_UML_HSOCK_STREAM);
	require(listener > 0, "listener open");
	const std::int32_t on = 1;
	require(sockets.set_option(listener, DARWIN_UML_HSOCK_OPT_REUSEADDR, &on,
				   sizeof(on)) == 0, "SO_REUSEADDR");
	/* A wildcard bind listens on loopback only by default. */
	require(sockets.bind(listener, wildcard4()) == 0, "bind");
	require(sockets.listen(listener, 8) == 0, "listen");
	darwin_uml_hsock_address bound{};
	require(sockets.name(listener, false, bound) == 0, "getsockname");
	require(bound.family == DARWIN_UML_HSOCK_INET && bound.port != 0,
		"a port was chosen");
	require(sockets.accept(listener, nullptr) == -l::eagain,
		"accept would wait");

	const int client = sockets.open(DARWIN_UML_HSOCK_INET,
					DARWIN_UML_HSOCK_STREAM);
	require(client > 0, "client open");
	const int connected = sockets.connect(client, loopback4(ntohs(bound.port)));
	require(connected == 0 || connected == -l::einprogress, "connect");

	require(sockets.arm(listener, DARWIN_UML_HSOCK_READABLE) == 0, "arm");
	require((wait_for(sockets, listener) & DARWIN_UML_HSOCK_READABLE) != 0,
		"the listener reports a connection");
	darwin_uml_hsock_address peer{};
	const int server = sockets.accept(listener, &peer);
	require(server > 0, "accept");
	require(peer.family == DARWIN_UML_HSOCK_INET, "the peer's address");

	require(sockets.arm(client, DARWIN_UML_HSOCK_WRITABLE) == 0, "arm write");
	require((wait_for(sockets, client) & DARWIN_UML_HSOCK_WRITABLE) != 0,
		"the client becomes writable");
	std::int32_t error = -1;
	unsigned int length = sizeof(error);
	require(sockets.get_option(client, DARWIN_UML_HSOCK_OPT_ERROR, &error,
				   &length) == 0 && error == 0,
		"the connect succeeded");

	std::array<char, 16> buffer{};
	require(sockets.receive(server, buffer.data(), buffer.size(), 0, nullptr,
				nullptr, nullptr) == -l::eagain,
		"nothing to read yet");
	require(sockets.arm(server, DARWIN_UML_HSOCK_READABLE) == 0, "arm read");
	constexpr std::string_view hello{"hello"};
	require(sockets.send(client, hello.data(), hello.size(), 0, nullptr) ==
			static_cast<long>(hello.size()), "send");
	require((wait_for(sockets, server) & DARWIN_UML_HSOCK_READABLE) != 0,
		"the server becomes readable");
	require(sockets.pending(server) == static_cast<int>(hello.size()),
		"the pending count");
	const long received = sockets.receive(server, buffer.data(),
					      buffer.size(), 0, nullptr,
					      nullptr, nullptr);
	require(received == static_cast<long>(hello.size()) &&
			std::string_view(buffer.data(), hello.size()) == hello,
		"the bytes arrive");

	require(sockets.shutdown(client, 1) == 0, "shutdown write");
	require(sockets.arm(server, DARWIN_UML_HSOCK_READABLE) == 0, "arm again");
	(void)wait_for(sockets, server);
	require((static_cast<std::uint32_t>(sockets.poll(server)) &
		 DARWIN_UML_HSOCK_READ_HANGUP) != 0,
		"the server sees the peer's shutdown");
	require(sockets.receive(server, buffer.data(), buffer.size(), 0, nullptr,
				nullptr, nullptr) == 0, "end of file");

	for (const int socket : {client, server, listener})
		require(sockets.close(socket) == 0, "close");
	require(sockets.close(listener) == -l::ebadf, "a closed socket");
	require(sockets.open_sockets() == 0, "the table is empty");
	sockets.stop();
}

void datagramsReportTheirWholeLength()
{
	HostSockets sockets;
	require(sockets.start() == 0, "start");
	const int receiver = sockets.open(DARWIN_UML_HSOCK_INET,
					  DARWIN_UML_HSOCK_DGRAM);
	const int sender = sockets.open(DARWIN_UML_HSOCK_INET,
					DARWIN_UML_HSOCK_DGRAM);
	require(receiver > 0 && sender > 0, "open");
	require(sockets.bind(receiver, loopback4()) == 0, "bind");
	darwin_uml_hsock_address bound{};
	require(sockets.name(receiver, false, bound) == 0, "getsockname");
	require(sockets.arm(receiver, DARWIN_UML_HSOCK_READABLE) == 0, "arm");
	std::array<char, 100> datagram{};
	datagram.fill('x');
	require(sockets.send(sender, datagram.data(), datagram.size(), 0, &bound) ==
			static_cast<long>(datagram.size()), "sendto");
	require((wait_for(sockets, receiver) & DARWIN_UML_HSOCK_READABLE) != 0,
		"readable");
	require(sockets.pending(receiver) == static_cast<int>(datagram.size()),
		"the pending datagram's length");
	std::array<char, 10> small{};
	darwin_uml_hsock_address from{};
	unsigned int flags = 0;
	unsigned long whole = 0;
	require(sockets.receive(receiver, small.data(), small.size(), 0, &from,
				&flags, &whole) == static_cast<long>(small.size()),
		"a truncated read");
	require((flags & DARWIN_UML_HSOCK_MSG_TRUNCATED) != 0, "truncation flag");
	require(whole == datagram.size(), "the whole length");
	darwin_uml_hsock_address sender_name{};
	require(sockets.name(sender, false, sender_name) == 0 &&
			sender_name.port == from.port, "the sender's address");
	sockets.stop();
	require(sockets.open_sockets() == 0, "stop closes every socket");
}

} // namespace

int main()
{
	errnosAreLinuxs();
	addressesRoundTrip();
	streamsConnectAcceptAndCarryData();
	datagramsReportTheirWholeLength();
	return 0;
}
