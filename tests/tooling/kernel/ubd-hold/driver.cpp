// SPDX-License-Identifier: GPL-2.0-or-later
// Scripts the host's answers to the UBD driver's held-request functions and
// vectored transfers (test_darwin_ubd_hold.py builds them from the series) and
// checks what the driver does with each: which failures it holds, how long it
// waits, what it redoes and what it prints, and where a vector that the host
// transfers in part continues.
#include <algorithm>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <functional>
#include <string>
#include <utility>
#include <vector>

extern "C" {
#include "kernel.h"
void test_run(struct ubd *, struct io_thread_req *, char *, unsigned long,
	      unsigned long);
void test_set_stopped(bool);
int test_vector_capacity(void);
void test_vector_reset(u64 offset);
void test_vector_add(void *base, unsigned long length);
bool test_vector_run(struct ubd *, struct io_thread_req *);
unsigned long jiffies = 1000;
}

namespace {

struct Attempt {
	std::string what;
	u64 entry_offset;
	unsigned long length;
	unsigned long byte_offset;
	char *buffer;
};

// One vectored host call: its direction, file, offset and buffers.
struct VectorCall {
	bool read;
	int fd;
	unsigned long long offset;
	std::vector<std::pair<char *, unsigned long>> buffers;
};

std::vector<VectorCall> vector_calls;
// What each vectored call returns; an empty script transfers everything.
std::deque<int> vector_script;

std::vector<Attempt> attempts;
std::deque<int> script;  // the status of each attempt; an empty script is OK
bool advance_on_failure = false;
std::vector<unsigned long> waits;
std::vector<std::string> lines;
std::function<void(size_t)> on_wait;
int failures = 0;

void check(bool condition, const char *what, int line)
{
	if (!condition) {
		std::fprintf(stderr, "FAIL line %d: %s\n", line, what);
		failures++;
	}
}
#define CHECK(condition) check((condition), #condition, __LINE__)

void attempt(const char *what, struct io_thread_req *request,
	     unsigned long length, unsigned long byte_offset,
	     char *buffer = nullptr)
{
	attempts.push_back({what, request->offset, length, byte_offset, buffer});
	int status = BLK_STS_OK;
	if (!script.empty()) {
		status = script.front();
		script.pop_front();
	}
	request->error = (blk_status_t)status;
	if (status == BLK_STS_OK || advance_on_failure)
		request->offset += length;
}

struct Fixture {
	struct request request;
	struct request_queue queue;
	struct io_thread_req io;
	struct gendisk disk;
	struct gendisk unassigned;  // what dev->disk names while a disk is added
	struct ubd dev;

	Fixture(enum req_op op, bool direct = true, u64 offset = 4096 * 7)
	{
		attempts.clear();
		script.clear();
		waits.clear();
		lines.clear();
		on_wait = nullptr;
		advance_on_failure = false;
		jiffies = 1000;
		test_set_stopped(false);
		request.op = op;
		request.q = &queue;
		queue.disk = &disk;
		io = {&request, direct, offset, BLK_STS_OK, {7, 7}};
		vector_calls.clear();
		vector_script.clear();
		std::strcpy(disk.disk_name, "ubdb");
		// The driver may run a request before it assigns dev->disk, so the
		// lines must name the disk through the request's queue.
		std::strcpy(unassigned.disk_name, "not the request's disk");
		dev = {&unassigned};
	}
	void run(unsigned long length = 4096, unsigned long byte_offset = 4096 * 7)
	{
		static char buffer[4096];
		test_run(&dev, &io, buffer, length, byte_offset);
	}
};

}  // namespace

extern "C" {

void darwin_ubd_do_segment(struct ubd *, struct io_thread_req *io_req,
			   char *buffer, unsigned long length,
			   unsigned long byte_offset)
{
	attempt("segment", io_req, length, byte_offset, buffer);
}

static int vector_call(bool read, int fd, const struct os_iovec *vector,
		       int count, unsigned long long offset)
{
	VectorCall call{read, fd, offset, {}};
	long total = 0;
	for (int i = 0; i < count; i++) {
		call.buffers.emplace_back(static_cast<char *>(vector[i].base),
					  vector[i].length);
		total += static_cast<long>(vector[i].length);
	}
	vector_calls.push_back(call);
	int result = static_cast<int>(total);
	if (!vector_script.empty()) {
		result = vector_script.front();
		vector_script.pop_front();
	}
	// A read fills what it transferred with 'r'.
	for (int i = 0, left = result; read && i < count && left > 0; i++) {
		const int part = std::min<int>(left,
			static_cast<int>(vector[i].length));
		std::memset(vector[i].base, 'r', part);
		left -= part;
	}
	return result;
}

long darwin_ubd_preadv(struct io_thread_req *io_req,
		       const struct os_iovec *vector, int count, u64 offset)
{
	return vector_call(true, io_req->fds[0], vector, count, offset);
}

long darwin_ubd_pwritev(struct io_thread_req *io_req,
			const struct os_iovec *vector, int count, u64 offset)
{
	return vector_call(false, io_req->fds[0], vector, count, offset);
}

// The driver's own mapping, for the errors these functions see.
int map_error(int error_code)
{
	switch (error_code) {
	case 0:
		return BLK_STS_OK;
	case ENOSPC:
		return BLK_STS_NOSPC;
	}
	return BLK_STS_IOERR;
}

void do_io(struct io_thread_req *req, struct io_desc *desc)
{
	CHECK(desc == nullptr);
	attempt("flush", req, 0, 0);
}

void test_print(const char *level, const char *format, ...)
{
	char text[256];
	va_list arguments;
	va_start(arguments, format);
	std::vsnprintf(text, sizeof(text), format, arguments);
	va_end(arguments);
	std::string line = text;
	CHECK(!line.empty() && line.back() == '\n');
	if (!line.empty())
		line.pop_back();
	lines.push_back(std::string(level) + ": " + line);
}

void test_wait(unsigned long timeout)
{
	if (waits.size() >= 100) {
		std::fputs("FAIL: a hold that never ends\n", stderr);
		std::exit(1);
	}
	waits.push_back(timeout);
	jiffies += timeout;
	if (on_wait)
		on_wait(waits.size());
}

}  // extern "C"

static bool is(const std::vector<unsigned long> &actual,
	       std::initializer_list<unsigned long> expected)
{
	return actual == std::vector<unsigned long>(expected);
}

int main()
{
	// An ordinary write is one attempt, no wait and no line.
	{
		Fixture f(REQ_OP_WRITE);
		f.run();
		CHECK(attempts.size() == 1 && waits.empty() && lines.empty());
		CHECK(f.io.error == BLK_STS_OK && f.io.offset == 4096 * 8);
	}

	// A write refused for want of space is redone, from the same offset and
	// with the same buffer window, after waits that double from 10 ms. The
	// driver says so once when the hold begins and once when it ends.
	{
		Fixture f(REQ_OP_WRITE);
		script = {BLK_STS_NOSPC, BLK_STS_NOSPC, BLK_STS_NOSPC};
		f.run();
		CHECK(attempts.size() == 4);
		for (const Attempt &a : attempts)
			CHECK(a.what == "segment" && a.entry_offset == 4096 * 7 &&
			      a.length == 4096 && a.byte_offset == 4096 * 7);
		CHECK(is(waits, {10, 20, 40}));
		CHECK(f.io.error == BLK_STS_OK && f.io.offset == 4096 * 8);
		CHECK(lines.size() == 2);
		CHECK(lines.size() == 2 &&
		      lines[0] == "warn: ubdb: host storage is full; holding I/O "
				  "until it has room");
		CHECK(lines.size() == 2 &&
		      lines[1] == "info: ubdb: host storage has room again after "
				  "70 ms; I/O resumed");
	}

	// The wait stops growing at one second, and a long hold is still two lines.
	{
		Fixture f(REQ_OP_WRITE);
		for (int i = 0; i < 12; i++)
			script.push_back(BLK_STS_NOSPC);
		f.run();
		CHECK(is(waits, {10, 20, 40, 80, 160, 320, 640, 1000, 1000, 1000,
				 1000, 1000}));
		CHECK(attempts.size() == 13 && lines.size() == 2);
		CHECK(f.io.error == BLK_STS_OK);
	}

	// A write that advances the offset before it fails, as a COW update of the
	// bitmap does, is redone from the offset it started at.
	{
		Fixture f(REQ_OP_WRITE);
		advance_on_failure = true;
		script = {BLK_STS_NOSPC, BLK_STS_NOSPC};
		f.run();
		CHECK(attempts.size() == 3);
		for (const Attempt &a : attempts)
			CHECK(a.entry_offset == 4096 * 7);
		CHECK(f.io.offset == 4096 * 8 && f.io.error == BLK_STS_OK);
	}

	// A flush and a write of zeroes are held like a write.
	{
		Fixture f(REQ_OP_FLUSH);
		script = {BLK_STS_NOSPC};
		f.run(0, 0);
		CHECK(attempts.size() == 2 && attempts[0].what == "flush" &&
		      attempts[1].what == "flush" && is(waits, {10}));
		CHECK(f.io.error == BLK_STS_OK && lines.size() == 2);
	}
	{
		Fixture f(REQ_OP_WRITE_ZEROES);
		script = {BLK_STS_NOSPC, BLK_STS_NOSPC};
		f.run(1 << 20, 4096 * 7);
		CHECK(attempts.size() == 3 && is(waits, {10, 20}));
		CHECK(f.io.error == BLK_STS_OK);
	}

	// A discard is never held: it fails as it always did, silently.
	{
		Fixture f(REQ_OP_DISCARD);
		script = {BLK_STS_NOSPC};
		f.run(1 << 20, 4096 * 7);
		CHECK(attempts.size() == 1 && waits.empty() && lines.empty());
		CHECK(f.io.error == BLK_STS_NOSPC);
	}

	// A COW disk is never held.
	{
		Fixture f(REQ_OP_WRITE, false);
		script = {BLK_STS_NOSPC};
		f.run();
		CHECK(attempts.size() == 1 && waits.empty() && lines.empty());
		CHECK(f.io.error == BLK_STS_NOSPC);
	}

	// Every other failure ends the request at once, as before.
	for (int status : {BLK_STS_IOERR, BLK_STS_NOTSUPP}) {
		Fixture f(REQ_OP_WRITE);
		script = {status};
		f.run();
		CHECK(attempts.size() == 1 && waits.empty() && lines.empty());
		CHECK(f.io.error == status);
	}

	// Once the exitcall has begun, a refusal is not held.
	{
		Fixture f(REQ_OP_WRITE);
		test_set_stopped(true);
		script = {BLK_STS_NOSPC};
		f.run();
		CHECK(attempts.size() == 1 && waits.empty() && lines.empty());
		CHECK(f.io.error == BLK_STS_NOSPC);
	}

	// A hold that the exitcall ends stops waiting, tries once more, and then
	// fails the request with the status it has. It never says the space is
	// back.
	{
		Fixture f(REQ_OP_WRITE);
		for (int i = 0; i < 20; i++)
			script.push_back(BLK_STS_NOSPC);
		on_wait = [](size_t n) {
			if (n == 2)
				test_set_stopped(true);
		};
		f.run();
		CHECK(is(waits, {10, 20}));
		CHECK(attempts.size() == 3 && f.io.error == BLK_STS_NOSPC);
		CHECK(lines.size() == 1 && lines[0].rfind("warn: ", 0) == 0);
	}

	// A hold ends in another failure without claiming the space came back.
	{
		Fixture f(REQ_OP_WRITE);
		script = {BLK_STS_NOSPC, BLK_STS_IOERR};
		f.run();
		CHECK(attempts.size() == 2 && f.io.error == BLK_STS_IOERR);
		CHECK(lines.size() == 1);
	}

	// A vector the host transfers whole is one call from the vector's
	// offset, through the request's file, with every buffer in order.
	{
		Fixture f(REQ_OP_READ);
		static char a[4096], b[8192], c[4096];
		test_vector_reset(4096 * 7);
		test_vector_add(a, sizeof(a));
		test_vector_add(b, sizeof(b));
		test_vector_add(c, sizeof(c));
		CHECK(test_vector_run(&f.dev, &f.io));
		CHECK(vector_calls.size() == 1 && vector_calls[0].read &&
		      vector_calls[0].fd == 7 &&
		      vector_calls[0].offset == 4096 * 7 &&
		      vector_calls[0].buffers.size() == 3 &&
		      vector_calls[0].buffers[1].first == b &&
		      vector_calls[0].buffers[1].second == sizeof(b));
		CHECK(f.io.error == BLK_STS_OK && attempts.empty());
	}

	// A short transfer continues inside the buffer it stopped in, and an
	// interrupted call is made again.
	{
		Fixture f(REQ_OP_WRITE);
		static char a[4096], b[8192], c[4096];
		test_vector_reset(4096 * 7);
		test_vector_add(a, sizeof(a));
		test_vector_add(b, sizeof(b));
		test_vector_add(c, sizeof(c));
		vector_script = {5000, -EINTR, 4000};
		CHECK(test_vector_run(&f.dev, &f.io));
		CHECK(vector_calls.size() == 4);
		if (vector_calls.size() == 4) {
			const VectorCall &second = vector_calls[1];
			CHECK(!second.read && second.offset == 4096 * 7 + 5000 &&
			      second.buffers.size() == 2 &&
			      second.buffers[0].first == b + 904 &&
			      second.buffers[0].second == sizeof(b) - 904);
			CHECK(vector_calls[2].offset == second.offset);
			const VectorCall &last = vector_calls[3];
			CHECK(last.offset == 4096 * 7 + 9000 &&
			      last.buffers.size() == 2 &&
			      last.buffers[0].first == b + 4904 &&
			      last.buffers[1].first == c);
		}
		CHECK(f.io.error == BLK_STS_OK && attempts.empty());
	}

	// A vector of the most buffers is one call.
	{
		Fixture f(REQ_OP_READ);
		static char pages[64][4096];
		const int capacity = test_vector_capacity();
		CHECK(capacity > 1 && capacity <= 64);
		test_vector_reset(0);
		for (int i = 0; i < capacity; i++)
			test_vector_add(pages[i], sizeof(pages[i]));
		CHECK(test_vector_run(&f.dev, &f.io));
		CHECK(vector_calls.size() == 1 &&
		      static_cast<int>(vector_calls[0].buffers.size()) == capacity);
	}

	// A read past the end of the file reads zeroes from where it ended.
	{
		Fixture f(REQ_OP_READ);
		static char a[4096], b[4096];
		std::memset(a, 'x', sizeof(a));
		std::memset(b, 'x', sizeof(b));
		test_vector_reset(0);
		test_vector_add(a, sizeof(a));
		test_vector_add(b, sizeof(b));
		vector_script = {1000, 0};
		CHECK(test_vector_run(&f.dev, &f.io));
		CHECK(a[999] == 'r' && a[1000] == 0 && a[4095] == 0 && b[0] == 0 &&
		      b[4095] == 0);
		CHECK(f.io.error == BLK_STS_OK && vector_calls.size() == 2);
	}

	// A write that transfers nothing, or a read that fails, fails the
	// request at once.
	{
		Fixture f(REQ_OP_WRITE);
		static char a[4096];
		test_vector_reset(0);
		test_vector_add(a, sizeof(a));
		vector_script = {0};
		CHECK(!test_vector_run(&f.dev, &f.io));
		CHECK(f.io.error == BLK_STS_IOERR && attempts.empty() &&
		      vector_calls.size() == 1);
	}
	{
		Fixture f(REQ_OP_READ);
		static char a[4096];
		test_vector_reset(0);
		test_vector_add(a, sizeof(a));
		vector_script = {-ENOSPC};
		CHECK(!test_vector_run(&f.dev, &f.io));
		CHECK(f.io.error == BLK_STS_NOSPC && attempts.empty() &&
		      waits.empty());
	}

	// A write the host refuses for want of space is redone a buffer at a
	// time, each from its own offset and held as a segment is: the buffer the
	// host still refuses waits and is redone until it has room.
	{
		Fixture f(REQ_OP_WRITE);
		static char a[4096], b[8192], c[4096];
		test_vector_reset(4096 * 7);
		test_vector_add(a, sizeof(a));
		test_vector_add(b, sizeof(b));
		test_vector_add(c, sizeof(c));
		vector_script = {4096, -ENOSPC};
		script = {BLK_STS_OK, BLK_STS_NOSPC, BLK_STS_NOSPC, BLK_STS_OK,
			  BLK_STS_OK};
		CHECK(test_vector_run(&f.dev, &f.io));
		CHECK(vector_calls.size() == 2);
		CHECK(attempts.size() == 5);
		if (attempts.size() == 5) {
			CHECK(attempts[0].buffer == a &&
			      attempts[0].entry_offset == 4096 * 7 &&
			      attempts[0].byte_offset == 4096 * 7);
			for (int i = 1; i < 4; i++)
				CHECK(attempts[i].buffer == b &&
				      attempts[i].length == sizeof(b) &&
				      attempts[i].entry_offset == 4096 * 8 &&
				      attempts[i].byte_offset == 4096 * 8);
			CHECK(attempts[4].buffer == c &&
			      attempts[4].entry_offset == 4096 * 10);
		}
		CHECK(is(waits, {10, 20}) && lines.size() == 2);
		CHECK(f.io.error == BLK_STS_OK);
	}

	// The redo of a refused vector ends at the first buffer that fails.
	{
		Fixture f(REQ_OP_WRITE);
		static char a[4096], b[4096];
		test_vector_reset(0);
		test_vector_add(a, sizeof(a));
		test_vector_add(b, sizeof(b));
		vector_script = {-ENOSPC};
		script = {BLK_STS_IOERR};
		CHECK(!test_vector_run(&f.dev, &f.io));
		CHECK(attempts.size() == 1 && f.io.error == BLK_STS_IOERR);
	}

	if (failures) {
		std::fprintf(stderr, "%d checks failed\n", failures);
		return 1;
	}
	std::puts("PASS UBD hold: redo from the failed segment, back-off, one line per "
		  "hold, no hold for discard, COW, other errors or a stopped driver; "
		  "vectors continue a short transfer, read zeroes past the end and "
		  "redo a refused write a buffer at a time");
	return 0;
}
