// SPDX-License-Identifier: GPL-2.0-or-later
/* The store of pieces that guests decompress of the system disk: what it keeps,
 * what it refuses, what the next guest finds, and that a second guest beside the
 * first only uses it. */
#include "require.hpp"
#include "unpacked_files.hpp"
#include "platform/unpacked_keeper.hpp"

#include <CommonCrypto/CommonDigest.h>
#include <array>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <exception>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <string>
#include <unistd.h>
#include <utime.h>
#include <vector>

namespace {

namespace fs = std::filesystem;
namespace android = uml::android;
using android::UnpackedFiles;
using android::UnpackedRequest;
using uml::testing::require;

constexpr std::size_t piece = android::unpackedPiece;
const std::string disk(64, 'a');

struct TestFile {
	std::uint64_t position;
	std::vector<std::byte> data;
};

std::vector<std::byte> bytesOf(std::size_t size, unsigned seed)
{
	std::vector<std::byte> bytes(size);
	for (std::size_t index = 0; index < size; ++index)
		bytes[index] = static_cast<std::byte>(index * seed + (index >> 8U) +
						      (index >> 16U) * 13);
	return bytes;
}

std::span<const std::byte> pieceOf(const TestFile &file, std::uint32_t chunk)
{
	const std::span<const std::byte> all{file.data};
	const auto rest = all.subspan(chunk * piece);
	return rest.first(std::min(piece, rest.size()));
}

template <typename T> void append(std::string &text, const T &value)
{
	text.append(reinterpret_cast<const char *>(&value), sizeof(value));
}

std::string digestTable(const std::vector<TestFile> &files)
{
	android::UnpackedDigestsHeader header{};
	std::memcpy(header.magic, "umlunpd1", 8);
	std::memset(header.disk, 0xaa, sizeof(header.disk));
	header.piece = piece;
	header.files = static_cast<std::uint32_t>(files.size());
	std::string records;
	std::string digests;
	for (const auto &file : files) {
		append(records, android::UnpackedDigestsFile{
			file.position, file.data.size(), header.pieces, 0});
		for (std::uint32_t chunk = 0; chunk * piece < file.data.size(); ++chunk) {
			const auto data = pieceOf(file, chunk);
			std::array<unsigned char, CC_SHA256_DIGEST_LENGTH> digest{};
			CC_SHA256(data.data(), static_cast<CC_LONG>(data.size()),
				  digest.data());
			digests.append(reinterpret_cast<const char *>(digest.data()),
				       android::unpackedDigestBytes);
			++header.pieces;
		}
	}
	std::string text;
	append(text, header);
	return text + records + digests;
}

void writeFile(const fs::path &path, const std::string &text)
{
	std::ofstream file(path, std::ios::binary | std::ios::trunc);
	file << text;
}

std::string readFile(const fs::path &path)
{
	std::ifstream file(path, std::ios::binary);
	return {std::istreambuf_iterator<char>{file}, {}};
}

struct Fixture {
	Fixture()
	{
		std::array<char, 64> name{"/tmp/uml-unpacked.XXXXXX"};
		require(mkdtemp(name.data()) != nullptr, "no folder");
		folder = name.data();
		writeFile(folder / "digests", digestTable(files));
	}
	~Fixture()
	{
		std::error_code error;
		fs::remove_all(folder, error);
	}
	[[nodiscard]] UnpackedRequest request() const
	{
		return {.folder = folder / "kept", .systemKey = disk,
			.digests = folder / "digests", .reserve = 0};
	}
	[[nodiscard]] fs::path own() const { return folder / "kept" / disk.substr(0, 16); }

	fs::path folder;
	std::vector<TestFile> files{{4096, bytesOf(2 * piece + 100, 7)},
				    {1 << 20, bytesOf(20000, 11)},
				    {2 << 20, bytesOf(30000, 3)}};
};

void whatTheReleaseVouchesForIsKept()
{
	const Fixture fixture;
	{
		UnpackedFiles kept{fixture.request()};
		require(kept.launchArguments() ==
				std::vector{"unpacked_window=0," + fixture.own().string()},
			"an empty store has a window");
		const auto &[large, small] =
			std::pair{fixture.files[0], fixture.files[1]};
		require(kept.keep(large.position, 2, pieceOf(large, 2)) &&
				kept.keep(small.position, 0, pieceOf(small, 0)) &&
				kept.keep(large.position, 0, pieceOf(large, 0)) &&
				kept.pieces() == 3,
			"a true piece was refused");
		require(kept.keep(large.position, 0, pieceOf(large, 0)) &&
				kept.pieces() == 3, "a piece is kept twice");
		auto changed = large.data;
		changed[piece + 5] ^= std::byte{1};
		const TestFile other{large.position, changed};
		require(!kept.keep(large.position, 1, pieceOf(other, 1)),
			"a changed piece was kept");
		require(!kept.keep(large.position, 1, pieceOf(large, 0)) &&
				!kept.keep(large.position + 32, 0, pieceOf(large, 0)) &&
				!kept.keep(large.position, 3, pieceOf(large, 0)) &&
				!kept.keep(large.position, 0xffffffffU, pieceOf(large, 0)) &&
				!kept.keep(fixture.files[2].position, 0, pieceOf(large, 0)) &&
				!kept.keep(fixture.files[2].position, 0,
					   pieceOf(fixture.files[2], 0).first(29999)) &&
				kept.pieces() == 3, "a piece of nothing was kept");
	}
	/* The next guest finds them where the index says, zeros behind a file's end,
	 * and sorted as its kernel looks for them. */
	const auto index = readFile(fixture.own() / "index");
	const auto data = readFile(fixture.own() / "data");
	android::UnpackedIndexHeader header{};
	require(index.size() == sizeof(header) + 3 * sizeof(android::UnpackedIndexEntry),
		"the index has another size");
	std::memcpy(&header, index.data(), sizeof(header));
	std::array<android::UnpackedIndexEntry, 3> entries{};
	std::memcpy(entries.data(), index.data() + sizeof(header), sizeof(entries));
	require(std::string_view{header.magic, 8} == "umlunpi1" && header.entries == 3 &&
			entries[0].position == 4096 && entries[0].chunk == 0 &&
			entries[1].position == 4096 && entries[1].chunk == 2 &&
			entries[2].position == (1 << 20) && data.size() == 3 * piece,
		"the index is not sorted");
	const auto expect = [&](const android::UnpackedIndexEntry &entry,
				const TestFile &file) {
		const auto want = pieceOf(file, entry.chunk);
		const auto *const have = data.data() + entry.slot * piece;
		require(std::memcmp(have, want.data(), want.size()) == 0,
			"a slot holds another piece");
		for (std::size_t at = want.size(); at < piece; ++at)
			require(have[at] == 0, "a file's end is not followed by zeros");
	};
	expect(entries[0], fixture.files[0]);
	expect(entries[1], fixture.files[0]);
	expect(entries[2], fixture.files[1]);
	UnpackedFiles next{fixture.request()};
	require(next.pieces() == 3 && next.launchArguments() ==
			std::vector{"unpacked_window=4194304," + fixture.own().string()},
		"the next guest has no window for what was kept");
}

void theGuestsOffersReachTheStore()
{
	const Fixture fixture;
	const auto &file = fixture.files[0];
	require(!uml::platform::keep_unpacked(file.position, 0, pieceOf(file, 0)),
		"a piece was kept without a store");
	{
		const UnpackedFiles kept{fixture.request()};
		require(uml::platform::keep_unpacked(file.position, 0, pieceOf(file, 0)) &&
				kept.pieces() == 1, "an offer did not reach the store");
	}
	require(!uml::platform::keep_unpacked(file.position, 1, pieceOf(file, 1)),
		"a piece was kept after the store's end");
}

void aSecondGuestOnlyUsesThem()
{
	const Fixture fixture;
	const auto &file = fixture.files[0];
	UnpackedFiles first{fixture.request()};
	require(first.keep(file.position, 0, pieceOf(file, 0)), "no first piece");
	first.save();
	UnpackedFiles second{fixture.request()};
	require(second.pieces() == 1 && second.launchArguments().size() == 1 &&
			!second.keep(file.position, 1, pieceOf(file, 1)),
		"a second guest writes beside the first");
	require(first.keep(file.position, 1, pieceOf(file, 1)) && first.pieces() == 2,
		"the first guest lost the store");
}

void aFullOrBrokenStoreBeginsAnew()
{
	const Fixture fixture;
	const auto &file = fixture.files[0];
	auto request = fixture.request();
	request.limit = 2 * piece;
	{
		UnpackedFiles kept{request};
		require(kept.keep(file.position, 0, pieceOf(file, 0)) &&
				kept.keep(file.position, 1, pieceOf(file, 1)) &&
				!kept.keep(file.position, 2, pieceOf(file, 2)),
			"the limit does not hold");
	}
	{
		UnpackedFiles kept{request};
		require(kept.pieces() == 0 &&
				kept.keep(file.position, 2, pieceOf(file, 2)),
			"a full store does not begin anew");
	}
	auto index = readFile(fixture.own() / "index");
	for (const auto &broken :
	     {std::string{}, index.substr(0, index.size() - 1), "x" + index.substr(1),
	      [&] {
		      auto text = index;
		      text[sizeof(android::UnpackedIndexHeader) + 12] = 9;
		      return text;
	      }()}) {
		writeFile(fixture.own() / "index", broken);
		const UnpackedFiles kept{fixture.request()};
		require(kept.pieces() == 0, "a broken index was believed");
	}
	request = fixture.request();
	request.reserve = ~std::uint64_t{0};
	UnpackedFiles full{request};
	require(!full.keep(file.position, 0, pieceOf(file, 0)),
		"a piece was kept on a full volume");
}

void nothingIsKeptWithoutTheReleasesDigests()
{
	const Fixture fixture;
	const auto table = readFile(fixture.folder / "digests");
	auto other = fixture.request();
	other.systemKey = std::string(64, 'b');
	require(UnpackedFiles{other}.launchArguments().empty(),
		"another disk's digests were used");
	for (const auto &broken : {std::string{}, table.substr(0, 40),
				   table.substr(0, table.size() - 1), "x" + table.substr(1)}) {
		writeFile(fixture.folder / "digests", broken);
		UnpackedFiles kept{fixture.request()};
		require(kept.launchArguments().empty() &&
				!kept.keep(4096, 0, pieceOf(fixture.files[0], 0)),
			"broken digests were used");
	}
}

void otherReleasesGo()
{
	const Fixture fixture;
	const auto kept = fixture.folder / "kept";
	const auto old = [&](const char *name, bool lock, std::time_t age) {
		fs::create_directories(kept / name);
		if (!lock)
			return;
		writeFile(kept / name / "lock", "");
		const utimbuf times{std::time(nullptr) - age, std::time(nullptr) - age};
		require(utime((kept / name / "lock").c_str(), &times) == 0, "no time");
	};
	old("recent", true, 3600);
	old("disused", true, 30 * 86400);
	old("foreign", false, 0);
	{
		const UnpackedFiles store{fixture.request()};
	}
	require(fs::exists(kept / "recent") && !fs::exists(kept / "disused") &&
			fs::exists(kept / "foreign"), "the wrong folder went");
	auto only = fixture.request();
	only.onlyRelease = true;
	const UnpackedFiles store{only};
	require(!fs::exists(kept / "recent") && fs::exists(kept / "foreign") &&
			fs::exists(fixture.own()), "another release stayed");
}

} // namespace

int main()
{
	try {
		whatTheReleaseVouchesForIsKept();
		theGuestsOffersReachTheStore();
		aSecondGuestOnlyUsesThem();
		aFullOrBrokenStoreBeginsAnew();
		nothingIsKeptWithoutTheReleasesDigests();
		otherReleasesGo();
	} catch (const std::exception &error) {
		std::fprintf(stderr, "FAIL: %s\n", error.what());
		return EXIT_FAILURE;
	}
	std::puts("PASS: unpacked files");
	return EXIT_SUCCESS;
}
