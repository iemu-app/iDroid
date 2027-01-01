// SPDX-License-Identifier: GPL-2.0-or-later
#ifndef UML_DEVICE_BLOCK_UNPACKED_FILES_HPP
#define UML_DEVICE_BLOCK_UNPACKED_FILES_HPP

#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <memory>
#include <span>
#include <string>
#include <vector>

/*
 * The compressed files of the system disk that guests use, kept decompressed.
 *
 * What every start uses is uncompressed in the disk, and the guest uses it in
 * place (README.md, "Files used in place"). Of the rest, each person uses a part:
 * an application, a service that only some of them need. The first guest that
 * uses a piece of such a file, 64 KiB, decompresses it into its memory. Ten
 * seconds later its kernel gives the piece to the host, which keeps it in a file
 * that all guests of the release share, and the next one uses it in place like an
 * uncompressed one. What nobody uses stays compressed and takes no space.
 *
 * A guest can name a piece and bring it, and that is all: the release carries a
 * digest for each piece of its compressed files, and nothing else is kept. So a
 * guest whose kernel an attacker controls cannot change what another one runs.
 *
 * Everything here is an optimization: nothing it fails at fails a start.
 */
namespace uml::android {

class Storage;

/* The release's digests, a file of the release root, and its form: a header, the
 * files sorted by where their inodes lie on the system disk, and for each piece
 * of each the first half of its SHA-256. android/lineage-24/tools/
 * unpacked_digests.py makes it from the disk; Andarium's staging puts it there. */
inline constexpr std::string_view releaseUnpackedDigests{"unpacked-digests.bin"};
inline constexpr std::size_t unpackedPiece = 65536;
inline constexpr std::size_t unpackedDigestBytes = 16;

struct UnpackedDigestsHeader {
	char magic[8]; /* "umlunpd1" */
	std::uint32_t piece;
	std::uint32_t files;
	std::uint32_t pieces;
	std::uint32_t reserved;
	/* The system disk's SHA-256. */
	unsigned char disk[32];
	unsigned char padding[8];
};
static_assert(sizeof(UnpackedDigestsHeader) == 64);

struct UnpackedDigestsFile {
	std::uint64_t position;
	std::uint64_t size;
	std::uint32_t first;
	std::uint32_t reserved;
};
static_assert(sizeof(UnpackedDigestsFile) == 24);

/* The kept pieces' index, which the guest's kernel reads
 * (arch/um/include/asm/image_window.h). */
struct UnpackedIndexHeader {
	char magic[8]; /* "umlunpi1" */
	std::uint32_t entries;
	std::uint32_t reserved;
};
struct UnpackedIndexEntry {
	std::uint64_t position;
	std::uint32_t chunk;
	std::uint32_t slot;
};
static_assert(sizeof(UnpackedIndexHeader) == 16 && sizeof(UnpackedIndexEntry) == 16);

struct UnpackedRequest {
	/* Where the releases' folders are, each named by its system disk. */
	std::filesystem::path folder;
	/* The release's system disk, as its layout states it. */
	std::string systemKey;
	std::filesystem::path digests;
	/* The most that is kept. A start that finds this much begins anew. */
	std::uint64_t limit{std::uint64_t{1} << 30U};
	/* Nothing is kept on a volume with less than this left. */
	std::uint64_t reserve{std::uint64_t{2} << 30U};
	/* Whether another release's folder goes at once, where the application
	 * has one release, or after a week without use. */
	bool onlyRelease{};
};

[[nodiscard]] UnpackedRequest unpackedRequest(const Storage &storage,
					      std::filesystem::path folder);

/* One guest's use of the kept pieces. One at a time in a process gives more:
 * beside another guest's, here or in another process, it only uses them. */
class UnpackedFiles final {
public:
	explicit UnpackedFiles(const UnpackedRequest &request);
	~UnpackedFiles();
	UnpackedFiles(const UnpackedFiles &) = delete;
	UnpackedFiles &operator=(const UnpackedFiles &) = delete;

	/* The kernel's argument, or none where nothing can be kept. */
	[[nodiscard]] std::vector<std::string> launchArguments() const;

	/* The file this guest maps, or empty while there is none. */
	[[nodiscard]] std::filesystem::path piecesFile() const;

	/* Keeps a piece that the release vouches for. False when the host wants
	 * no more of its file. */
	bool keep(std::uint64_t position, std::uint32_t chunk,
		  std::span<const std::byte> data);

	/* For its test. */
	[[nodiscard]] std::size_t pieces() const;
	void save();

private:
	struct State;
	std::unique_ptr<State> state_;
};

} // namespace uml::android

#endif
