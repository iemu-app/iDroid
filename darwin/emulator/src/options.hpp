/* SPDX-License-Identifier: GPL-2.0-or-later */
#pragma once

#include "runtime/execution_engine.hpp"
#include "runtime/hibernation_mode.hpp"

#include <array>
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

/* --aot-release=ID,MANIFEST,SYSTEM[,AS_BUILT]: the Android release a launch
 * boots, as its own files state it (its ID and the SHA-256, in lowercase hex,
 * of its manifest and of its system partition; and, for a staged unsigned
 * proof, of the manifest it was staged from). The launcher that attaches the
 * release states it (device/block: Storage::releaseIdentity); a launch with
 * none boots no Android release, and the ahead-of-time component stays off. */
inline constexpr std::string_view aot_release_prefix{"--aot-release="};

/* The argument that states a release; empty for an identity that is not one.
 * `as_built_sha256` is empty for every release but a staged proof that states
 * one. */
[[nodiscard]] std::string aot_release_argument(std::string_view id,
	std::string_view manifest_sha256, std::string_view system_sha256,
	std::string_view as_built_sha256 = {});

/* How the guest reaches the network (the kernel's darwin_net.mode=,
 * include/net/darwin_hostnet.h in the kernel): no network, the host's
 * sockets behind mirrors of its interfaces, or the guest's own stack behind
 * the kernel's proxy to the host's sockets. Unstated, the guest has a user
 * network, perhaps with host sockets. */
enum class NetworkMode {
	unstated,
	null,
	host,
	tproxy,
};

/* --network-mode=null|host|tproxy. */
inline constexpr std::string_view network_mode_prefix{"--network-mode="};

/* The mode's name, as darwin_net.mode= and the option take it; empty for
 * an unstated one. */
[[nodiscard]] std::string_view network_mode_name(NetworkMode mode) noexcept;

/* The mode a launch's arguments state: the last --network-mode=, or host
 * for --host-network. A value that names no mode states none. */
[[nodiscard]] NetworkMode stated_network_mode(
	const std::vector<std::string> &arguments) noexcept;

/*
 * Kernel command-line policy is shared by every composition root.  Keeping
 * it outside the public C ABI makes the policy testable without constructing
 * an emulator or linking a kernel image.
 */
struct EmulatorOptions final {
	std::vector<std::string> arguments;
	::uml::runtime::ExecutionEngine engine{
		::uml::runtime::ExecutionEngine::automatic};
	/* Whole-process budget for translated-code caches, read only by a run
	 * on the JIT. --jit-cache-budget= states it. Otherwise it is half of
	 * guest memory, which is what the guest's own mem= argument reports,
	 * and under a process memory limit (--memory-limit=,
	 * UML_MEMORY_LIMIT_MIB or the host's own) the gadget cache's budget at
	 * the vCPU count, the figure the iOS runtime states
	 * (runtime::jit_cache_budget_for). Each executor's cache is capped
	 * separately; a budget beyond the caps is not allocated
	 * (cpu/arm64/jit/jit_cache_geometry.hpp).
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
	/* --aot, --aot=on|off|auto: ahead-of-time code for the Android image's
	 * own libraries (cpu/arm64/aot). Auto, the default, is on in a build that
	 * carries the component unless DARWIN_UML_AOT=0; on fails a launch whose
	 * build has none. */
	::uml::runtime::AotSelection aot{::uml::runtime::AotSelection::automatic};
	/* --aot-release=: the release the launch boots, when it states one. */
	bool aot_release_stated{};
	std::string aot_release_id;
	std::array<std::uint8_t, 32> aot_manifest_sha256{};
	std::array<std::uint8_t, 32> aot_system_sha256{};
	bool aot_as_built_stated{};
	std::array<std::uint8_t, 32> aot_as_built_manifest_sha256{};
	std::size_t guest_memory_bytes{};
	/* The addresses the host's files take behind the guest's memory
	 * (configured_image_window_bytes). */
	std::size_t image_window_bytes{};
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
	/* --network-mode=, or host for the older --host-network. */
	NetworkMode network_mode{NetworkMode::unstated};
	/* The run has host sockets (darwin/device/network/host_sockets): with
	 * --host-sockets in a run that states no mode, the guest's TCP and UDP
	 * sockets are host sockets beside its user network; in host and tproxy
	 * modes the kernel uses them itself. */
	bool host_sockets{};
	/* --host-sockets=network: a wildcard listener, the guest's own or the
	 * proxy's for a guest listener in tproxy mode, also takes connections
	 * from the network, not only from this device. */
	bool host_sockets_reach_network{};
	/* Host and tproxy modes: the run reports the host's network
	 * (darwin/device/network/host_network) instead of offering a user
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

/* The most arguments prepare_emulator_options appends to a caller's vector:
 * the root disk, its name and filesystem, two consoles, the memory size, the
 * management console's two, the guest's write-back policy and, on the macOS
 * x86-64 slice, its cgroup accounting. */
[[nodiscard]] int maximum_appended_arguments() noexcept;

/* Whether `argc` caller arguments leave the final count, with everything the
 * policy appends, representable by the kernel entry's `int`. */
[[nodiscard]] bool argument_count_fits(int argc) noexcept;

[[nodiscard]] EmulatorOptions prepare_emulator_options(
	int argc, const char *const argv[], std::string_view rootfs);

} // namespace uml::emulator
