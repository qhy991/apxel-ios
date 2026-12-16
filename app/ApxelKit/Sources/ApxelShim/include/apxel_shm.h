// The one kernel call the Swift side cannot declare for itself on iOS.
#pragma once
#include <stdint.h>
#include <sys/resource.h>

// Fills `out` with the kernel's rusage_info_v4 record for `pid`, which carries
// the disk byte counters. Returns 0 on success, as proc_pid_rusage does.
int apxel_rusage_v4(int pid, struct rusage_info_v4 * out);
