// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <dlfcn.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

namespace uml::testing {

/* Takes every Internet socket of this process away, as iOS does to a
 * suspended application: with the same system call, which has no public
 * declaration and works on another process of the same user, here from a
 * child. False when the system does not have it. */
inline bool lose_internet_sockets()
{
	using Shutdown = int (*)(int pid, int level);
	const auto shut_down = reinterpret_cast<Shutdown>(
		::dlsym(RTLD_DEFAULT, "pid_shutdown_sockets"));
	if (shut_down == nullptr)
		return false;
	constexpr int disconnect_all = 2;
	const pid_t parent = ::getpid();
	const pid_t child = ::fork();
	if (child == 0)
		::_exit(shut_down(parent, disconnect_all) == 0 ? 0 : 1);
	int status = 0;
	return child > 0 && ::waitpid(child, &status, 0) == child &&
		WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

} // namespace uml::testing
