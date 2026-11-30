// SPDX-License-Identifier: GPL-2.0-or-later
#include "wait_until.hpp"
#include "word_shared_mutex.hpp"

#include <array>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <ctime>
#include <mutex>
#include <shared_mutex>
#include <thread>
#include <unistd.h>
#include <vector>

namespace {

using uml::memory::WordSharedMutex;

[[nodiscard]] bool expect(bool condition, const char *message) noexcept
{
	if (!condition)
		std::fprintf(stderr, "word shared mutex: %s\n", message);
	return condition;
}

template<std::size_t Count>
[[nodiscard]] bool every_reader_passed(
	const std::array<std::atomic<unsigned long>, Count> &passes)
{
	for (const auto &count : passes)
		if (count.load(std::memory_order_acquire) == 0)
			return false;
	return true;
}

/* Waits until every reader has made a pass, so that what follows overlaps
 * them: a loaded host can schedule a reader only after the test is over, and
 * the test would then pass having read nothing. */
template<std::size_t Count>
[[nodiscard]] bool readers_are_going(
	const std::array<std::atomic<unsigned long>, Count> &passes)
{
	return uml::testing::waitUntil(
		[&] { return every_reader_passed(passes); },
		std::chrono::seconds{10});
}

/* Writers exclude each other and every reader: a writer tears the two halves
 * of the pair apart for the length of its hold, and nobody may see that. */
[[nodiscard]] bool writers_exclude_readers_and_each_other()
{
	constexpr unsigned writers = 3;
	constexpr unsigned readers = 5;
	constexpr unsigned rounds = 20000;
	WordSharedMutex mutex;
	std::uint64_t first = 0;
	std::uint64_t second = 0;
	std::atomic<bool> torn{false};
	std::atomic<bool> done{false};
	std::array<std::atomic<unsigned long>, readers> passes{};
	const auto read_pair = [&] {
		std::shared_lock lock{mutex};
		if (first != second)
			torn.store(true, std::memory_order_relaxed);
	};
	std::vector<std::thread> threads;
	for (unsigned index = 0; index < readers; ++index) {
		threads.emplace_back([&, index] {
			/* The first pass is made whatever `done` says. */
			do {
				read_pair();
				++passes[index];
			} while (!done.load(std::memory_order_relaxed));
		});
	}
	const bool going = readers_are_going(passes);
	const unsigned writer_count = going ? writers : 0;
	std::vector<std::thread> writing;
	for (unsigned index = 0; index < writer_count; ++index) {
		writing.emplace_back([&] {
			for (unsigned round = 0; round < rounds; ++round) {
				std::lock_guard lock{mutex};
				++first;
				if (first == second)
					torn.store(true, std::memory_order_relaxed);
				++second;
			}
		});
	}
	for (auto &thread : writing)
		thread.join();
	done.store(true, std::memory_order_relaxed);
	for (auto &thread : threads)
		thread.join();
	return expect(going, "the readers never started") &&
		expect(every_reader_passed(passes), "a reader made no pass") &&
		expect(!torn.load(), "a holder saw another writer's update") &&
		expect(first == writers * rounds && second == first,
			"writers lost updates");
}

/* Readers share: a second reader gets in while the first still holds. */
[[nodiscard]] bool readers_hold_the_lock_together()
{
	WordSharedMutex mutex;
	std::shared_lock first{mutex};
	std::atomic<bool> entered{false};
	std::thread second{[&] {
		std::shared_lock lock{mutex};
		entered.store(true);
	}};
	second.join();
	const bool writer_kept_out = !mutex.try_lock();
	first.unlock();
	const bool writer_admitted = mutex.try_lock();
	if (writer_admitted)
		mutex.unlock();
	return expect(entered.load(), "a second reader waited for the first") &&
		expect(writer_kept_out, "a writer entered beside a reader") &&
		expect(writer_admitted, "a writer was refused a free lock");
}

/* A steady stream of overlapping readers does not starve a writer: a waiting
 * writer holds new readers off. */
[[nodiscard]] bool a_waiting_writer_is_not_starved()
{
	constexpr unsigned readers = 4;
	WordSharedMutex mutex;
	std::atomic<bool> done{false};
	std::array<std::atomic<unsigned long>, readers> passes{};
	const auto hold_shared = [&] {
		std::shared_lock lock{mutex};
		for (volatile unsigned spin = 0; spin < 200; spin = spin + 1) {
		}
	};
	std::vector<std::thread> threads;
	for (unsigned index = 0; index < readers; ++index) {
		threads.emplace_back([&, index] {
			/* The first pass is made whatever `done` says. */
			do {
				hold_shared();
				++passes[index];
			} while (!done.load(std::memory_order_relaxed));
		});
	}
	const bool going = readers_are_going(passes);
	const auto started = std::chrono::steady_clock::now();
	unsigned acquired = 0;
	while (going && acquired < 1000 &&
	       std::chrono::steady_clock::now() - started <
		       std::chrono::seconds{10}) {
		std::lock_guard lock{mutex};
		++acquired;
	}
	done.store(true, std::memory_order_relaxed);
	for (auto &thread : threads)
		thread.join();
	return expect(going, "the readers never started") &&
		expect(every_reader_passed(passes), "a reader made no pass") &&
		expect(acquired == 1000,
			"a writer starved behind overlapping readers");
}

[[nodiscard]] std::chrono::nanoseconds thread_cpu_time() noexcept
{
	timespec now{};
	(void)clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now);
	return std::chrono::seconds{now.tv_sec} +
		std::chrono::nanoseconds{now.tv_nsec};
}

/* A process that outlives its deadline has lost a wakeup: a thread asleep on
 * the lock would never return to be joined. */
class Watchdog final {
public:
	explicit Watchdog(std::chrono::seconds limit)
		: thread_{[this, limit] {
			if (!uml::testing::waitUntil(
				    [&] { return done_.load(); }, limit)) {
				std::fprintf(stderr,
					"word shared mutex: a waiter was never woken\n");
				_exit(1);
			}
		}}
	{
	}

	~Watchdog()
	{
		done_.store(true);
		thread_.join();
	}

	Watchdog(const Watchdog &) = delete;
	Watchdog &operator=(const Watchdog &) = delete;

private:
	std::atomic<bool> done_{false};
	std::thread thread_;
};

/* A writer that waits out a reader holding the lock for a long time sleeps
 * meanwhile rather than turning its core over, and the reader's release lets
 * it in. */
[[nodiscard]] bool a_waiting_writer_sleeps_until_the_reader_leaves()
{
	constexpr auto hold = std::chrono::milliseconds{300};
	const Watchdog watchdog{std::chrono::seconds{30}};
	WordSharedMutex mutex;
	std::shared_lock reader{mutex};
	std::atomic<bool> waiting{false};
	std::atomic<bool> entered{false};
	std::chrono::nanoseconds spent{};
	std::thread writer{[&] {
		waiting.store(true);
		const auto before = thread_cpu_time();
		std::lock_guard lock{mutex};
		spent = thread_cpu_time() - before;
		entered.store(true);
	}};
	const bool started = uml::testing::waitUntil(
		[&] { return waiting.load(); }, std::chrono::seconds{10});
	std::this_thread::sleep_for(hold);
	const bool kept_out = !entered.load();
	reader.unlock();
	writer.join();
	/* A spinning or yielding waiter spends milliseconds of the hold; a
	 * sleeping one spends its spins and two system calls. */
	return expect(started, "the writer never started") &&
		expect(kept_out, "a writer entered beside a reader") &&
		expect(entered.load(), "the writer never entered") &&
		expect(spent < std::chrono::milliseconds{2},
			"a waiting writer used its core while the reader held");
}

/* Readers asleep behind a writer are woken by its release, and so is a
 * writer asleep behind readers that a waiting writer holds back. */
[[nodiscard]] bool sleepers_on_both_sides_are_woken()
{
	constexpr unsigned readers = 4;
	const Watchdog watchdog{std::chrono::seconds{30}};
	WordSharedMutex mutex;
	std::atomic<unsigned> entered{0};
	std::vector<std::thread> threads;
	{
		std::lock_guard writer{mutex};
		for (unsigned index = 0; index < readers; ++index)
			threads.emplace_back([&] {
				std::shared_lock lock{mutex};
				++entered;
			});
		std::this_thread::sleep_for(std::chrono::milliseconds{100});
		if (entered.load() != 0) {
			for (auto &thread : threads)
				thread.join();
			return expect(false, "a reader entered beside a writer");
		}
	}
	for (auto &thread : threads)
		thread.join();
	threads.clear();
	const bool readers_woken = entered.load() == readers;

	/* A writer waits on a reader; readers that arrive after it wait on it
	 * in turn, asleep, and enter once it has had the lock. */
	std::atomic<bool> writer_entered{false};
	entered.store(0);
	std::shared_lock first{mutex};
	std::thread writer{[&] {
		std::lock_guard lock{mutex};
		writer_entered.store(true);
	}};
	/* While `first` is held only a waiting writer refuses a reader. */
	const bool writer_waits = uml::testing::waitUntil([&] {
		if (!mutex.try_lock_shared())
			return true;
		mutex.unlock_shared();
		return false;
	}, std::chrono::seconds{10});
	for (unsigned index = 0; index < readers; ++index)
		threads.emplace_back([&] {
			std::shared_lock lock{mutex};
			if (!writer_entered.load())
				return;
			++entered;
		});
	std::this_thread::sleep_for(std::chrono::milliseconds{100});
	const bool held_back = entered.load() == 0 && !writer_entered.load();
	first.unlock();
	writer.join();
	for (auto &thread : threads)
		thread.join();
	return expect(readers_woken, "a reader behind a writer was not woken") &&
		expect(writer_waits, "the writer never waited") &&
		expect(held_back, "a reader passed a waiting writer") &&
		expect(writer_entered.load() && entered.load() == readers,
			"a sleeper behind readers was not woken");
}

/* Holders that keep the lock long enough for every waiter to sleep: no
 * wakeup is lost and the exclusion holds. */
[[nodiscard]] bool long_holds_lose_no_wakeup()
{
	constexpr unsigned writers = 3;
	constexpr unsigned readers = 5;
	constexpr unsigned rounds = 150;
	const Watchdog watchdog{std::chrono::seconds{120}};
	WordSharedMutex mutex;
	std::uint64_t first = 0;
	std::uint64_t second = 0;
	std::atomic<bool> torn{false};
	std::vector<std::thread> threads;
	for (unsigned index = 0; index < writers; ++index)
		threads.emplace_back([&] {
			for (unsigned round = 0; round < rounds; ++round) {
				std::lock_guard lock{mutex};
				++first;
				std::this_thread::sleep_for(
					std::chrono::microseconds{200});
				++second;
			}
		});
	for (unsigned index = 0; index < readers; ++index)
		threads.emplace_back([&] {
			for (unsigned round = 0; round < rounds; ++round) {
				std::shared_lock lock{mutex};
				if (first != second)
					torn.store(true, std::memory_order_relaxed);
				std::this_thread::sleep_for(
					std::chrono::microseconds{100});
			}
		});
	for (auto &thread : threads)
		thread.join();
	return expect(!torn.load(), "a reader saw a writer's update torn") &&
		expect(first == writers * rounds && second == first,
			"writers lost updates");
}

} // namespace

int main()
{
	const bool passed = writers_exclude_readers_and_each_other() &&
		readers_hold_the_lock_together() &&
		a_waiting_writer_is_not_starved() &&
		a_waiting_writer_sleeps_until_the_reader_leaves() &&
		sleepers_on_both_sides_are_woken() &&
		long_holds_lose_no_wakeup();
	return passed ? 0 : 1;
}
