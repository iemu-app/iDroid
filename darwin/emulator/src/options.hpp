/* SPDX-License-Identifier: GPL-2.0-or-later */
#pragma once

#include "runtime/execution_engine.hpp"
#include "runtime/hibernation_mode.hpp"

#include <cstddef>
#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

namespace uml::emulator {

inline constexpr std::size_t default_jit_executor_cache_budget =
	256U * 1024U * 1024U;
inline constexpr std::size_t maximum_jit_executor_cache_budget =
	256U * 1024U * 1024U;

/*
 * Kernel command-line policy is shared by every composition root.  Keeping
 * it outside the public C ABI makes the policy testable without constructing
 * an emulator or linking a kernel image.
 */
struct EmulatorOptions final {
	std::vector<std::string> arguments;
	::uml::runtime::ExecutionEngine engine{
		::uml::runtime::ExecutionEngine::automatic};
	/* Whole-process budget for translated-code caches. Zero selects half of
	 * guest memory, which is what the guest's own mem= argument reports;
	 * --jit-cache-budget= overrides it. Private executor caches are capped
	 * separately so the shared tier receives the remaining budget.
	 */
	std::size_t jit_cache_budget{};
	std::size_t jit_executor_cache_budget{
		default_jit_executor_cache_budget};
	/* --gadget-cache-budget=: the process's byte budget for what the gadget
	 * engines keep per address space. Zero derives it from guest memory, the
	 * host's limit on the process and the vCPU count
	 * (runtime::set_gadget_cache_budget). */
	std::size_t gadget_cache_budget{};
	/* --memory-limit=: the footprint this launch states as the process's
	 * limit on a host that sets none (platform/host_environment.hpp), so a Mac
	 * measurement derives its budgets from the figure the iPad has. Zero
	 * states none and leaves UML_MEMORY_LIMIT_MIB, then the host's own, in
	 * force. */
	std::size_t memory_limit_bytes{};
	/* --jit-tier=: the instructions an x86-64 address space runs on the
	 * gadget engine before the x86-64 JIT takes it over. Zero is the JIT from
	 * the first instruction. */
	std::uint64_t jit_tier_instructions{};
	/* --guest-hibernation=auto|off|on: whether quiescing also writes the
	 * guest's RAM to a file and takes it out of the process
	 * (runtime/guest_hibernation.hpp). Auto is physical iOS, the one host
	 * that wires guest RAM; on forces it anywhere, for diagnosis. */
	::uml::runtime::HibernationMode guest_hibernation{
		::uml::runtime::HibernationMode::automatic};
	/* --session-record=: the file the run records how its session ended in,
	 * for the next launch (runtime/session_record.hpp). Empty keeps none. */
	std::string session_record_path;
	std::size_t guest_memory_bytes{};
	unsigned guest_cpus{1};
	/* Whether the engines ignore the top byte of a data address. On for every
	 * guest; --guest-no-top-byte-ignore turns it off, and the accepted
	 * --guest-top-byte-ignore turns it on, the default. */
	bool top_byte_ignore{true};
	/* --host-directory=TAG=PATH and --host-directory-read-only=TAG=PATH:
	 * host directories the guest mounts by tag (darwin/device/files). */
	struct HostDirectory final {
		std::string tag;
		std::string path;
		bool read_only{};
	};
	std::vector<HostDirectory> host_directories;
	/* --host-sockets: the guest's TCP and UDP sockets are host sockets
	 * (darwin/device/network/host_sockets). */
	bool host_sockets{};
	/* --host-sockets=network: a wildcard listener also takes connections
	 * from the network, not only from this device. */
	bool host_sockets_reach_network{};
	/* --host-network: the guest mirrors the host's network
	 * (darwin/device/network/host_network) instead of joining a user
	 * network, and its host sockets answer DNS. */
	bool host_network{};
	bool informational{};
	/* uml_dir= is the host's own, so the run prepares and removes the
	 * console's location; a caller's directory is left to the caller. */
	bool host_console_directory{};
	bool valid{true};
};

/* The vCPU count the last valid ncpus= argument states, clamped to the guest
 * maximum, or the host's default when there is none: what prepare_emulator_options
 * puts in EmulatorOptions::guest_cpus. Launchers size host resources from it. */
[[nodiscard]] unsigned configured_guest_cpu_count(
	const std::vector<std::string> &arguments) noexcept;

/* The vCPU count a standalone launcher states when its command line states
 * none: the host's physical cores, at most the count the memory budget is
 * measured for (runtime::guest_memory::application_vcpu_limit, the one rule
 * the applications share). An explicit ncpus= keeps the guest maximum. */
[[nodiscard]] unsigned default_application_guest_cpu_count() noexcept;

/* The vCPU count a standalone launcher boots with: the last valid ncpus=
 * argument's, as configured_guest_cpu_count(), and
 * default_application_guest_cpu_count() when the command line has no ncpus=
 * argument, which the launcher then appends. A launcher sizes what depends
 * on the count, such as the Android timeout multiplier, from it. */
[[nodiscard]] unsigned launch_guest_cpu_count(
	const std::vector<std::string> &arguments) noexcept;

[[nodiscard]] EmulatorOptions prepare_emulator_options(
	int argc, const char *const argv[], std::string_view rootfs);

} // namespace uml::emulator
