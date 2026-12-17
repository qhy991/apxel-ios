#include "apxrun.h"
#include <limits.h>
#include <stdio.h>

// Compare the same bridge as iOS. Reports contain transcripts and stay in
// the runner's temporary directory, never in the shell output.
int main(int argc, char **argv) {
    char output[PATH_MAX], report[PATH_MAX];
    apx_set_aux_reuse(1);
    for (int i = 3; i < argc; ++i) {
        int n = snprintf(output, sizeof output, "%s.%d", argv[2], i - 2);
        int m = snprintf(report, sizeof report, "%s.report", output);
        if (n < 0 || n >= PATH_MAX || m < 0 || m >= PATH_MAX) return 2;
        if (apx_asr_run(argv[1], argv[i], "", output, report, NULL)) {
            fprintf(stderr, "Failed to transcribe input %d\n", i - 2);
            return 1;
        }
    }
    apx_trim_model_cache();
    return 0;
}
