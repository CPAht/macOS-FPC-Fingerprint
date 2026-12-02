/*
 * fpcmon.c — 守护进程里的实时指标采样
 *
 * 为什么放在 root 守护进程：
 *   - GPU 利用率、电池、CPU 负载这些普通进程也能读，但温度/封装功耗要走
 *     ZenMaster（DirectHW 需要 root）；放进 GUI 就得每次弹密码。
 *   - 状态栏每 2 秒要一次数据，GUI 自己起 ioreg / python 会明显拖慢菜单栏。
 *   这里统一采样、缓存，SYS MON 只回一行现成结果。
 */
#include "fpcmon.h"
#include "fpcsys.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>
#include <pthread.h>
#include <sys/sysctl.h>
#include <sys/mount.h>
#include <sys/types.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <mach/mach.h>
#include <mach/mach_host.h>
#include <mach/processor_info.h>

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/ps/IOPowerSources.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/graphics/IOGraphicsLib.h>
#include <sys/wait.h>

extern void logmsg(const char *fmt, ...);

typedef struct {
    double   cpu;
    int      gpu;
    int      gpu_render;
    int      gpu_tiler;
    int      gpu_state;      /* -1 未知, 1 = 供电正常, 0 = AGC 已断电 */
    int      gpu_clk;
    double   gpu_temp;
    double   gpu_power;
    uint64_t mem_used;
    uint64_t mem_total;
    double   mem_pct;
    uint64_t disk_used;
    uint64_t disk_total;
    double   disk_pct;
    double   rx;
    double   tx;
    double   cpu_temp;
    double   power;
    int      sensor_ok;
    int      battery;
    int      charging;
} MonData;

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static MonData g_data;
static pthread_once_t g_once = PTHREAD_ONCE_INIT;
static uid_t g_owner = 0;

/* CPU 两次采样之间的差值 */
static uint64_t g_prev_busy, g_prev_total;
static int      g_cpu_have_prev;

/* 网络两次采样之间的差值 */
static uint64_t g_prev_rx, g_prev_tx;
static struct timespec g_prev_net_t;
static int      g_net_have_prev;

static uint64_t g_mem_total_cached;

/* ------------------------------------------------------------------ */
/* 基础采样                                                            */
/* ------------------------------------------------------------------ */

static void sample_cpu(void)
{
    natural_t ncpu = 0;
    processor_info_array_t info = NULL;
    mach_msg_type_number_t cnt = 0;
    if (host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO,
                            &ncpu, &info, &cnt) != KERN_SUCCESS)
        return;

    uint64_t busy = 0, total = 0;
    processor_cpu_load_info_t ld = (processor_cpu_load_info_t)info;
    for (natural_t i = 0; i < ncpu; i++) {
        uint64_t u  = ld[i].cpu_ticks[CPU_STATE_USER];
        uint64_t n  = ld[i].cpu_ticks[CPU_STATE_NICE];
        uint64_t sy = ld[i].cpu_ticks[CPU_STATE_SYSTEM];
        uint64_t id = ld[i].cpu_ticks[CPU_STATE_IDLE];
        busy  += u + n + sy;
        total += u + n + sy + id;
    }
    vm_deallocate(mach_task_self(), (vm_address_t)info, cnt * sizeof(integer_t));

    double pct = 0;
    if (g_cpu_have_prev && total > g_prev_total && total - g_prev_total > 0)
        pct = (double)(busy - g_prev_busy) * 100.0 / (double)(total - g_prev_total);
    if (pct < 0) pct = 0;
    if (pct > 100) pct = 100;

    g_prev_busy = busy;
    g_prev_total = total;
    g_cpu_have_prev = 1;

    pthread_mutex_lock(&g_lock);
    g_data.cpu = pct;
    pthread_mutex_unlock(&g_lock);
}

static void sample_mem(void)
{
    uint64_t total = g_mem_total_cached;
    if (!total) {
        size_t len = sizeof total;
        if (sysctlbyname("hw.memsize", &total, &len, NULL, 0) != 0) total = 0;
        g_mem_total_cached = total;
    }

    uint64_t used = 0;
    vm_statistics64_data_t vm;
    mach_msg_type_number_t cnt = HOST_VM_INFO64_COUNT;
    if (host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&vm, &cnt) == KERN_SUCCESS) {
        uint64_t page = 4096;
        used = (uint64_t)(vm.active_count + vm.wire_count + vm.compressor_page_count) * page;
    }

    pthread_mutex_lock(&g_lock);
    g_data.mem_total = total;
    g_data.mem_used  = used;
    g_data.mem_pct   = total ? (double)used * 100.0 / (double)total : 0;
    pthread_mutex_unlock(&g_lock);
}

static void sample_disk(void)
{
    struct statfs fs;
    uint64_t total = 0, used = 0;
    if (statfs("/", &fs) == 0) {
        total = (uint64_t)fs.f_blocks * (uint64_t)fs.f_bsize;
        uint64_t avail = (uint64_t)fs.f_bavail * (uint64_t)fs.f_bsize;
        used = total > avail ? total - avail : 0;
    }
    pthread_mutex_lock(&g_lock);
    g_data.disk_total = total;
    g_data.disk_used  = used;
    g_data.disk_pct   = total ? (double)used * 100.0 / (double)total : 0;
    pthread_mutex_unlock(&g_lock);
}

static void sample_net(void)
{
    uint64_t rx = 0, tx = 0;
    struct ifaddrs *ifa = NULL;
    if (getifaddrs(&ifa) == 0) {
        for (struct ifaddrs *p = ifa; p; p = p->ifa_next) {
            if (!p->ifa_addr || p->ifa_addr->sa_family != AF_LINK) continue;
            if (p->ifa_flags & IFF_LOOPBACK) continue;
            const char *n = p->ifa_name;
            /* 排除本地虚拟接口，免得「网速」一直是几十 MB/s 的内部流量 */
            if (strncmp(n, "awdl", 4) == 0 || strncmp(n, "llw", 3) == 0 ||
                strncmp(n, "anpi", 4) == 0 || strncmp(n, "bridge", 6) == 0 ||
                strncmp(n, "gif", 3) == 0 || strncmp(n, "stf", 3) == 0)
                continue;
            struct if_data *d = (struct if_data *)p->ifa_data;
            if (!d) continue;
            rx += d->ifi_ibytes;
            tx += d->ifi_obytes;
        }
        freeifaddrs(ifa);
    }

    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    double down = 0, up = 0;
    if (g_net_have_prev) {
        double dt = (double)(now.tv_sec - g_prev_net_t.tv_sec) +
                    (double)(now.tv_nsec - g_prev_net_t.tv_nsec) / 1e9;
        if (dt > 0.2) {
            down = (double)(rx - g_prev_rx) / dt;
            up   = (double)(tx - g_prev_tx) / dt;
        }
    }
    g_prev_rx = rx; g_prev_tx = tx; g_prev_net_t = now; g_net_have_prev = 1;

    if (down < 0) down = 0;
    if (up < 0) up = 0;

    pthread_mutex_lock(&g_lock);
    g_data.rx = down;
    g_data.tx = up;
    pthread_mutex_unlock(&g_lock);
}

static int cfnum(CFDictionaryRef d, const char *key, int *out)
{
    CFStringRef k = CFStringCreateWithCString(kCFAllocatorDefault, key, kCFStringEncodingUTF8);
    if (!k) return 0;
    CFTypeRef v = CFDictionaryGetValue(d, k);
    int ok = 0;
    if (v && CFGetTypeID(v) == CFNumberGetTypeID()) {
        int iv = 0;
        if (CFNumberGetValue((CFNumberRef)v, kCFNumberIntType, &iv)) { *out = iv; ok = 1; }
    }
    CFRelease(k);
    return ok;
}

static void sample_gpu(void)
{
    int util = -1, clk = -1, temp = -1, powerW = -1;
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &it) == KERN_SUCCESS) {
        io_object_t o;
        while ((o = IOIteratorNext(it))) {
            CFMutableDictionaryRef props = NULL;
            if (IORegistryEntryCreateCFProperties(o, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props) {
                CFTypeRef ps = CFDictionaryGetValue(props, CFSTR("PerformanceStatistics"));
                if (ps && CFGetTypeID(ps) == CFDictionaryGetTypeID()) {
                    CFDictionaryRef pd = (CFDictionaryRef)ps;
                    int v = 0;
                    if (cfnum(pd, "Device Utilization %", &v) ||
                        cfnum(pd, "GPU Activity(%)", &v)) util = v;
                    /* Stats/Modules/GPU/reader.swift：Renderer / Tiler 利用率 */
                    int r = 0, t = 0;
                    if (cfnum(pd, "Renderer Utilization %", &r)) g_data.gpu_render = r;
                    if (cfnum(pd, "Tiler Utilization %", &t)) g_data.gpu_tiler = t;
                    if (cfnum(pd, "Core Clock(MHz)", &v)) clk = v;
                    if (cfnum(pd, "Temperature(C)", &v) && v > 0) temp = v;
                    if (cfnum(pd, "Total Power(W)", &v) && v > 0) powerW = v;
                }
                /* Stats：AGCInfo.poweredOffByAGC == 0 表示核显供电正常 */
                CFTypeRef ag = CFDictionaryGetValue(props, CFSTR("AGCInfo"));
                if (ag && CFGetTypeID(ag) == CFDictionaryGetTypeID()) {
                    int off = -1;
                    if (cfnum((CFDictionaryRef)ag, "poweredOffByAGC", &off)) g_data.gpu_state = off ? 0 : 1;
                }
                CFRelease(props);
            }
            IOObjectRelease(o);
            if (util >= 0) break;
        }
        IOObjectRelease(it);
    }

    pthread_mutex_lock(&g_lock);
    if (util >= 0) g_data.gpu = util;
    if (clk >= 0) g_data.gpu_clk = clk;
    if (temp > 0) g_data.gpu_temp = temp;
    if (powerW > 0) g_data.gpu_power = powerW;
    pthread_mutex_unlock(&g_lock);
}

static void sample_battery(void)
{
    int pct = -1, charging = 0;
    CFTypeRef blob = IOPSCopyPowerSourcesInfo();
    if (blob) {
        CFArrayRef list = IOPSCopyPowerSourcesList(blob);
        if (list && CFArrayGetCount(list) > 0) {
            CFDictionaryRef ps = IOPSGetPowerSourceDescription(blob, CFArrayGetValueAtIndex(list, 0));
            if (ps) {
                int cur = 0, max = 0, ch = 0, present = 0;
                if (cfnum(ps, kIOPSCurrentCapacityKey, &cur) &&
                    cfnum(ps, kIOPSMaxCapacityKey, &max) && max > 0)
                    pct = (int)((double)cur * 100.0 / (double)max + 0.5);
                if (cfnum(ps, kIOPSIsChargingKey, &ch)) charging = ch;
                if (cfnum(ps, kIOPSIsPresentKey, &present) && !present) pct = -1;
            }
        }
        if (list) CFRelease(list);
        CFRelease(blob);
    }
    pthread_mutex_lock(&g_lock);
    if (pct >= 0) g_data.battery = pct > 100 ? 100 : pct;
    g_data.charging = charging;
    pthread_mutex_unlock(&g_lock);
}

/* ------------------------------------------------------------------ */
/* SMU 传感器（ZenMaster）                                             */
/* ------------------------------------------------------------------ */

static int zenmaster_path(char *out, size_t n)
{
    const char *home = fpc_home_of(g_owner);
    static const char *rels[] = {
        "Documents/codex/tools/zenmaster-venv/bin/zenmaster",
        "Documents/codex/tools/zenmaster/zenmaster",
        NULL
    };
    for (int i = 0; rels[i]; i++) {
        snprintf(out, n, "%s/%s", home, rels[i]);
        if (access(out, X_OK) == 0) return 1;
    }
    static const char *abs[] = {
        "/usr/local/bin/zenmaster",
        "/opt/homebrew/bin/zenmaster",
        NULL
    };
    for (int i = 0; abs[i]; i++) {
        snprintf(out, n, "%s", abs[i]);
        if (access(out, X_OK) == 0) return 1;
    }
    out[0] = 0;
    return 0;
}

static int json_num(const char *s, const char *key, double *v)
{
    char pat[80];
    snprintf(pat, sizeof pat, "\"%s\"", key);
    const char *p = strstr(s, pat);
    if (!p) return 0;
    p = strchr(p + strlen(pat), ':');
    if (!p) return 0;
    char *end = NULL;
    double d = strtod(p + 1, &end);
    if (end == p + 1) return 0;
    *v = d;
    return 1;
}

static void sample_sensors(void)
{
    char zm[1024];
    if (!zenmaster_path(zm, sizeof zm)) return;

    char out[8192];
    char *argv[] = { zm, "--sensors", "--json", NULL };
    int st = 0;
    if (fpc_runv(argv, out, sizeof out, &st, 9000) != 0 || st != 0) return;

    double tctl = 0, power = 0, gfx_temp = 0, gfx_clk = 0, busy = 0;
    int ok = 0;
    if (json_num(out, "tctl_temp", &tctl) && tctl > 1 && tctl < 150) ok = 1;
    if (!json_num(out, "socket_power", &power)) power = 0;
    if (!json_num(out, "gfx_temp", &gfx_temp)) gfx_temp = 0;
    if (!json_num(out, "gfx_clk", &gfx_clk)) gfx_clk = 0;
    if (!json_num(out, "cclk_busy", &busy)) busy = 0;
    (void)busy;

    if (!ok) return;

    pthread_mutex_lock(&g_lock);
    g_data.cpu_temp = tctl;
    g_data.power = power;
    if (gfx_temp > 1 && g_data.gpu_temp <= 0) g_data.gpu_temp = gfx_temp;
    if (gfx_clk > 1 && g_data.gpu_clk <= 0) g_data.gpu_clk = (int)gfx_clk;
    g_data.sensor_ok = 1;
    pthread_mutex_unlock(&g_lock);
}

/* ------------------------------------------------------------------ */
/* 线程                                                                */
/* ------------------------------------------------------------------ */

static void *base_thread(void *arg)
{
    (void)arg;
    for (;;) {
        sample_cpu();
        sample_mem();
        sample_disk();
        sample_net();
        sample_gpu();
        sample_battery();
        sleep(2);
    }
    return NULL;
}

static void *sensor_thread(void *arg)
{
    (void)arg;
    int misses = 0;
    for (;;) {
        sample_sensors();
        pthread_mutex_lock(&g_lock);
        if (!g_data.sensor_ok) misses++;
        pthread_mutex_unlock(&g_lock);
        /* 连续几次读不到就把旧值清掉，状态栏显示「—」而不是过期数字 */
        if (misses >= 3) {
            pthread_mutex_lock(&g_lock);
            g_data.cpu_temp = 0;
            g_data.power = 0;
            g_data.sensor_ok = 0;
            pthread_mutex_unlock(&g_lock);
        }
        if (misses > 1000) misses = 0;
        sleep(6);
    }
    return NULL;
}

static void mon_init(void)
{
    memset(&g_data, 0, sizeof g_data);
    g_data.gpu_state = -1;
    /* 先同步采一轮，GUI 第一次查询就有数 */
    sample_cpu(); sample_cpu();
    sample_mem();
    sample_disk();
    sample_net();
    sample_gpu();
    sample_battery();

    pthread_t t;
    if (pthread_create(&t, NULL, base_thread, NULL) == 0) pthread_detach(t);
    if (pthread_create(&t, NULL, sensor_thread, NULL) == 0) pthread_detach(t);
    logmsg("监控采样线程已启动");
}

void mon_start(uid_t owner)
{
    g_owner = owner;
    pthread_once(&g_once, mon_init);
}

/* ------------------------------------------------------------------ */
/* 控制面板状态                                                        */
/* ------------------------------------------------------------------ */

/* 从 IODisplayParameters 读亮度：value / max，换算成 0-100。
 * 这个问题 Status Trio 用私有 CoreDisplay API，这里直接用 IOKit 公开属性，
 * 不需要私有符号，也不需要 helper。 */
static int read_brightness(void)
{
    io_iterator_t it = 0;
    int pct = -1;
    if (IOServiceGetMatchingServices(kIOMainPortDefault,
            IOServiceMatching("AppleBacklightDisplay"), &it) != KERN_SUCCESS) return -1;
    io_object_t o;
    while ((o = IOIteratorNext(it))) {
        CFMutableDictionaryRef props = NULL;
        if (IORegistryEntryCreateCFProperties(o, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props) {
            CFDictionaryRef par = (CFDictionaryRef)CFDictionaryGetValue(props, CFSTR("IODisplayParameters"));
            if (par && CFGetTypeID(par) == CFDictionaryGetTypeID()) {
                CFDictionaryRef b = (CFDictionaryRef)CFDictionaryGetValue(par, CFSTR("brightness"));
                if (b && CFGetTypeID(b) == CFDictionaryGetTypeID()) {
                    int v = 0, mx = 0;
                    CFNumberRef vn = (CFNumberRef)CFDictionaryGetValue(b, CFSTR("value"));
                    CFNumberRef mn = (CFNumberRef)CFDictionaryGetValue(b, CFSTR("max"));
                    if (vn && CFGetTypeID(vn) == CFNumberGetTypeID()) CFNumberGetValue(vn, kCFNumberIntType, &v);
                    if (mn && CFGetTypeID(mn) == CFNumberGetTypeID()) CFNumberGetValue(mn, kCFNumberIntType, &mx);
                    if (mx > 0 && v >= 0) { pct = (int)((double)v * 100.0 / (double)mx + 0.5); break; }
                }
            }
            CFRelease(props);
        }
        IOObjectRelease(o);
    }
    IOObjectRelease(it);
    return pct;
}

/* 跑一个短命令，取第一行。root 进程里 PATH 很短，全部用绝对路径。 */
static int run_first_line(char *const argv[], char *out, size_t outsz, int timeout_ms)
{
    int fd[2];
    if (pipe(fd) != 0) return -1;
    pid_t pid = fork();
    if (pid == 0) {
        dup2(fd[1], STDOUT_FILENO);
        dup2(fd[1], STDERR_FILENO);
        close(fd[0]); close(fd[1]);
        execv(argv[0], argv);
        _exit(127);
    }
    close(fd[1]);
    if (pid < 0) { close(fd[0]); return -1; }
    size_t n = 0;
    char tmp[512];
    while (n + 1 < outsz) {
        ssize_t r = read(fd[0], tmp, sizeof tmp);
        if (r <= 0) break;
        for (ssize_t i = 0; i < r && n + 1 < outsz; i++) {
            if (tmp[i] == '\n' || tmp[i] == '\r') { out[n] = 0; close(fd[0]); waitpid(pid, NULL, 0); return (int)n; }
            out[n++] = tmp[i];
        }
    }
    out[n] = 0;
    close(fd[0]);
    int st = 0; waitpid(pid, &st, 0);
    return (int)n;
}

int mon_panel(char *out, size_t outsz)
{
    int vol = -1, bri = -1, wifi_on = 0, bt_on = 0, vpn_on = 0;
    char wifi_name[128] = "";

    /* 音量：osascript 在 root 下能读到系统音量（AudioObject 在 root session
     * 里有时拿不到默认设备，osascript 走的是另一条路径，稳定）。 */
    char *av[] = { "/usr/bin/osascript", "-e", "output volume of (get volume settings)", NULL };
    char vbuf[64] = "";
    if (run_first_line(av, vbuf, sizeof vbuf, 4000) > 0) vol = atoi(vbuf);

    bri = read_brightness();

    /* Wi-Fi：networksetup getairportnetwork 返回 SSID 或 not associated */
    char *aw[] = { "/usr/sbin/networksetup", "-getairportnetwork", "en0", NULL };
    char wbuf[256] = "";
    if (run_first_line(aw, wbuf, sizeof wbuf, 4000) > 0) {
        const char *p = strstr(wbuf, ": ");
        if (p) {
            p += 2;
            if (strncmp(p, "You are not", 11) != 0 && *p) {
                strncpy(wifi_name, p, sizeof wifi_name - 1);
                wifi_on = 1;
            }
        }
    }
    /* 接口没开时上面会失败，再问一次 power 状态 */
    if (!wifi_on) {
        char *ap[] = { "/usr/sbin/networksetup", "-getairportpower", "en0", NULL };
        char pbuf[256] = "";
        if (run_first_line(ap, pbuf, sizeof pbuf, 4000) > 0 && strstr(pbuf, "On")) wifi_on = 1;
    }

    /* 蓝牙：ControllerPowerState，1=开 */
    char *ab[] = { "/usr/bin/defaults", "read", "/Library/Preferences/com.apple.Bluetooth", "ControllerPowerState", NULL };
    char bbuf[64] = "";
    if (run_first_line(ab, bbuf, sizeof bbuf, 4000) > 0) bt_on = atoi(bbuf) ? 1 : 0;

    /* VPN：system_profiler 太慢，用 scutil 看 ppp/vpn 接口 */
    char *ac[] = { "/usr/sbin/scutil", "--nc", "list", NULL };
    char cbuf[1024] = "";
    if (run_first_line(ac, cbuf, sizeof cbuf, 4000) > 0 && strstr(cbuf, "VPN")) vpn_on = 1;

    /* 电池和充电状态直接复用 MON 的缓存 */
    pthread_mutex_lock(&g_lock);
    int battery = g_data.battery, charging = g_data.charging;
    pthread_mutex_unlock(&g_lock);

    /* Wi-Fi 名称里可能有 | 或换行，压一下 */
    fpc_flatten(wifi_name);

    return snprintf(out, outsz,
        "vol|%d;;bri|%d;;wifi|%d;;wifi_name|%s;;bt|%d;;vpn|%d"
        ";;battery|%d;;charging|%d",
        vol, bri, wifi_on, wifi_name[0] ? wifi_name : "-", bt_on, vpn_on,
        battery, charging);
}

int mon_format(char *out, size_t outsz)
{
    pthread_mutex_lock(&g_lock);
    MonData d = g_data;
    pthread_mutex_unlock(&g_lock);

    return snprintf(out, outsz,
        "cpu|%.1f;;gpu|%d;;gpu_render|%d;;gpu_tiler|%d;;gpu_state|%d;;gpu_clk|%d;;gpu_temp|%.1f;;gpu_power|%.1f"
        ";;mem_used|%llu;;mem_total|%llu;;mem_pct|%.1f"
        ";;disk_used|%llu;;disk_total|%llu;;disk_pct|%.1f"
        ";;rx|%.0f;;tx|%.0f;;cpu_temp|%.1f;;power|%.1f;;sensor|%d"
        ";;battery|%d;;charging|%d",
        d.cpu, d.gpu, d.gpu_render, d.gpu_tiler, d.gpu_state, d.gpu_clk, d.gpu_temp, d.gpu_power,
        (unsigned long long)d.mem_used, (unsigned long long)d.mem_total, d.mem_pct,
        (unsigned long long)d.disk_used, (unsigned long long)d.disk_total, d.disk_pct,
        d.rx, d.tx, d.cpu_temp, d.power, d.sensor_ok,
        d.battery, d.charging);
}
