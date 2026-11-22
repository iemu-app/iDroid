/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "engine_factory.hpp"

#include "cpu/arm64/engine_adapters.hpp"
#include "cpu/arm64/gadgets/sme_support.hpp"
#include "cpu/arm64/fp_environment.hpp"
#include "cpu/arm64/sme_profile.hpp"
#if UML_ARM64_JIT_ENGINE
#include "cpu/arm64/aot/aot_runtime.hpp"
#include "cpu/arm64/engine_execution.hpp"
#include "cpu/arm64/gadgets/executor.hpp"
#include "cpu/arm64/jit/jit_cache_geometry.hpp"
#include "cpu/arm64/jit/jit_executor.hpp"
#include "cpu/arm64/jit/jit_memory_preparation.hpp"
#include "cpu/arm64/jit/jit_sme_support.hpp"
#endif

#include <array>
#include <cctype>
#include <cstdint>
#include <utility>

namespace uml::cpu {

/* The guest-SME policy is on by default (platform/apple/host_features.hpp),
 * so a guest on an SME host is told of every form of the profile but SME2's,
 * which neither engine may then take as illegal. */
static_assert(arm64::gadgets::sme_support >= arm64::SmeSupport::complete);
#if UML_ARM64_JIT_ENGINE
static_assert(arm64::jit::sme_support >= arm64::SmeSupport::complete);
#endif

#if UML_ARM64_JIT_ENGINE
namespace {

/* The gadget engine of a process with an ahead-of-time pack (cpu/arm64/aot):
 * each block the pack holds runs natively, on an executor of the JIT's that
 * runs nothing else and needs no executable memory, and every other on the
 * gadget engine. The gadget engine is asked only for what the pack declines,
 * so it translates no block the pack holds, and its links to one stay
 * unlinked: they return here, and the pack runs the block.
 *
 * Each has its own guest memory, and one of the two is in the guest at a
 * time: each executor's execution context is a reader of the address
 * space's gate, and a second reader on the thread would wait for a
 * shootdown that waits for the first. Ending one and beginning the other
 * also leaves the CPU's state the next one expects. A PC the pack declined
 * goes straight to the gadget engine next time, unless only this time; the
 * note only steers, since either executor runs what it is given correctly
 * or declines it. */
class PackedExecutor final {
public:
	explicit PackedExecutor(EngineConfiguration configuration)
		: gadgets_{arm64::gadgets::BuildOptions{
			  .host_capabilities = configuration.host_capabilities,
		  }},
		  pack_{arm64::JitExecutor::PackOnly{}, configuration}
	{
	}

	[[nodiscard]] bool begin_execution(unsigned long generation,
		std::uint64_t guest_pc)
	{
		if (!gadgets_.begin_execution(generation, guest_pc))
			return false;
		active_ = Active::gadgets;
		last_ = Active::gadgets;
		return true;
	}

	void end_execution() noexcept
	{
		leave();
	}

	[[nodiscard]] EngineEvent run_block(arm64::CpuState &cpu,
		::uml::memory::StaticGuestMemory &memory,
		unsigned long generation, std::size_t &executed)
	{
		auto &note = declined_[(cpu.pc >> 2) % declined_.size()];
		const bool declined_before =
			note.generation == generation && note.pc == cpu.pc;
		if (!declined_before && pack_.budget_admitted() &&
		    enter(Active::pack, generation, cpu.pc)) {
			const auto event =
				pack_.run_block(cpu, pack_memory_, generation, executed);
			if (!pack_.declined()) {
				last_ = Active::pack;
				return event;
			}
			if (!pack_.declined_for_now())
				note = {generation, cpu.pc};
		}
		if (!enter(Active::gadgets, generation, cpu.pc)) {
			executed = 0;
			return EngineEvent::fatal;
		}
		last_ = Active::gadgets;
		return gadgets_.run_block(cpu, memory, generation, executed);
	}

	[[nodiscard]] EngineEvent run_a32_block(arm64::CpuState &cpu,
		::uml::memory::StaticGuestMemory &memory,
		unsigned long generation, std::size_t &executed)
	{
		if (!enter(Active::gadgets, generation, cpu.pc)) {
			executed = 0;
			return EngineEvent::fatal;
		}
		last_ = Active::gadgets;
		return gadgets_.run_a32_block(cpu, memory, generation, executed);
	}

	static void enter_aarch32(arm64::CpuState &cpu) noexcept
	{
		arm64::gadgets::GadgetExecutor::enter_aarch32(cpu);
	}

	void set_single_step(bool enabled) noexcept
	{
		gadgets_.set_single_step(enabled);
		pack_.set_single_step(enabled);
	}

	[[nodiscard]] bool preempted() const noexcept
	{
		return last_ == Active::pack ? pack_.preempted() :
					       gadgets_.preempted();
	}
	[[nodiscard]] std::uint64_t fault_address() const noexcept
	{
		return last_ == Active::pack ? pack_.fault_address() :
					       gadgets_.fault_address();
	}
	[[nodiscard]] ::uml::memory::Access fault_access() const noexcept
	{
		return last_ == Active::pack ? pack_.fault_access() :
					       gadgets_.fault_access();
	}
	[[nodiscard]] bool fault_alignment() const noexcept
	{
		return last_ == Active::pack ? pack_.fault_alignment() :
					       gadgets_.fault_alignment();
	}
	[[nodiscard]] std::uint32_t floating_point_syndrome() const noexcept
	{
		return last_ == Active::pack ? pack_.floating_point_syndrome() :
					       gadgets_.floating_point_syndrome();
	}
	[[nodiscard]] std::uint32_t breakpoint_immediate() const noexcept
	{
		return gadgets_.breakpoint_immediate();
	}

private:
	enum class Active { none, gadgets, pack };

	/* Makes `wanted` the executor in the guest. */
	[[nodiscard]] bool enter(Active wanted, unsigned long generation,
		std::uint64_t guest_pc)
	{
		if (active_ == wanted)
			return true;
		leave();
		const bool entered = wanted == Active::pack ?
			pack_.begin_execution(generation, guest_pc) :
			gadgets_.begin_execution(generation, guest_pc);
		if (entered)
			active_ = wanted;
		return entered;
	}

	void leave() noexcept
	{
		if (active_ == Active::pack)
			pack_.end_execution();
		else if (active_ == Active::gadgets)
			gadgets_.end_execution();
		active_ = Active::none;
	}

	struct Declined final {
		unsigned long generation{};
		std::uint64_t pc{~std::uint64_t{0}};
	};

	arm64::gadgets::GadgetExecutor gadgets_;
	arm64::JitExecutor pack_;
	/* The pack's guest memory, apart from the gadget engine's: each
	 * executor prepares the memory it is given only when its own record of
	 * the address space changed, so one shared with the other would keep
	 * the other's generation and translate in the wrong address space. */
	::uml::memory::StaticGuestMemory pack_memory_;
	Active active_{Active::none};
	Active last_{Active::gadgets};
	std::array<Declined, 4096> declined_{};
};

class PackedGadgetEngine final : public CpuEngine {
public:
	explicit PackedGadgetEngine(EngineConfiguration configuration)
		: executor_{configuration}
	{
	}

	[[nodiscard]] EngineKind kind() const noexcept override
	{
		return EngineKind::gadgets;
	}

	[[nodiscard]] ExecutionResult run(
		ExecutionRequest &request) noexcept override
	{
		try {
			return arm64::detail::run_translated(executor_, request);
		} catch (...) {
			return {.reason = ExitReason::fatal};
		}
	}

	[[nodiscard]] ExecutionResult run_aarch32(
		ExecutionRequest &request) noexcept override
	{
		try {
			return arm64::detail::run_translated_aarch32_blocks(
				executor_, request);
		} catch (...) {
			return {.reason = ExitReason::fatal};
		}
	}

private:
	PackedExecutor executor_;
};

} // namespace
#endif

std::unique_ptr<CpuEngine> make_cpu_engine(
	EngineKind kind, EngineConfiguration configuration)
{
	switch (kind) {
	case EngineKind::gadgets:
#if UML_ARM64_JIT_ENGINE
		if (arm64::aot::installed_pack() != nullptr)
			return std::make_unique<PackedGadgetEngine>(configuration);
#endif
		return arm64::detail::make_gadget_engine(configuration);
	case EngineKind::jit:
#if UML_ARM64_JIT_ENGINE
		return arm64::detail::make_jit_engine(configuration);
#else
		return nullptr;
#endif
	}
	return nullptr;
}

std::optional<HostCapabilities> pack_host_capabilities() noexcept
{
#if UML_ARM64_JIT_ENGINE
	if (const auto *pack = arm64::aot::installed_pack())
		return pack->capabilities();
#endif
	return std::nullopt;
}

bool host_profile_within([[maybe_unused]] const HostCapabilities &profile,
	[[maybe_unused]] const HostCapabilities &host) noexcept
{
#if UML_ARM64_JIT_ENGINE
	return arm64::aot::profile_within(profile, host);
#else
	return false;
#endif
}

bool cpu_engine_available(EngineKind kind) noexcept
{
	switch (kind) {
	case EngineKind::gadgets:
		return true;
	case EngineKind::jit:
#if UML_ARM64_JIT_ENGINE
		return arm64::detail::native_jit_engine_available();
#else
		return false;
#endif
	}
	return false;
}

HostCapabilities engine_host_capabilities(
	[[maybe_unused]] EngineKind kind, HostCapabilities host) noexcept
{
#if UML_ARM64_JIT_ENGINE
	const bool jit = kind == EngineKind::jit;
	const auto support = jit ? arm64::jit::sme_support :
				   arm64::gadgets::sme_support;
#else
	const auto support = arm64::gadgets::sme_support;
#endif
	return ::uml::platform::without_sve(
		arm64::sme_host_for_support(std::move(host), support));
}

void materialize_architectural_state(arm64::CpuState &cpu) noexcept
{
	arm64::restore_native_fp_environment(cpu);
}

#if UML_ARM64_JIT_ENGINE
bool set_translation_cache_budget(std::size_t total_bytes,
	unsigned executors, std::size_t per_executor_bytes) noexcept
{
	return arm64::set_jit_cache_budget(
		total_bytes, executors, per_executor_bytes);
}

bool acquire_translation_cache_run_session() noexcept
{
	return arm64::acquire_jit_cache_run_session();
}

void release_translation_cache_run_session() noexcept
{
	arm64::release_jit_cache_run_session();
}

#ifndef UML_APP_STORE_RUNTIME
JitMemoryStatus prepare_jit_memory(std::size_t total_bytes,
	unsigned executors, std::size_t per_executor_bytes) noexcept
{
	return arm64::prepare_jit_memory(
		total_bytes, executors, per_executor_bytes);
}

bool jit_debugger_attached() noexcept
{
	return arm64::jit_debugger_attached();
}

void release_jit_debugger() noexcept
{
	arm64::release_jit_debugger();
}

std::size_t prepared_jit_region_bytes() noexcept
{
	return arm64::prepared_jit_region_bytes();
}
#endif
#else
/* No JIT engine, so no translated-code cache to size or to serialize. */
bool set_translation_cache_budget(std::size_t, unsigned,
	std::size_t) noexcept
{
	return false;
}

bool acquire_translation_cache_run_session() noexcept
{
	return false;
}

void release_translation_cache_run_session() noexcept {}
#endif

std::size_t parse_translation_cache_quantity(const char *text) noexcept
{
	if (text == nullptr || *text == '\0')
		return 0;
	std::uint64_t value = 0;
	const char *cursor = text;
	for (; *cursor >= '0' && *cursor <= '9'; ++cursor) {
		const auto digit =
			static_cast<std::uint64_t>(*cursor - '0');
		if (value > (~std::uint64_t{} - digit) / 10U)
			return 0;
		value = value * 10U + digit;
	}
	if (cursor == text)
		return 0;
	std::uint64_t multiplier = 1;
	switch (std::tolower(static_cast<unsigned char>(*cursor))) {
	case 'k':
		multiplier = 1024U;
		++cursor;
		break;
	case 'm':
		multiplier = 1024U * 1024U;
		++cursor;
		break;
	case 'g':
		multiplier = 1024U * 1024U * 1024U;
		++cursor;
		break;
	default:
		break;
	}
	if (*cursor != '\0')
		return 0;
	if (value > ~std::uint64_t{} / multiplier)
		return 0;
	return static_cast<std::size_t>(value * multiplier);
}

} // namespace uml::cpu
