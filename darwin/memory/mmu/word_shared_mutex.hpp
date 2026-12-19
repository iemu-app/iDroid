// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstdint>
#include <os/os_sync_wait_on_address.h>
#include <thread>

/* Under ThreadSanitizer the shared mutexes describe themselves to it as
 * mutexes. A test defines UML_WORD_SHARED_MUTEX_TSAN as 0 to leave that out,
 * so that only a lock's own atomic orderings order what it protects. */
#ifndef UML_WORD_SHARED_MUTEX_TSAN
#if defined(__has_feature)
#if __has_feature(thread_sanitizer)
#define UML_WORD_SHARED_MUTEX_TSAN 1
#endif
#endif
#endif
#ifndef UML_WORD_SHARED_MUTEX_TSAN
#define UML_WORD_SHARED_MUTEX_TSAN 0
#endif

#if UML_WORD_SHARED_MUTEX_TSAN
#include <sanitizer/tsan_interface.h>
#endif

namespace uml::memory {

/* How a waiter for a shared mutex spends its turn. The holder is normally gone
 * within a few hundred nanoseconds. Past a short spin it has been preempted, or
 * it is applying a large batch, and the core is better given away than burned.
 * A writer can also wait out a reader that holds the lock for as long as a vCPU
 * stays in its guest; that wait sleeps between its looks. */
inline void shared_mutex_backoff(unsigned attempt) noexcept
{
	if (attempt < 64) {
		__asm__ volatile("isb");
		return;
	}
	if (attempt < 4096) {
		std::this_thread::yield();
		return;
	}
	std::this_thread::sleep_for(std::chrono::microseconds{100});
}

/* A reader-writer lock for a table that vCPU threads read on a hot path and
 * that is held, on either side, for a lookup or an insertion.
 *
 * It was written for one generation's page mappings. Every software-TLB miss
 * on every vCPU thread reads them, and every guest page fault writes them, so
 * with several vCPUs in one guest process that is the most contended lock in
 * the emulator, held for a few hundred nanoseconds at a time.
 *
 * libc++'s shared_mutex is a mutex and two condition variables: lock_shared
 * and unlock_shared each take the mutex, so readers serialize on it, a reader
 * that meets a writer sleeps in the kernel for a critical section shorter than
 * the wakeup, and every unlock can notify. Eight vCPUs running multi-core
 * Navigation on 4 KiB pages spent 30 percent of their time inside it.
 *
 * This one is a word. A reader is one compare-and-swap in and one subtraction
 * out. A waiter spins briefly, which is all it takes while the holder is done
 * long before a sleeper could be woken, and then sleeps on the word itself
 * until the release it waits for wakes it: a holder that was preempted, or a
 * reader that stays for as long as a vCPU stays in its guest, costs the waiter
 * no turns of its core. A sleeper marks the word, and only a release that
 * finds the mark makes the wake call, so an uncontended release stays one
 * atomic operation. A waiting writer sets `pending`, which holds new readers
 * off so that a steady stream of readers cannot starve it.
 *
 * It meets the standard SharedMutex requirements, so std::shared_lock,
 * std::unique_lock and std::lock_guard work on it unchanged.
 */
class WordSharedMutex final {
public:
	WordSharedMutex() noexcept
	{
#if UML_WORD_SHARED_MUTEX_TSAN
		__tsan_mutex_create(this, __tsan_mutex_not_static);
#endif
	}

	~WordSharedMutex()
	{
#if UML_WORD_SHARED_MUTEX_TSAN
		__tsan_mutex_destroy(this, __tsan_mutex_not_static);
#endif
	}

	WordSharedMutex(const WordSharedMutex &) = delete;
	WordSharedMutex &operator=(const WordSharedMutex &) = delete;

	void lock() noexcept
	{
#if UML_WORD_SHARED_MUTEX_TSAN
		__tsan_mutex_pre_lock(this, 0);
#endif
		for (unsigned attempt = 0;; ++attempt) {
			auto state = state_.load(std::memory_order_relaxed);
			if ((state & ~(pending | sleepers)) == 0) {
				/* Taking the lock drops `pending`, which a writer still
				 * waiting sets again; the sleepers' mark stays for this
				 * writer's release to answer. */
				if (state_.compare_exchange_weak(state,
					writer | (state & sleepers),
					std::memory_order_acquire,
					std::memory_order_relaxed))
					break;
				continue;
			}
			if ((state & pending) == 0) {
				if (!state_.compare_exchange_weak(state, state | pending,
					    std::memory_order_relaxed,
					    std::memory_order_relaxed))
					continue;
				state |= pending;
			}
			wait(state, attempt);
		}
#if UML_WORD_SHARED_MUTEX_TSAN
		__tsan_mutex_post_lock(this, 0, 0);
#endif
	}

	[[nodiscard]] bool try_lock() noexcept
	{
#if UML_WORD_SHARED_MUTEX_TSAN
		__tsan_mutex_pre_lock(this, __tsan_mutex_try_lock);
#endif
		auto state = state_.load(std::memory_order_relaxed);
		const bool locked = (state & ~(pending | sleepers)) == 0 &&
			state_.compare_exchange_strong(state,
				writer | (state & sleepers),
				std::memory_order_acquire, std::memory_order_relaxed);
#if UML_WORD_SHARED_MUTEX_TSAN
		__tsan_mutex_post_lock(this, locked ? __tsan_mutex_try_lock :
			__tsan_mutex_try_lock | __tsan_mutex_try_lock_failed, 0);
#endif
		return locked;
	}

	void unlock() noexcept
	{
#if UML_WORD_SHARED_MUTEX_TSAN
		__tsan_mutex_pre_unlock(this, 0);
#endif
		/* A writer that arrived meanwhile left `pending` set; it stays.
		 * Every sleeper is woken, readers and writers alike, and one that
		 * still cannot enter marks the word again before it sleeps. */
		const auto previous = state_.fetch_and(~(writer | sleepers),
			std::memory_order_release);
		if ((previous & sleepers) != 0)
			wake();
#if UML_WORD_SHARED_MUTEX_TSAN
		__tsan_mutex_post_unlock(this, 0);
#endif
	}

	void lock_shared() noexcept
	{
#if UML_WORD_SHARED_MUTEX_TSAN
		__tsan_mutex_pre_lock(this, __tsan_mutex_read_lock);
#endif
		for (unsigned attempt = 0;; ++attempt) {
			auto state = state_.load(std::memory_order_relaxed);
			if ((state & (writer | pending)) == 0) {
				if (state_.compare_exchange_weak(state, state + reader,
					std::memory_order_acquire,
					std::memory_order_relaxed))
					break;
				continue;
			}
			wait(state, attempt);
		}
#if UML_WORD_SHARED_MUTEX_TSAN
		__tsan_mutex_post_lock(this, __tsan_mutex_read_lock, 0);
#endif
	}

	[[nodiscard]] bool try_lock_shared() noexcept
	{
#if UML_WORD_SHARED_MUTEX_TSAN
		__tsan_mutex_pre_lock(this,
			__tsan_mutex_read_lock | __tsan_mutex_try_lock);
#endif
		auto state = state_.load(std::memory_order_relaxed);
		const bool locked = (state & (writer | pending)) == 0 &&
			state_.compare_exchange_strong(state, state + reader,
				std::memory_order_acquire, std::memory_order_relaxed);
#if UML_WORD_SHARED_MUTEX_TSAN
		__tsan_mutex_post_lock(this, __tsan_mutex_read_lock |
			(locked ? __tsan_mutex_try_lock :
				__tsan_mutex_try_lock | __tsan_mutex_try_lock_failed), 0);
#endif
		return locked;
	}

	void unlock_shared() noexcept
	{
#if UML_WORD_SHARED_MUTEX_TSAN
		__tsan_mutex_pre_unlock(this, __tsan_mutex_read_lock);
#endif
		const auto previous = state_.fetch_sub(reader,
			std::memory_order_release);
		/* Only the last reader out can let a sleeping writer in. A reader
		 * asleep behind `pending` wakes with it and sleeps again until that
		 * writer's release. */
		if ((previous & sleepers) != 0 && (previous & readers) == reader &&
		    (state_.fetch_and(~sleepers, std::memory_order_relaxed) &
		     sleepers) != 0)
			wake();
#if UML_WORD_SHARED_MUTEX_TSAN
		__tsan_mutex_post_unlock(this, __tsan_mutex_read_lock);
#endif
	}

private:
	static constexpr std::uint64_t writer = 1;
	static constexpr std::uint64_t pending = 2;
	/* Some waiter sleeps, or is about to, on the word. */
	static constexpr std::uint64_t sleepers = 4;
	static constexpr std::uint64_t reader = 8;
	static constexpr std::uint64_t readers = ~(reader - 1);
	/* The holder is normally gone within a few hundred nanoseconds, well
	 * inside these spins. */
	static constexpr unsigned spins = 64;

	/* Waits for the word to change from `observed`, which kept the caller
	 * out: by spinning at first, and then asleep. A sleeper marks the word
	 * first and sleeps only while it still reads `observed` with the mark:
	 * a release that comes before the sleep changes the word, and one that
	 * comes after it finds the mark and wakes every sleeper. The release that
	 * clears the mark wakes after clearing it, so a sleeper that marked the
	 * word before is either woken or finds the word changed. */
	void wait(std::uint64_t observed, unsigned attempt) noexcept
	{
		if (attempt < spins) {
			__asm__ volatile("isb");
			return;
		}
		if ((observed & sleepers) == 0) {
			if (!state_.compare_exchange_weak(observed,
				    observed | sleepers, std::memory_order_relaxed,
				    std::memory_order_relaxed))
				return;
			observed |= sleepers;
		}
		/* An early return (a signal, a transient failure) only sends the
		 * caller round its loop again. The caller's errno is its own. */
		const int saved_errno = errno;
		(void)os_sync_wait_on_address(&state_, observed, sizeof(observed),
			OS_SYNC_WAIT_ON_ADDRESS_NONE);
		errno = saved_errno;
	}

	void wake() noexcept
	{
		const int saved_errno = errno;
		(void)os_sync_wake_by_address_all(&state_, sizeof(std::uint64_t),
			OS_SYNC_WAKE_BY_ADDRESS_NONE);
		errno = saved_errno;
	}

	static_assert(sizeof(std::atomic<std::uint64_t>) == sizeof(std::uint64_t) &&
		std::atomic<std::uint64_t>::is_always_lock_free,
		"the word is waited on in place");

	std::atomic<std::uint64_t> state_{};
};

} // namespace uml::memory
