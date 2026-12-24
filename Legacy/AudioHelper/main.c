// arcring-audiorestart: setuid-root helper. Restarts mediaserverd so the ArcRing call-audio tap gets loaded into it
// (after an h3lix re-jailbreak mediaserverd is already running without tweaks). Only ever kills mediaserverd.
#include <sys/sysctl.h>
#include <signal.h>
#include <unistd.h>
#include <stdlib.h>

static int same(const char *a, const char *b) { while (*a && *a == *b) { a++; b++; } return *a == 0 && *b == 0; }

int main(void) {
    setuid(0); setgid(0);
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t size = 0;
    if (sysctl(mib, 3, NULL, &size, NULL, 0) != 0) return 1;
    struct kinfo_proc *procs = malloc(size + 4096);
    if (!procs) return 1;
    size += 4096;
    if (sysctl(mib, 3, procs, &size, NULL, 0) != 0) { free(procs); return 1; }
    int count = (int)(size / sizeof(struct kinfo_proc)), killed = 0;
    for (int i = 0; i < count; i++) {
        if (same(procs[i].kp_proc.p_comm, "mediaserverd")) { kill(procs[i].kp_proc.p_pid, SIGKILL); killed++; }
    }
    free(procs);
    return killed ? 0 : 2;
}
