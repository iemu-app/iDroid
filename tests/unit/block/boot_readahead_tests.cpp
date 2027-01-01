// SPDX-License-Identifier: GPL-2.0-or-later

/* What a guest's start uses of the host's files, recorded and read ahead: the
 * list's text, which refuses anything the host did not write, the order and the
 * bounds of a plan, and starts over a disk, a data folder and code made here:
 * what is recorded and what is left out, each half without the other, the
 * limits, when a release's list stands in, and that what was read ahead stays. */

#include "boot_readahead.hpp"
#include "platform/read_observer.hpp"
#include "readahead_list.hpp"
#include "require.hpp"
#include "scratch_directory.hpp"

#include <fcntl.h>
#include <sys/stat.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach/mach.h>
#include <sys/mman.h>
#include <unistd.h>

#include <chrono>
#include <cstdint>
#include <cstdio>
#include <exception>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

namespace {

namespace android = uml::android;
namespace fs = std::filesystem;
using namespace std::chrono_literals;
using android::PageSet;
using android::readaheadPage;
using android::ReadaheadList;
using android::ReadaheadSpan;
using uml::testing::require;

ReadaheadList sample()
{
	ReadaheadList list{.systemKey = "disk", .codeKey = "code"};
	list.system.addRange(0, 3 * readaheadPage, 0);
	list.system.addRange(100 * readaheadPage, 1, 3);
	list.code.addRange(7 * readaheadPage + 5, readaheadPage, 1);
	list.files["app/a b/base.apk"].addRange(0, 10, 2);
	return list;
}

void testText()
{
	const auto text = sample().text();
	const auto read = ReadaheadList::parse(text);
	require(read.has_value(), "the host's own list was refused");
	require(read->text() == text, "a list did not survive its text");
	require(read->system.size() == 4 && read->code.size() == 2 &&
			read->files.at("app/a b/base.apk").size() == 1,
		"a list lost pages");
	require(ReadaheadList::parse(ReadaheadList{}.text()).has_value(),
		"an empty list was refused");
	/* Cut short at every place, and what no host wrote. */
	for (std::size_t length = 0; length < text.size(); ++length)
		require(!ReadaheadList::parse(
				std::string_view{text}.substr(0, length)),
			"a list that was cut short was read");
	const std::string head = "uml-readahead 1\nsystem d\ncode c\n";
	for (const std::string_view line :
	     {"s 0 1", "s 0 1 0", "s 28 1 1", "s 0 -1 1", "s 0 67108863 2",
	      "s 0 1 1 x", "x 0 1 1", "f 0 1 1", "f 0 1 1 ",
	      "f 0 1 1 /etc/passwd", "f 0 1 1 a/../../b", "f 0 1 1 a//b",
	      "s 0 0 1048576\ns 0 1048576 1", "s", ""})
		require(!ReadaheadList::parse(head + std::string{line} + "\nend\n"),
			"a line that is not a list's was read");
	require(ReadaheadList::parse(head + "f 0 1 1 a/b\nend\n").has_value(),
		"a plain line was refused");
	require(!ReadaheadList::parse(head + "end\nmore\n"),
		"text after the end was read");
	/* A name the text cannot hold is left out. */
	auto odd = sample();
	odd.files["a\nb"].addRange(0, 1, 0);
	require(odd.text() == text, "a name with a line end was written");
}

void testPhases()
{
	using android::readaheadPhase;
	require(readaheadPhase(-1) == 0 && readaheadPhase(0) == 0 &&
			readaheadPhase(0.05) == 0 && readaheadPhase(0.15) == 1 &&
			readaheadPhase(1.95) == 19 && readaheadPhase(2) == 20 &&
			readaheadPhase(3.9) == 23 && readaheadPhase(4) == 24 &&
			readaheadPhase(8) == 25 && readaheadPhase(16) == 26 &&
			readaheadPhase(32) == 27 && readaheadPhase(1e6) == 27,
		"a moment is in the wrong phase");
	static_assert(android::readaheadPhases == 28);
	int last = 0;
	for (int step = 0; step < 4000; ++step) {
		const int phase = readaheadPhase(step / 100.0);
		require(phase == last || phase == last + 1, "a phase is missing");
		last = phase;
	}
}

void testPlan()
{
	ReadaheadList list{.systemKey = "disk", .codeKey = "code"};
	list.system.addRange(10 * readaheadPage, readaheadPage, 1);
	list.system.addRange(13 * readaheadPage, readaheadPage, 1);
	list.system.addRange(12 * readaheadPage, readaheadPage, 4);
	list.system.addRange(40 * readaheadPage, 130 * readaheadPage, 0);
	require(list.system.addRange(9 * readaheadPage, 2 * readaheadPage, 5) == 1,
		"a page counts twice");
	list.code.addRange(0, readaheadPage, 1);
	list.files["b"].addRange(0, 1, 0);
	const auto plan = android::readaheadPlan(list, 1U << 30U);
	using Source = ReadaheadSpan::Source;
	require(plan.size() == 7, "a plan has the wrong requests");
	require(plan[0].source == Source::system &&
			plan[0].offset == 40 * readaheadPage &&
			plan[0].length == 64 * readaheadPage &&
			plan[2].length == 2 * readaheadPage,
		"a long run is not split");
	require(plan[3].source == Source::file && *plan[3].path == "b",
		"a file is not in its phase");
	require(plan[4].source == Source::code &&
			plan[5].offset == 10 * readaheadPage &&
			plan[5].length == 4 * readaheadPage,
		"a gap is not joined");
	require(plan[6].offset == 9 * readaheadPage &&
			plan[6].length == readaheadPage,
		"a page is asked for twice");
	require(android::readaheadPlan(list, 65 * readaheadPage).size() == 1,
		"a plan is larger than its budget");
	require(android::readaheadPlan({}, 1U << 30U).empty(),
		"nothing makes a plan");
}

void writeFile(const fs::path &path, std::size_t bytes)
{
	fs::create_directories(path.parent_path());
	std::ofstream file(path, std::ios::binary | std::ios::trunc);
	file << std::string(bytes, 'x');
}

std::string readFile(const fs::path &path)
{
	std::ifstream file(path, std::ios::binary);
	return {std::istreambuf_iterator<char>{file}, {}};
}

/* Reads and reports as the kernel's disk and the shared directories do. */
void guestReads(const fs::path &path, std::uint64_t offset, std::size_t length,
		bool disk)
{
	std::string buffer(length, '\0');
	const int descriptor = open(path.c_str(), O_RDONLY | O_CLOEXEC);
	require(descriptor >= 0, "a test file cannot be opened");
	const auto count = pread(descriptor, buffer.data(), length,
				 static_cast<off_t>(offset));
	if (disk)
		uml::platform::observe_disk_read(descriptor, offset, count);
	else
		uml::platform::observe_file_read(descriptor, offset, count);
	close(descriptor);
}

/* Waits until `start` has written its list so often and is done asking. */
android::BootReadahead::Progress waitFor(const android::BootReadahead &start,
					 unsigned saves, bool asks = true)
{
	for (int attempt = 0; attempt < 500; ++attempt) {
		const auto progress = start.progress();
		if (progress.saves >= saves && progress.finished == asks)
			return progress;
		std::this_thread::sleep_for(10ms);
	}
	throw std::runtime_error("a start did not do what it was asked to");
}

/* A disk, a data folder and a shared one, and the start that uses them. */
struct Guest {
	Guest()
	{
		writeFile(disk, 40 * readaheadPage);
		writeFile(data / "app/base.apk", 3 * readaheadPage);
		writeFile(data / "big", 20 * readaheadPage);
		writeFile(data / "gone", 10);
		writeFile(shared, 10);
		request = {.systemDisk = disk,
			   .systemKey = "disk",
			   .dataFolder = data,
			   .list = root / "identity.json.readahead",
			   .releaseList = root / "none",
			   .firstSave = 200ms,
			   .lastSave = 400ms};
	}

	const uml::testing::ScratchSubdirectory scratch{"readahead-XXXXXX"};
	const fs::path root = scratch.path();
	const fs::path disk = root / "system.img";
	const fs::path data = root / "data";
	const fs::path shared = root / "shared/photo.jpg";
	android::ReadaheadRequest request;
};

constexpr std::string_view head = "uml-readahead 1\nsystem disk\ncode \n";

void testStarts()
{
	Guest guest;
	const auto &request = guest.request;
	{
		const android::BootReadahead start{request};
		guestReads(guest.disk, 2 * readaheadPage, 2 * readaheadPage, true);
		guestReads(guest.disk, 40 * readaheadPage, 10, true);
		guestReads(guest.data / "app/base.apk", 0, 10, false);
		guestReads(guest.data / "gone", 0, 10, false);
		guestReads(guest.shared, 0, 10, false);
		guestReads(guest.shared, 0, 10, true);
		require(waitFor(start, 2).requests == 0,
			"a first start read something ahead");
	}
	require(uml::platform::read_observer.load() == nullptr,
		"a start that ended still listens");
	guestReads(guest.disk, 9 * readaheadPage, 10, true);
	require(readFile(request.list) ==
			std::string{head} +
				"s 0 2 2\nf 0 0 1 app/base.apk\nf 0 0 1 gone\nend\n",
		"the recording is another one");

	/* The next start asks for that, all but the file that is not there, and
	 * its own list is what it used alone. */
	fs::remove(guest.data / "gone");
	{
		const android::BootReadahead start{request};
		guestReads(guest.disk, 0, 10, true);
		const auto progress = waitFor(start, 2);
		require(progress.requests == 2 &&
				progress.bytes == 3 * readaheadPage,
			"the next start did not ask for what the first used");
	}
	const auto kept = std::string{head} + "s 0 0 1\nend\n";
	require(readFile(request.list) == kept,
		"a list holds more than the last start");

	/* A start that ends early leaves the list as it was. */
	{
		auto brief = request;
		brief.firstSave = 1h;
		brief.lastSave = 2h;
		const android::BootReadahead start{brief};
		guestReads(guest.disk, 5 * readaheadPage, 10, true);
	}
	require(readFile(request.list) == kept, "a brief start changed the list");

	/* Nor does one whose guest never came up, however long it takes. */
	{
		auto stuck = request;
		stuck.unfinished = [] { return true; };
		const android::BootReadahead start{stuck};
		guestReads(guest.disk, 5 * readaheadPage, 10, true);
		std::this_thread::sleep_for(500ms);
		require(start.progress().saves == 0, "an unfinished start was saved");
	}
	require(readFile(request.list) == kept,
		"an unfinished start changed the list");

	/* Each half without the other. */
	{
		auto ahead = request;
		ahead.record = false;
		const android::BootReadahead start{ahead};
		guestReads(guest.disk, 5 * readaheadPage, 10, true);
		require(waitFor(start, 0).requests == 1,
			"a start that is not recorded reads nothing ahead");
		std::this_thread::sleep_for(500ms);
	}
	require(readFile(request.list) == kept,
		"a start that is not recorded changed the list");
	{
		auto recorded = request;
		recorded.prefetch = false;
		const android::BootReadahead start{recorded};
		guestReads(guest.disk, 6 * readaheadPage, 10, true);
		require(waitFor(start, 2, false).requests == 0,
			"a start told not to read ahead did");
	}
	require(readFile(request.list) == std::string{head} + "s 0 6 1\nend\n",
		"a start that reads nothing ahead was not recorded");
}

void testLimits()
{
	Guest guest;
	auto &request = guest.request;
	/* A file the start reads more of than the limit is not in the list, and
	 * does not count for it; the rest is cut where the list is full. */
	request.fileLimit = 10 * readaheadPage;
	request.totalLimit = 12 * readaheadPage;
	{
		const android::BootReadahead start{request};
		guestReads(guest.data / "big", 0, 9 * readaheadPage, false);
		guestReads(guest.data / "big", 9 * readaheadPage, 2 * readaheadPage,
			   false);
		guestReads(guest.data / "big", 11 * readaheadPage, 10, false);
		guestReads(guest.disk, 0, 8 * readaheadPage, true);
		guestReads(guest.data / "app/base.apk", 0, 10, false);
		guestReads(guest.disk, 8 * readaheadPage, 4 * readaheadPage, true);
		guestReads(guest.disk, 30 * readaheadPage, 10, true);
		(void)waitFor(start, 2);
	}
	require(readFile(request.list) ==
			std::string{head} + "s 0 0 12\nf 0 0 1 app/base.apk\nend\n",
		"the limits are not kept");
}

/* What the guest uses of the kept pieces, which its kernel reports as it does the
 * disk's pages: whole, however much, and only while the store is the same file. */
void testUnpackedPieces()
{
	Guest guest;
	auto &request = guest.request;
	request.unpackedPieces = guest.root / "pieces/data";
	request.fileLimit = 4 * readaheadPage;
	writeFile(request.unpackedPieces, 30 * readaheadPage);
	const auto record = [&] {
		const android::BootReadahead start{request};
		guestReads(request.unpackedPieces, 0, 20 * readaheadPage, true);
		guestReads(guest.disk, 3 * readaheadPage, 10, true);
		return waitFor(start, 2);
	};
	require(record().requests == 0, "a first start read pieces ahead");
	struct stat status{};
	require(stat(request.unpackedPieces.c_str(), &status) == 0, "no pieces");
	require(readFile(request.list) ==
			std::string{head} + "s 0 3 1\nf 0 0 20 unpacked-pieces:" +
				std::to_string(status.st_ino) + "\nend\n",
		"the pieces' recording is another one");
	require(record().bytes == 21 * readaheadPage,
		"the next start did not ask for the pieces");
	/* A store that began anew has other pieces there. */
	const auto other = guest.root / "pieces/new";
	writeFile(other, 30 * readaheadPage);
	fs::rename(other, request.unpackedPieces);
	require(record().bytes == readaheadPage, "an old store's pages were asked for");
}

void testReleaseList()
{
	Guest guest;
	auto &request = guest.request;
	request.record = false;
	request.releaseList = guest.root / "readahead.txt";
	std::ofstream{request.releaseList} << head << "s 0 0 1\ns 0 20 2\nend\n";
	const auto asked = [&request] {
		const android::BootReadahead start{request};
		return waitFor(start, 0).bytes / readaheadPage;
	};
	require(asked() == 3, "a release's list does not serve a first start");
	std::ofstream{request.list} << head << "s 0 7 1\nend\n";
	require(asked() == 1, "a release's list is used beside the start's own");
	/* After an update: the own list is of the old disk, but the guest's own
	 * files are the same. */
	std::ofstream{request.list} << "uml-readahead 1\nsystem old\ncode \n"
				    << "s 0 7 9\nf 0 0 1 app/base.apk\nend\n";
	require(asked() == 4, "an old disk's list was used, or a file was not");
	request.systemKey = "newer";
	require(asked() == 1, "a release's list was used for another disk");
}

/* This program's own code: the pages it ran are marked, others are not all. */
void testCode()
{
	Guest guest;
	auto &request = guest.request;
	unsigned long size = 0;
	const auto *const text = getsegmentdata(
		reinterpret_cast<const mach_header_64 *>(_dyld_get_image_header(0)),
		"__TEXT", &size);
	require(text != nullptr, "the program's code was not found");
	request.code = {.begin = reinterpret_cast<const std::byte *>(text),
			.size = size,
			.file = _dyld_get_image_name(0),
			.offset = 0,
			.key = "program"};
	const auto here = static_cast<std::uint32_t>(
		(reinterpret_cast<std::uintptr_t>(&testCode) -
		 reinterpret_cast<std::uintptr_t>(text)) /
		readaheadPage);
	{
		const android::BootReadahead start{request};
		(void)waitFor(start, 2);
	}
	const auto list = ReadaheadList::parse(readFile(request.list));
	require(list && list->codeKey == "program" &&
			list->code.pages().contains(here),
		"code that ran is not in the list");
	{
		const android::BootReadahead start{request};
		require(waitFor(start, 0).bytes >= readaheadPage,
			"the code is not read ahead");
	}

	/* The release's code is read ahead beside the recorded, once each. */
	request.record = false;
	request.releaseList = guest.root / "readahead.txt";
	const auto asked = [&request] {
		const android::BootReadahead start{request};
		return waitFor(start, 0).bytes / readaheadPage;
	};
	const auto lists = [&](std::string_view own, std::string_view released) {
		std::ofstream{request.list}
			<< "uml-readahead 1\nsystem \ncode " << own << "\nend\n";
		std::ofstream{request.releaseList}
			<< "uml-readahead 1\nsystem \ncode " << released << "\nend\n";
	};
	lists("program\nc 0 0 1", "program\nc 0 0 2");
	require(asked() == 2, "the release's code is not read ahead as well");
	lists("older\nc 0 0 1", "program\nc 0 0 2");
	require(asked() == 2, "a first start does not use the release's code");
	lists("program\nc 0 0 1", "other\nc 0 0 2");
	require(asked() == 1, "another release's code is read ahead");
}

/* How many of a file's pages the host has, and how many of those it only read
 * ahead: nothing used them, and it gives them up first. */
struct Held {
	std::size_t pages{};
	std::size_t unused{};
};

Held held(const fs::path &path, bool drop)
{
	const auto size = fs::file_size(path);
	const int descriptor = open(path.c_str(), O_RDONLY | O_CLOEXEC);
	void *const at = mmap(nullptr, size, PROT_READ, MAP_SHARED, descriptor, 0);
	close(descriptor);
	require(at != MAP_FAILED, "a test file cannot be mapped");
	require(!drop || msync(at, size, MS_SYNC | MS_INVALIDATE) == 0,
		"a test file cannot be dropped from memory");
	Held result;
	for (std::size_t offset = 0; offset < size; offset += readaheadPage) {
		integer_t disposition = 0;
		integer_t references = 0;
		require(vm_map_page_query(mach_task_self(),
					  reinterpret_cast<vm_address_t>(at) + offset,
					  &disposition, &references) == KERN_SUCCESS,
			"a page cannot be asked about");
		if ((disposition & VM_PAGE_QUERY_PAGE_PRESENT) != 0)
			++result.pages;
		if ((disposition & VM_PAGE_QUERY_PAGE_SPECULATIVE) != 0)
			++result.unused;
	}
	munmap(at, size);
	return result;
}

void testStays()
{
	Guest guest;
	auto &request = guest.request;
	request.record = false;
	writeFile(guest.disk, 200 * readaheadPage);
	std::ofstream{request.list}
		<< head << "s 0 0 180\nf 0 0 3 app/base.apk\nend\n";
	(void)held(guest.data / "app/base.apk", true);
	require(held(guest.disk, true).pages == 0, "a dropped file is in memory");
	{
		const android::BootReadahead start{request};
		(void)waitFor(start, 0);
	}
	const auto disk = held(guest.disk, false);
	require(disk.pages >= 180 && disk.unused <= disk.pages - 180,
		"what was read ahead of the disk is not there, or not used");
	const auto file = held(guest.data / "app/base.apk", false);
	require(file.pages == 3 && file.unused == 0,
		"what was read ahead of a file is not there, or not used");
}

} // namespace

int main()
{
	try {
		testText();
		testPhases();
		testPlan();
		testStarts();
		testLimits();
		testUnpackedPieces();
		testReleaseList();
		testCode();
		testStays();
	} catch (const std::exception &error) {
		std::fprintf(stderr, "%s\n", error.what());
		return 1;
	}
	return 0;
}
