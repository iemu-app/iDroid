// SPDX-License-Identifier: GPL-2.0-or-later
#include "translation.hpp"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstring>

namespace uml::network::host_sockets {

static_assert(sizeof(darwin_uml_hsock_address) == 28);
static_assert(sizeof(darwin_uml_hsock_linger) == 8);
static_assert(sizeof(darwin_uml_hsock_event) == 8);
static_assert(sizeof(darwin_uml_hsock_error) == 68);

int linux_errno_from_darwin(int darwin_errno) noexcept
{
	namespace l = linux_errno;
	switch (darwin_errno) {
	/* Darwin and Linux agree below 35. */
	case EPERM: return l::eperm;
	case ENOENT: return l::enoent;
	case E2BIG: return l::e2big;
	case EBUSY: return l::ebusy;
	case EEXIST: return l::eexist;
	case EXDEV: return l::exdev;
	case ENODEV: return l::enodev;
	case ENOTDIR: return l::enotdir;
	case EISDIR: return l::eisdir;
	case ETXTBSY: return l::etxtbsy;
	case EFBIG: return l::efbig;
	case ENOSPC: return l::enospc;
	case ESPIPE: return l::espipe;
	case EROFS: return l::erofs;
	case EMLINK: return l::emlink;
	case ERANGE: return l::erange;
	case ENAMETOOLONG: return l::enametoolong;
	case ENOTEMPTY: return l::enotempty;
	case ELOOP: return l::eloop;
	case ENOATTR: return l::enodata;
	case EOVERFLOW: return l::eoverflow;
	case EILSEQ: return l::eilseq;
	case ESTALE: return l::estale;
	case EDQUOT: return l::edquot;
	case ENOSYS: return l::enosys;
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

std::uint16_t internet_checksum(std::span<const std::uint8_t> bytes) noexcept
{
	std::uint32_t sum = 0;
	std::size_t index = 0;
	for (; index + 1 < bytes.size(); index += 2)
		sum += static_cast<std::uint32_t>(bytes[index] << 8 | bytes[index + 1]);
	if (index < bytes.size())
		sum += static_cast<std::uint32_t>(bytes[index] << 8);
	while ((sum >> 16) != 0)
		sum = (sum & 0xffffU) + (sum >> 16);
	return htons(static_cast<std::uint16_t>(~sum & 0xffffU));
}

namespace {

struct Conversion final {
	int error;
	bool fatal;
};

[[nodiscard]] std::uint16_t read16(std::span<const std::uint8_t> bytes,
				   std::size_t offset) noexcept
{
	std::uint16_t value = 0;
	std::memcpy(&value, bytes.data() + offset, sizeof(value));
	return value;
}

/* Linux's icmp_err_convert(). */
[[nodiscard]] Conversion convert_icmp(std::uint8_t type, std::uint8_t code) noexcept
{
	namespace l = linux_errno;
	if (type == 11)
		return {l::ehostunreach, false};
	if (type == 12)
		return {l::eproto, true};
	static constexpr std::array<Conversion, 16> unreachable{{
		{l::enetunreach, false}, {l::ehostunreach, false},
		{l::enoprotoopt, true}, {l::econnrefused, true},
		{l::emsgsize, false}, {l::eopnotsupp, false},
		{l::enetunreach, true}, {l::ehostdown, true},
		{l::enonet, true}, {l::enetunreach, true},
		{l::ehostunreach, true}, {l::enetunreach, false},
		{l::ehostunreach, false}, {l::ehostunreach, true},
		{l::ehostunreach, true}, {l::ehostunreach, true},
	}};
	return code < unreachable.size() ? unreachable[code] :
		Conversion{l::ehostunreach, false};
}

/* Linux's icmpv6_err_convert(). */
[[nodiscard]] Conversion convert_icmp6(std::uint8_t type, std::uint8_t code) noexcept
{
	namespace l = linux_errno;
	switch (type) {
	case 1: {
		static constexpr std::array<Conversion, 7> unreachable{{
			{l::enetunreach, false}, {l::eacces, true},
			{l::ehostunreach, false}, {l::ehostunreach, false},
			{l::econnrefused, true}, {l::eacces, true},
			{l::eacces, true},
		}};
		return code < unreachable.size() ? unreachable[code] :
			Conversion{l::eproto, true};
	}
	case 2: return {l::emsgsize, false};
	case 3: return {l::ehostunreach, false};
	default: return {l::eproto, true};
	}
}

} // namespace

IcmpClassification classify_icmp(std::span<const std::uint8_t> datagram,
				 bool icmp6, std::uint16_t identifier) noexcept
{
	IcmpClassification result;
	if (!icmp6) {
		std::size_t offset = 0;
		if (datagram.size() >= 20 && (datagram[0] >> 4) == 4)
			offset = static_cast<std::size_t>(datagram[0] & 0x0f) * 4;
		if (offset > datagram.size() || datagram.size() - offset < 8)
			return result;
		const std::uint8_t type = datagram[offset];
		const std::uint8_t code = datagram[offset + 1];
		if (type == 0) {
			if (read16(datagram, offset + 4) == identifier) {
				result.kind = IcmpClassification::Kind::reply;
				result.offset = offset;
			}
			return result;
		}
		if (type != 3 && type != 11 && type != 12)
			return result;
		const std::size_t inner = offset + 8;
		if (datagram.size() < inner + 20 || (datagram[inner] >> 4) != 4)
			return result;
		const std::size_t inner_length =
			static_cast<std::size_t>(datagram[inner] & 0x0f) * 4;
		const std::size_t quoted = inner + inner_length;
		if (inner_length < 20 || datagram[inner + 9] != IPPROTO_ICMP ||
		    datagram.size() < quoted + 8 || datagram[quoted] != 8 ||
		    read16(datagram, quoted + 4) != identifier)
			return result;
		const auto conversion = convert_icmp(type, code);
		result.kind = IcmpClassification::Kind::error;
		result.offset = quoted;
		result.fatal = conversion.fatal;
		result.error.error = conversion.error;
		result.error.type = type;
		result.error.code = code;
		if (type == 3 && code == 4)
			result.error.info = ntohs(read16(datagram, offset + 6));
		result.error.destination.family = DARWIN_UML_HSOCK_INET;
		std::memcpy(result.error.destination.address,
			    datagram.data() + inner + 16, 4);
		return result;
	}

	if (datagram.size() < 8)
		return result;
	const std::uint8_t type = datagram[0];
	const std::uint8_t code = datagram[1];
	if (type == 129) {
		if (read16(datagram, 4) == identifier)
			result.kind = IcmpClassification::Kind::reply;
		return result;
	}
	if (type < 1 || type > 4)
		return result;
	constexpr std::size_t inner = 8;
	constexpr std::size_t quoted = inner + 40;
	if (datagram.size() < quoted + 8 || (datagram[inner] >> 4) != 6 ||
	    datagram[inner + 6] != IPPROTO_ICMPV6 || datagram[quoted] != 128 ||
	    read16(datagram, quoted + 4) != identifier)
		return result;
	const auto conversion = convert_icmp6(type, code);
	result.kind = IcmpClassification::Kind::error;
	result.offset = quoted;
	result.fatal = conversion.fatal;
	result.error.error = conversion.error;
	result.error.icmp6 = 1;
	result.error.type = type;
	result.error.code = code;
	if (type == 2) {
		std::uint32_t mtu = 0;
		std::memcpy(&mtu, datagram.data() + 4, sizeof(mtu));
		result.error.info = ntohl(mtu);
	}
	result.error.destination.family = DARWIN_UML_HSOCK_INET6;
	std::memcpy(result.error.destination.address,
		    datagram.data() + inner + 24, 16);
	return result;
}

} // namespace uml::network::host_sockets
