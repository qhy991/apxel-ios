#include "apxel_shm.h"

// The iOS SDK has no libproc.h, so this is the declaration from the macOS
// SDK's libproc.h, word for word minus the availability macro:
//
//   int proc_pid_rusage(int pid, int flavor, rusage_info_t *buffer)
//       __OSX_AVAILABLE_STARTING(__MAC_10_9, __IPHONE_7_0);
//
// The symbol is exported by libSystem in both iOS SDKs. `buffer` is a pointer
// to the v0 record; libproc passes its value to the kernel as the address to
// fill, and the flavor says how much is written there.
extern int proc_pid_rusage(int pid, int flavor, rusage_info_t *buffer);

int apxel_rusage_v4(int pid, struct rusage_info_v4 *out) {
    return proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)out);
}
