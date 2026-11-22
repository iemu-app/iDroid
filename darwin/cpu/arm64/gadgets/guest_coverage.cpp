// SPDX-License-Identifier: GPL-2.0-or-later
#include "guest_coverage.hpp"

#include <pthread.h>
#include <signal.h>

#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace uml::cpu::arm64::gadgets::diagnostics {
namespace {

class Coverage final {
public:
	explicit Coverage(const char *path) : path_{path}
	{
		/* The writer starts with every signal blocked, so none the
		 * guest or the host directs at the process lands on it. */
		sigset_t all{};
		sigset_t previous{};
		sigfillset(&all);
		pthread_sigmask(SIG_BLOCK, &all, &previous);
		worker_ = std::thread{[this] { run(); }};
		pthread_sigmask(SIG_SETMASK, &previous, nullptr);
		worker_.detach();
	}

	void note(unsigned long generation, std::uint64_t pc,
		std::span<const std::uint32_t> words) noexcept
	{
		if (words.empty())
			return;
		std::uint64_t hash = 0xcbf2'9ce4'8422'2325ULL ^ words.size();
		for (const auto word : words) {
			hash ^= word;
			hash *= 0x0000'0100'0000'01b3ULL;
		}
		const std::uint64_t place =
			(std::uint64_t{generation} * 0x9e37'79b9'7f4a'7c15ULL) ^
			pc ^ (hash << 1);
		const std::lock_guard lock{mutex_};
		try {
			if (!places_seen_.insert(place).second)
				return;
			auto [found, made] = indices_.try_emplace(hash,
				static_cast<std::uint32_t>(blocks_.size()));
			if (made)
				blocks_.emplace_back(words.begin(), words.end());
			places_.push_back({generation, pc, found->second});
		} catch (...) {
			return;
		}
		changed_ = true;
	}

	/* Every ten seconds, and when the process exits normally. */
	void dump() noexcept
	{
		std::vector<unsigned char> out;
		{
			const std::lock_guard lock{mutex_};
			if (!changed_)
				return;
			changed_ = false;
			try {
				put(out, std::uint32_t{0x5643'474bU}); /* "KGCV" */
				put(out, std::uint32_t{2U});
				put(out, static_cast<std::uint32_t>(blocks_.size()));
				for (const auto &words : blocks_) {
					put(out, static_cast<std::uint32_t>(words.size()));
					for (const auto word : words)
						put(out, word);
				}
				put(out, static_cast<std::uint64_t>(places_.size()));
				for (const auto &place : places_) {
					put(out, place.generation);
					put(out, place.pc);
					put(out, place.block);
				}
			} catch (...) {
				changed_ = true;
				return;
			}
		}
		const std::string temporary = path_ + ".new";
		std::FILE *file = std::fopen(temporary.c_str(), "wb");
		if (file == nullptr)
			return;
		const bool written =
			std::fwrite(out.data(), 1, out.size(), file) == out.size();
		if (std::fclose(file) == 0 && written)
			std::rename(temporary.c_str(), path_.c_str());
	}

private:
	struct Place final {
		std::uint64_t generation;
		std::uint64_t pc;
		std::uint32_t block;
	};

	void run()
	{
		for (;;) {
			std::this_thread::sleep_for(std::chrono::seconds{10});
			dump();
		}
	}

	template <typename Value>
	static void put(std::vector<unsigned char> &out, Value value)
	{
		unsigned char bytes[sizeof(Value)];
		std::memcpy(bytes, &value, sizeof(Value));
		out.insert(out.end(), bytes, bytes + sizeof(Value));
	}

	std::string path_;
	std::mutex mutex_;
	std::vector<std::vector<std::uint32_t>> blocks_;
	std::unordered_map<std::uint64_t, std::uint32_t> indices_;
	std::unordered_set<std::uint64_t> places_seen_;
	std::vector<Place> places_;
	bool changed_{};
	std::thread worker_;
};

/* Never destroyed: carriers may still translate while the process exits. */
Coverage *coverage() noexcept
{
	static Coverage *const made = []() -> Coverage * {
		const char *path = std::getenv("DARWIN_UML_GUEST_COVERAGE");
		if (path == nullptr || *path == '\0')
			return nullptr;
		try {
			auto *made = new Coverage{path};
			std::atexit([] { coverage()->dump(); });
			return made;
		} catch (...) {
			return nullptr;
		}
	}();
	return made;
}

} // namespace

bool guest_coverage_enabled() noexcept
{
	return coverage() != nullptr;
}

void guest_coverage_note(unsigned long generation, std::uint64_t pc,
	std::span<const std::uint32_t> words) noexcept
{
	if (auto *recorder = coverage())
		recorder->note(generation, pc, words);
}

} // namespace uml::cpu::arm64::gadgets::diagnostics
