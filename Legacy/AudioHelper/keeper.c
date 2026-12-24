// arcring-keeper: started by launchd once a minute (as user mobile). If the ArcRing Bridge app is not running (it crashed,
// the phone restarted, somebody swiped it away), it starts it again in the background: nothing opens on the screen.
// Off switch: create /var/mobile/arcring-keeper-off or /var/mobile/Media/arcring-keeper-off
#include <CoreFoundation/CoreFoundation.h>
#include <sys/sysctl.h>
#include <sys/proc.h>
#include <dlfcn.h>
#include <stdlib.h>
#include <unistd.h>

static int same(const char *a, const char *b) { while (*a && *a == *b) { a++; b++; } return *a == 0 && *b == 0; }

static int running(const char *name) {                           // 1 yes, 0 no, -1 cannot tell
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 }; size_t size = 0;
    if (sysctl(mib, 3, NULL, &size, NULL, 0) != 0) return -1;
    size += 16384;                                               // room for programs that start in between
    struct kinfo_proc *procs = malloc(size); if (!procs) return -1;
    if (sysctl(mib, 3, procs, &size, NULL, 0) != 0) { free(procs); return -1; }
    int found = 0;
    for (size_t i = 0; i < size / sizeof(struct kinfo_proc); i++)
        if (procs[i].kp_proc.p_stat != SZOMB && same(procs[i].kp_proc.p_comm, name)) found = 1;
    free(procs);
    return found;
}

int main(void) {
    if (access("/var/mobile/arcring-keeper-off", F_OK) == 0 || access("/var/mobile/Media/arcring-keeper-off", F_OK) == 0) return 0;
    if (running("ArcRingLegacy") != 0 || running("SpringBoard") != 1) return 0;
    void *lib = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_NOW);
    int (*launch)(CFStringRef, Boolean) = lib ? (int (*)(CFStringRef, Boolean))dlsym(lib, "SBSLaunchApplicationWithIdentifier") : NULL;
    if (!launch) return 1;
    return launch(CFSTR("com.example.arcring.legacy"), true) == 0 ? 0 : 2;     // true = in the background
}
