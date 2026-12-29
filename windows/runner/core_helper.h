#ifndef RUNNER_CORE_HELPER_H_
#define RUNNER_CORE_HELPER_H_

namespace core_helper {

// True when the command line requests helper mode (--core-helper).
bool IsHelperInvocation();

// Runs the core supervisor and returns the process exit code.
//
// The helper is our own exe relaunched (elevated via UAC for TUN mode)
// so that something with the same integrity level owns sing-box.exe:
// the unelevated app cannot terminate an elevated core, but it can ask
// the helper to via a stop-file. The helper starts sing-box in its own
// console process group so it can request a graceful shutdown with
// Ctrl+Break (sing-box handles it like Ctrl+C: removes TUN adapter,
// routes and strict_route firewall rules), falling back to
// TerminateProcess. It also stops the core if the parent app dies, so
// a crash never leaves a tunnel or routes behind.
//
// Args: --core-helper --exe <sing-box.exe> --config <config.json>
//       --workdir <dir> --pidfile <path> --stopfile <path>
//       --exitfile <path> --parent <pid>
int Run();

}  // namespace core_helper

#endif  // RUNNER_CORE_HELPER_H_
