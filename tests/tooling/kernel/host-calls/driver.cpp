// SPDX-License-Identifier: GPL-2.0-or-later
// Plays the kernel for the Darwin host workers (test_darwin_host_calls.py
// builds os-Darwin/host_call.c from the series): queues calls and checks how
// the workers start, finish, hand over and stop them.
#include <atomic>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <functional>
#include <mutex>
#include <set>
#include <thread>
#include <vector>

#include <os.h>

namespace {

int failures = 0;

void check(bool condition, const char *what, int line)
{
	if (!condition) {
		std::fprintf(stderr, "FAIL line %d: %s\n", line, what);
		failures++;
	}
}
#define CHECK(condition) check((condition), #condition, __LINE__)

std::mutex lock;
std::condition_variable changed;
// The vector raises: the CPU the worker named, and the vector.
std::vector<std::pair<int, int>> raises;
std::atomic<int> signal_masks{0};

// A call whose host function the test scripts.
struct Call {
	struct os_host_call call;
	std::function<long()> body;
};

long run_body(struct os_host_call *call)
{
	return reinterpret_cast<Call *>(call)->body();
}

void prepare(Call &call, int state, int cpu, std::function<long()> body)
{
	call = {};
	call.call.run = run_body;
	call.call.state = state;
	call.call.cpu = cpu;
	call.body = std::move(body);
}

template <typename Predicate>
bool wait_for(Predicate predicate)
{
	std::unique_lock<std::mutex> held(lock);
	return changed.wait_for(held, std::chrono::seconds(10), predicate);
}

// Every finished call the list holds now and later, until `count` are taken.
std::vector<struct os_host_call *> take(size_t count)
{
	std::vector<struct os_host_call *> taken;
	const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(10);
	while (taken.size() < count && std::chrono::steady_clock::now() < deadline) {
		for (struct os_host_call *call = os_host_calls_completed(); call; call = call->next)
			taken.push_back(call);
		std::this_thread::sleep_for(std::chrono::microseconds(200));
	}
	return taken;
}

} // namespace

extern "C" {

void os_fix_helper_thread_signals(void)
{
	signal_masks++;
}

void os_set_thread_name(const char *) {}

void os_send_host_call_ipi(int preferred, int vector)
{
	std::lock_guard<std::mutex> held(lock);
	raises.emplace_back(preferred, vector);
	changed.notify_all();
}

struct FileArguments {
	int op = -1;
	int fd = -1;
	const void *buffer = nullptr;
	long length = -1;
	unsigned long long offset = 0;
} file_arguments;

static int file_result(int op, int fd, const void *buffer, long length,
		       unsigned long long offset)
{
	file_arguments = {op, fd, buffer, length, offset};
	return 1000 + op;
}

int os_pread_file(int fd, void *buffer, int length, unsigned long long offset)
{
	return file_result(OS_HOST_FILE_PREAD, fd, buffer, length, offset);
}

int os_pwrite_file(int fd, const void *buffer, int length, unsigned long long offset)
{
	return file_result(OS_HOST_FILE_PWRITE, fd, buffer, length, offset);
}

int os_preadv_file(int fd, const struct os_iovec *vector, int count,
		   unsigned long long offset)
{
	return file_result(OS_HOST_FILE_PREADV, fd, vector, count, offset);
}

int os_pwritev_file(int fd, const struct os_iovec *vector, int count,
		    unsigned long long offset)
{
	return file_result(OS_HOST_FILE_PWRITEV, fd, vector, count, offset);
}

int os_sync_file(int fd)
{
	return file_result(OS_HOST_FILE_FSYNC, fd, nullptr, 0, 0);
}

int os_falloc_punch(int fd, unsigned long long offset, int length)
{
	return file_result(OS_HOST_FILE_PUNCH, fd, nullptr, length, offset);
}

int os_falloc_zeroes(int fd, unsigned long long offset, int length)
{
	return file_result(OS_HOST_FILE_ZEROES, fd, nullptr, length, offset);
}

} // extern "C"

int main()
{
	// Calls end through the completion list, each once, with its result,
	// and every finished call raises the vector for the CPU that queued it.
	{
		CHECK(os_host_calls_start(3, 5) == 3);
		std::vector<Call> calls(40);
		std::mutex seen_lock;
		std::set<std::thread::id> threads;
		for (size_t i = 0; i < calls.size(); i++)
			prepare(calls[i], OS_HOST_CALL_INTERRUPT, static_cast<int>(i % 4), [&, i] {
				{
					std::lock_guard<std::mutex> held(seen_lock);
					threads.insert(std::this_thread::get_id());
				}
				std::this_thread::sleep_for(std::chrono::microseconds(300));
				return static_cast<long>(i * 3);
			});
		for (Call &call : calls)
			os_host_call_queue(&call.call);
		const auto taken = take(calls.size());
		CHECK(taken.size() == calls.size());
		std::set<struct os_host_call *> unique(taken.begin(), taken.end());
		CHECK(unique.size() == calls.size());
		for (size_t i = 0; i < calls.size(); i++) {
			CHECK(unique.count(&calls[i].call) == 1);
			CHECK(calls[i].call.result == static_cast<long>(i * 3));
		}
		CHECK(wait_for([&] { return raises.size() == calls.size(); }));
		{
			std::lock_guard<std::mutex> held(lock);
			std::vector<int> per_cpu(4);
			for (const auto &raise : raises) {
				CHECK(raise.second == 5);
				if (raise.first >= 0 && raise.first < 4)
					per_cpu[raise.first]++;
			}
			for (int count : per_cpu)
				CHECK(count == 10);
			raises.clear();
		}
		CHECK(threads.size() > 1 && threads.size() <= 3);
		os_host_calls_stop();
		CHECK(signal_masks == 3);
	}

	// One worker starts calls in the order they were queued.
	{
		CHECK(os_host_calls_start(1, 5) == 1);
		std::vector<Call> calls(10);
		std::vector<int> order;
		std::mutex order_lock;
		for (size_t i = 0; i < calls.size(); i++)
			prepare(calls[i], OS_HOST_CALL_INTERRUPT, 0, [&, i] {
				std::lock_guard<std::mutex> held(order_lock);
				order.push_back(static_cast<int>(i));
				return 0L;
			});
		for (Call &call : calls)
			os_host_call_queue(&call.call);
		CHECK(take(calls.size()).size() == calls.size());
		CHECK(order == std::vector<int>({0, 1, 2, 3, 4, 5, 6, 7, 8, 9}));
		os_host_calls_stop();
		std::lock_guard<std::mutex> held(lock);
		raises.clear();
	}

	// A call whose caller still spins is handed over: it finishes, and
	// neither goes on the list nor raises the vector.
	{
		CHECK(os_host_calls_start(2, 5) == 2);
		Call call;
		prepare(call, OS_HOST_CALL_SPIN, 1, [] { return 77L; });
		os_host_call_queue(&call.call);
		const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(10);
		while (__atomic_load_n(&call.call.state, __ATOMIC_ACQUIRE) != OS_HOST_CALL_FINISHED &&
		       std::chrono::steady_clock::now() < deadline)
			std::this_thread::yield();
		CHECK(__atomic_load_n(&call.call.state, __ATOMIC_ACQUIRE) == OS_HOST_CALL_FINISHED);
		CHECK(call.call.result == 77);
		os_host_calls_drain();
		CHECK(os_host_calls_completed() == nullptr);
		std::lock_guard<std::mutex> held(lock);
		CHECK(raises.empty());
	}

	// A drain returns once every queued call has run.
	{
		std::vector<Call> calls(6);
		std::atomic<int> ran{0};
		for (Call &call : calls)
			prepare(call, OS_HOST_CALL_INTERRUPT, 0, [&] {
				std::this_thread::sleep_for(std::chrono::milliseconds(20));
				ran++;
				return 0L;
			});
		for (Call &call : calls)
			os_host_call_queue(&call.call);
		os_host_calls_drain();
		CHECK(ran == 6);
		CHECK(take(calls.size()).size() == calls.size());
		os_host_calls_stop();
		std::lock_guard<std::mutex> held(lock);
		raises.clear();
	}

	// A stop lets the call under way finish and abandons the queued ones.
	{
		CHECK(os_host_calls_start(1, 5) == 1);
		std::mutex gate_lock;
		std::condition_variable gate;
		bool started = false;
		bool open = false;
		std::atomic<int> ran{0};
		std::vector<Call> calls(4);
		prepare(calls[0], OS_HOST_CALL_INTERRUPT, 0, [&] {
			std::unique_lock<std::mutex> held(gate_lock);
			started = true;
			gate.notify_all();
			gate.wait(held, [&] { return open; });
			ran++;
			return 0L;
		});
		for (size_t i = 1; i < calls.size(); i++)
			prepare(calls[i], OS_HOST_CALL_INTERRUPT, 0, [&] { ran++; return 0L; });
		for (Call &call : calls)
			os_host_call_queue(&call.call);
		{
			std::unique_lock<std::mutex> held(gate_lock);
			CHECK(gate.wait_for(held, std::chrono::seconds(10), [&] { return started; }));
		}
		std::thread stopper([] { os_host_calls_stop(); });
		std::this_thread::sleep_for(std::chrono::milliseconds(50));
		{
			std::lock_guard<std::mutex> held(gate_lock);
			open = true;
			gate.notify_all();
		}
		stopper.join();
		CHECK(ran == 1);
		// A drain after the stop does not wait for the abandoned calls.
		os_host_calls_drain();
		os_host_calls_completed();
		std::lock_guard<std::mutex> held(lock);
		raises.clear();
	}

	// A file call reaches the os function of its operation, with its
	// arguments, and an unknown operation fails.
	{
		struct os_host_file_call file = {};
		struct os_iovec vector[2] = {};
		file.op = OS_HOST_FILE_PREADV;
		file.fd = 9;
		file.buffer = vector;
		file.length = 2;
		file.offset = 4096;
		CHECK(os_host_file_call_run(&file.call) == 1000 + OS_HOST_FILE_PREADV);
		CHECK(file_arguments.fd == 9 && file_arguments.buffer == vector &&
		      file_arguments.length == 2 && file_arguments.offset == 4096);
		file.op = OS_HOST_FILE_PUNCH;
		file.length = 1 << 20;
		CHECK(os_host_file_call_run(&file.call) == 1000 + OS_HOST_FILE_PUNCH);
		CHECK(file_arguments.length == 1 << 20 && file_arguments.offset == 4096);
		file.op = static_cast<enum os_host_file_op>(99);
		CHECK(os_host_file_call_run(&file.call) == -EINVAL);
	}

	if (failures) {
		std::fprintf(stderr, "%d checks failed\n", failures);
		return 1;
	}
	std::puts("PASS host calls: completion list and vector, order, spinning caller, "
		  "drain, stop, file calls");
	return 0;
}
