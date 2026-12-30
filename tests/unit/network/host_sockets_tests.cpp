// SPDX-License-Identifier: GPL-2.0-or-later
//
// The host side of guest host sockets: the neutral-to-Darwin translations,
// and a socket table driven over the host's loopback the way the guest
// kernel drives it: non-blocking calls, one-shot arms and the notification
// descriptor.

#include "host_sockets/host_sockets.hpp"
#include "host_sockets/translation.hpp"
#include "lost_sockets.hpp"
#include "require.hpp"

#include <arpa/inet.h>
#include <ifaddrs.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cstdio>
#include <cerrno>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <span>
#include <string_view>
#include <thread>
#include <vector>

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

darwin_uml_hsock_address with_port(darwin_uml_hsock_address address,
				   std::uint16_t port)
{
	address.port = htons(port);
	return address;
}

/* An IPv4 address of this host's other than loopback, if it has one. */
bool network_address4(darwin_uml_hsock_address &found)
{
	ifaddrs *list = nullptr;
	if (::getifaddrs(&list) != 0)
		return false;
	bool have = false;
	for (const ifaddrs *item = list; item != nullptr && !have; item = item->ifa_next) {
		if (item->ifa_addr == nullptr || item->ifa_addr->sa_family != AF_INET)
			continue;
		const auto &address =
			reinterpret_cast<const sockaddr_in *>(item->ifa_addr)->sin_addr;
		if ((ntohl(address.s_addr) >> 24) == 127)
			continue;
		found = {};
		found.family = DARWIN_UML_HSOCK_INET;
		std::memcpy(found.address, &address, 4);
		have = true;
	}
	::freeifaddrs(list);
	return have;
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

darwin_uml_hsock_address loopback6(std::uint16_t port)
{
	darwin_uml_hsock_address address{};
	address.family = DARWIN_UML_HSOCK_INET6;
	address.port = htons(port);
	address.address[15] = 1;
	return address;
}

/* Opens a stream socket of `family`, connects it to `address`, and returns 0
 * once it is connected or the negated Linux errno the attempt ended with. */
int connect_outcome(HostSockets &sockets, int family,
		    const darwin_uml_hsock_address &address, int &client)
{
	client = sockets.open(family, DARWIN_UML_HSOCK_STREAM);
	require(client > 0, "client open");
	const int started = sockets.connect(client, address);
	if (started != -l::einprogress)
		return started;
	require(sockets.arm(client, DARWIN_UML_HSOCK_WRITABLE) == 0, "arm connect");
	(void)wait_for(sockets, client);
	std::int32_t error = -1;
	unsigned int length = sizeof(error);
	require(sockets.get_option(client, DARWIN_UML_HSOCK_OPT_ERROR, &error,
				   &length) == 0, "SO_ERROR");
	return -error;
}

/* A wildcard listener listens on the host's loopback by default. A
 * connection to one of this host's network addresses, which a computer on
 * the network could make as well, is refused at the handshake, as Linux
 * refuses one to a listener bound to lo; one over loopback reaches the
 * guest. A listener of both families takes IPv4 over loopback as
 * IPv4-mapped, and each still reports the wildcard it was bound to. */
void narrowedListenersRefuseTheNetwork()
{
	darwin_uml_hsock_address network{};
	const bool have_network = network_address4(network);
	if (!have_network)
		std::puts("skipped the network address: the host has none but loopback");
	struct Shape final {
		int family;
		bool v6only;
	};
	for (const Shape shape : {Shape{DARWIN_UML_HSOCK_INET, false},
				  Shape{DARWIN_UML_HSOCK_INET6, false},
				  Shape{DARWIN_UML_HSOCK_INET6, true}}) {
		HostSockets sockets;
		require(sockets.start() == 0, "start");
		const int listener = sockets.open(shape.family, DARWIN_UML_HSOCK_STREAM);
		require(listener > 0, "listener open");
		const std::int32_t on = 1;
		require(sockets.set_option(listener, DARWIN_UML_HSOCK_OPT_REUSEADDR,
					   &on, sizeof(on)) == 0, "SO_REUSEADDR");
		if (shape.v6only)
			require(sockets.set_option(listener,
					DARWIN_UML_HSOCK_OPT_IPV6_V6ONLY, &on,
					sizeof(on)) == 0, "IPV6_V6ONLY");
		darwin_uml_hsock_address any{};
		any.family = static_cast<std::uint16_t>(shape.family);
		require(sockets.bind(listener, any) == 0, "bind the wildcard");
		require(sockets.listen(listener, 8) == 0, "listen");
		darwin_uml_hsock_address bound{};
		require(sockets.name(listener, false, bound) == 0, "getsockname");
		require(bound.family == shape.family && host::is_wildcard(bound) &&
				bound.port != 0,
			"the listener reports the wildcard it was bound to");
		const auto port = ntohs(bound.port);
		std::int32_t reuse = 0;
		unsigned int length = sizeof(reuse);
		require(sockets.get_option(listener, DARWIN_UML_HSOCK_OPT_REUSEADDR,
					   &reuse, &length) == 0 && reuse != 0,
			"the listener keeps the options set before it listened");

		int client = 0;
		if (have_network)
			require(connect_outcome(sockets, DARWIN_UML_HSOCK_INET,
						with_port(network, port), client) ==
					-l::econnrefused,
				"a connection to the network address is refused");
		const bool takes4 = shape.family == DARWIN_UML_HSOCK_INET ||
			!shape.v6only;
		const bool takes6 = shape.family == DARWIN_UML_HSOCK_INET6;
		if (!takes4)
			require(connect_outcome(sockets, DARWIN_UML_HSOCK_INET,
						loopback4(port), client) ==
					-l::econnrefused,
				"an IPv6-only listener refuses IPv4");
		for (const bool six : {false, true}) {
			if (six ? !takes6 : !takes4)
				continue;
			require(connect_outcome(sockets,
						six ? DARWIN_UML_HSOCK_INET6 :
						      DARWIN_UML_HSOCK_INET,
						six ? loopback6(port) : loopback4(port),
						client) == 0,
				"a connection over loopback is made");
			require(sockets.arm(listener, DARWIN_UML_HSOCK_READABLE) == 0,
				"arm the listener");
			require((wait_for(sockets, listener) &
				 DARWIN_UML_HSOCK_READABLE) != 0,
				"the listener reports the loopback connection");
			darwin_uml_hsock_address peer{};
			const int server = sockets.accept(listener, &peer);
			require(server > 0, "loopback is accepted");
			require(peer.family == shape.family,
				"the peer is of the listener's family");
			if (!six && shape.family == DARWIN_UML_HSOCK_INET6)
				require(peer.address[10] == 0xff &&
						peer.address[11] == 0xff &&
						peer.address[12] == 127,
					"IPv4 arrives IPv4-mapped");
			darwin_uml_hsock_address local{};
			require(sockets.name(server, false, local) == 0 &&
					local.family == shape.family &&
					!host::is_wildcard(local),
				"the connection's own address is of its family");
			constexpr std::string_view hello{"hi"};
			require(sockets.send(client, hello.data(), hello.size(), 0,
					     nullptr) == static_cast<long>(hello.size()),
				"send");
			require(sockets.arm(server, DARWIN_UML_HSOCK_READABLE) == 0,
				"arm the connection");
			require((wait_for(sockets, server) &
				 DARWIN_UML_HSOCK_READABLE) != 0,
				"the connection becomes readable");
			std::array<char, 4> buffer{};
			require(sockets.receive(server, buffer.data(), buffer.size(), 0,
						nullptr, nullptr, nullptr) ==
					static_cast<long>(hello.size()),
				"the bytes arrive");
		}
		sockets.stop();
	}
}

/* The port Darwin picks for a wildcard listener is one the listener can have
 * on the loopback addresses too, however many of them the host's other
 * programs serve there: Android's netd binds [::] to port 0 and listens at
 * every boot, and a refused listen restarts the guest's user space. */
void pickedPortsAreFreeOnLoopback()
{
	/* Darwin picks a port near the last one, so the crowd is spread out. */
	constexpr int first = 49'152;
	constexpr int step = 16;
	constexpr int crowd = (65'536 - first) / step;
	constexpr int rounds = 100;
	rlimit files{};
	require(::getrlimit(RLIMIT_NOFILE, &files) == 0, "getrlimit");
	const rlimit before = files;
	files.rlim_cur = std::min<rlim_t>(
		files.rlim_max, std::max<rlim_t>(files.rlim_cur, crowd + 512));
	require(::setrlimit(RLIMIT_NOFILE, &files) == 0, "room for the crowd");
	std::vector<int> others;
	for (int port = first; port < 65'536; port += step) {
		const int other = ::socket(AF_INET, SOCK_STREAM, 0);
		require(other >= 0, "another program's socket");
		others.push_back(other);
		sockaddr_in address{};
		address.sin_len = sizeof(address);
		address.sin_family = AF_INET;
		address.sin_port = htons(static_cast<std::uint16_t>(port));
		address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
		/* One that is refused is a real program's, and serves as well. */
		if (::bind(other, reinterpret_cast<const sockaddr *>(&address),
			   sizeof(address)) == 0)
			require(::listen(other, 1) == 0,
				"another program listens on 127.0.0.1");
	}
	HostSockets sockets;
	require(sockets.start() == 0, "start");
	for (const int family : {DARWIN_UML_HSOCK_INET6, DARWIN_UML_HSOCK_INET})
		for (const bool named : {true, false})
			for (int round = 0; round < rounds; ++round) {
				const int listener =
					sockets.open(family, DARWIN_UML_HSOCK_STREAM);
				require(listener > 0, "listener open");
				darwin_uml_hsock_address picked{};
				if (named) {
					darwin_uml_hsock_address any{};
					any.family = static_cast<std::uint16_t>(family);
					require(sockets.bind(listener, any) == 0,
						"bind the wildcard to port 0");
					require(sockets.name(listener, false, picked) == 0 &&
							picked.port != 0,
						"the socket has a port");
				}
				require(sockets.listen(listener, 1) == 0,
					"the port is free on loopback");
				darwin_uml_hsock_address bound{};
				require(sockets.name(listener, false, bound) == 0 &&
						bound.port != 0,
					"the listener has a port");
				require(!named || bound.port == picked.port,
					"the port is the one the bind picked");
				require(sockets.close(listener) == 0, "close");
			}
	sockets.stop();
	for (const int other : others)
		(void)::close(other);
	require(::setrlimit(RLIMIT_NOFILE, &before) == 0, "the limit as before");
}

/* Under the network policy a wildcard listener is the host's own wildcard:
 * a connection to one of this host's network addresses reaches it. */
void networkPolicyListensOnTheWildcard()
{
	darwin_uml_hsock_address network{};
	if (!network_address4(network)) {
		std::puts("skipped: the host has no IPv4 address but loopback");
		return;
	}
	HostSockets sockets{{.wildcard_binds_reach_network = true}};
	require(sockets.start() == 0, "start");
	const int listener = sockets.open(DARWIN_UML_HSOCK_INET6,
					  DARWIN_UML_HSOCK_STREAM);
	require(listener > 0, "listener open");
	darwin_uml_hsock_address any6{};
	any6.family = DARWIN_UML_HSOCK_INET6;
	require(sockets.bind(listener, any6) == 0, "bind ::");
	require(sockets.listen(listener, 8) == 0, "listen");
	darwin_uml_hsock_address bound{};
	require(sockets.name(listener, false, bound) == 0, "getsockname");
	int client = 0;
	require(connect_outcome(sockets, DARWIN_UML_HSOCK_INET,
				with_port(network, ntohs(bound.port)), client) == 0,
		"a connection to the network address is made");
	require(sockets.arm(listener, DARWIN_UML_HSOCK_READABLE) == 0, "arm");
	require((wait_for(sockets, listener) & DARWIN_UML_HSOCK_READABLE) != 0,
		"the listener reports it");
	darwin_uml_hsock_address peer{};
	require(sockets.accept(listener, &peer) > 0, "it is accepted");
	require(peer.family == DARWIN_UML_HSOCK_INET6 && peer.address[10] == 0xff &&
			std::memcmp(peer.address + 12, network.address, 4) == 0,
		"from the network address, IPv4-mapped");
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

/* Carriers look sockets up at once while another opens and closes its own:
 * each lookup finds its live socket, and a closed one is gone. */
void carriersShareTheTable()
{
	HostSockets sockets;
	require(sockets.start() == 0, "start");
	constexpr int carriers = 4;
	constexpr int rounds = 2000;
	std::array<int, carriers> live{};
	for (auto &socket : live) {
		socket = sockets.open(DARWIN_UML_HSOCK_INET, DARWIN_UML_HSOCK_DGRAM);
		require(socket > 0 && sockets.bind(socket, loopback4()) == 0,
			"a carrier's socket");
	}
	std::atomic<bool> churning{true};
	std::atomic<int> failures{0};
	std::thread churn{[&] {
		for (int round = 0; round < rounds; ++round) {
			const int socket = sockets.open(DARWIN_UML_HSOCK_INET,
							DARWIN_UML_HSOCK_DGRAM);
			if (socket <= 0 || sockets.close(socket) != 0 ||
			    sockets.pending(socket) != -l::ebadf)
				++failures;
		}
		churning.store(false);
	}};
	std::vector<std::thread> lookups;
	for (int carrier = 0; carrier < carriers; ++carrier) {
		lookups.emplace_back([&, carrier] {
			const int socket = live[static_cast<std::size_t>(carrier)];
			/* At least one pass, however the threads are scheduled. */
			do {
				darwin_uml_hsock_address name{};
				if (sockets.pending(socket) != 0 ||
				    sockets.name(socket, false, name) != 0 ||
				    name.port == 0)
					++failures;
			} while (churning.load());
		});
	}
	churn.join();
	for (auto &thread : lookups)
		thread.join();
	require(failures.load() == 0, "a lookup beside open and close failed");
	require(sockets.open_sockets() == live.size(),
		"open and close left the table changed");
	sockets.stop();
}

void udpRouteChecksConnectToPortZero()
{
	HostSockets sockets;
	require(sockets.start() == 0, "start");
	const int socket = sockets.open(DARWIN_UML_HSOCK_INET, DARWIN_UML_HSOCK_DGRAM);
	require(socket > 0, "open");
	require(sockets.connect(socket, loopback4(0)) == 0,
		"a UDP connect to port 0 succeeds, as on Linux");
	darwin_uml_hsock_address peer{};
	require(sockets.name(socket, true, peer) == 0 && peer.port == 0,
		"the peer is reported at port 0");
	darwin_uml_hsock_address local{};
	require(sockets.name(socket, false, local) == 0 && local.port != 0,
		"the route check chose a source");
	constexpr std::string_view datagram{"x"};
	require(sockets.send(socket, datagram.data(), datagram.size(), 0,
			     nullptr) == 1, "a datagram to port 0 is dropped");
	sockets.stop();
}

std::array<std::uint8_t, 16> echo_request(std::uint8_t type)
{
	std::array<std::uint8_t, 16> request{};
	request[0] = type;
	request[4] = 0x12; /* the guest's identifier, which the host replaces */
	request[5] = 0x34;
	request[7] = 9; /* sequence */
	std::memcpy(request.data() + 8, "host-ping", 8);
	return request;
}

void echoesReachLoopback(int family)
{
	HostSockets sockets;
	require(sockets.start() == 0, "start");
	const int socket = sockets.open(family, DARWIN_UML_HSOCK_ICMP);
	require(socket > 0, "an ICMP echo socket opens without privilege");
	darwin_uml_hsock_address local{};
	require(sockets.name(socket, false, local) == 0 && local.port != 0,
		"the socket's port is its echo identifier");
	darwin_uml_hsock_address target{};
	target.family = static_cast<std::uint16_t>(family);
	if (family == DARWIN_UML_HSOCK_INET) {
		const std::uint32_t value = htonl(INADDR_LOOPBACK);
		std::memcpy(target.address, &value, 4);
	} else {
		target.address[15] = 1;
	}
	const auto request = echo_request(family == DARWIN_UML_HSOCK_INET ? 8 : 128);
	auto wrong = request;
	wrong[0] = 13;
	require(sockets.send(socket, wrong.data(), wrong.size(), 0, &target) ==
			-l::einval, "only echo requests are sent");
	require(sockets.arm(socket, DARWIN_UML_HSOCK_READABLE) == 0, "arm");
	require(sockets.send(socket, request.data(), request.size(), 0, &target) ==
			static_cast<long>(request.size()), "send the echo");
	std::array<std::uint8_t, 64> reply{};
	long received = -l::eagain;
	const auto end = std::chrono::steady_clock::now() + deadline;
	while (received == -l::eagain && std::chrono::steady_clock::now() < end) {
		(void)wait_for(sockets, socket);
		darwin_uml_hsock_address from{};
		received = sockets.receive(socket, reply.data(), reply.size(), 0,
					   &from, nullptr, nullptr);
		if (received == -l::eagain)
			require(sockets.arm(socket, DARWIN_UML_HSOCK_READABLE) == 0,
				"re-arm");
	}
	require(received == static_cast<long>(request.size()), "the echo reply");
	require(reply[0] == (family == DARWIN_UML_HSOCK_INET ? 0 : 129),
		"a bare ICMP reply, without an IP header");
	require(std::memcmp(reply.data() + 4, &local.port, 2) == 0,
		"the reply carries the socket's identifier");
	require(std::memcmp(reply.data() + 8, "host-ping", 8) == 0, "the payload");
	sockets.stop();
}

void icmpErrorsAreDemultiplexed()
{
	/* A time-exceeded for an echo whose identifier is 0x1234, as a router
	 * sends it and Darwin hands it over, IPv4 header first. */
	std::vector<std::uint8_t> v4(20 + 8 + 20 + 8, 0);
	v4[0] = 0x45;
	v4[9] = IPPROTO_ICMP;
	v4[20] = 11;
	v4[28] = 0x45;
	v4[28 + 9] = IPPROTO_ICMP;
	v4[28 + 16] = 8;
	v4[28 + 17] = 8;
	v4[28 + 18] = 8;
	v4[28 + 19] = 8;
	v4[48] = 8;
	v4[52] = 0x12;
	v4[53] = 0x34;
	v4[55] = 3;
	const std::uint16_t identifier = htons(0x1234);
	auto found = host::classify_icmp(v4, false, identifier);
	require(found.kind == host::IcmpClassification::Kind::error, "an error");
	require(found.error.error == l::ehostunreach && found.error.type == 11 &&
			!found.fatal, "time exceeded converts as Linux does");
	require(found.offset == 48 && found.error.destination.address[0] == 8,
		"the quoted echo and its destination");
	require(host::classify_icmp(v4, false, htons(0x9999)).kind ==
			host::IcmpClassification::Kind::foreign,
		"another socket's error is foreign");
	v4[20] = 3;
	v4[21] = 3;
	found = host::classify_icmp(v4, false, identifier);
	require(found.error.error == l::econnrefused && found.fatal,
		"port unreachable is fatal");

	std::vector<std::uint8_t> v6(8 + 40 + 8, 0);
	v6[0] = 2;
	v6[7] = 0xdc; /* MTU 1500 */
	v6[6] = 0x05;
	v6[8] = 0x60;
	v6[8 + 6] = IPPROTO_ICMPV6;
	v6[8 + 24] = 0x20;
	v6[48] = 128;
	v6[52] = 0x12;
	v6[53] = 0x34;
	found = host::classify_icmp(v6, true, identifier);
	require(found.kind == host::IcmpClassification::Kind::error &&
			found.error.icmp6 == 1 && found.error.error == l::emsgsize &&
			found.error.info == 1500 &&
			found.error.destination.address[0] == 0x20,
		"packet too big carries its MTU");

	std::array<std::uint8_t, 8> reply{0, 0, 0, 0, 0x12, 0x34, 0, 1};
	require(host::classify_icmp(reply, false, identifier).kind ==
			host::IcmpClassification::Kind::reply, "a bare reply");
	std::array<std::uint8_t, 4> bytes{0x00, 0x01, 0xf2, 0x03};
	require(ntohs(host::internet_checksum(bytes)) == 0x0dfb,
		"the RFC 1071 checksum");

	HostSockets sockets;
	require(sockets.start() == 0, "start");
	const int socket = sockets.open(DARWIN_UML_HSOCK_INET, DARWIN_UML_HSOCK_ICMP);
	const std::int32_t on = 1;
	require(sockets.set_option(socket, DARWIN_UML_HSOCK_OPT_RECVERR, &on,
				   sizeof(on)) == 0, "IP_RECVERR");
	std::int32_t value = 0;
	unsigned int length = sizeof(value);
	require(sockets.get_option(socket, DARWIN_UML_HSOCK_OPT_RECVERR, &value,
				   &length) == 0 && value == 1, "IP_RECVERR reads back");
	darwin_uml_hsock_error error{};
	std::array<std::uint8_t, 8> quoted{};
	require(sockets.receive_error(socket, error, quoted.data(), quoted.size()) ==
			-l::eagain, "an empty error queue");
	sockets.stop();
}

constexpr std::array<std::uint8_t, 4> name_server{10, 255, 255, 254};

darwin_uml_hsock_address name_server4(std::uint16_t port)
{
	darwin_uml_hsock_address address{};
	address.family = DARWIN_UML_HSOCK_INET;
	address.port = htons(port);
	std::memcpy(address.address, name_server.data(), 4);
	return address;
}

darwin_uml_hsock_address name_server_mapped(std::uint16_t port)
{
	darwin_uml_hsock_address address{};
	address.family = DARWIN_UML_HSOCK_INET6;
	address.port = htons(port);
	address.address[10] = 0xff;
	address.address[11] = 0xff;
	std::memcpy(address.address + 12, name_server.data(), 4);
	return address;
}

bool same_endpoint(const darwin_uml_hsock_address &a,
		   const darwin_uml_hsock_address &b)
{
	return a.family == b.family && a.port == b.port &&
		std::memcmp(a.address, b.address, sizeof(a.address)) == 0;
}

/* A header without a question, which the resolver answers FORMERR itself:
 * the test needs no system resolver and no network. */
constexpr std::array<std::uint8_t, 12> headless_query{0x12, 0x34, 0x01, 0x00};

bool formerr_for_the_query(std::span<const std::uint8_t> answer)
{
	return answer.size() >= 12 && answer[0] == 0x12 && answer[1] == 0x34 &&
		(answer[2] & 0x80) != 0 && (answer[3] & 0x0f) == 1;
}

void expect_datagram_answer(HostSockets &sockets, int socket,
			    const darwin_uml_hsock_address &server,
			    const char *what)
{
	require(sockets.arm(socket, DARWIN_UML_HSOCK_READABLE) == 0, what);
	require((wait_for(sockets, socket) & DARWIN_UML_HSOCK_READABLE) != 0,
		what);
	std::array<std::uint8_t, 512> answer{};
	darwin_uml_hsock_address from{};
	const long received = sockets.receive(socket, answer.data(),
		answer.size(), 0, &from, nullptr, nullptr);
	require(received > 0 &&
		formerr_for_the_query({answer.data(),
				       static_cast<std::size_t>(received)}),
		what);
	require(same_endpoint(from, server), "the answer is the name server's");
}

void nameServerSocketsReachTheResolver()
{
	HostSockets sockets{{.name_server = name_server}};
	require(sockets.start() == 0, "start with a name server");

	const int connected = sockets.open(DARWIN_UML_HSOCK_INET,
					   DARWIN_UML_HSOCK_DGRAM);
	require(sockets.connect(connected, name_server4(53)) == 0,
		"UDP connects to the name server");
	darwin_uml_hsock_address peer{};
	require(sockets.name(connected, true, peer) == 0 &&
			same_endpoint(peer, name_server4(53)),
		"a resolver socket's peer is the name server");
	require(sockets.send(connected, headless_query.data(),
			     headless_query.size(), 0, nullptr) ==
			static_cast<long>(headless_query.size()),
		"a query goes to the resolver");
	expect_datagram_answer(sockets, connected, name_server4(53),
			       "a connected socket's answer");
	const std::int32_t on = 1;
	require(sockets.set_option(connected, DARWIN_UML_HSOCK_OPT_IP_TOS, &on,
				   sizeof(on)) == 0,
		"an Internet option of a resolver socket is taken");
	sockets.close(connected);

	const int unconnected = sockets.open(DARWIN_UML_HSOCK_INET,
					     DARWIN_UML_HSOCK_DGRAM);
	const auto server = name_server4(53);
	require(sockets.send(unconnected, headless_query.data(),
			     headless_query.size(), 0, &server) ==
			static_cast<long>(headless_query.size()),
		"a query sent to the name server goes to the resolver");
	expect_datagram_answer(sockets, unconnected, server,
			       "an unconnected socket's answer");
	sockets.close(unconnected);

	const int mapped = sockets.open(DARWIN_UML_HSOCK_INET6,
					DARWIN_UML_HSOCK_DGRAM);
	require(sockets.connect(mapped, name_server_mapped(53)) == 0,
		"an IPv6 socket connects to the mapped name server");
	require(sockets.send(mapped, headless_query.data(),
			     headless_query.size(), 0, nullptr) ==
			static_cast<long>(headless_query.size()),
		"an IPv6 socket's query goes to the resolver");
	expect_datagram_answer(sockets, mapped, name_server_mapped(53),
			       "an IPv6 socket's answer");
	sockets.close(mapped);

	const int used = sockets.open(DARWIN_UML_HSOCK_INET,
				      DARWIN_UML_HSOCK_DGRAM);
	require(sockets.connect(used, loopback4(9)) == 0, "UDP connects");
	require(sockets.send(used, headless_query.data(), headless_query.size(),
			     0, &server) == -l::enetunreach,
		"a socket that carried other traffic cannot reach the resolver");
	sockets.close(used);

	const int stream = sockets.open(DARWIN_UML_HSOCK_INET,
					DARWIN_UML_HSOCK_STREAM);
	require(sockets.connect(stream, name_server4(53)) == 0,
		"TCP connects to the name server at once");
	std::array<std::uint8_t, 2 + headless_query.size()> framed{
		0, static_cast<std::uint8_t>(headless_query.size())};
	std::copy(headless_query.begin(), headless_query.end(),
		  framed.begin() + 2);
	require(sockets.send(stream, framed.data(), framed.size(), 0, nullptr) ==
			static_cast<long>(framed.size()),
		"a framed query goes to the resolver");
	std::vector<std::uint8_t> answer;
	const auto end = std::chrono::steady_clock::now() + deadline;
	while ((answer.size() < 2 ||
		answer.size() < 2U + ((answer[0] << 8) | answer[1])) &&
	       std::chrono::steady_clock::now() < end) {
		require(sockets.arm(stream, DARWIN_UML_HSOCK_READABLE) == 0,
			"arm the stream");
		(void)wait_for(sockets, stream);
		std::array<std::uint8_t, 512> chunk{};
		const long received = sockets.receive(stream, chunk.data(),
			chunk.size(), 0, nullptr, nullptr, nullptr);
		if (received > 0)
			answer.insert(answer.end(), chunk.begin(),
				      chunk.begin() + received);
	}
	require(answer.size() >= 2 &&
			formerr_for_the_query(
				std::span{answer}.subspan(2)),
		"a framed FORMERR comes back over TCP");
	sockets.close(stream);

	const int refused = sockets.open(DARWIN_UML_HSOCK_INET,
					 DARWIN_UML_HSOCK_STREAM);
	require(sockets.connect(refused, name_server4(853)) == -l::econnrefused,
		"the name server refuses every other TCP port");
	sockets.close(refused);
	sockets.stop();
}

/* What iOS takes from a suspended application is there again after renew():
 * datagram sockets and listeners at their addresses, with their options and
 * peers, idle and not readable for ever; connections are reset, and a socket
 * nothing was taken from is left alone. */
void lostSocketsAreRenewed()
{
	HostSockets sockets;
	require(sockets.start() == 0, "start");
	const auto datagram = [&](int family = DARWIN_UML_HSOCK_INET) {
		return sockets.open(family, DARWIN_UML_HSOCK_DGRAM);
	};
	const int bound = datagram();
	const std::int32_t on = 1, hops = 7;
	require(sockets.set_option(bound, DARWIN_UML_HSOCK_OPT_BROADCAST, &on,
				   sizeof(on)) == 0 &&
			sockets.set_option(bound, DARWIN_UML_HSOCK_OPT_IP_TTL,
					   &hops, sizeof(hops)) == 0,
		"options are set");
	require(sockets.bind(bound, loopback4()) == 0, "bind");
	const int connected = datagram();
	darwin_uml_hsock_address at{}, from{};
	require(sockets.name(bound, false, at) == 0 &&
			sockets.connect(connected, at) == 0 &&
			sockets.name(connected, false, from) == 0,
		"a second socket connects to it");
	const int listener = sockets.open(DARWIN_UML_HSOCK_INET6,
					  DARWIN_UML_HSOCK_STREAM);
	darwin_uml_hsock_address any6{}, listening{};
	any6.family = DARWIN_UML_HSOCK_INET6;
	require(sockets.bind(listener, any6) == 0 &&
			sockets.listen(listener, 8) == 0 &&
			sockets.name(listener, false, listening) == 0,
		"a listener of both families, narrowed to loopback");
	const auto dial = [&] {
		const int client = sockets.open(DARWIN_UML_HSOCK_INET,
						DARWIN_UML_HSOCK_STREAM);
		const int result = sockets.connect(client,
			with_port(loopback4(), ntohs(listening.port)));
		require(result == 0 || result == -l::einprogress, "connect");
		require(sockets.arm(listener, DARWIN_UML_HSOCK_READABLE) == 0 &&
				wait_for(sockets, listener) != 0,
			"the listener hears of a connection");
		return client;
	};
	const int client = dial();
	const int server = sockets.accept(listener, nullptr);
	require(server > 0, "accept");
	const int fresh = sockets.open(DARWIN_UML_HSOCK_INET, DARWIN_UML_HSOCK_STREAM);

	sockets.renew();
	std::array<char, 8> data{};
	const auto receive = [&](int socket) {
		return sockets.receive(socket, data.data(), data.size(), 0, nullptr,
				       nullptr, nullptr);
	};
	require(sockets.send(client, "a", 1, 0, nullptr) == 1 &&
			sockets.arm(server, DARWIN_UML_HSOCK_READABLE) == 0 &&
			wait_for(sockets, server) != 0 && receive(server) == 1,
		"a renewal with nothing lost leaves a connection alone");
	require(sockets.arm(bound, DARWIN_UML_HSOCK_READABLE) == 0, "arm");

	if (!uml::testing::lose_internet_sockets()) {
		std::puts("lost sockets: this system does not take them");
		return;
	}
	require((sockets.poll(bound) & DARWIN_UML_HSOCK_READABLE) != 0 &&
			receive(bound) == -l::enotconn,
		"a lost datagram socket is readable with nothing to read");
	sockets.renew();
	require(wait_for(sockets, bound) != 0, "its waiter is woken");
	for (const int socket : {bound, connected})
		require(sockets.poll(socket) == DARWIN_UML_HSOCK_WRITABLE &&
				receive(socket) == -l::eagain,
			"a renewed datagram socket is idle");
	darwin_uml_hsock_address now{};
	require(sockets.name(bound, false, now) == 0 && same_endpoint(now, at) &&
			sockets.name(connected, true, now) == 0 &&
			same_endpoint(now, at) &&
			sockets.name(connected, false, now) == 0 &&
			now.port == from.port,
		"both have their addresses, and the connected one its peer");
	std::int32_t value = 0;
	unsigned int size = sizeof(value);
	require(sockets.get_option(bound, DARWIN_UML_HSOCK_OPT_IP_TTL, &value,
				   &size) == 0 && value == hops &&
			sockets.get_option(bound, DARWIN_UML_HSOCK_OPT_BROADCAST,
					   &value, &size) == 0 && value != 0,
		"and their options");
	require(sockets.send(connected, "hi", 2, 0, nullptr) == 2 &&
			sockets.arm(bound, DARWIN_UML_HSOCK_READABLE) == 0 &&
			wait_for(sockets, bound) != 0 && receive(bound) == 2,
		"a datagram goes between them");

	for (const int socket : {client, server})
		require(receive(socket) == -l::econnreset, "a connection was reset");
	const int again = dial();
	const int accepted = sockets.accept(listener, nullptr);
	require(accepted > 0 &&
			sockets.name(listener, false, now) == 0 &&
			now.port == listening.port,
		"the listener accepts at its port again, on IPv4 as well");
	require(sockets.poll(fresh) == 0 ||
			(sockets.poll(fresh) & DARWIN_UML_HSOCK_HANGUP) == 0,
		"a stream not used yet can be");
	for (const int socket : {bound, connected, listener, client, server, fresh,
				 again, accepted})
		require(sockets.close(socket) == 0, "close");
	sockets.stop();
}

/* Another process with a datagram socket at `port` (network byte order) of the
 * loopback, which it shares with one that lets it (SO_REUSEPORT). */
class OtherProcess final {
public:
	explicit OtherProcess(std::uint16_t port)
	{
		std::array<int, 2> ready{}, end{};
		require(::pipe(ready.data()) == 0 && ::pipe(end.data()) == 0, "pipes");
		child_ = ::fork();
		if (child_ == 0) {
			(void)::close(end[1]);
			const int socket = ::socket(AF_INET, SOCK_DGRAM, 0), on = 1;
			sockaddr_in address{};
			address.sin_len = sizeof(address);
			address.sin_family = AF_INET;
			address.sin_port = port;
			address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
			(void)::setsockopt(socket, SOL_SOCKET, SO_REUSEPORT, &on,
					   sizeof(on));
			char byte = ::bind(socket,
				reinterpret_cast<const sockaddr *>(&address),
				sizeof(address)) == 0;
			(void)::write(ready[1], &byte, 1);
			(void)::read(end[0], &byte, 1);
			::_exit(0);
		}
		(void)::close(ready[1]);
		(void)::close(end[0]);
		end_ = end[1];
		char bound = 0;
		require(child_ > 0 && ::read(ready[0], &bound, 1) == 1 && bound != 0,
			"another process has the port too");
		(void)::close(ready[0]);
	}
	~OtherProcess()
	{
		(void)::close(end_);
		(void)::waitpid(child_, nullptr, 0);
	}
	OtherProcess(const OtherProcess &) = delete;
	OtherProcess &operator=(const OtherProcess &) = delete;

private:
	pid_t child_{};
	int end_{-1};
};

/* An address that is another application's by the time the sockets are renewed
 * is not the guest's any more, which it is told: once by a datagram socket,
 * for good by a listener. Both can be bound and used again. Darwin frees a
 * lost listener's port at once, but a datagram socket's only when that is
 * closed, so here the other one has shared it since before. */
void lostAddressesAreReported()
{
	HostSockets sockets;
	require(sockets.start() == 0, "start");
	const int datagram = sockets.open(DARWIN_UML_HSOCK_INET,
					  DARWIN_UML_HSOCK_DGRAM);
	const int asked = sockets.open(DARWIN_UML_HSOCK_INET,
				       DARWIN_UML_HSOCK_DGRAM);
	darwin_uml_hsock_address at{}, listening{}, any{};
	const auto share = [&](std::int32_t on) {
		require(sockets.set_option(datagram, DARWIN_UML_HSOCK_OPT_REUSEPORT,
					   &on, sizeof(on)) == 0, "share the port");
	};
	share(1);
	require(sockets.bind(datagram, loopback4()) == 0 &&
			sockets.name(datagram, false, at) == 0 &&
			sockets.connect(asked, at) == 0,
		"a bound datagram socket, and one with a port of no one's asking");
	any.family = DARWIN_UML_HSOCK_INET6;
	const int listener = sockets.open(DARWIN_UML_HSOCK_INET6,
					  DARWIN_UML_HSOCK_STREAM);
	require(sockets.bind(listener, any) == 0 &&
			sockets.listen(listener, 8) == 0 &&
			sockets.name(listener, false, listening) == 0 &&
			sockets.arm(listener, DARWIN_UML_HSOCK_READABLE) == 0,
		"a listener of both families");
	const OtherProcess other{at.port};
	share(0);
	if (!uml::testing::lose_internet_sockets())
		return;

	/* The listener's IPv4 half alone is enough to end it. */
	const uml::platform::UniqueDescriptor taken{::socket(AF_INET, SOCK_STREAM, 0)};
	sockaddr_in address{};
	address.sin_len = sizeof(address);
	address.sin_family = AF_INET;
	address.sin_port = listening.port;
	address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	require(::bind(taken.get(), reinterpret_cast<const sockaddr *>(&address),
		       sizeof(address)) == 0 && ::listen(taken.get(), 1) == 0,
		"another application takes the listener's port");
	sockets.renew();

	std::array<char, 8> data{};
	const auto receive = [&](int socket) {
		return sockets.receive(socket, data.data(), data.size(), 0, nullptr,
				       nullptr, nullptr);
	};
	require(wait_for(sockets, datagram) != 0 &&
			(sockets.poll(datagram) & DARWIN_UML_HSOCK_READABLE) != 0 &&
			receive(datagram) == -l::econnaborted,
		"a datagram socket that lost its port says so");
	require(sockets.poll(datagram) == DARWIN_UML_HSOCK_WRITABLE &&
			receive(datagram) == -l::eagain,
		"once: it is idle then");
	darwin_uml_hsock_address now{};
	require(sockets.name(datagram, false, now) == 0 && now.port == 0,
		"and has no address");
	require(sockets.bind(datagram, loopback4()) == 0 &&
			sockets.send(datagram, "x", 1, 0, &at) == 1,
		"it can be bound and used again");
	require(sockets.poll(asked) == DARWIN_UML_HSOCK_WRITABLE &&
			receive(asked) == -l::eagain,
		"a port the guest did not ask for is no loss");

	require((sockets.poll(listener) & DARWIN_UML_HSOCK_HANGUP) != 0 &&
			sockets.accept(listener, nullptr) == -l::einval &&
			(sockets.poll(listener) & DARWIN_UML_HSOCK_HANGUP) != 0,
		"a listener that lost its port has ended");
	require(sockets.listen(listener, 8) == 0 && sockets.poll(listener) == 0 &&
			sockets.accept(listener, nullptr) == -l::eagain &&
			sockets.name(listener, false, now) == 0 &&
			now.port != 0 && now.port != listening.port,
		"it can listen again, at another port");
	for (const int socket : {datagram, asked, listener})
		require(sockets.close(socket) == 0, "close");
	sockets.stop();
}

} // namespace

int main()
{
	errnosAreLinuxs();
	addressesRoundTrip();
	streamsConnectAcceptAndCarryData();
	narrowedListenersRefuseTheNetwork();
	pickedPortsAreFreeOnLoopback();
	networkPolicyListensOnTheWildcard();
	datagramsReportTheirWholeLength();
	carriersShareTheTable();
	udpRouteChecksConnectToPortZero();
	echoesReachLoopback(DARWIN_UML_HSOCK_INET);
	echoesReachLoopback(DARWIN_UML_HSOCK_INET6);
	icmpErrorsAreDemultiplexed();
	nameServerSocketsReachTheResolver();
	lostSocketsAreRenewed();
	lostAddressesAreReported();
	return 0;
}
