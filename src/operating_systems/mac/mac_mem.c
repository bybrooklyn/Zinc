/* macOS facts with no /proc: memory, CPU ticks, RSS, processes, argv (sysctl, mach, libproc). Elsewhere: stubs. */
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint64_t total, avail, swap_total, swap_used;
    uint64_t swapins, swapouts, pageins; /* pages, since boot */
    uint64_t page_size;
    int pressure; /* kern.memorystatus_vm_pressure_level: 1 normal, 2 warn, 4 critical */
    uint64_t wired; /* bytes no one can take back, of all programs and the kernel */
} ZincMacMem;

/* The app that a program's path belongs to, in out (32 bytes): the outermost .app ("Zen" for
 * /Applications/Zen.app/.../plugin-container.app/...). All of an iPhone simulator's processes are
 * one, though each has a path and an app of its own. false: no app, the process's own name counts. */
bool zinc_app_of(const char *path, char *out) {
    /* (its renderer and Metal host live outside those folders, in CoreSimulator.framework and beside it) */
    static const char *const sim[] = { "/CoreSimulator/", "/CoreSimulator.framework/", ".simruntime/", "/Simulator.app/", "/SimRenderServer", "/SimMetalHost" };
    for (size_t i = 0; i < sizeof sim / sizeof *sim; i++) if (strstr(path, sim[i])) {
        memcpy(out, "iPhone Simulator", sizeof "iPhone Simulator");
        return true;
    }
    const char *e = strstr(path, ".app/");
    if (!e) return false;
    const char *s = e;
    while (s > path && s[-1] != '/') s--;
    size_t n = (size_t)(e - s) < 31 ? (size_t)(e - s) : 31;
    memcpy(out, s, n);
    out[n] = 0;
    return n > 0;
}

#if defined(__APPLE__)
#include <libproc.h>
#include <mach/mach.h>
#include <pthread/qos.h>
#include <sys/sysctl.h>

bool zinc_mac_mem(ZincMacMem *o) {
    memset(o, 0, sizeof *o);
    size_t n = sizeof o->total;
    if (sysctlbyname("hw.memsize", &o->total, &n, 0, 0) != 0) return false;
    vm_size_t ps = 0;
    mach_port_t h = mach_host_self();
    host_page_size(h, &ps);
    vm_statistics64_data_t v;
    mach_msg_type_number_t cnt = HOST_VM_INFO64_COUNT;
    if (host_statistics64(h, HOST_VM_INFO64, (host_info64_t)&v, &cnt) != KERN_SUCCESS) return false;
    o->page_size = ps;
    /* what the kernel can hand out without compressing or swapping: free, file pages, purgeable. Not
     * the inactive ones: other programs' own memory is among them. Speculative pages are in the free
     * count and in the file count. */
    o->avail = ((uint64_t)v.free_count - (v.speculative_count < v.free_count ? v.speculative_count : v.free_count) + v.external_page_count + v.purgeable_count) * ps;
    o->wired = (uint64_t)v.wire_count * ps;
    o->swapins = v.swapins;
    o->swapouts = v.swapouts;
    o->pageins = v.pageins;
    struct xsw_usage sw;
    n = sizeof sw;
    if (sysctlbyname("vm.swapusage", &sw, &n, 0, 0) == 0) o->swap_total = sw.xsu_total, o->swap_used = sw.xsu_used;
    n = sizeof o->pressure;
    if (sysctlbyname("kern.memorystatus_vm_pressure_level", &o->pressure, &n, 0, 0) != 0) o->pressure = 0;
    return true;
}

/* pages since boot: put into the compressor, taken out of it, written out, looked at to be taken away and still in use */
bool zinc_mac_vm(uint64_t *out) {
    vm_statistics64_data_t v;
    mach_msg_type_number_t cnt = HOST_VM_INFO64_COUNT;
    if (host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&v, &cnt) != KERN_SUCCESS) return false;
    out[0] = v.compressions, out[1] = v.decompressions, out[2] = v.pageouts, out[3] = v.reactivations;
    return true;
}

/* per-CPU busy and total ticks ([0] the sum, as /proc/stat's cpu line); returns 1 + CPUs */
int zinc_mac_cpu_ticks(uint64_t *busy, uint64_t *total, int cap) {
    natural_t n = 0;
    processor_info_array_t info;
    mach_msg_type_number_t cnt = 0;
    if (cap < 1 || host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &n, &info, &cnt) != KERN_SUCCESS) return 0;
    int m = (int)n + 1 < cap ? (int)n + 1 : cap;
    busy[0] = total[0] = 0;
    for (int i = 1; i < m; i++) {
        const integer_t *t = info + (i - 1) * CPU_STATE_MAX;
        uint64_t b = (uint64_t)(uint32_t)t[CPU_STATE_USER] + (uint32_t)t[CPU_STATE_SYSTEM] + (uint32_t)t[CPU_STATE_NICE];
        busy[i] = b, total[i] = b + (uint32_t)t[CPU_STATE_IDLE];
        busy[0] += busy[i], total[0] += total[i];
    }
    vm_deallocate(mach_task_self(), (vm_address_t)info, cnt * sizeof(integer_t));
    return m;
}

/* pid's argv NUL-separated, as /proc/PID/cmdline (KERN_PROCARGS2: argc, exec path, padding,
 * argv); bytes copied, or -1 if it is gone, a zombie, or not ours */
long zinc_mac_proc_args(int pid, char *out, size_t cap) {
    int mib[3] = { CTL_KERN, KERN_ARGMAX, 0 }, argmax = 0;
    size_t n = sizeof argmax;
    if (sysctl(mib, 2, &argmax, &n, 0, 0) != 0 || argmax <= 0) return -1;
    char *buf = malloc((size_t)argmax);
    if (!buf) return -1;
    mib[1] = KERN_PROCARGS2, mib[2] = pid, n = (size_t)argmax;
    long len = -1;
    int argc;
    if (sysctl(mib, 3, buf, &n, 0, 0) == 0 && n > sizeof argc) {
        memcpy(&argc, buf, sizeof argc);
        size_t i = sizeof argc;
        while (i < n && buf[i]) i++;
        while (i < n && !buf[i]) i++;
        size_t start = i;
        for (int a = 0; a < argc && i < n; a++) {
            while (i < n && buf[i]) i++;
            i++;
        }
        size_t m = (i < n ? i : n) - start;
        if (m > cap) m = cap;
        memcpy(out, buf + start, m);
        len = (long)m;
    }
    free(buf);
    return len;
}

static void app_name(int pid, char out[32]) {
    char p[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath(pid, p, sizeof p) > 0 && zinc_app_of(p, out)) return;
    if (proc_name(pid, out, 32) <= 0) strlcpy(out, "?", 32);
}

/* up to cap processes we may inspect: pid, bytes, name (32 bytes each); returns the count. The bytes
 * are the footprint where macOS gives it: resident counts shared pages again in every process. */
int zinc_mac_procs(int *pid, uint64_t *rss, char (*name)[32], int cap) {
    int n = proc_listallpids(0, 0);
    if (n <= 0) return 0;
    n += 64;
    int *all = malloc(sizeof(int) * (size_t)n);
    if (!all) return 0;
    n = proc_listallpids(all, (int)sizeof(int) * n);
    int k = 0;
    for (int i = 0; i < n && k < cap; i++) {
        struct proc_taskinfo ti;
        if (proc_pidinfo(all[i], PROC_PIDTASKINFO, 0, &ti, sizeof ti) != (int)sizeof ti) continue;
        pid[k] = all[i];
        rss[k] = ti.pti_resident_size;
        /* Activity Monitor's "Memory": what is squeezed or swapped out counts too */
        struct rusage_info_v2 ru;
        if (proc_pid_rusage(all[i], RUSAGE_INFO_V2, (rusage_info_t *)&ru) == 0 && ru.ri_phys_footprint > 0) rss[k] = ru.ri_phys_footprint;
        app_name(all[i], name[k]);
        k++;
    }
    free(all);
    return k;
}

/* this process's resident bytes */
uint64_t zinc_mac_rss(void) {
    struct mach_task_basic_info ti;
    mach_msg_type_number_t c = MACH_TASK_BASIC_INFO_COUNT;
    return task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&ti, &c) == KERN_SUCCESS ? ti.resident_size : 0;
}

/* of it, the file pages (the model's): resident less what the process owns. 0 if unknown */
uint64_t zinc_mac_clean(void) {
    task_vm_info_data_t ti;
    mach_msg_type_number_t c = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&ti, &c) != KERN_SUCCESS || c < TASK_VM_INFO_REV1_COUNT) return 0;
    return ti.resident_size > ti.phys_footprint ? ti.resident_size - ti.phys_footprint : 0;
}

/* the calling thread's place among all others (engine/hardware/cpu/prio.zig): 0 a reply is waited for: the fast cores,
 * but behind what the user touches; 1 its helpers, 2 what can wait: the slow cores will do */
bool zinc_mac_role(int role) {
    /* (ZINC_DEV_QOS=1, to compare: the highest class for what a reply waits for) */
    qos_class_t q = role == 0 ? (getenv("ZINC_DEV_QOS") ? QOS_CLASS_USER_INTERACTIVE : QOS_CLASS_USER_INITIATED) : role == 1 ? QOS_CLASS_DEFAULT : QOS_CLASS_UTILITY;
    return pthread_set_qos_class_self_np(q, 0) == 0;
}
int zinc_mac_role_now(void) {
    qos_class_t q = qos_class_self();
    return q == QOS_CLASS_USER_INITIATED || q == QOS_CLASS_USER_INTERACTIVE ? 0 : q == QOS_CLASS_DEFAULT ? 1 : q == QOS_CLASS_UTILITY ? 2 : -1;
}

/* a sysctl string (machdep.cpu.brand_string, ...) or an int as text */
bool zinc_sysctl_str(const char *name, char *out, size_t cap) {
    size_t n = cap;
    if (sysctlbyname(name, out, &n, 0, 0) != 0 || n == 0) return false;
    out[n < cap ? n : cap - 1] = 0;
    return true;
}
long long zinc_sysctl_int(const char *name) {
    long long v = 0;
    size_t n = sizeof v;
    if (sysctlbyname(name, &v, &n, 0, 0) != 0) return -1;
    if (n == 4) {
        int i;
        memcpy(&i, &v, 4);
        return i;
    }
    return v;
}
#else
bool zinc_mac_vm(uint64_t *out) { memset(out, 0, 32); return false; }
bool zinc_mac_mem(ZincMacMem *o) { memset(o, 0, sizeof *o); return false; }
int zinc_mac_cpu_ticks(uint64_t *busy, uint64_t *total, int cap) { (void)busy, (void)total, (void)cap; return 0; }
uint64_t zinc_mac_rss(void) { return 0; }
uint64_t zinc_mac_clean(void) { return 0; }
bool zinc_mac_role(int role) { (void)role; return false; }
int zinc_mac_role_now(void) { return -1; }
int zinc_mac_procs(int *pid, uint64_t *rss, char (*name)[32], int cap) { (void)pid, (void)rss, (void)name, (void)cap; return 0; }
long zinc_mac_proc_args(int pid, char *out, size_t cap) { (void)pid, (void)out, (void)cap; return -1; }
bool zinc_sysctl_str(const char *name, char *out, size_t cap) { (void)name, (void)out, (void)cap; return false; }
long long zinc_sysctl_int(const char *name) { (void)name; return -1; }
#endif
