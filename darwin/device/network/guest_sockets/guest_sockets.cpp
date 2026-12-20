// SPDX-License-Identifier: GPL-2.0-or-later
#include "guest_sockets.hpp"
#include "guest_socket_open.hpp"

#include "host_sockets/translation.hpp"

#include <arpa/inet.h>
#include <sys/event.h>
#include <sys/socket.h>
#include <pthread.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstring>

namespace uml::network {
namespace {

namespace linux_errno = host_sockets::linux_errno;
using host_sockets::linux_errno_from_darwin;

constexpr uintptr_t stop_event = 1;
constexpr uintptr_t sweep_event = 2;
/* The largest datagram either way. */
constexpr std::size_t datagram_size = 64 * 1024;

std::mutex active_mutex;
std::shared_ptr<GuestSockets> active_sockets;

[[nodiscard]] int darwin_failure() noexcept
{
	return -linux_errno_from_darwin(errno);
}

[[nodiscard]] void *tag(int socket) noexcept
{
	return reinterpret_cast<void *>(static_cast<intptr_t>(socket));
}

} // namespace

GuestSockets::GuestSockets() noexcept = default;

GuestSockets::~GuestSockets()
{
	stop();
}

std::shared_ptr<GuestSockets> GuestSockets::active() noexcept
{
	const std::lock_guard lock{active_mutex};
	return active_sockets;
}

void GuestSockets::publish(std::shared_ptr<GuestSockets> sockets) noexcept
{
	const std::lock_guard lock{active_mutex};
	active_sockets = std::move(sockets);
}

bool guest_sockets_running() noexcept
{
	return GuestSockets::active() != nullptr;
}

int connect_guest_socket(uml::platform::UniqueDescriptor descriptor,
			 std::uint32_t uid, bool stream, const char *address,
			 std::uint16_t port,
			 std::chrono::milliseconds timeout) noexcept
{
	darwin_uml_hsock_address peer{};
	peer.port = htons(port);
	if (inet_pton(AF_INET, address, peer.address) == 1)
		peer.family = DARWIN_UML_HSOCK_INET;
	else if (inet_pton(AF_INET6, address, peer.address) == 1)
		peer.family = DARWIN_UML_HSOCK_INET6;
	else
		return -linux_errno::einval;
	const auto sockets = GuestSockets::active();
	if (sockets == nullptr)
		return -linux_errno::enodev;
	return sockets->connect(std::move(descriptor), uid,
				stream ? DARWIN_UML_HSOCK_STREAM :
					 DARWIN_UML_HSOCK_DGRAM,
				peer, timeout);
}

int GuestSockets::start()
{
	const std::lock_guard lock{mutex_};
	if (started_)
		return 0;
	uml::platform::UniqueDescriptor queue{::kqueue()};
	if (queue.get() < 0)
		return darwin_failure();
	std::array<int, 2> ends{-1, -1};
	if (::pipe(ends.data()) != 0)
		return darwin_failure();
	uml::platform::UniqueDescriptor read_end{ends[0]};
	uml::platform::UniqueDescriptor write_end{ends[1]};
	if (!uml::platform::configureDescriptor(read_end.get(),
			{.closeOnExec = true, .nonblocking = true}) ||
	    !uml::platform::configureDescriptor(write_end.get(),
			{.closeOnExec = true, .nonblocking = true, .noSigpipe = true}))
		return darwin_failure();
	struct kevent stop{};
	EV_SET(&stop, stop_event, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, nullptr);
	if (::kevent(queue.get(), &stop, 1, nullptr, 0, nullptr) != 0)
		return darwin_failure();
	queue_ = std::move(queue);
	{
		const std::lock_guard events_lock{events_mutex_};
		notify_read_ = std::move(read_end);
		notify_write_ = std::move(write_end);
	}
	try {
		worker_ = std::thread{[this] { run(); }};
	} catch (...) {
		return -linux_errno::enomem;
	}
	started_ = true;
	return 0;
}

void GuestSockets::stop() noexcept
{
	bool was_started = false;
	{
		/* Waiting connects fail, and new ones are refused, before the
		 * descriptors close. */
		const std::lock_guard lock{mutex_};
		was_started = started_;
		started_ = false;
		for (auto &[socket, entry] : table_)
			if (entry->state == State::waiting) {
				entry->state = State::failed;
				entry->result = -linux_errno::econnaborted;
			}
		table_.clear();
		datagrams_ = 0;
		sweeping_ = false;
	}
	decided_.notify_all();
	if (was_started) {
		struct kevent stop{};
		EV_SET(&stop, stop_event, EVFILT_USER, 0, NOTE_TRIGGER, 0, nullptr);
		(void)::kevent(queue_.get(), &stop, 1, nullptr, 0, nullptr);
		if (worker_.joinable())
			worker_.join();
	}
	{
		const std::lock_guard lock{events_mutex_};
		pending_.clear();
		pending_index_.clear();
		notified_ = false;
		notify_read_.reset();
		notify_write_.reset();
	}
	queue_.reset();
}

int GuestSockets::irq_fd() const noexcept
{
	return notify_read_.get() >= 0 ? notify_read_.get() : -linux_errno::enosys;
}

std::size_t GuestSockets::open_sockets() const noexcept
{
	const std::lock_guard lock{mutex_};
	return table_.size();
}

int GuestSockets::connect(uml::platform::UniqueDescriptor descriptor,
			  std::uint32_t uid, std::uint32_t type,
			  const darwin_uml_hsock_address &peer,
			  std::chrono::milliseconds timeout) noexcept
{
	if (peer.family != DARWIN_UML_HSOCK_INET &&
	    peer.family != DARWIN_UML_HSOCK_INET6)
		return -linux_errno::eafnosupport;
	return open(std::move(descriptor),
		    {.uid = uid, .type = type, .peer = peer}, timeout);
}

int GuestSockets::inbound(uml::platform::UniqueDescriptor descriptor,
			  std::uint32_t type, const darwin_uml_hsock_address &source,
			  std::uint16_t port, std::chrono::milliseconds timeout) noexcept
{
	if (source.family != DARWIN_UML_HSOCK_INET &&
	    source.family != DARWIN_UML_HSOCK_INET6)
		return -linux_errno::eafnosupport;
	if (port == 0 || source.port == 0)
		return -linux_errno::einval;
	struct darwin_uml_gsock_request request{.type = type,
		.flags = DARWIN_UML_GSOCK_INBOUND, .source = source};
	request.peer.family = source.family;
	request.peer.port = htons(port);
	return open(std::move(descriptor), request, timeout);
}

int GuestSockets::open(uml::platform::UniqueDescriptor descriptor,
		       const struct darwin_uml_gsock_request &request,
		       std::chrono::milliseconds timeout) noexcept
{
	const std::uint32_t type = request.type;
	if (type != DARWIN_UML_HSOCK_STREAM && type != DARWIN_UML_HSOCK_DGRAM)
		return -linux_errno::einval;
	if (descriptor.get() < 0)
		return -linux_errno::ebadf;
	if (!uml::platform::configureDescriptor(descriptor.get(),
			{.closeOnExec = true, .nonblocking = true, .noSigpipe = true}))
		return darwin_failure();
	int socket = 0;
	{
		std::unique_lock lock{mutex_};
		if (!started_)
			return -linux_errno::enodev;
		std::unique_ptr<Entry> entry;
		try {
			entry = std::make_unique<Entry>();
		} catch (...) {
			return -linux_errno::enomem;
		}
		entry->descriptor = std::move(descriptor);
		entry->request = request;
		entry->stream = type == DARWIN_UML_HSOCK_STREAM;
		socket = next_identifier_++;
		if (next_identifier_ <= 0)
			next_identifier_ = 1;
		try {
			table_.emplace(socket, std::move(entry));
		} catch (...) {
			return -linux_errno::enomem;
		}
	}
	post(socket, DARWIN_UML_GSOCK_OPEN);
	std::unique_lock lock{mutex_};
	const auto decided = decided_.wait_for(lock, timeout, [&] {
		const auto found = table_.find(socket);
		return found == table_.end() ||
			found->second->state != State::waiting;
	});
	const auto found = table_.find(socket);
	if (found == table_.end())
		return -linux_errno::econnaborted;
	auto &entry = *found->second;
	if (!decided) {
		/* A kernel that never asked forgets nothing; one that did
		 * hears the hangup and closes its socket. */
		if (!entry.requested) {
			erase_locked(socket);
			return -linux_errno::etimedout;
		}
		entry.abandoned = true;
		entry.state = State::failed;
		entry.result = -linux_errno::etimedout;
		lock.unlock();
		post(socket, DARWIN_UML_GSOCK_HANGUP);
		return -linux_errno::etimedout;
	}
	if (entry.state == State::failed) {
		const int result = entry.result;
		erase_locked(socket);
		return result;
	}
	watch_locked(socket, entry);
	if (!entry.stream) {
		entry.swept = true;
		++datagrams_;
		sweep_locked();
	}
	return 0;
}

void GuestSockets::post(int socket, std::uint32_t ready) noexcept
{
	const std::lock_guard lock{events_mutex_};
	if (notify_write_.get() < 0)
		return;
	try {
		if (const auto found = pending_index_.find(socket);
		    found != pending_index_.end()) {
			pending_[found->second].ready |= ready;
		} else {
			pending_index_.emplace(socket, pending_.size());
			pending_.push_back({.socket = socket, .ready = ready});
		}
	} catch (...) {
		return;
	}
	if (!notified_) {
		notified_ = true;
		const char byte = 1;
		(void)::write(notify_write_.get(), &byte, 1);
	}
}

int GuestSockets::events(darwin_uml_hsock_event *events,
			 unsigned int capacity) noexcept
{
	if (events == nullptr && capacity != 0)
		return -linux_errno::efault;
	const std::lock_guard lock{events_mutex_};
	const auto count = std::min<std::size_t>(capacity, pending_.size());
	std::copy_n(pending_.begin(), count, events);
	pending_.erase(pending_.begin(),
		       pending_.begin() + static_cast<std::ptrdiff_t>(count));
	pending_index_.clear();
	for (std::size_t index = 0; index < pending_.size(); ++index)
		pending_index_.emplace(pending_[index].socket, index);
	if (pending_.empty() && notified_) {
		char drained[16];
		while (::read(notify_read_.get(), drained, sizeof(drained)) > 0)
			;
		notified_ = false;
	}
	return static_cast<int>(count);
}

int GuestSockets::request(int socket,
			  struct darwin_uml_gsock_request *request) noexcept
{
	if (request == nullptr)
		return -linux_errno::efault;
	const std::lock_guard lock{mutex_};
	const auto found = table_.find(socket);
	if (found == table_.end())
		return -linux_errno::enoent;
	if (found->second->abandoned) {
		erase_locked(socket);
		return -linux_errno::enoent;
	}
	found->second->requested = true;
	*request = found->second->request;
	return 0;
}

int GuestSockets::connected(int socket, int result) noexcept
{
	{
		const std::lock_guard lock{mutex_};
		const auto found = table_.find(socket);
		if (found == table_.end())
			return -linux_errno::enoent;
		auto &entry = *found->second;
		if (entry.abandoned) {
			/* The caller gave up: a failure is the kernel's last
			 * word, and an open socket ends at the hangup. */
			if (result != 0)
				erase_locked(socket);
			return 0;
		}
		if (entry.state != State::waiting)
			return -linux_errno::einval;
		entry.result = result > 0 ? -linux_errno::einval : result;
		entry.state = result == 0 ? State::open : State::failed;
		if (result != 0)
			entry.kernel_done = true;
	}
	decided_.notify_all();
	return 0;
}

std::size_t GuestSockets::inbound_size(const Entry &entry) const noexcept
{
	if (entry.stream)
		return entry.inbound.size() - entry.inbound_offset;
	std::size_t total = 0;
	for (const auto &datagram : entry.inbound_datagrams)
		total += datagram.size();
	return total;
}

/* Watches the descriptor for what the entry can take and give. */
void GuestSockets::watch_locked(int socket, Entry &entry) noexcept
{
	const bool room = entry.stream ? inbound_size(entry) < buffer_limit :
		entry.inbound_datagrams.size() < datagram_limit;
	const bool read = entry.state == State::open && !entry.inbound_end &&
		room;
	const bool write = entry.outbound.size() > entry.outbound_offset;
	std::array<struct kevent, 2> changes{};
	int count = 0;
	if (read != entry.reading) {
		EV_SET(&changes[static_cast<std::size_t>(count++)],
		       entry.descriptor.get(), EVFILT_READ,
		       read ? EV_ADD | EV_ENABLE : EV_DELETE, 0, 0, tag(socket));
		entry.reading = read;
	}
	if (write != entry.writing) {
		EV_SET(&changes[static_cast<std::size_t>(count++)],
		       entry.descriptor.get(), EVFILT_WRITE,
		       write ? EV_ADD | EV_ENABLE : EV_DELETE, 0, 0, tag(socket));
		entry.writing = write;
	}
	if (count != 0)
		(void)::kevent(queue_.get(), changes.data(), count, nullptr, 0,
			       nullptr);
}

/* Reads what the descriptor has for the guest; `closed` when its peer is
 * gone. */
void GuestSockets::fill_locked(int socket, Entry &entry, bool closed) noexcept
{
	const bool was_empty = inbound_size(entry) == 0;
	bool news = false;
	try {
		if (entry.stream) {
			while (inbound_size(entry) < buffer_limit) {
				std::array<std::uint8_t, 16 * 1024> bytes;
				const auto want = std::min(bytes.size(),
					buffer_limit - inbound_size(entry));
				const ssize_t got = ::read(entry.descriptor.get(),
							   bytes.data(), want);
				if (got > 0) {
					if (entry.inbound_offset > 0 &&
					    entry.inbound_offset ==
						    entry.inbound.size()) {
						entry.inbound.clear();
						entry.inbound_offset = 0;
					}
					entry.inbound.insert(entry.inbound.end(),
						bytes.begin(), bytes.begin() + got);
					continue;
				}
				if (got < 0 && (errno == EAGAIN || errno == EINTR))
					break;
				/* The end of the host's stream, or its error:
				 * the guest socket's sending side ends. */
				entry.inbound_end = true;
				news = true;
				break;
			}
		} else {
			std::vector<std::uint8_t> datagram(datagram_size);
			while (entry.inbound_datagrams.size() < datagram_limit) {
				const ssize_t got = ::recv(entry.descriptor.get(),
							   datagram.data(),
							   datagram.size(), 0);
				if (got < 0) {
					if (errno != EAGAIN && errno != EINTR)
						entry.inbound_end = true;
					break;
				}
				entry.inbound_datagrams.emplace_back(
					datagram.begin(), datagram.begin() + got);
			}
			if (closed)
				entry.inbound_end = true;
		}
	} catch (...) {
	}
	if ((was_empty && inbound_size(entry) != 0) || news ||
	    (!entry.stream && !entry.inbound_datagrams.empty()))
		post(socket, DARWIN_UML_GSOCK_READABLE);
	if (!entry.stream && entry.inbound_end)
		post(socket, DARWIN_UML_GSOCK_HANGUP);
	watch_locked(socket, entry);
}

/* Writes what the guest sent to the descriptor. */
void GuestSockets::flush_locked(int socket, Entry &entry) noexcept
{
	const bool was_full = entry.outbound.size() - entry.outbound_offset >=
		buffer_limit;
	while (entry.outbound_offset < entry.outbound.size()) {
		const ssize_t wrote = ::write(entry.descriptor.get(),
			entry.outbound.data() + entry.outbound_offset,
			entry.outbound.size() - entry.outbound_offset);
		if (wrote > 0) {
			entry.outbound_offset += static_cast<std::size_t>(wrote);
			continue;
		}
		if (wrote < 0 && (errno == EAGAIN || errno == EINTR))
			break;
		/* The host's side is gone: the guest socket closes. */
		entry.outbound.clear();
		entry.outbound_offset = 0;
		entry.inbound_end = true;
		post(socket, DARWIN_UML_GSOCK_HANGUP);
		break;
	}
	if (entry.outbound_offset == entry.outbound.size()) {
		entry.outbound.clear();
		entry.outbound_offset = 0;
	}
	if (was_full && entry.outbound.size() - entry.outbound_offset <
				buffer_limit)
		post(socket, DARWIN_UML_GSOCK_WRITABLE);
	finish_locked(socket, entry);
}

/* Once all the guest sent is written, ends the descriptor's sending side
 * after the peer's end of stream, and closes it after the guest socket's. */
void GuestSockets::finish_locked(int socket, Entry &entry) noexcept
{
	if (entry.outbound.size() > entry.outbound_offset) {
		watch_locked(socket, entry);
		return;
	}
	if (entry.guest_ended && entry.stream && !entry.shut) {
		(void)::shutdown(entry.descriptor.get(), SHUT_WR);
		entry.shut = true;
	}
	if (entry.kernel_done) {
		erase_locked(socket);
		return;
	}
	watch_locked(socket, entry);
}

/* Closing the descriptor takes its kqueue filters with it. */
void GuestSockets::erase_locked(int socket) noexcept
{
	const auto found = table_.find(socket);
	if (found == table_.end())
		return;
	const bool swept = found->second->swept;
	table_.erase(found);
	if (swept) {
		--datagrams_;
		sweep_locked();
	}
}

/* Runs the once-a-second read of datagram sockets while any is open. */
void GuestSockets::sweep_locked() noexcept
{
	const bool sweep = datagrams_ != 0;
	if (sweep == sweeping_ || queue_.get() < 0)
		return;
	struct kevent timer{};
	EV_SET(&timer, sweep_event, EVFILT_TIMER, sweep ? EV_ADD | EV_ENABLE :
	       EV_DELETE, NOTE_SECONDS, 1, nullptr);
	if (::kevent(queue_.get(), &timer, 1, nullptr, 0, nullptr) == 0)
		sweeping_ = sweep;
}

long GuestSockets::read(int socket, void *buffer, std::size_t capacity) noexcept
{
	if (buffer == nullptr && capacity != 0)
		return -linux_errno::efault;
	const std::lock_guard lock{mutex_};
	const auto found = table_.find(socket);
	if (found == table_.end())
		return -linux_errno::econnreset;
	auto &entry = *found->second;
	if (entry.state != State::open)
		return -linux_errno::econnreset;
	long taken = 0;
	if (entry.stream) {
		const auto available = inbound_size(entry);
		if (available == 0)
			return entry.inbound_end ? 0 : -linux_errno::eagain;
		const auto count = std::min(available, capacity);
		std::memcpy(buffer, entry.inbound.data() + entry.inbound_offset,
			    count);
		entry.inbound_offset += count;
		if (entry.inbound_offset == entry.inbound.size()) {
			entry.inbound.clear();
			entry.inbound_offset = 0;
		}
		taken = static_cast<long>(count);
	} else {
		if (entry.inbound_datagrams.empty())
			return -linux_errno::eagain;
		auto &datagram = entry.inbound_datagrams.front();
		const auto count = std::min(datagram.size(), capacity);
		std::memcpy(buffer, datagram.data(), count);
		entry.inbound_datagrams.pop_front();
		taken = static_cast<long>(count);
	}
	watch_locked(socket, entry);
	return taken;
}

long GuestSockets::write(int socket, const void *buffer,
			 std::size_t length) noexcept
{
	if (buffer == nullptr && length != 0)
		return -linux_errno::efault;
	const std::lock_guard lock{mutex_};
	const auto found = table_.find(socket);
	if (found == table_.end())
		return -linux_errno::econnreset;
	auto &entry = *found->second;
	if (entry.state != State::open || (entry.inbound_end && !entry.stream))
		return -linux_errno::econnreset;
	if (!entry.stream) {
		const ssize_t sent = ::send(entry.descriptor.get(), buffer,
					    length, 0);
		if (sent >= 0)
			return static_cast<long>(length);
		if (errno == EAGAIN || errno == ENOBUFS) {
			/* A datagram the host cannot take now is dropped. */
			return static_cast<long>(length);
		}
		return darwin_failure();
	}
	const auto held = entry.outbound.size() - entry.outbound_offset;
	if (held >= buffer_limit)
		return -linux_errno::eagain;
	const auto count = std::min(length, buffer_limit - held);
	try {
		const auto *bytes = static_cast<const std::uint8_t *>(buffer);
		entry.outbound.insert(entry.outbound.end(), bytes, bytes + count);
	} catch (...) {
		return -linux_errno::enomem;
	}
	flush_locked(socket, entry);
	return static_cast<long>(count);
}

int GuestSockets::shutdown(int socket) noexcept
{
	const std::lock_guard lock{mutex_};
	const auto found = table_.find(socket);
	if (found == table_.end())
		return -linux_errno::enoent;
	auto &entry = *found->second;
	if (entry.state != State::open)
		return -linux_errno::enotconn;
	entry.guest_ended = true;
	finish_locked(socket, entry);
	return 0;
}

int GuestSockets::end(int socket, int error) noexcept
{
	const std::lock_guard lock{mutex_};
	const auto found = table_.find(socket);
	if (found == table_.end())
		return -linux_errno::enoent;
	auto &entry = *found->second;
	entry.kernel_done = true;
	entry.guest_ended = true;
	if (error != 0 || entry.abandoned) {
		/* The guest's socket broke: the host's side ends at once. */
		entry.result = error;
		erase_locked(socket);
		return 0;
	}
	finish_locked(socket, entry);
	return 0;
}

void GuestSockets::run() noexcept
{
	(void)::pthread_setname_np("uml-guest-sockets");
	std::array<struct kevent, 64> fired{};
	for (;;) {
		const int count = ::kevent(queue_.get(), nullptr, 0, fired.data(),
					   static_cast<int>(fired.size()), nullptr);
		if (count < 0) {
			if (errno == EINTR)
				continue;
			return;
		}
		for (int index = 0; index < count; ++index) {
			const auto &event = fired[static_cast<std::size_t>(index)];
			if (event.filter == EVFILT_USER)
				return;
			if (event.filter == EVFILT_TIMER) {
				const std::lock_guard lock{mutex_};
				for (auto &[socket, entry] : table_)
					if (!entry->stream &&
					    entry->state == State::open &&
					    !entry->inbound_end)
						fill_locked(socket, *entry, false);
				continue;
			}
			const auto socket = static_cast<int>(
				reinterpret_cast<intptr_t>(event.udata));
			const std::lock_guard lock{mutex_};
			const auto found = table_.find(socket);
			if (found == table_.end())
				continue;
			if (event.filter == EVFILT_READ)
				fill_locked(socket, *found->second,
					    (event.flags & EV_EOF) != 0 &&
						    event.data == 0);
			else if (event.filter == EVFILT_WRITE)
				flush_locked(socket, *found->second);
		}
	}
}

} // namespace uml::network
