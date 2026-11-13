// SPDX-License-Identifier: GPL-2.0-or-later
#include "translation.hpp"

#include <netinet/in.h>
#include <netinet/tcp.h>

#include <algorithm>
#include <cerrno>
#include <cstring>

namespace uml::network::host_sockets {

static_assert(sizeof(darwin_uml_hsock_address) == 28);
static_assert(sizeof(darwin_uml_hsock_linger) == 8);
static_assert(sizeof(darwin_uml_hsock_event) == 8);

int linux_errno_from_darwin(int darwin_errno) noexcept
{
	namespace l = linux_errno;
	switch (darwin_errno) {
	/* Darwin and Linux agree below 35. */
	case EPERM: return l::eperm;
	case ENOENT: return l::enoent;
	case EINTR: return l::eintr;
	case EIO: return l::eio;
	case EBADF: return l::ebadf;
	case ENOMEM: return l::enomem;
	case EACCES: return l::eacces;
	case EFAULT: return l::efault;
	case EINVAL: return l::einval;
	case ENFILE: return l::enfile;
	case EMFILE: return l::emfile;
	case EPIPE: return l::epipe;
	case EAGAIN: return l::eagain;
	case EINPROGRESS: return l::einprogress;
	case EALREADY: return l::ealready;
	case ENOTSOCK: return l::enotsock;
	case EDESTADDRREQ: return l::edestaddrreq;
	case EMSGSIZE: return l::emsgsize;
	case EPROTOTYPE: return l::eprototype;
	case ENOPROTOOPT: return l::enoprotoopt;
	case EPROTONOSUPPORT: return l::eprotonosupport;
	case ENOTSUP: return l::eopnotsupp;
	case EOPNOTSUPP: return l::eopnotsupp;
	case EAFNOSUPPORT: return l::eafnosupport;
	case EADDRINUSE: return l::eaddrinuse;
	case EADDRNOTAVAIL: return l::eaddrnotavail;
	case ENETDOWN: return l::enetdown;
	case ENETUNREACH: return l::enetunreach;
	case ENETRESET: return l::enetreset;
	case ECONNABORTED: return l::econnaborted;
	case ECONNRESET: return l::econnreset;
	case ENOBUFS: return l::enobufs;
	case EISCONN: return l::eisconn;
	case ENOTCONN: return l::enotconn;
	case ESHUTDOWN: return l::eshutdown;
	case ETIMEDOUT: return l::etimedout;
	case ECONNREFUSED: return l::econnrefused;
	case EHOSTDOWN: return l::ehostdown;
	case EHOSTUNREACH: return l::ehostunreach;
	default: return l::eio;
	}
}

bool darwin_address(const darwin_uml_hsock_address &address,
		    sockaddr_storage &storage, socklen_t &length) noexcept
{
	std::memset(&storage, 0, sizeof(storage));
	if (address.family == DARWIN_UML_HSOCK_INET) {
		auto *inet = reinterpret_cast<sockaddr_in *>(&storage);
		inet->sin_len = sizeof(*inet);
		inet->sin_family = AF_INET;
		inet->sin_port = address.port;
		std::memcpy(&inet->sin_addr, address.address, 4);
		length = sizeof(*inet);
		return true;
	}
	if (address.family == DARWIN_UML_HSOCK_INET6) {
		auto *inet6 = reinterpret_cast<sockaddr_in6 *>(&storage);
		inet6->sin6_len = sizeof(*inet6);
		inet6->sin6_family = AF_INET6;
		inet6->sin6_port = address.port;
		inet6->sin6_flowinfo = address.flowinfo;
		inet6->sin6_scope_id = address.scope_id;
		std::memcpy(&inet6->sin6_addr, address.address, 16);
		length = sizeof(*inet6);
		return true;
	}
	return false;
}

darwin_uml_hsock_address neutral_address(const sockaddr *address,
					 socklen_t length) noexcept
{
	darwin_uml_hsock_address neutral{};
	if (address == nullptr)
		return neutral;
	if (address->sa_family == AF_INET &&
	    length >= static_cast<socklen_t>(sizeof(sockaddr_in))) {
		const auto *inet = reinterpret_cast<const sockaddr_in *>(address);
		neutral.family = DARWIN_UML_HSOCK_INET;
		neutral.port = inet->sin_port;
		std::memcpy(neutral.address, &inet->sin_addr, 4);
	} else if (address->sa_family == AF_INET6 &&
		   length >= static_cast<socklen_t>(sizeof(sockaddr_in6))) {
		const auto *inet6 = reinterpret_cast<const sockaddr_in6 *>(address);
		neutral.family = DARWIN_UML_HSOCK_INET6;
		neutral.port = inet6->sin6_port;
		neutral.flowinfo = inet6->sin6_flowinfo;
		neutral.scope_id = inet6->sin6_scope_id;
		std::memcpy(neutral.address, &inet6->sin6_addr, 16);
	}
	return neutral;
}

std::optional<DarwinOption> darwin_option(int option) noexcept
{
	switch (option) {
	case DARWIN_UML_HSOCK_OPT_REUSEADDR: return DarwinOption{SOL_SOCKET, SO_REUSEADDR};
	case DARWIN_UML_HSOCK_OPT_REUSEPORT: return DarwinOption{SOL_SOCKET, SO_REUSEPORT};
	case DARWIN_UML_HSOCK_OPT_KEEPALIVE: return DarwinOption{SOL_SOCKET, SO_KEEPALIVE};
	case DARWIN_UML_HSOCK_OPT_LINGER: return DarwinOption{SOL_SOCKET, SO_LINGER_SEC};
	case DARWIN_UML_HSOCK_OPT_BROADCAST: return DarwinOption{SOL_SOCKET, SO_BROADCAST};
	case DARWIN_UML_HSOCK_OPT_RCVBUF: return DarwinOption{SOL_SOCKET, SO_RCVBUF};
	case DARWIN_UML_HSOCK_OPT_SNDBUF: return DarwinOption{SOL_SOCKET, SO_SNDBUF};
	case DARWIN_UML_HSOCK_OPT_OOBINLINE: return DarwinOption{SOL_SOCKET, SO_OOBINLINE};
	case DARWIN_UML_HSOCK_OPT_ERROR: return DarwinOption{SOL_SOCKET, SO_ERROR};
	case DARWIN_UML_HSOCK_OPT_TCP_NODELAY: return DarwinOption{IPPROTO_TCP, TCP_NODELAY};
	case DARWIN_UML_HSOCK_OPT_TCP_KEEPIDLE: return DarwinOption{IPPROTO_TCP, TCP_KEEPALIVE};
	case DARWIN_UML_HSOCK_OPT_TCP_KEEPINTVL: return DarwinOption{IPPROTO_TCP, TCP_KEEPINTVL};
	case DARWIN_UML_HSOCK_OPT_TCP_KEEPCNT: return DarwinOption{IPPROTO_TCP, TCP_KEEPCNT};
	case DARWIN_UML_HSOCK_OPT_TCP_MAXSEG: return DarwinOption{IPPROTO_TCP, TCP_MAXSEG};
	case DARWIN_UML_HSOCK_OPT_TCP_CORK: return DarwinOption{IPPROTO_TCP, TCP_NOPUSH};
	case DARWIN_UML_HSOCK_OPT_IP_TOS: return DarwinOption{IPPROTO_IP, IP_TOS};
	case DARWIN_UML_HSOCK_OPT_IP_TTL: return DarwinOption{IPPROTO_IP, IP_TTL};
	case DARWIN_UML_HSOCK_OPT_IP_MULTICAST_TTL: return DarwinOption{IPPROTO_IP, IP_MULTICAST_TTL};
	case DARWIN_UML_HSOCK_OPT_IP_MULTICAST_LOOP: return DarwinOption{IPPROTO_IP, IP_MULTICAST_LOOP};
	case DARWIN_UML_HSOCK_OPT_IPV6_V6ONLY: return DarwinOption{IPPROTO_IPV6, IPV6_V6ONLY};
	case DARWIN_UML_HSOCK_OPT_IPV6_TCLASS: return DarwinOption{IPPROTO_IPV6, IPV6_TCLASS};
	case DARWIN_UML_HSOCK_OPT_IPV6_UNICAST_HOPS: return DarwinOption{IPPROTO_IPV6, IPV6_UNICAST_HOPS};
	case DARWIN_UML_HSOCK_OPT_IPV6_MULTICAST_HOPS: return DarwinOption{IPPROTO_IPV6, IPV6_MULTICAST_HOPS};
	case DARWIN_UML_HSOCK_OPT_IPV6_MULTICAST_LOOP: return DarwinOption{IPPROTO_IPV6, IPV6_MULTICAST_LOOP};
	default: return std::nullopt;
	}
}

std::optional<int> darwin_message_flags(unsigned int flags) noexcept
{
	constexpr unsigned int known = DARWIN_UML_HSOCK_MSG_PEEK |
		DARWIN_UML_HSOCK_MSG_OOB | DARWIN_UML_HSOCK_MSG_DONTROUTE;
	if ((flags & ~known) != 0)
		return std::nullopt;
	int darwin = 0;
	if ((flags & DARWIN_UML_HSOCK_MSG_PEEK) != 0)
		darwin |= MSG_PEEK;
	if ((flags & DARWIN_UML_HSOCK_MSG_OOB) != 0)
		darwin |= MSG_OOB;
	if ((flags & DARWIN_UML_HSOCK_MSG_DONTROUTE) != 0)
		darwin |= MSG_DONTROUTE;
	return darwin;
}

bool is_wildcard(const darwin_uml_hsock_address &address) noexcept
{
	const std::size_t size =
		address.family == DARWIN_UML_HSOCK_INET ? 4 : 16;
	return std::all_of(address.address, address.address + size,
			   [](std::uint8_t byte) { return byte == 0; });
}

} // namespace uml::network::host_sockets
