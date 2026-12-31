// SPDX-License-Identifier: GPL-2.0-or-later
#include "boot_readahead.hpp"

#include "android_boot.hpp"
#include "readahead_list.hpp"

#include "platform/descriptor.hpp"
#include "platform/read_observer.hpp"

#include <CommonCrypto/CommonDigest.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <pthread.h>
#include <sys/mman.h>
#include <sys/param.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cerrno>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <exception>
#include <map>
#include <mutex>
#include <optional>
#include <thread>
#include <utility>
#include <vector>

namespace uml::android {
namespace {

using Clock = std::chrono::steady_clock;
using platform::UniqueDescriptor;

/* A list the host wrote is far smaller. */
constexpr off_t listBytes = 16 << 20;

/*
 * The recording under way. It is never destroyed: a thread that took the
 * observer before it was taken back may still report.
 */
class Recorder final {
public:
	void begin(const ReadaheadRequest &request, Clock::time_point start)
	{
		const std::lock_guard lock{mutex_};
		used_ = {.systemKey = request.systemKey,
			 .codeKey = request.code.key};
		files_.clear();
		start_ = start;
		total_ = 0;
		totalLimit_ = request.totalLimit / readaheadPage;
		fileLimit_ = request.fileLimit / readaheadPage;
		disk_.reset();
		struct stat status{};
		if (stat(request.systemDisk.c_str(), &status) == 0)
			disk_ = Identity{status.st_dev, status.st_ino};
		/* As the system spells it, which is how it names the files. */
		folder_.clear();
		const UniqueDescriptor folder{open(request.dataFolder.c_str(),
			O_RDONLY | O_DIRECTORY | O_CLOEXEC)};
		std::array<char, MAXPATHLEN> path{};
		if (folder.get() >= 0 &&
		    fcntl(folder.get(), F_GETPATH, path.data()) == 0)
			folder_ = std::string{path.data()} + '/';
		active_ = true;
	}

	void end() noexcept
	{
		const std::lock_guard lock{mutex_};
		active_ = false;
	}

	[[nodiscard]] ReadaheadList used() const
	{
		const std::lock_guard lock{mutex_};
		return used_;
	}

	void disk(int descriptor, std::uint64_t offset, std::size_t length)
	{
		struct stat status{};
		if (fstat(descriptor, &status) != 0)
			return;
		const std::lock_guard lock{mutex_};
		if (active_ && disk_ == Identity{status.st_dev, status.st_ino})
			count(used_.system.addRange(offset, length, phase()));
	}

	/* Adds the pages of `code` that were run by now, as far as the system
	 * says: macOS and the Simulator mark each page as it is first run, an
	 * iPhone about one in eight. */
	void code(const CodeFile &code)
	{
		std::vector<char> resident(
			(code.size + readaheadPage - 1) / readaheadPage);
		if (resident.empty() ||
		    mincore(const_cast<std::byte *>(code.begin), code.size,
			    resident.data()) != 0)
			return;
		PageSet known;
		{
			const std::lock_guard lock{mutex_};
			known = used_.code;
		}
		std::vector<std::uint32_t> run;
		for (std::uint32_t page = 0; page < resident.size(); ++page) {
			integer_t disposition = 0;
			integer_t references = 0;
			if ((resident[page] & MINCORE_INCORE) != 0 &&
			    !known.pages().contains(page) &&
			    vm_map_page_query(
				    mach_task_self(),
				    reinterpret_cast<vm_offset_t>(
					    code.begin + page * readaheadPage),
				    &disposition, &references) == KERN_SUCCESS &&
			    (disposition & VM_PAGE_QUERY_PAGE_CS_VALIDATED) != 0)
				run.push_back(page);
		}
		const std::lock_guard lock{mutex_};
		/* All the code of the start comes first: it is what every process
		 * waits for. */
		const auto phase = known.empty() ? std::uint8_t{} : this->phase();
		for (const auto page : run)
			used_.code.add(page, phase);
	}

	void file(int descriptor, std::uint64_t offset, std::size_t length)
	{
		struct stat status{};
		if (fstat(descriptor, &status) != 0)
			return;
		const Identity identity{status.st_dev, status.st_ino};
		const std::lock_guard lock{mutex_};
		if (!active_ || folder_.empty())
			return;
		auto known = files_.find(identity);
		if (known == files_.end()) {
			/* The name the file has now. A shared folder's files are not
			 * in the data folder. */
			std::array<char, MAXPATHLEN> path{};
			PageSet *pages = nullptr;
			if (fcntl(descriptor, F_GETPATH, path.data()) == 0 &&
			    std::string_view{path.data()}.starts_with(folder_))
				pages = &used_.files[path.data() + folder_.size()];
			known = files_.emplace(identity, pages).first;
		}
		auto *&pages = known->second;
		if (pages == nullptr)
			return;
		count(pages->addRange(offset, length, phase()));
		if (pages->size() <= fileLimit_)
			return;
		total_ -= pages->size();
		pages->clear();
		pages = nullptr;
	}

private:
	using Identity = std::pair<dev_t, ino_t>;

	[[nodiscard]] std::uint8_t phase() const noexcept
	{
		return readaheadPhase(std::chrono::duration<double>(
					      Clock::now() - start_)
					      .count());
	}

	/* What comes first in a start is what it waits for: a recording that is
	 * full keeps that. */
	void count(std::size_t pages) noexcept
	{
		total_ += pages;
		if (total_ >= totalLimit_)
			active_ = false;
	}

	mutable std::mutex mutex_;
	bool active_{};
	Clock::time_point start_;
	std::size_t total_{};
	std::size_t totalLimit_{};
	std::size_t fileLimit_{};
	std::optional<Identity> disk_;
	std::string folder_;
	/* The pages of each file that was read, or null for one the list leaves
	 * out. */
	std::map<Identity, PageSet *> files_;
	ReadaheadList used_;
};

Recorder &recorder()
{
	static auto *const instance = new Recorder;
	return *instance;
}

void observeDisk(int descriptor, std::uint64_t offset,
		 std::size_t length) noexcept
{
	const int saved = errno;
	try {
		recorder().disk(descriptor, offset, length);
	} catch (...) {
	}
	errno = saved;
}

void observeFile(int descriptor, std::uint64_t offset,
		 std::size_t length) noexcept
{
	const int saved = errno;
	try {
		recorder().file(descriptor, offset, length);
	} catch (...) {
	}
	errno = saved;
}

constexpr platform::ReadObserver observer{&observeDisk, &observeFile};

std::optional<ReadaheadList> readList(const std::filesystem::path &path)
{
	if (path.empty())
		return std::nullopt;
	const UniqueDescriptor file{
		open(path.c_str(), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)};
	struct stat status{};
	if (file.get() < 0 || fstat(file.get(), &status) != 0 ||
	    !S_ISREG(status.st_mode) || status.st_size > listBytes)
		return std::nullopt;
	std::string text(static_cast<std::size_t>(status.st_size), '\0');
	std::size_t done = 0;
	while (done < text.size()) {
		const auto count = pread(file.get(), text.data() + done,
					 text.size() - done,
					 static_cast<off_t>(done));
		if (count < 0 && errno == EINTR)
			continue;
		if (count <= 0)
			return std::nullopt;
		done += static_cast<std::size_t>(count);
	}
	return ReadaheadList::parse(text);
}

/* Replaces the list in one step. It is no loss when the device stops before
 * it is on the storage, so nothing waits for that. */
bool writeList(const std::filesystem::path &path, const std::string &text)
{
	auto temporary = path;
	temporary += ".new";
	{
		(void)unlink(temporary.c_str());
		const UniqueDescriptor file{open(temporary.c_str(),
			O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
			S_IRUSR | S_IWUSR)};
		if (file.get() < 0)
			return false;
		std::size_t done = 0;
		while (done < text.size()) {
			const auto count = write(file.get(), text.data() + done,
						 text.size() - done);
			if (count < 0 && errno == EINTR)
				continue;
			if (count <= 0) {
				(void)unlink(temporary.c_str());
				return false;
			}
			done += static_cast<std::size_t>(count);
		}
	}
	if (rename(temporary.c_str(), path.c_str()) == 0)
		return true;
	(void)unlink(temporary.c_str());
	return false;
}

} // namespace

std::uint64_t ReadaheadRequest::readaheadTotalLimit() noexcept
{
	std::uint64_t memory = 0;
	std::size_t size = sizeof(memory);
	if (sysctlbyname("hw.memsize", &memory, &size, nullptr, 0) != 0)
		memory = std::uint64_t{4} << 30U;
	return memory / 8;
}

CodeFile aheadOfTimeCode()
{
	const auto *const begin = static_cast<const std::byte *>(
		dlsym(RTLD_DEFAULT, "uml_aot_blob"));
	const auto *const end = static_cast<const std::byte *>(
		dlsym(RTLD_DEFAULT, "uml_aot_blob_end"));
	Dl_info image{};
	/* The header names the release the code was made from. */
	constexpr std::size_t header = 256;
	if (begin == nullptr || end == nullptr || end < begin + header ||
	    dladdr(begin, &image) == 0 || image.dli_fname == nullptr ||
	    reinterpret_cast<std::uintptr_t>(begin) % readaheadPage != 0)
		return {};
	/* The code is in the image's first segment, which starts with the file. */
	const auto offset = static_cast<std::uint64_t>(
		begin - static_cast<const std::byte *>(image.dli_fbase));
	const UniqueDescriptor file{open(image.dli_fname, O_RDONLY | O_CLOEXEC)};
	std::array<std::byte, header> there{};
	if (file.get() < 0 ||
	    pread(file.get(), there.data(), there.size(),
		  static_cast<off_t>(offset)) !=
		    static_cast<ssize_t>(there.size()) ||
	    std::memcmp(there.data(), begin, there.size()) != 0)
		return {};
	std::array<unsigned char, CC_SHA256_DIGEST_LENGTH> digest{};
	CC_SHA256(there.data(), static_cast<CC_LONG>(there.size()),
		  digest.data());
	std::string key = std::to_string(end - begin) + '-';
	for (const auto byte : digest) {
		constexpr std::string_view digits{"0123456789abcdef"};
		key += digits[byte >> 4U];
		key += digits[byte & 15U];
	}
	return {.begin = begin,
		.size = static_cast<std::size_t>(end - begin),
		.file = image.dli_fname,
		.offset = offset,
		.key = std::move(key)};
}

ReadaheadRequest readaheadRequest(const Storage &storage,
				  const std::filesystem::path &identity)
{
	auto list = identity;
	if (!list.empty())
		list += readaheadFileSuffix;
	return {.systemDisk = storage.systemDisk(),
		.systemKey = storage.layout().systemDiskSha256,
		.dataFolder = storage.folders().data,
		.list = std::move(list),
		.releaseList = storage.release() / releaseReadaheadList,
		.code = aheadOfTimeCode()};
}

struct BootReadahead::State {
	explicit State(ReadaheadRequest value) : request(std::move(value)) {}

	void run()
	{
		(void)pthread_setname_np("uml-readahead");
		if (request.prefetch)
			readAhead();
		if (!request.record)
			return;
		if (waitUntil(request.firstSave)) {
			save();
			(void)waitUntil(request.lastSave);
		}
		save();
		recorder().end();
	}

	/* The installation's list. Where it has none of this release's system
	 * disk, the release's own stands in; the code is always both. */
	[[nodiscard]] ReadaheadList list() const
	{
		auto list = readList(request.list).value_or(ReadaheadList{});
		auto released = readList(request.releaseList)
					.value_or(ReadaheadList{});
		if (list.systemKey != request.systemKey || list.system.empty())
			list.system = released.systemKey == request.systemKey
				? std::move(released.system)
				: PageSet{};
		if (list.codeKey != request.code.key)
			list.code.clear();
		/* An iPhone marks only some of the code pages that ran
		 * (Recorder::code), so a recording made there is short of most.
		 * Starts of one release run nearly the same code. */
		if (released.codeKey == request.code.key)
			for (const auto &[page, phase] : released.code.pages())
				list.code.add(page, phase);
		return list;
	}

	void readAhead()
	{
		const auto pages = list();
		const auto plan = readaheadPlan(pages, request.totalLimit);
		const UniqueDescriptor system{
			open(request.systemDisk.c_str(), O_RDONLY | O_CLOEXEC)};
		const UniqueDescriptor code{
			request.code.file.empty()
				? -1
				: open(request.code.file.c_str(),
				       O_RDONLY | O_CLOEXEC)};
		const UniqueDescriptor folder{open(request.dataFolder.c_str(),
			O_RDONLY | O_DIRECTORY | O_CLOEXEC)};
		UniqueDescriptor file;
		const std::string *path = nullptr;
		Progress asked;
		for (const auto &span : plan) {
			{
				const std::lock_guard lock{mutex};
				if (ending)
					return;
			}
			auto offset = span.offset;
			int descriptor = -1;
			switch (span.source) {
			case ReadaheadSpan::Source::system:
				descriptor = system.get();
				break;
			case ReadaheadSpan::Source::code:
				descriptor = code.get();
				offset += request.code.offset;
				break;
			case ReadaheadSpan::Source::file:
				if (path != span.path) {
					path = span.path;
					file = UniqueDescriptor{openat(
						folder.get(), path->c_str(),
						O_RDONLY | O_NOFOLLOW |
							O_NONBLOCK | O_CLOEXEC)};
				}
				descriptor = file.get();
				break;
			}
			/* The host reads it into its file cache, with no copy and
			 * without waiting for all of it. A file that is gone was
			 * the last start's. */
			radvisory advisory{
				.ra_offset = static_cast<off_t>(offset),
				.ra_count = static_cast<int>(span.length)};
			if (descriptor < 0 ||
			    fcntl(descriptor, F_RDADVISE, &advisory) != 0)
				continue;
			asked.bytes += span.length;
			++asked.requests;
		}
		std::printf("Android: read ahead %.0f MiB in %zu requests by "
			    "%.2f s\n",
			    static_cast<double>(asked.bytes) / 1048576.0,
			    asked.requests,
			    std::chrono::duration<double>(Clock::now() - start)
				    .count());
		const std::lock_guard lock{mutex};
		made.bytes = asked.bytes;
		made.requests = asked.requests;
		made.finished = true;
	}

	/* False when the start ended before `time`. */
	[[nodiscard]] bool waitUntil(std::chrono::milliseconds time)
	{
		std::unique_lock lock{mutex};
		return !condition.wait_until(lock, start + time,
					     [this] { return ending; });
	}

	void save()
	{
		if (Clock::now() - start < request.firstSave ||
		    (request.unfinished && request.unfinished()))
			return;
		recorder().code(request.code);
		if (!writeList(request.list, recorder().used().text()))
			return;
		const std::lock_guard lock{mutex};
		++made.saves;
	}

	const ReadaheadRequest request;
	const Clock::time_point start{Clock::now()};

	mutable std::mutex mutex;
	std::condition_variable condition;
	bool ending{};
	Progress made;
	std::thread thread;
};

BootReadahead::BootReadahead(ReadaheadRequest request)
	: state_(std::make_unique<State>(std::move(request)))
{
	if (state_->request.record) {
		recorder().begin(state_->request, state_->start);
		platform::read_observer.store(&observer, std::memory_order_release);
	}
	state_->thread = std::thread{[state = state_.get()] {
		try {
			state->run();
		} catch (const std::exception &error) {
			std::fprintf(stderr, "Android: nothing more is read "
				     "ahead or recorded: %s\n", error.what());
		}
	}};
}

BootReadahead::~BootReadahead()
{
	{
		const std::lock_guard lock{state_->mutex};
		state_->ending = true;
	}
	state_->condition.notify_all();
	state_->thread.join();
	platform::read_observer.store(nullptr, std::memory_order_release);
	recorder().end();
}

BootReadahead::Progress BootReadahead::progress() const
{
	const std::lock_guard lock{state_->mutex};
	return state_->made;
}

} // namespace uml::android
