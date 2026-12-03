// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "cpu/aot_selection.hpp"
#include "cpu/arm64/cpu_state.hpp"
#include "cpu/execution_types.hpp"
#include "memory/static_guest_memory.hpp"
#include "memory/tlb.hpp"

#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <type_traits>

/* Ahead-of-time native code for the Android image's own arm64 libraries
 * (docs/architecture.md, "Ahead-of-time code"). The framework holds one
 * generated blob (tools/aot/rewrite.py): the entry routine, one unit of
 * rewritten code per library with its entry table and page digests. This
 * header is the whole boundary the gadget executor sees. Counters, reports
 * and test switches are in aot_diagnostics.hpp and exist only in builds that
 * set UML_AOT_DIAGNOSTICS. */
namespace uml::cpu::arm64::aot {

/* Whether AOT code may be entered. Decided by the select() of each run, before
 * its first executor, which reads the answer once when it is made; a process
 * whose launch selected nothing has it off (a diagnostics build, which tests
 * drive without a launch, takes the environment's answer: on unless
 * DARWIN_UML_AOT=0). Always off when the framework's blob is not valid. */
[[nodiscard]] bool enabled() noexcept;

/* The release the framework's blob was made from, as its header names it
 * (the ID points into the blob); empty when the blob is not valid. */
[[nodiscard]] std::optional<::uml::cpu::AotRelease> embedded_release() noexcept;

/* Where the framework's blob lies, for the host-side guest sampler: a host PC
 * in [begin, end) is in the entry routine or a unit, and its offset from begin
 * places it in a library (tools/aot/rewrite.py: build_blob). Both null when
 * the blob is not valid. */
struct BlobRange final {
	const std::uint8_t *begin{};
	const std::uint8_t *end{};
};
[[nodiscard]] BlobRange blob_range() noexcept;

/* A launch's own word (--aot=) and the release it boots (null for a guest
 * that is not an Android release). The blob runs only with the release it
 * was made from: `automatic` is on (unless DARWIN_UML_AOT=0) only for that
 * release, and `on` fails for any other release or none. The decision is made
 * before any executor, so a launch the blob does not fit allocates nothing
 * of it. A run that starts again in the process (a guest restart) decides
 * again: a release the blob no longer fits is off, and a session that ran
 * without the component does not turn it on, so `automatic` runs on the
 * engine. False when it cannot be kept: `on` for a framework whose blob is not
 * valid, for a release it does not fit, or in a session that already runs
 * without it. */
[[nodiscard]] bool select(::uml::cpu::AotSelection selection,
	const ::uml::cpu::AotRelease *release) noexcept;

/* The end of a session: Android's clean power-off, whose guest was released to
 * the process, so that no executor of it exists. The next session's select()
 * chooses again, which a start without the component would otherwise forbid
 * for the rest of the process (the loader reuses it). A restart inside a
 * session is no end and keeps what its session chose. Nothing about a release
 * is remembered: select() validates it at every boot. */
void end_session() noexcept;

/* The session's choice as it stands, and putting it back: a start that took
 * the choice and then failed before its guest ran leaves the process as it
 * was. The value means nothing but to restore_choice(). */
[[nodiscard]] int choice() noexcept;
void restore_choice(int choice) noexcept;

/* Why an entry was refused, for the diagnostics build's counters. */
enum class Refusal : unsigned {
	tbi_disabled,
	sp_misaligned,
	exclusive_monitor,
	fp_environment,
	short_entry,
	count,
};
void note_refusal(Refusal reason) noexcept;
/* Where a diagnostics build's test hook runs: after the dispatcher read the
 * address space's sequences, before anything is looked up (nothing in a
 * production build). */
void note_run_start() noexcept;
/* A number that changes when a diagnostics build's tests switch the
 * component on or off: the engine forgets what it learned about instructions
 * that faulted and about short entries (always 0 in a production build). */
[[nodiscard]] std::uint64_t learning_epoch() noexcept;
/* Bracket the engine's execution of one instruction rewritten code left to
 * it (counted and timed in a diagnostics build only). */
[[nodiscard]] std::uint64_t step_begin() noexcept;
void step_end(std::uint64_t began) noexcept;

/* Why AOT code returned; the numbers are the generator's. */
enum class Reason : std::uint64_t {
	budget = 0,
	branch = 1,
	step = 2,
};

/* `retired` is the budget the entry used up. In the product layout charge
 * points pay for the run that follows them in advance, so it is not a count
 * of instructions (a single RET reports 33); a build rewritten with
 * UML_AOT_COUNT_RETIRED reports the exact count. */
struct EnterResult final {
	Reason reason;
	std::uint64_t retired;
};

/* One guest instruction the rewritten code can be entered at. `pages` is
 * the state of the text pages of the instance it is in: byte p is 1 once
 * text page p matched its stored hash (rewritten code reads it
 * where it leaves a page; the binder alone writes it, between entries). */
struct Hit final {
	const void *native{};
	std::uint64_t bias{};
	std::uint32_t instance{};
	std::uint32_t library{};
	const std::uint8_t *pages{};
};

/* A library instance rewritten code may branch to. The thunk generated for
 * a cross-library branch reads `bias` and `pages` (tools/aot/rewrite.py:
 * CROSS_BIAS, CROSS_PAGES). */
struct CrossEntry final {
	std::uint64_t low;
	std::uint64_t high;
	std::uint64_t bias;
	const std::uint8_t *pages;
	std::uint32_t library;
	std::uint32_t reserved;
};
static_assert(offsetof(CrossEntry, bias) == 16 &&
	offsetof(CrossEntry, pages) == 24);

/* The answer of a cross-library lookup: the native code of a guest address
 * in another library instance, and that instance's entry. */
struct Target final {
	const void *native;
	const CrossEntry *entry;
};

/* What the dispatcher would end an entry for, which rewritten code whose
 * budget ran out asks the host about instead of leaving (CrossTable::poll):
 * the run's interrupt token, the executor's renewal ask, the address space's
 * interrupt, code-change and mapping-change sequences as the dispatcher read
 * them, and the budget the run has left. While none of them moved the entry
 * goes on with a new budget, so every one of them is still looked at within
 * the same budget of rewritten code as when the entry left at each. */
struct Poll final {
	::uml::cpu::InterruptToken interrupt;
	void *context;
	std::uint64_t code_changes;
	std::uint64_t mapping_changes;
	/* The executor's renewal ask; null when it has none or it stands. */
	const std::atomic<bool> *renew;
	/* The units the entry may use in all before the run's budget is spent. */
	std::uint64_t allowance;
};

/* Move `size` bytes between `data` and the guest pages at `address` in the
 * direction `access` (0 read, 1 write), every page translated first: 1, or 0
 * when one cannot be (nothing moved). */
using Transfer = std::uint32_t (*)(::uml::memory::Tlb *tlb,
	std::uint64_t address, void *data, std::size_t size,
	std::uint32_t access) noexcept;

/* What rewritten code asks the host for, and the libraries it may branch to
 * without leaving: the instances of the entered address space. The first
 * four members are called by the generated refill, lookup, MOPS and budget
 * thunks (tools/aot/rewrite.py: XTAB_*); the generated code also reads
 * `host_features`, `transfer`, `version` and `remembered`, and everything
 * else is the host's alone.
 *
 * One table belongs to one binder and so to one executor thread: that thread
 * rebuilds it (Binder::cross) and the rewritten code it runs reads it, never
 * at the same time and never from another thread. */
struct CrossTable final {
	/* The instances of one address space the table holds; one more is left
	 * to the engine. The hint names an entry in a byte. */
	static constexpr std::size_t capacity = 128;
	static_assert(capacity < 255);
	/* A lookup's guess is kept per 2^hint_shift bytes of address, folded to
	 * 2^hint_bits slots. */
	static constexpr unsigned hint_shift = 18;
	static constexpr unsigned hint_bits = 9;
	static constexpr std::size_t hint_slots = std::size_t{1} << hint_bits;
	[[nodiscard]] static constexpr std::size_t hint_slot(
		std::uint64_t address) noexcept
	{
		return static_cast<std::size_t>((address >> hint_shift) ^
			(address >> (hint_shift + hint_bits))) & (hint_slots - 1);
	}
	/* Where the blob's generated code reads `version` (tools/aot/rewrite.py:
	 * XTAB_VERSION); `remembered` follows at the next 64 bytes. */
	static constexpr std::size_t version_offset = 2616;
	using Entry = CrossEntry;
	/* Fill the TLB entry of an access: `address` is the address the probe
	 * formed (the last byte of an access of more than one byte) and `code`
	 * is 0 or 1 (read or write) | bytes << 8. Answers whether the entry now
	 * holds the page and the access fits in it. */
	std::uint64_t (*refill)(void *tlb, std::uint64_t address,
		std::uint64_t code) noexcept;
	Target (*lookup)(const CrossTable *table, std::uint64_t address) noexcept;
	/* The epilogue of a memory copy or set (FEAT_MOPS) when the thunk's own
	 * fast path does not apply. `registers` holds the destination, count and
	 * source (the fill value of a set) and the flags, in that order; the
	 * three are updated as the engine's epilogue does. `kind` is 0 for CPYF,
	 * 1 for CPY and 2 for SET. Answers 1 when the epilogue completed, 0 when
	 * it stopped at a fault (the registers are committed to the region the
	 * fault is in) and 2 when the registers cannot have come from the
	 * prologue. */
	std::uint64_t (*mops)(CpuState *cpu, ::uml::memory::Tlb *tlb,
		std::uint64_t *registers, std::uint64_t kind) noexcept;
	/* The entry's budget ran out after `used` units: answers the units it
	 * may run on without leaving, or 0 to leave (`poll_state` null, or
	 * anything the dispatcher stops for has moved). Null: always leave. */
	std::uint64_t (*poll)(const CrossTable *table,
		std::uint64_t used) noexcept;
	/* The optional host features the executor's profile has, a bit each
	 * (host_feature_*): rewritten code runs an instruction of one as the
	 * host's own only when its bit is set, and steps it otherwise. */
	std::uint64_t host_features{};
	/* The engine's transfer of a crossing access's bytes
	 * (uml_arm64_memory_transfer, which the executor names): a crossing
	 * site of tools/aot/crossing.py moves its bytes through it. */
	Transfer transfer{};
	std::uint64_t count{};
	/* Set by seal(): the entries are not empty and none overlaps the next,
	 * so at most one holds any address (the first one then is that one) and
	 * the nearest entry at or below an address is the only one that can. */
	bool indexed{};
	/* A guess for each slot of the address: the entry that last held an
	 * address of it. Only a guess: find() uses one only when it is below
	 * `count` and its entry holds the address, so that what an older table
	 * left in a slot cannot change an answer, and it learns a slot only
	 * from the answer of the search that found it. */
	mutable std::array<std::uint8_t, hint_slots> hint{};
	/* Unused: the members before keep `version` at its offset. */
	std::array<std::uint8_t, version_offset - 7 * sizeof(std::uint64_t) -
		sizeof(bool) - hint_slots> spare{};
	/* The lookups this set of entries answered, which rewritten code reads
	 * itself before it asks (tools/aot/rewrite.py: XTAB_VERSION,
	 * XTAB_REMEMBERED): a target's set is remembered_set() of it, either
	 * of the set's two slots may hold it (the host fills the first and moves
	 * what it held to the second), and the key is the target XOR the
	 * version << 48, so a slot holds for the version it was filled under.
	 * The binder starts a new version whenever it changes the entries. A hit
	 * still tests the target page's state, as the full lookup does; a slot
	 * with no native code says no instance of these entries holds the
	 * target (none covers it, or its library has no code there), which only
	 * a new version can change. */
	struct Remembered final {
		std::uint64_t key;
		const void *native;
		const CrossEntry *entry;
		const std::uint8_t *state;
	};
	static constexpr std::size_t remembered_sets = 2048;
	static constexpr std::size_t remembered_ways = 2;
	static constexpr std::size_t remembered_slots =
		remembered_sets * remembered_ways;
	static constexpr unsigned remembered_fold = 13;
	[[nodiscard]] static constexpr std::size_t remembered_set(
		std::uint64_t target) noexcept
	{
		return ((target ^ (target >> remembered_fold)) >> 2) %
			remembered_sets;
	}
	static constexpr unsigned version_shift = 48;
	static constexpr std::uint64_t version_mask = 0xFFFF;
	std::uint64_t version{1};
	alignas(64) mutable std::array<Remembered, remembered_slots>
		remembered{};
	/* The entry's stop conditions, which the binder sets with the table for
	 * each entry (Binder::cross). */
	const Poll *poll_state{};
	/* The instances, [0, `count`) of them, sorted by `low` (seal()). */
	std::array<Entry, capacity> entries{};

	/* The host's lookup of the entry that holds `address`. Both answer the
	 * first entry of the table whose [low, high) holds it, or null. */
	[[nodiscard]] const Entry *find(std::uint64_t address) const noexcept;
	/* The scan over every entry in order: what find() must equal, and what
	 * it does for a table it cannot index. */
	[[nodiscard]] const Entry *find_by_scan(
		std::uint64_t address) const noexcept;
	/* Make `entries`[0, `count`), written in any order, the table: sort them
	 * by their low addresses and decide whether find() may index them. Call
	 * after every change to them. */
	void seal() noexcept;
};
static_assert(std::is_standard_layout_v<CrossTable>);
static_assert(offsetof(CrossTable, refill) == 0 &&
	offsetof(CrossTable, lookup) == 8 && offsetof(CrossTable, mops) == 16 &&
	offsetof(CrossTable, poll) == 24 &&
	offsetof(CrossTable, host_features) == 32 &&
	offsetof(CrossTable, transfer) == 40 &&
	offsetof(CrossTable, version) == 2616 &&
	offsetof(CrossTable, remembered) == 2624 &&
	sizeof(CrossTable::Remembered) == 32 &&
	CrossTable::remembered_ways == 2,
	"tools/aot/rewrite.py: XTAB_*, REMEMBERED_SLOT_BITS, "
	"REMEMBERED_SET_BITS and REMEMBERED_FOLD");
static_assert(offsetof(CrossTable, version) == CrossTable::version_offset);

/* The bits of CrossTable::host_features (tools/aot/rewrite.py:
 * HOST_FEATURE_*). */
inline constexpr std::uint64_t host_feature_sha512 = std::uint64_t{1} << 0;

/* The libraries an address space has mapped, identified by the digest of
 * their code pages. Each text page is hashed (SHA-256) and the hash compared
 * with the one stored for the page before any rewritten instruction of it
 * runs (when find() is asked for an entry in it, and when rewritten code
 * leaves another page for it: it tests the page's state byte), and again
 * after the address space's code-change history names it. An instance with a
 * page whose hash differs is never entered again in that address space
 * generation; a page that cannot be read yet is tried again later. One
 * binder belongs to one executor thread. */
class Binder final {
public:
	Binder() noexcept;
	~Binder();
	Binder(const Binder &) = delete;
	Binder &operator=(const Binder &) = delete;

	/* The AOT entry for `pc`, or an empty Hit. `context` is the executor's
	 * execution context (it names the code-change history); `code_changes`
	 * is the sequence the dispatcher read. */
	[[nodiscard]] Hit find(::uml::memory::StaticGuestMemory &memory,
		void *context, unsigned long generation, std::uint64_t code_changes,
		std::uint64_t pc) noexcept;
	/* The entry for `pc` in an instance find() returned, or an empty Hit. */
	[[nodiscard]] Hit entry(std::uint32_t instance,
		std::uint64_t pc) const noexcept;
	/* The instances rewritten code may branch to: those usable in
	 * `generation`, current as of the sequence find() was given (call it
	 * after find()). The table stays the same object, with the lookups it
	 * remembers, until the address space's instances or code change.
	 * `poll` is what the entry asks about when its budget runs out (null:
	 * it leaves then); it must outlive the entry. */
	[[nodiscard]] const CrossTable &cross(unsigned long generation,
		std::uint64_t code_changes, const Poll *poll = nullptr) noexcept;
	/* The optional host features its executor's profile has
	 * (host_feature_*), which every table it gives out carries. */
	void set_host_features(std::uint64_t features) noexcept
	{
		host_features_ = features;
	}
	/* The transfer every table it gives out carries (CrossTable::transfer);
	 * until one is named, a crossing site's transfer fails and the site
	 * steps. */
	void set_transfer(Transfer transfer) noexcept;
	/* The library and offset a guest address belongs to, for reports. */
	[[nodiscard]] bool locate(unsigned long generation, std::uint64_t address,
		std::uint32_t &library, std::uint64_t &offset) const noexcept;
	/* A diagnostics build's measure of the tables (instances, index and page
	 * slots): their size, and how much of it the host holds in memory. */
	[[nodiscard]] std::size_t tables_bytes() const noexcept;
	[[nodiscard]] std::size_t tables_resident_bytes() const noexcept;

private:
	/* A library of an address space at a load bias. A place that has never
	 * held one is all zero bytes. */
	struct Instance final {
		unsigned long generation;
		std::uint64_t bias;
		std::uint64_t state_changes;
		/* `page_count` bytes, one per text page: 1 = its mapping carried
		 * the kernel's immutable fact, it matched its stored hash and no
		 * code change names it since (a mapping that loses the fact is
		 * one); as of `state_changes`. Rewritten code reads them. */
		std::uint8_t *pages;
		std::uint32_t library;
		std::uint32_t page_count;
		/* The next instance of the same hash bucket, plus one (0: none). */
		std::uint16_t chain;
		bool poisoned;
		bool used;
	};
	static_assert(std::is_trivial_v<Instance> && sizeof(Instance) == 48);
	/* What is known of a text page of an address space: the instance it is
	 * in and the code-change sequence that was current when it was bound. A
	 * slot of all zero bytes is empty. */
	struct PageSlot final {
		/* The page's address with bit 0 set. */
		std::uint64_t page{};
		std::uint64_t stamp{};
		/* An unreadable page, or a page of a mapping without the kernel's
		 * immutable fact, is not tried again before this many lookups. */
		std::uint64_t retry_at{};
		/* The low 32 bits of the address space's generation. A kernel
		 * generation is a 32-bit counter (memory/mmu/code_holders.hpp);
		 * the instance a slot names holds, and is checked for, the whole
		 * value. */
		std::uint32_t generation{};
		/* The instance the page is in, or -1: not in a library. */
		std::int16_t instance{-1};
		/* The wait before a retry doubles from 64 lookups to 65536: 0 is
		 * none, n is 64 << (n - 1). */
		std::uint8_t backoff{};
		/* The retry waits for a mapping that lacks the fact. */
		bool mutable_page{};
	};
	static_assert(sizeof(PageSlot) == 32);

	/* resolve() answers an instance index, none (not a library page, or a
	 * poisoned instance: remembered), or not_ready (do not remember). */
	static constexpr std::int32_t none = -1;
	static constexpr std::int32_t not_ready = -2;
	/* `mutable_page`: the mapping does not carry the kernel's immutable fact,
	 * so nothing says the bytes stay what they were hashed as. */
	enum class Verdict { match, unreadable, mutable_page, mismatch };
	[[nodiscard]] std::int32_t resolve(
		::uml::memory::StaticGuestMemory &memory, void *context,
		unsigned long generation, std::uint64_t code_changes,
		std::uint64_t page) noexcept;
	/* The instances of `generation` changed (one was made, replaced or
	 * poisoned): its cross table is built again before it is used. */
	void stale_cross(unsigned long generation) noexcept;
	/* Bring the page states of every instance of `generation` up to
	 * `code_changes`: pages the code-change history names since an
	 * instance's last sequence are cleared. */
	void sync(void *context, unsigned long generation,
		std::uint64_t code_changes) noexcept;
	/* Hash text page `index` of the instance and compare it with the stored
	 * hash. */
	[[nodiscard]] Verdict verify_page(
		::uml::memory::StaticGuestMemory &memory, void *context,
		Instance &instance, std::uint64_t index) noexcept;
	/* Whether a code change after `sequence` touches [low, high). */
	[[nodiscard]] static bool changed_since(void *context,
		std::uint64_t sequence, std::uint64_t low, std::uint64_t high,
		std::uint64_t &current) noexcept;

	[[nodiscard]] static std::size_t bucket_of(unsigned long generation,
		std::uint32_t library, std::uint64_t bias) noexcept;
	[[nodiscard]] Instance *find_instance(unsigned long generation,
		std::uint32_t library, std::uint64_t bias) noexcept;
	void unlink_instance(std::size_t index) noexcept;
	void link_instance(std::size_t index) noexcept;
	/* The tables are one mapping of fresh pages: the instances, the heads of
	 * the index's hash chains (an instance's place plus one; 0: none) and
	 * the page slots, each from pages of its own. All zero bytes is the
	 * empty state of each, so the host backs the pages a binder has used
	 * and no more, and the capacity costs memory only as it is reached. A
	 * mapping the host refuses leaves the binder without tables: it finds
	 * nothing and the engine runs everything. */
	void *tables_{};
	std::size_t tables_size_{};
	Instance *instances_{};
	std::uint16_t *heads_{};
	PageSlot *pages_{};
	/* Places [0, used_) of `instances_` have held an instance: the ones
	 * that are searched. */
	std::size_t used_{};
	/* The place the next instance takes, first in, first out. */
	std::size_t next_instance_{};
	std::uint64_t ticks_{};
	/* The last (generation, sequence) sync() brought the instances to. */
	unsigned long sync_generation_{};
	std::uint64_t sync_changes_{};
	/* The last code-change sequence find() was given (a diagnostics build
	 * counts how often it moves). The layout is the same in both
	 * compilations of the runtime, which share the executor's object. */
	[[maybe_unused]] std::uint64_t last_changes_{};
	/* The cross tables of the address spaces this thread ran last, one each
	 * (the least recently used is built again for another), so that a
	 * switch between address spaces keeps each table's remembered lookups.
	 * A table holds the instances of one address space (at most a library
	 * each, a few more where a library is mapped twice): one it has no room
	 * for is left to the engine, never written past its entries. It is
	 * current while `built` holds (stale_cross clears it when the address
	 * space's instances change) and the code-change sequence is the one it
	 * was built at; building it starts a new version of its remembered
	 * lookups. */
	struct CrossSlot final {
		CrossTable table{};
		unsigned long generation{};
		std::uint64_t changes{};
		std::uint64_t used{};
		bool built{};
	};
	static constexpr std::size_t cross_slots = 4;
	std::array<CrossSlot, cross_slots> cross_{};
	std::uint64_t cross_ticks_{};
	std::uint64_t host_features_{};
	Transfer transfer_{};
};

/* Run rewritten code from `hit` until it leaves. `budget` bounds the
 * instructions it may retire before it returns. The guest registers, vectors
 * and flags are committed in `cpu` on every return. */
[[nodiscard]] EnterResult enter(CpuState &cpu, ::uml::memory::Tlb &tlb,
	const Hit &hit, std::uint64_t budget, const CrossTable &table) noexcept;

} // namespace uml::cpu::arm64::aot
