// SPDX-License-Identifier: GPL-2.0-or-later
#include "unpacked_files.hpp"

#include "android_boot.hpp"
#include "platform/descriptor.hpp"
#include "platform/unpacked_keeper.hpp"

#include <CommonCrypto/CommonDigest.h>
#include <algorithm>
#include <array>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <map>
#include <mutex>
#include <pthread.h>
#include <optional>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <thread>
#include <unistd.h>
#include <utility>

namespace uml::android {

namespace {

using platform::UniqueDescriptor;

constexpr std::string_view digestsMagic{"umlunpd1"};
constexpr std::string_view indexMagic{"umlunpi1"};
constexpr std::string_view dataName{"data"};
constexpr std::string_view indexName{"index"};
constexpr std::string_view lockName{"lock"};
/* The guest's page allocator works with blocks of this size. */
constexpr std::uint64_t windowAlignment = 4U << 20U;
/* The index is written once the guest gives no more for a moment. */
constexpr std::chrono::seconds quiet{2};
constexpr auto disused = std::chrono::hours{24 * 7};

[[nodiscard]] std::optional<std::array<unsigned char, 32>> digestBytes(
	std::string_view text)
{
	std::array<unsigned char, 32> bytes{};
	if (text.size() != 2 * bytes.size())
		return std::nullopt;
	const auto digit = [](char value) -> int {
		if (value >= '0' && value <= '9')
			return value - '0';
		if (value >= 'a' && value <= 'f')
			return value - 'a' + 10;
		return -1;
	};
	for (std::size_t index = 0; index < bytes.size(); ++index) {
		const int high = digit(text[2 * index]);
		const int low = digit(text[2 * index + 1]);
		if (high < 0 || low < 0)
			return std::nullopt;
		bytes[index] = static_cast<unsigned char>(high * 16 + low);
	}
	return bytes;
}

/* What the release says its compressed files' pieces are. */
class Digests final {
public:
	Digests(const std::filesystem::path &path, std::string_view disk)
	{
		const auto expected = digestBytes(disk);
		const UniqueDescriptor file{open(path.c_str(),
			O_RDONLY | O_NOFOLLOW | O_CLOEXEC)};
		struct stat status{};
		if (!expected || file.get() < 0 || fstat(file.get(), &status) != 0 ||
		    !S_ISREG(status.st_mode) ||
		    status.st_size < static_cast<off_t>(sizeof(UnpackedDigestsHeader)))
			return;
		const auto size = static_cast<std::size_t>(status.st_size);
		void *const at = mmap(nullptr, size, PROT_READ, MAP_PRIVATE,
				      file.get(), 0);
		if (at == MAP_FAILED)
			return;
		bytes_ = {static_cast<const std::byte *>(at), size};
		UnpackedDigestsHeader header{};
		std::memcpy(&header, at, sizeof(header));
		if (std::string_view{header.magic, sizeof(header.magic)} !=
			    digestsMagic ||
		    header.piece != unpackedPiece ||
		    !std::equal(expected->begin(), expected->end(), header.disk) ||
		    size != sizeof(header) +
				    std::uint64_t{header.files} *
					    sizeof(UnpackedDigestsFile) +
				    std::uint64_t{header.pieces} * unpackedDigestBytes)
			return;
		files_ = {reinterpret_cast<const UnpackedDigestsFile *>(
				  bytes_.data() + sizeof(header)),
			  header.files};
		pieces_ = header.pieces;
		digests_ = reinterpret_cast<const unsigned char *>(
			files_.data() + files_.size());
	}
	~Digests()
	{
		if (!bytes_.empty())
			(void)munmap(const_cast<std::byte *>(bytes_.data()),
				     bytes_.size());
	}
	Digests(const Digests &) = delete;
	Digests &operator=(const Digests &) = delete;

	[[nodiscard]] bool usable() const noexcept { return digests_ != nullptr; }

	/* Whether `data` is the piece the release has there. */
	[[nodiscard]] bool match(std::uint64_t position, std::uint32_t chunk,
				 std::span<const std::byte> data) const noexcept
	{
		const auto file = std::lower_bound(files_.begin(), files_.end(),
			position, [](const auto &entry, std::uint64_t value) {
				return entry.position < value;
			});
		if (file == files_.end() || file->position != position)
			return false;
		const auto offset = std::uint64_t{chunk} * unpackedPiece;
		if (offset >= file->size ||
		    data.size() != std::min<std::uint64_t>(unpackedPiece,
							   file->size - offset) ||
		    std::uint64_t{file->first} + chunk >= pieces_)
			return false;
		std::array<unsigned char, CC_SHA256_DIGEST_LENGTH> digest{};
		CC_SHA256(data.data(), static_cast<CC_LONG>(data.size()),
			  digest.data());
		return std::memcmp(digest.data(),
				   digests_ + (std::size_t{file->first} + chunk) *
					   unpackedDigestBytes,
				   unpackedDigestBytes) == 0;
	}

private:
	std::span<const std::byte> bytes_;
	std::span<const UnpackedDigestsFile> files_;
	std::uint32_t pieces_{};
	const unsigned char *digests_{};
};

[[nodiscard]] bool transferred(int descriptor, const void *bytes,
			       std::size_t size, off_t offset)
{
	const auto *const from = static_cast<const std::byte *>(bytes);
	std::size_t done = 0;
	while (done < size) {
		const auto count = pwrite(descriptor, from + done, size - done,
					  offset + static_cast<off_t>(done));
		if (count < 0 && errno == EINTR)
			continue;
		if (count <= 0)
			return false;
		done += static_cast<std::size_t>(count);
	}
	return true;
}

using Key = std::pair<std::uint64_t, std::uint32_t>;
using Slots = std::map<Key, std::uint32_t>;

/* The index of `folder`, whose every slot lies in the data; nothing for one the
 * host did not write whole. */
[[nodiscard]] std::optional<Slots> readIndex(const std::filesystem::path &folder)
{
	struct stat data{};
	struct stat status{};
	const UniqueDescriptor file{open((folder / indexName).c_str(),
		O_RDONLY | O_NOFOLLOW | O_CLOEXEC)};
	UnpackedIndexHeader header{};
	if (file.get() < 0 || fstat(file.get(), &status) != 0 ||
	    lstat((folder / dataName).c_str(), &data) != 0 ||
	    !S_ISREG(data.st_mode) ||
	    pread(file.get(), &header, sizeof(header), 0) != sizeof(header) ||
	    std::string_view{header.magic, sizeof(header.magic)} != indexMagic)
		return std::nullopt;
	const auto slots = static_cast<std::uint64_t>(data.st_size) / unpackedPiece;
	const auto size = std::size_t{header.entries} * sizeof(UnpackedIndexEntry);
	if (header.entries > slots ||
	    static_cast<std::uint64_t>(status.st_size) != sizeof(header) + size)
		return std::nullopt;
	std::vector<UnpackedIndexEntry> entries(header.entries);
	if (pread(file.get(), entries.data(), size, sizeof(header)) !=
	    static_cast<ssize_t>(size))
		return std::nullopt;
	Slots found;
	std::vector<bool> taken(slots);
	for (const auto &entry : entries) {
		if (entry.slot >= slots || taken[entry.slot])
			return std::nullopt;
		taken[entry.slot] = true;
		const Key key{entry.position, entry.chunk};
		if (!found.empty() && found.rbegin()->first >= key)
			return std::nullopt;
		found.emplace_hint(found.end(), key, entry.slot);
	}
	return found;
}

/* The folders of other releases that nobody uses. */
void removeOthers(const std::filesystem::path &folder,
		  const std::filesystem::path &own, bool all)
{
	std::error_code error;
	for (const auto &entry : std::filesystem::directory_iterator{folder, error}) {
		if (entry.path().filename() == own.filename() ||
		    !entry.is_directory(error) || entry.is_symlink(error))
			continue;
		const UniqueDescriptor lock{open((entry.path() / lockName).c_str(),
			O_RDWR | O_NOFOLLOW | O_CLOEXEC)};
		struct stat status{};
		/* A start touches the lock. What has none is no folder of ours. */
		if (lock.get() < 0 || fstat(lock.get(), &status) != 0 ||
		    flock(lock.get(), LOCK_EX | LOCK_NB) != 0)
			continue;
		const auto age = std::chrono::system_clock::now() -
			std::chrono::system_clock::from_time_t(status.st_mtime);
		if (all || age > disused)
			std::filesystem::remove_all(entry.path(), error);
	}
}

/* The guest's offers come through a function without a context. */
std::mutex keeperMutex;
UnpackedFiles *keeper{};

bool offered(std::uint64_t position, std::uint32_t chunk,
	     std::span<const std::byte> data) noexcept
{
	const int saved = errno;
	bool kept = false;
	try {
		const std::lock_guard lock{keeperMutex};
		kept = keeper != nullptr && keeper->keep(position, chunk, data);
	} catch (...) {
	}
	errno = saved;
	return kept;
}

} // namespace

struct UnpackedFiles::State {
	explicit State(const UnpackedRequest &given)
		: request{given}, digests{given.digests, given.systemKey}
	{
	}

	/* Writes what was added, data first, so that the index never names a piece
	 * that is not there. */
	void write(std::unique_lock<std::mutex> &lock)
	{
		if (data.get() < 0)
			return;
		lock.unlock();
		const std::lock_guard alone{writing};
		lock.lock();
		if (!added)
			return;
		const auto slots = kept;
		added = false;
		lock.unlock();
		std::vector<UnpackedIndexEntry> entries;
		entries.reserve(slots.size());
		for (const auto &[key, slot] : slots)
			entries.push_back({key.first, key.second, slot});
		UnpackedIndexHeader header{};
		std::ranges::copy(indexMagic, header.magic);
		header.entries = static_cast<std::uint32_t>(entries.size());
		const auto path = folder / indexName;
		const auto fresh = folder / "index.new";
		(void)unlink(fresh.c_str());
		bool done = fcntl(data.get(), F_BARRIERFSYNC) == 0 ||
			fsync(data.get()) == 0;
		{
			const UniqueDescriptor file{open(fresh.c_str(),
				O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
				S_IRUSR | S_IWUSR)};
			done = done && file.get() >= 0 &&
				transferred(file.get(), &header, sizeof(header), 0) &&
				transferred(file.get(), entries.data(),
					    entries.size() * sizeof(entries[0]),
					    sizeof(header));
		}
		if (!done || rename(fresh.c_str(), path.c_str()) != 0)
			(void)unlink(fresh.c_str());
		lock.lock();
	}

	void run()
	{
		std::unique_lock lock{mutex};
		for (;;) {
			condition.wait(lock, [this] { return ending || added; });
			while (!ending && condition.wait_until(lock, last + quiet) !=
						  std::cv_status::timeout) {
			}
			if (!ending && std::chrono::steady_clock::now() < last + quiet)
				continue;
			write(lock);
			if (ending)
				return;
		}
	}

	const UnpackedRequest request;
	const Digests digests;
	std::filesystem::path folder;
	/* Held for as long as this guest may add. */
	UniqueDescriptor owner;
	UniqueDescriptor data;
	std::uint64_t window{};

	/* Taken before `mutex`, by who writes the index. */
	std::mutex writing;
	mutable std::mutex mutex;
	std::condition_variable condition;
	Slots kept;
	std::uint32_t next{};
	std::array<std::byte, unpackedPiece> piece{};
	std::chrono::steady_clock::time_point last;
	bool added{};
	bool ending{};
	bool refused{};
	std::thread thread;
};

UnpackedFiles::UnpackedFiles(const UnpackedRequest &request)
	: state_(std::make_unique<State>(request))
{
	auto &state = *state_;
	if (!state.digests.usable() || !request.folder.is_absolute())
		return;
	std::error_code error;
	const auto folder = request.folder / request.systemKey.substr(0, 16);
	std::filesystem::create_directories(folder, error);
	if (error || std::filesystem::is_symlink(folder, error))
		return;
	(void)chmod(folder.c_str(), S_IRWXU);
	UniqueDescriptor owner{open((folder / lockName).c_str(),
		O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)};
	if (owner.get() < 0)
		return;
	(void)futimes(owner.get(), nullptr);
	const bool alone = flock(owner.get(), LOCK_EX | LOCK_NB) == 0;
	state.folder = folder;
	auto kept = readIndex(folder);
	if (alone && (!kept || kept->size() * unpackedPiece >= request.limit)) {
		/* Not cut short, but made anew: a guest may still use the old. */
		(void)unlink((folder / indexName).c_str());
		(void)unlink((folder / dataName).c_str());
		kept.emplace();
	}
	if (kept)
		state.kept = std::move(*kept);
	for (const auto &[key, slot] : state.kept)
		state.next = std::max(state.next, slot + 1);
	state.window = std::uint64_t{state.next} * unpackedPiece;
	if (!alone)
		return;
	removeOthers(request.folder, folder, request.onlyRelease);
	state.data = UniqueDescriptor{open((folder / dataName).c_str(),
		O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)};
	if (state.data.get() < 0)
		return;
	state.owner = std::move(owner);
	state.thread = std::thread{[&state] {
		(void)pthread_setname_np("uml-unpacked");
		try {
			state.run();
		} catch (const std::exception &problem) {
			std::fprintf(stderr, "Android: unpacked files are not "
				     "written: %s\n", problem.what());
		}
	}};
	const std::lock_guard lock{keeperMutex};
	keeper = this;
	platform::unpacked_keeper.store(&offered, std::memory_order_release);
}

UnpackedFiles::~UnpackedFiles()
{
	{
		const std::lock_guard lock{keeperMutex};
		if (keeper == this) {
			platform::unpacked_keeper.store(nullptr,
							std::memory_order_release);
			keeper = nullptr;
		}
	}
	if (!state_->thread.joinable())
		return;
	{
		const std::lock_guard lock{state_->mutex};
		state_->ending = true;
	}
	state_->condition.notify_all();
	state_->thread.join();
}

std::vector<std::string> UnpackedFiles::launchArguments() const
{
	if (state_->folder.empty())
		return {};
	const auto room = (state_->window + windowAlignment - 1) /
		windowAlignment * windowAlignment;
	return {"unpacked_window=" + std::to_string(room) + "," +
		state_->folder.string()};
}

std::filesystem::path UnpackedFiles::piecesFile() const
{
	return state_->window == 0 ? std::filesystem::path{}
				   : state_->folder / dataName;
}

bool UnpackedFiles::keep(std::uint64_t position, std::uint32_t chunk,
			 std::span<const std::byte> data)
{
	auto &state = *state_;
	const std::lock_guard lock{state.mutex};
	if (state.data.get() < 0 || data.size() > unpackedPiece || state.refused)
		return false;
	const Key key{position, chunk};
	if (state.kept.contains(key))
		return true;
	struct statfs volume{};
	if ((state.kept.size() + 1) * unpackedPiece > state.request.limit ||
	    fstatfs(state.data.get(), &volume) != 0 ||
	    volume.f_bavail * volume.f_bsize < state.request.reserve)
		return false;
	/* The guest could still change its own copy after the check. */
	std::ranges::copy(data, state.piece.begin());
	std::fill(state.piece.begin() + static_cast<std::ptrdiff_t>(data.size()),
		  state.piece.end(), std::byte{});
	if (!state.digests.match(position, chunk,
				 std::span{state.piece}.first(data.size())))
		return false;
	if (!transferred(state.data.get(), state.piece.data(), unpackedPiece,
			 static_cast<off_t>(state.next) * unpackedPiece)) {
		state.refused = true;
		return false;
	}
	state.kept.emplace(key, state.next++);
	state.added = true;
	state.last = std::chrono::steady_clock::now();
	state.condition.notify_all();
	return true;
}

std::size_t UnpackedFiles::pieces() const
{
	const std::lock_guard lock{state_->mutex};
	return state_->kept.size();
}

void UnpackedFiles::save()
{
	std::unique_lock lock{state_->mutex};
	state_->write(lock);
}

UnpackedRequest unpackedRequest(const Storage &storage,
				std::filesystem::path folder)
{
	return {.folder = std::move(folder),
		.systemKey = storage.layout().systemDiskSha256,
		.digests = storage.release() / releaseUnpackedDigests};
}

} // namespace uml::android
