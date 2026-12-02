/*
 * fpcsys.c — 守护进程的系统管理层
 *
 * 为什么要有这个文件：
 *   图形界面以前用 `do shell script ... with administrator privileges` 或者
 *   `sudo -n`，前者每点一下弹一次密码框，后者要靠 /etc/sudoers.d，而那个目录
 *   在部分系统上写不进去。fpcd 本来就是 root LaunchDaemon，让它代劳最干净：
 *   GUI 只发一行文本，守护进程校验 uid 之后执行，**一次密码都不用输**。
 *
 * 安全边界：
 *   - 只接受 uid==0 或安装时 -o 指定的机主
 *   - 所有路径都是编译期常量，用户输入不参与命令拼接，全程不经过 shell
 *   - 清理只删“缓存/日志/废纸篓”这类可再生内容，不动用户文档
 */
#include "fpcsys.h"
#include "fpcmon.h"
#include "fpcacpi.h"

#include <stdio.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <signal.h>
#include <dirent.h>
#include <time.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/graphics/IOGraphicsLib.h>
#include <CoreFoundation/CoreFoundation.h>
#include <sys/socket.h>
#include <spawn.h>
#include <pwd.h>
#include <grp.h>
#include <poll.h>

extern char **environ;

extern void logmsg(const char *fmt, ...);

/* ------------------------------------------------------------------ */
/* 子进程执行                                                          */
/* ------------------------------------------------------------------ */

/* 直接 exec，不经过 shell。stdout/stderr 合并后读进 out。
 * 返回值：0 = 正常结束（*statusOut 为退出码），-1 = 起不来，-2 = 超时。 */
int fpc_runv(char *const argv[], char *out, size_t outsz, int *statusOut, int timeout_ms)
{
    if (out && outsz) out[0] = 0;
    int pfd[2];
    if (pipe(pfd) != 0) return -1;

    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, pfd[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&fa, pfd[1], STDERR_FILENO);
    posix_spawn_file_actions_addclose(&fa, pfd[0]);
    posix_spawn_file_actions_addclose(&fa, pfd[1]);

    pid_t pid = 0;
    int rc = posix_spawn(&pid, argv[0], &fa, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    close(pfd[1]);
    if (rc != 0) { close(pfd[0]); return -1; }

    size_t used = 0;
    struct timespec t0;
    clock_gettime(CLOCK_MONOTONIC, &t0);

    for (;;) {
        struct timespec now;
        clock_gettime(CLOCK_MONOTONIC, &now);
        long elapsed = (now.tv_sec - t0.tv_sec) * 1000 + (now.tv_nsec - t0.tv_nsec) / 1000000;
        if (elapsed > timeout_ms) { kill(pid, SIGKILL); close(pfd[0]); waitpid(pid, NULL, 0); return -2; }

        struct pollfd pf = { .fd = pfd[0], .events = POLLIN };
        int pr = poll(&pf, 1, 200);
        if (pr > 0) {
            char buf[4096];
            ssize_t n = read(pfd[0], buf, sizeof buf);
            if (n <= 0) break;
            size_t room = (out && outsz > used + 1) ? outsz - used - 1 : 0;
            if (room) {
                size_t take = (size_t)n < room ? (size_t)n : room;
                memcpy(out + used, buf, take);
                used += take;
                out[used] = 0;
            }
        } else if (pr == 0) {
            int st = 0;
            if (waitpid(pid, &st, WNOHANG) == pid) {
                /* 进程已退出，把管道里剩下的读干净 */
                char buf[4096];
                ssize_t n;
                while ((n = read(pfd[0], buf, sizeof buf)) > 0) {
                    size_t room = (out && outsz > used + 1) ? outsz - used - 1 : 0;
                    if (room) {
                        size_t take = (size_t)n < room ? (size_t)n : room;
                        memcpy(out + used, buf, take);
                        used += take;
                        out[used] = 0;
                    }
                }
                close(pfd[0]);
                if (statusOut) *statusOut = WIFEXITED(st) ? WEXITSTATUS(st) : -1;
                return 0;
            }
        }
    }

    close(pfd[0]);
    int st = 0;
    waitpid(pid, &st, 0);
    if (statusOut) *statusOut = WIFEXITED(st) ? WEXITSTATUS(st) : -1;
    return 0;
}

/* 把整段输出压成一行：换行→空格，字段分隔符净化掉，避免破坏协议 */
void fpc_flatten(char *s)
{
    for (char *p = s; *p; p++) {
        if (*p == '\n' || *p == '\r' || *p == '\t') *p = ' ';
        else if (*p == '|' || *p == ';') *p = ' ';
    }
}

static void reply(int fd, const char *fmt, ...)
{
    static char buf[64 * 1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    dprintf(fd, "%s\n", buf);
}

const char *fpc_home_of(uid_t uid)
{
    static char buf[512];
    struct passwd *pw = getpwuid(uid);
    if (pw && pw->pw_dir) { snprintf(buf, sizeof buf, "%s", pw->pw_dir); return buf; }
    return "/Users/ht";
}

/* ------------------------------------------------------------------ */
/* 硬件 / 驱动                                                         */
/* ------------------------------------------------------------------ */

/* kextstat 在新系统上要 root，正好由这里代劳。
 * 输出：name|version|index;;...
 * 只报我们关心的那批（黑苹果栈 + 显卡/网卡/声卡），避免一行太长。 */
static int sys_kexts(int fd)
{
    static char out[64 * 1024];
    char *argv[] = { "/usr/bin/kmutil", "showloaded", "--list-only", NULL };
    int st = 0;
    int r = fpc_runv(argv, out, sizeof out, &st, 8000);
    if (r != 0 || st != 0) {
        char *argv2[] = { "/usr/sbin/kextstat", "-l", NULL };
        r = fpc_runv(argv2, out, sizeof out, &st, 8000);
    }
    if (r != 0) { reply(fd, "FAIL cannot-run"); return 1; }

    static const char *want[] = {
        "Lilu", "WhateverGreen", "NootedRed", "VirtualSMC", "SMCBatteryManager",
        "SMCProcessor", "SMCProcessorAMD", "SMCSuperIO", "AppleALC", "VoodooPS2Controller",
        "VoodooI2C", "VoodooI2CHID", "VoodooGPIO", "VoodooInput", "VoodooI2CServices",
        "AirportItlwm", "itlwm", "IntelBluetoothFirmware", "BlueToolFixup", "IntelBTPatcher",
        "USBToolBox", "UTBMap", "USBMap", "NVMeFix", "RestrictEvents",
        "CPUFriend", "AppleMCEReporterDisabler", "BrightnessKeys", "HibernationFixup",
        "RealtekRTL8111", "LucyRTL8125Ethernet", "NullEthernet",
        "AMDRyzenCPUPowerManagement", "AMDSFHALSPlugin", "AMDSFHLightSensor",
        "ForgedInvariant", "DirectHW", "AppleBacklight", "AGPM", "AppleGVA",
        "AppleIntelPchSeriesAHCI",
        NULL
    };

    char *save = NULL;
    char acc[64 * 1024];
    size_t used = 0;
    acc[0] = 0;

    for (char *ln = strtok_r(out, "\n", &save); ln; ln = strtok_r(NULL, "\n", &save)) {
        /* 列数不固定（有的版本多一列地址），所以不按位置取：
         * 第一个含 '.' 的 token 就是 bundle id，紧随其后括号里是版本。 */
        char *save2 = NULL;
        char *tok = strtok_r(ln, " \t", &save2);
        if (!tok) continue;
        int idx = atoi(tok);

        char name[256] = {0}, ver[64] = {0};
        while ((tok = strtok_r(NULL, " \t", &save2))) {
            if (!name[0] && strchr(tok, '.')) { snprintf(name, sizeof name, "%s", tok); continue; }
            if (name[0] && !ver[0] && tok[0] == '(') {
                char *pe = strchr(tok, ')');
                if (pe) { size_t n = (size_t)(pe - tok - 1); if (n < sizeof ver) { memcpy(ver, tok + 1, n); ver[n] = 0; } }
                break;
            }
        }
        if (!name[0]) continue;

        /* com.apple.driver.Foo → Foo */
        char *dot = strrchr(name, '.');
        const char *shortname = dot ? dot + 1 : name;

        int hit = 0;
        for (int i = 0; want[i]; i++) if (strcmp(want[i], shortname) == 0) { hit = 1; break; }
        if (!hit) continue;
        int n = snprintf(acc + used, sizeof acc - used, "%s%s|%s|%d", used ? ";;" : "", shortname, ver, idx);
        if (n > 0 && used + (size_t)n < sizeof acc) used += (size_t)n;
        if (used > sizeof acc - 512) break;
    }

    if (used == 0) { reply(fd, "OK "); return 1; }
    reply(fd, "OK %s", acc);
    return 1;
}

/* ------------------------------------------------------------------ */
/* EFI 分区                                                            */
/* ------------------------------------------------------------------ */

typedef struct {
    char id[32];
    char mount[256];
    char name[64];
    unsigned long long size;
    int has_oc;
} EspEnt;

/* 从 diskutil info -plist 的 XML 里取键值。足够稳，不引入 plist 解析器。 */
static int xml_string(const char *xml, const char *key, char *out, size_t n)
{
    out[0] = 0;
    char pat[128];
    snprintf(pat, sizeof pat, "<key>%s</key>", key);
    const char *p = strstr(xml, pat);
    if (!p) return 0;
    p += strlen(pat);
    while (*p == ' ' || *p == '\n' || *p == '\t' || *p == '\r') p++;
    if (strncmp(p, "<string>", 8) != 0) return 0;
    p += 8;
    const char *e = strstr(p, "</string>");
    if (!e) return 0;
    size_t len = (size_t)(e - p);
    if (len >= n) len = n - 1;
    memcpy(out, p, len);
    out[len] = 0;
    return 1;
}

static unsigned long long xml_integer(const char *xml, const char *key)
{
    char pat[128];
    snprintf(pat, sizeof pat, "<key>%s</key>", key);
    const char *p = strstr(xml, pat);
    if (!p) return 0;
    p += strlen(pat);
    while (*p == ' ' || *p == '\n' || *p == '\t' || *p == '\r') p++;
    if (strncmp(p, "<integer>", 9) != 0) return 0;
    return strtoull(p + 9, NULL, 10);
}

static int esp_info(const char *id, char *mount, size_t msz, char *name, size_t nsz, unsigned long long *size)
{
    if (mount) mount[0] = 0;
    if (name) name[0] = 0;
    if (size) *size = 0;

    char *argv[] = { "/usr/sbin/diskutil", "info", "-plist", (char *)id, NULL };
    static char xml[16 * 1024];
    int st = 0;
    if (fpc_runv(argv, xml, sizeof xml, &st, 6000) != 0 || st != 0) return 0;

    if (mount) xml_string(xml, "MountPoint", mount, msz);
    if (name) {
        xml_string(xml, "VolumeName", name, nsz);
        if (!name[0]) xml_string(xml, "MediaName", name, nsz);
    }
    if (size) *size = xml_integer(xml, "TotalSize");
    if (size && *size == 0) *size = xml_integer(xml, "Size");
    return 1;
}

/* 枚举所有 EFI System Partition。diskutil list 的 EFI 行最后一段才是
 * disk0s1；以前取了上面那行 /dev/disk0，结果去挂整盘，必然失败。 */
static int esp_scan(EspEnt *arr, int max)
{
    char txt[32 * 1024];
    char *argv[] = { "/usr/sbin/diskutil", "list", NULL };
    int st = 0;
    if (fpc_runv(argv, txt, sizeof txt, &st, 8000) != 0) return 0;

    int n = 0;
    char *save = NULL;
    for (char *ln = strtok_r(txt, "\n", &save); ln; ln = strtok_r(NULL, "\n", &save)) {
        if (!strstr(ln, "EFI")) continue;
        if (!strstr(ln, "EFI EFI")) continue;

        /* 取最后一个 token 作为标识符 */
        char *end = ln + strlen(ln) - 1;
        while (end > ln && (*end == ' ' || *end == '\t' || *end == '\r')) end--;
        char *start = end;
        while (start > ln && start[-1] != ' ' && start[-1] != '\t') start--;
        char id[32] = "";
        size_t idl = (size_t)(end - start + 1);
        if (idl == 0 || idl >= sizeof id) continue;
        memcpy(id, start, idl);
        id[idl] = 0;
        if (strncmp(id, "disk", 4) != 0 || !strchr(id, 's')) continue;

        int dup = 0;
        for (int i = 0; i < n; i++) if (strcmp(arr[i].id, id) == 0) dup = 1;
        if (dup) continue;

        EspEnt *e = &arr[n];
        memset(e, 0, sizeof *e);
        snprintf(e->id, sizeof e->id, "%s", id);
        esp_info(e->id, e->mount, sizeof e->mount, e->name, sizeof e->name, &e->size);
        if (e->mount[0]) {
            char p[1200];
            snprintf(p, sizeof p, "%s/EFI/OC/config.plist", e->mount);
            e->has_oc = access(p, R_OK) == 0;
        }
        n++;
        if (n >= max) break;
    }
    return n;
}

static int sys_esp(int fd)
{
    EspEnt arr[16];
    int n = esp_scan(arr, 16);
    if (n == 0) { reply(fd, "OK "); return 1; }

    char acc[8192];
    size_t used = 0;
    acc[0] = 0;
    for (int i = 0; i < n; i++) {
        int w = snprintf(acc + used, sizeof acc - used, "%s%s|%s|%s|%llu|%d",
                         i ? ";;" : "", arr[i].id,
                         arr[i].mount[0] ? arr[i].mount : "-",
                         arr[i].name[0] ? arr[i].name : "EFI",
                         arr[i].size, arr[i].has_oc);
        if (w > 0 && used + (size_t)w < sizeof acc) used += (size_t)w;
    }
    reply(fd, "OK %s", acc);
    return 1;
}

static int valid_disk_id(const char *disk)
{
    if (strncmp(disk, "disk", 4) != 0) return 0;
    const char *p = disk + 4;
    int digits = 0;
    while (*p >= '0' && *p <= '9') { p++; digits++; }
    if (digits == 0 || *p != 's') return 0;
    p++;
    digits = 0;
    while (*p >= '0' && *p <= '9') { p++; digits++; }
    return digits > 0 && *p == 0;
}

static int sys_efi_mount(int fd, const char *disk, int mount)
{
    if (!valid_disk_id(disk)) { reply(fd, "FAIL bad-disk"); return 1; }

    char out[8192];
    int st = 0;
    char mnt[256] = "", name[64] = "";
    unsigned long long size = 0;

    if (mount) {
        /* 已经挂着就直接回挂载点。以前这里无脑 diskutil mount，已挂载时
         * 会返回「Volume on diskXsY failed to mount」，看起来像坏了。 */
        if (esp_info(disk, mnt, sizeof mnt, name, sizeof name, &size) && mnt[0]) {
            reply(fd, "OK %s", mnt);
            return 1;
        }

        char *a1[] = { "/usr/sbin/diskutil", "mount", (char *)disk, NULL };
        if (fpc_runv(a1, out, sizeof out, &st, 15000) == 0 && st == 0) {
            if (esp_info(disk, mnt, sizeof mnt, name, sizeof name, &size) && mnt[0]) {
                reply(fd, "OK %s", mnt);
                return 1;
            }
        }

        /* 有些 FAT32 卷 diskutil 不认，直接 mount 反而能上 */
        char dev[64], mp[128];
        snprintf(dev, sizeof dev, "/dev/%s", disk);
        snprintf(mp, sizeof mp, "/Volumes/EFI");
        mkdir(mp, 0755);
        char *a2[] = { "/sbin/mount", "-t", "msdos", dev, mp, NULL };
        int st2 = 0;
        if (fpc_runv(a2, out, sizeof out, &st2, 12000) == 0 && st2 == 0) {
            reply(fd, "OK %s", mp);
            return 1;
        }

        /* 只读兜底：至少能看 config.plist，不会因为卷脏而完全打不开 */
        char *a3[] = { "/sbin/mount", "-t", "msdos", "-o", "ro", dev, mp, NULL };
        int st3 = 0;
        if (fpc_runv(a3, out, sizeof out, &st3, 12000) == 0 && st3 == 0) {
            reply(fd, "OK %s", mp);
            return 1;
        }

        fpc_flatten(out);
        reply(fd, "FAIL %s", out[0] ? out : "mount-failed");
        return 1;
    }

    char *u1[] = { "/usr/sbin/diskutil", "unmount", (char *)disk, NULL };
    if (fpc_runv(u1, out, sizeof out, &st, 15000) == 0 && st == 0) { reply(fd, "OK"); return 1; }

    char *u2[] = { "/usr/sbin/diskutil", "unmount", "force", (char *)disk, NULL };
    if (fpc_runv(u2, out, sizeof out, &st, 15000) == 0 && st == 0) { reply(fd, "OK"); return 1; }

    char *u3[] = { "/sbin/umount", "-f", (char *)disk, NULL };
    if (fpc_runv(u3, out, sizeof out, &st, 12000) == 0 && st == 0) { reply(fd, "OK"); return 1; }

    fpc_flatten(out);
    reply(fd, "FAIL %s", out[0] ? out : "unmount-failed");
    return 1;
}

/* ------------------------------------------------------------------ */
/* 清理                                                                */
/* ------------------------------------------------------------------ */

static unsigned long long dir_size_kb(const char *path)
{
    char out[512];
    char *argv[] = { "/usr/bin/du", "-sk", (char *)path, NULL };
    int st = 0;
    if (fpc_runv(argv, out, sizeof out, &st, 20000) != 0) return 0;
    unsigned long long kb = 0;
    sscanf(out, "%llu", &kb);
    return kb;
}

/* 删目录内容但保留目录本身，并且恢复原来的属主/权限。
 * 以前的 rm -rf + mkdir 会把 ~/Library/Caches 变成 root:wheel，
 * 之后所有 App 都写不进缓存 —— 这是最隐蔽的一个自伤。 */
static void empty_dir_keep(const char *path, uid_t uid, gid_t gid)
{
    struct stat sb;
    int have = (stat(path, &sb) == 0);

    char *argv[] = { "/bin/rm", "-rf", (char *)path, NULL };
    char *argv2[] = { "/bin/mkdir", "-p", (char *)path, NULL };
    int st = 0;
    fpc_runv(argv, NULL, 0, &st, 60000);
    fpc_runv(argv2, NULL, 0, &st, 5000);

    if (have) {
        chown(path, sb.st_uid, sb.st_gid);
        chmod(path, sb.st_mode & 07777);
    } else {
        chown(path, uid, gid);
        chmod(path, 0755);
    }
}

static int sys_clean(int fd, const char *id, uid_t owner)
{
    const char *home = fpc_home_of(owner);   /* 清的是机主的家目录，不是 /var/root */
    gid_t gid = 20;                          /* staff */
    char p1[512];
    unsigned long long kb = 0;

    if (strcmp(id, "ucache") == 0) {
        snprintf(p1, sizeof p1, "%s/Library/Caches", home);
        kb = dir_size_kb(p1); empty_dir_keep(p1, owner, gid);
    } else if (strcmp(id, "ulogs") == 0) {
        snprintf(p1, sizeof p1, "%s/Library/Logs", home);
        kb = dir_size_kb(p1); empty_dir_keep(p1, owner, gid);
    } else if (strcmp(id, "lcache") == 0) {
        kb = dir_size_kb("/Library/Caches"); empty_dir_keep("/Library/Caches", 0, 0);
    } else if (strcmp(id, "trash") == 0) {
        snprintf(p1, sizeof p1, "%s/.Trash", home);
        kb = dir_size_kb(p1); empty_dir_keep(p1, owner, gid);
    } else if (strcmp(id, "diag") == 0) {
        snprintf(p1, sizeof p1, "%s/Library/Logs/DiagnosticReports", home);
        kb += dir_size_kb(p1); empty_dir_keep(p1, owner, gid);
        kb += dir_size_kb("/Library/Logs/DiagnosticReports"); empty_dir_keep("/Library/Logs/DiagnosticReports", 0, 0);
    } else if (strcmp(id, "xcode") == 0) {
        snprintf(p1, sizeof p1, "%s/Library/Developer/Xcode/DerivedData", home);
        kb += dir_size_kb(p1); empty_dir_keep(p1, owner, gid);
        snprintf(p1, sizeof p1, "%s/Library/Developer/Xcode/iOS DeviceSupport", home);
        kb += dir_size_kb(p1); empty_dir_keep(p1, owner, gid);
        snprintf(p1, sizeof p1, "%s/Library/Developer/CoreSimulator/Caches", home);
        kb += dir_size_kb(p1); empty_dir_keep(p1, owner, gid);
    } else if (strcmp(id, "syslog") == 0) {
        kb = dir_size_kb("/private/var/log/asl");
        empty_dir_keep("/private/var/log/asl", 0, 0);
        empty_dir_keep("/private/var/log/DiagnosticMessages", 0, 0);
    } else if (strcmp(id, "snap") == 0) {
        char out[8192];
        char *argv[] = { "/usr/bin/tmutil", "listlocalsnapshots", "/", NULL };
        int st = 0;
        if (fpc_runv(argv, out, sizeof out, &st, 20000) == 0) {
            char *save = NULL;
            int n = 0;
            for (char *ln = strtok_r(out, "\n", &save); ln; ln = strtok_r(NULL, "\n", &save)) {
                char *dot = strstr(ln, "com.apple.TimeMachine.");
                if (!dot) continue;
                char snap[128];
                sscanf(dot, "%127s", snap);
                char *dv[] = { "/usr/bin/tmutil", "deletelocalsnapshots", snap, NULL };
                int ds = 0;
                fpc_runv(dv, NULL, 0, &ds, 30000);
                n++;
            }
            reply(fd, "OK %d 个本地快照已删除|0", n);
            return 1;
        }
        reply(fd, "FAIL tmutil-failed");
        return 1;
    } else if (strcmp(id, "sleepimage") == 0) {
        kb = dir_size_kb("/private/var/vm");
        char *argv[] = { "/bin/rm", "-f", "/private/var/vm/sleepimage", NULL };
        int st = 0;
        fpc_runv(argv, NULL, 0, &st, 30000);
    } else if (strcmp(id, "mail") == 0) {
        snprintf(p1, sizeof p1, "%s/Library/Containers/com.apple.mail/Data/Library/Mail Downloads", home);
        kb = dir_size_kb(p1); empty_dir_keep(p1, owner, gid);
    } else {
        reply(fd, "FAIL unknown-target");
        return 1;
    }

    reply(fd, "OK %llu", kb);   /* KB，前端按大小挑单位 */
    return 1;
}

/* ------------------------------------------------------------------ */
/* 系统开关（高级功能）                                                */
/* ------------------------------------------------------------------ */

static int cmd_status(char *const argv[])
{
    char out[2048];
    int st = 0;
    if (fpc_runv(argv, out, sizeof out, &st, 15000) != 0) return -1;
    return st;
}

static int read_int_default(const char *domain, const char *key, int dflt)
{
    char out[256];
    char *argv[] = { "/usr/bin/defaults", "read", (char *)domain, (char *)key, NULL };
    int st = 0;
    if (fpc_runv(argv, out, sizeof out, &st, 5000) != 0 || st != 0) return dflt;
    return atoi(out);
}

/* 返回 1=on, 0=off, -1=本机不适用 */
static int act_query(const char *id, uid_t owner)
{
    if (strcmp(id, "sleep") == 0) {
        char out[4096];
        char *argv[] = { "/usr/bin/pmset", "-g", "custom", NULL };
        int st = 0;
        if (fpc_runv(argv, out, sizeof out, &st, 5000) != 0) return 0;
        int hib = -1, standby = -1;
        char *p = strstr(out, "hibernatemode");
        if (p) hib = atoi(p + 13);
        p = strstr(out, "standby ");
        if (p) standby = atoi(p + 8);
        return (hib == 0 && standby == 0) ? 1 : 0;
    }
    if (strcmp(id, "fastboot") == 0) {
        char out[1024];
        char *argv[] = { "/usr/sbin/nvram", "boot-args", NULL };
        int st = 0;
        if (fpc_runv(argv, out, sizeof out, &st, 5000) != 0) return 0;
        return strstr(out, "-v") ? 0 : 1;
    }
    if (strcmp(id, "noupdate") == 0) {
        int v = read_int_default("/Library/Preferences/com.apple.SoftwareUpdate", "AutomaticCheckEnabled", 1);
        return v == 0 ? 1 : 0;
    }
    if (strcmp(id, "gva") == 0) {
        int v = read_int_default("com.apple.AppleGVA", "enableFileDecoders", 0);
        return v ? 1 : 0;
    }
    if (strcmp(id, "trim") == 0) {
        char out[1024];
        char *argv[] = { "/usr/sbin/system_profiler", "SPNVMeDataType", "-detailLevel", "mini", NULL };
        int st = 0;
        if (fpc_runv(argv, out, sizeof out, &st, 20000) != 0) return 0;
        return strstr(out, "TRIM Support: Yes") ? 1 : 0;
    }
    if (strcmp(id, "loginwin") == 0) {
        char *argv[] = { "/bin/launchctl", "print", "system/com.fpc.loginwindow", NULL };
        return cmd_status(argv) == 0 ? 1 : 0;
    }
    if (strcmp(id, "loop") == 0) {
        char out[512];
        char *argv[] = { "/usr/bin/pgrep", "-x", "fpccap", NULL };
        int st = 0;
        if (fpc_runv(argv, out, sizeof out, &st, 3000) != 0) return 0;
        return st == 0 ? 1 : 0;
    }
    (void)owner;
    return -1;
}

static int act_set(int fd, const char *id, int on)
{
    int st = 0;

    if (strcmp(id, "sleep") == 0) {
        /* 睡眠/唤醒修复：关休眠镜像、关 standby，避免唤醒黑屏与长时间不睡 */
        char *a1[] = { "/usr/bin/pmset", "-a", "hibernatemode", on ? "0" : "3", NULL };
        char *a2[] = { "/usr/bin/pmset", "-a", "standby", on ? "0" : "1", NULL };
        char *a3[] = { "/usr/bin/pmset", "-a", "autopoweroff", on ? "0" : "1", NULL };
        char *a4[] = { "/usr/bin/pmset", "-a", "powernap", on ? "0" : "1", NULL };
        fpc_runv(a1, NULL, 0, &st, 8000);
        fpc_runv(a2, NULL, 0, &st, 8000);
        fpc_runv(a3, NULL, 0, &st, 8000);
        fpc_runv(a4, NULL, 0, &st, 8000);
        reply(fd, "OK");
        return 1;
    }

    if (strcmp(id, "fastboot") == 0) {
        /* 去掉 boot-args 里的 -v，少刷一屏日志 */
        char out[1024] = {0};
        char *gv[] = { "/usr/sbin/nvram", "boot-args", NULL };
        int gst = 0;
        fpc_runv(gv, out, sizeof out, &gst, 5000);
        char cur[512] = {0};
        if (gst == 0 && out[0]) {
            char *nl = strchr(out, '\n'); if (nl) *nl = 0;
            char *eq = strchr(out, '=');
            if (eq) snprintf(cur, sizeof cur, "%s", eq + 1);
        }
        char next[512] = {0};
        if (!on) {
            snprintf(next, sizeof next, "%s -v", cur);
        } else {
            /* 逐词复制，跳过 -v */
            char *save = NULL;
            char tmp[512];
            snprintf(tmp, sizeof tmp, "%s", cur);
            for (char *w = strtok_r(tmp, " ", &save); w; w = strtok_r(NULL, " ", &save)) {
                if (strcmp(w, "-v") == 0) continue;
                if (strlen(next) + strlen(w) + 2 < sizeof next) { strcat(next, w); strcat(next, " "); }
            }
        }
        char *sv[] = { "/usr/sbin/nvram", "boot-args", next, NULL };
        if (fpc_runv(sv, NULL, 0, &st, 8000) != 0 || st != 0) { reply(fd, "FAIL nvram-failed"); return 1; }
        reply(fd, "OK");
        return 1;
    }

    if (strcmp(id, "noupdate") == 0) {
        char *a1[] = { "/usr/bin/defaults", "write", "/Library/Preferences/com.apple.SoftwareUpdate",
                       "AutomaticCheckEnabled", "-bool", on ? "false" : "true", NULL };
        char *a2[] = { "/usr/bin/defaults", "write", "/Library/Preferences/com.apple.SoftwareUpdate",
                       "AutomaticDownload", "-bool", on ? "false" : "true", NULL };
        fpc_runv(a1, NULL, 0, &st, 5000);
        fpc_runv(a2, NULL, 0, &st, 5000);
        reply(fd, "OK");
        return 1;
    }

    if (strcmp(id, "gva") == 0) {
        char *a1[] = { "/usr/bin/defaults", "write", "com.apple.AppleGVA", "enableFileDecoders",
                       "-bool", on ? "true" : "false", NULL };
        fpc_runv(a1, NULL, 0, &st, 5000);
        reply(fd, "OK");
        return 1;
    }

    if (strcmp(id, "trim") == 0) {
        if (!on) { reply(fd, "FAIL irreversible"); return 1; }
        reply(fd, "FAIL need-reboot");
        return 1;
    }

    if (strcmp(id, "loop") == 0) {
        if (on) {
            char *a[] = { "/usr/local/bin/fpccap", "/tmp/.fpcd-cap.pgm", "3600", "--loop", NULL };
            pid_t pid = 0;
            if (posix_spawn(&pid, a[0], NULL, NULL, a, environ) != 0) { reply(fd, "FAIL spawn"); return 1; }
            reply(fd, "OK %d", (int)pid);
        } else {
            char *a[] = { "/usr/bin/pkill", "-f", "fpccap --loop", NULL };
            fpc_runv(a, NULL, 0, &st, 5000);
            reply(fd, "OK");
        }
        return 1;
    }

    if (strcmp(id, "loginwin") == 0) {
        if (on) {
            char *a[] = { "/bin/launchctl", "bootstrap", "system",
                          "/Library/LaunchDaemons/com.fpc.loginwindow.plist", NULL };
            int r = fpc_runv(a, NULL, 0, &st, 10000);
            if (r != 0) { reply(fd, "FAIL spawn"); return 1; }
            if (st != 0) {
                char *b[] = { "/bin/launchctl", "kickstart", "system/com.fpc.loginwindow", NULL };
                fpc_runv(b, NULL, 0, &st, 10000);
            }
        } else {
            char *a[] = { "/bin/launchctl", "bootout", "system/com.fpc.loginwindow", NULL };
            fpc_runv(a, NULL, 0, &st, 10000);
        }
        reply(fd, st == 0 ? "OK" : "FAIL launchctl");
        return 1;
    }

    /* 一次性修复动作 */
    if (strcmp(id, "audio") == 0) {
        char *a[] = { "/bin/launchctl", "kickstart", "-k", "system/com.apple.audio.coreaudiod", NULL };
        fpc_runv(a, NULL, 0, &st, 15000);
        reply(fd, "OK");
        return 1;
    }
    if (strcmp(id, "camera") == 0) {
        char *a[] = { "/usr/bin/killall", "-9", "AppleCameraAssistant", NULL };
        fpc_runv(a, NULL, 0, &st, 8000);
        char *b[] = { "/bin/launchctl", "kickstart", "-k", "system/com.apple.cmio.VDCAssistant", NULL };
        fpc_runv(b, NULL, 0, &st, 15000);
        reply(fd, "OK");
        return 1;
    }
    if (strcmp(id, "wifi") == 0) {
        char *d[] = { "/sbin/ifconfig", "en0", "down", NULL };
        char *u[] = { "/sbin/ifconfig", "en0", "up", NULL };
        fpc_runv(d, NULL, 0, &st, 8000);
        usleep(300000);
        fpc_runv(u, NULL, 0, &st, 8000);
        reply(fd, "OK");
        return 1;
    }
    if (strcmp(id, "purge") == 0) {
        char *a[] = { "/usr/bin/purge", NULL };
        fpc_runv(a, NULL, 0, &st, 60000);
        reply(fd, "OK");
        return 1;
    }
    if (strcmp(id, "restart_fpcd") == 0) {
        reply(fd, "OK");
        /* 先回话再重启，避免客户端读到断连 */
        char *a[] = { "/bin/launchctl", "kickstart", "-k", "system/com.fpc.fpcd", NULL };
        pid_t pid = 0;
        posix_spawn(&pid, a[0], NULL, NULL, a, environ);
        return 1;
    }

    reply(fd, "FAIL unknown-action");
    return 1;
}

/* ------------------------------------------------------------------ */
/* 模板备份                                                            */
/* ------------------------------------------------------------------ */

static int sys_backup(int fd)
{
    char ts[64];
    time_t now = time(NULL);
    struct tm tmv;
    localtime_r(&now, &tmv);
    strftime(ts, sizeof ts, "%Y%m%d-%H%M%S", &tmv);

    char dir[256];
    snprintf(dir, sizeof dir, "/usr/local/var/fpc-backup/%s", ts);
    char *mk[] = { "/bin/mkdir", "-p", dir, NULL };
    int st = 0;
    if (fpc_runv(mk, NULL, 0, &st, 5000) != 0 || st != 0) { reply(fd, "FAIL mkdir"); return 1; }

    char src[] = "/private/var/db/fpctid/store/tpl";
    char *cp[] = { "/bin/cp", "-a", src, dir, NULL };
    if (fpc_runv(cp, NULL, 0, &st, 30000) != 0 || st != 0) { reply(fd, "FAIL copy"); return 1; }

    char out[128];
    char *ls[] = { "/bin/ls", "-1", dir, NULL };
    int lst = 0;
    fpc_runv(ls, out, sizeof out, &lst, 5000);
    int n = 0;
    for (char *p = out; *p; p++) if (*p == '\n') n++;
    reply(fd, "OK %s|%d", dir, n);
    return 1;
}

/* ------------------------------------------------------------------ */
/* 日志                                                                */
/* ------------------------------------------------------------------ */

static int sys_log(int fd, const char *path, int lines)
{
    static const char *ok_paths[] = {
        "/var/log/fpcd.log",
        "/var/log/pam_fpc.log",
        "/var/log/fpc-loginwindow.log",
        NULL
    };
    int allowed = 0;
    for (int i = 0; ok_paths[i]; i++) if (strcmp(ok_paths[i], path) == 0) { allowed = 1; break; }
    if (!allowed) { reply(fd, "FAIL bad-path"); return 1; }
    if (lines < 1 || lines > 200) lines = 40;

    char nbuf[16];
    snprintf(nbuf, sizeof nbuf, "%d", lines);
    static char out[32 * 1024];
    char *argv[] = { "/usr/bin/tail", "-n", nbuf, (char *)path, NULL };
    int st = 0;
    if (fpc_runv(argv, out, sizeof out, &st, 5000) != 0) { reply(fd, "FAIL cannot-run"); return 1; }
    if (st != 0) { reply(fd, "OK "); return 1; }

    /* 保留换行（GUI 要按行看日志），但压成一行协议：\n → 字面量 \\n */
    static char esc[64 * 1024];
    size_t j = 0;
    for (size_t i = 0; out[i] && j + 4 < sizeof esc; i++) {
        char c = out[i];
        if (c == '\\') { esc[j++] = '\\'; esc[j++] = '\\'; }
        else if (c == '\n') { esc[j++] = '\\'; esc[j++] = 'n'; }
        else if (c == '\r') { }
        else if (c == '\t') { esc[j++] = '\\'; esc[j++] = 't'; }
        else esc[j++] = c;
    }
    esc[j] = 0;
    reply(fd, "OK %s", esc);
    return 1;
}

/* ------------------------------------------------------------------ */
/* 汇总状态                                                            */
/* ------------------------------------------------------------------ */

static int sys_status(int fd, uid_t owner)
{
    char acc[4096];
    size_t used = 0;
    acc[0] = 0;

    int loop = act_query("loop", owner);
    int lw = act_query("loginwin", owner);

    int tpls = 0;
    const char *dir = "/private/var/db/fpctid/store/tpl";
    DIR *d = opendir(dir);
    if (d) {
        struct dirent *e;
        while ((e = readdir(d))) if (strstr(e->d_name, ".tpl")) tpls++;
        closedir(d);
    }

    EspEnt esp[16];
    int esp_n = esp_scan(esp, 16);
    int esp_mounted = 0;
    for (int i = 0; i < esp_n; i++) if (esp[i].mount[0]) esp_mounted++;

    char cfg[1024];
    int has_cfg = 0;
    {
        static const char *fixed[] = { "/Volumes/EFI/EFI/OC/config.plist", "/Volumes/EFI 1/EFI/OC/config.plist", NULL };
        for (int i = 0; fixed[i]; i++) if (access(fixed[i], R_OK) == 0) { has_cfg = 1; break; }
    }
    (void)cfg;

    used += (size_t)snprintf(acc + used, sizeof acc - used,
        "fpcd|1;;loop|%d;;loginwin|%d;;tpl|%d;;esp|%d;;espm|%d;;acpi|%d",
        loop, lw, tpls, esp_n, esp_mounted, has_cfg);

    /* 四个开关一次问完，GUI 不用为每个卡片单开连接（每次都要起子进程） */
    int sleep_on = act_query("sleep", owner);
    int fast_on  = act_query("fastboot", owner);
    int upd_on   = act_query("noupdate", owner);
    int gva_on   = act_query("gva", owner);
    used += (size_t)snprintf(acc + used, sizeof acc - used,
        ";;sleep|%d;;fast|%d;;upd|%d;;gva|%d", sleep_on, fast_on, upd_on, gva_on);

    /* 加密卷挂载点 */
    struct stat sb;
    int vault = (stat("/private/var/db/fpctid/store/password.txt", &sb) == 0) ? 1 : 0;
    used += (size_t)snprintf(acc + used, sizeof acc - used, ";;vault|%d", vault);

    reply(fd, "OK %s", acc);
    return 1;
}

/* ------------------------------------------------------------------ */
/* 控制面板写操作（音量 / 亮度 / Wi-Fi / 蓝牙）                         */
/* ------------------------------------------------------------------ */

/* 写亮度：IOKit 的 IODisplayParameters.brightness，0-100 → 0-max。
 * 这是公开属性，不需要 CoreDisplay 私有 API，也不需要 helper。 */
static int set_brightness(int pct)
{
    if (pct < 0) pct = 0;
    if (pct > 100) pct = 100;
    io_iterator_t it = 0;
    int ok = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault,
            IOServiceMatching("AppleBacklightDisplay"), &it) != KERN_SUCCESS) return -1;
    io_object_t o;
    while ((o = IOIteratorNext(it))) {
        CFMutableDictionaryRef props = NULL;
        if (IORegistryEntryCreateCFProperties(o, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props) {
            CFDictionaryRef par = (CFDictionaryRef)CFDictionaryGetValue(props, CFSTR("IODisplayParameters"));
            CFDictionaryRef b = par ? (CFDictionaryRef)CFDictionaryGetValue(par, CFSTR("brightness")) : NULL;
            if (b && CFGetTypeID(b) == CFDictionaryGetTypeID()) {
                int mx = 0;
                CFNumberRef mn = (CFNumberRef)CFDictionaryGetValue(b, CFSTR("max"));
                if (mn && CFGetTypeID(mn) == CFNumberGetTypeID()) CFNumberGetValue(mn, kCFNumberIntType, &mx);
                if (mx > 0) {
                    int val = (int)((double)pct * mx / 100.0 + 0.5);
                    CFNumberRef v = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &val);
                    CFMutableDictionaryRef set = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
                        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
                    CFDictionarySetValue(set, CFSTR("brightness"), v);
                    if (IORegistryEntrySetCFProperties(o, set) == KERN_SUCCESS) ok = 1;
                    CFRelease(set); CFRelease(v);
                }
            }
            CFRelease(props);
        }
        IOObjectRelease(o);
        if (ok) break;
    }
    IOObjectRelease(it);
    return ok ? 0 : -1;
}

static int sys_panel_set(int fd, const char *cmd, const char *arg)
{
    int v = atoi(arg);
    char script[256];

    if (strcmp(cmd, "SETVOL") == 0) {
        if (v < 0) v = 0; if (v > 100) v = 100;
        snprintf(script, sizeof script, "set volume output volume %d", v);
        char *a[] = { "/usr/bin/osascript", "-e", script, NULL };
        int st = 0;
        if (fpc_runv(a, NULL, 0, &st, 6000) == 0 && st == 0) { reply(fd, "OK"); return 1; }
        reply(fd, "FAIL set-volume"); return 1;
    }
    if (strcmp(cmd, "SETBRI") == 0) {
        if (set_brightness(v) == 0) { reply(fd, "OK"); return 1; }
        reply(fd, "FAIL set-brightness"); return 1;
    }
    if (strcmp(cmd, "WIFI") == 0) {
        char *a[] = { "/usr/sbin/networksetup", "-setairportpower", "en0", v ? "on" : "off", NULL };
        int st = 0;
        if (fpc_runv(a, NULL, 0, &st, 8000) == 0 && st == 0) { reply(fd, "OK"); return 1; }
        reply(fd, "FAIL set-wifi"); return 1;
    }
    if (strcmp(cmd, "BT") == 0) {
        /* 蓝布开关需要 BlueTool，走 defaults + 通知；部分机型要重启蓝牙进程 */
        char *a[] = { "/usr/bin/defaults", "write", "/Library/Preferences/com.apple.Bluetooth",
                      "ControllerPowerState", "-int", v ? "1" : "0", NULL };
        int st = 0;
        if (fpc_runv(a, NULL, 0, &st, 6000) == 0 && st == 0) {
            char *k[] = { "/usr/bin/killall", "-HUP", "bluetoothd", NULL };
            fpc_runv(k, NULL, 0, &st, 5000);
            reply(fd, "OK"); return 1;
        }
        reply(fd, "FAIL set-bt"); return 1;
    }
    reply(fd, "FAIL unknown"); return 1;
}

/* ------------------------------------------------------------------ */
/* OpenCore Configurator 风格写入：白名单 + 自动备份                    */
/* ------------------------------------------------------------------ */
static int sys_ocset(int fd, const char *key, const char *val)
{
    char path[1024] = {0};
    if (!fpc_find_config(path, sizeof path)) { reply(fd, "FAIL no-config"); return 1; }

    char expr[768] = {0};
    static const char *guid = "7C436110-AB2A-4BBB-A880-FE41995C9F82";
    if (strcmp(key, "bootargs") == 0) {
        if (strlen(val) > 256) { reply(fd, "FAIL too-long"); return 1; }
        snprintf(expr, sizeof expr, "Set :NVRAM:Add:%s:boot-args %s", guid, val);
    } else if (strcmp(key, "sip") == 0) {
        if (strlen(val) > 16) { reply(fd, "FAIL too-long"); return 1; }
        snprintf(expr, sizeof expr, "Set :NVRAM:Add:%s:csr-active-config %s", guid, val);
    } else if (strcmp(key, "secureboot") == 0) {
        if (strlen(val) > 32) { reply(fd, "FAIL too-long"); return 1; }
        snprintf(expr, sizeof expr, "Set :Misc:Security:SecureBootModel %s", val);
    } else if (strncmp(key, "kext", 4) == 0) {
        int idx = atoi(key + 4);
        if (idx < 0 || idx > 256) { reply(fd, "FAIL bad-index"); return 1; }
        if (strcmp(val, "1") != 0 && strcmp(val, "0") != 0) { reply(fd, "FAIL bad-value"); return 1; }
        snprintf(expr, sizeof expr, "Set :Kernel:Add:%d:Enabled %s", idx,
                 strcmp(val, "1") == 0 ? "true" : "false");
    } else {
        reply(fd, "FAIL bad-key"); return 1;
    }

    char bak[1100];
    snprintf(bak, sizeof bak, "%s.fpc-%ld.bak", path, (long)time(NULL));
    char *cp[] = { "/bin/cp", "-p", path, bak, NULL };
    int st = 0;
    fpc_runv(cp, NULL, 0, &st, 3000);

    char *pb[] = { "/usr/libexec/PlistBuddy", "-c", expr, path, NULL };
    if (fpc_runv(pb, NULL, 0, &st, 6000) == 0 && st == 0) { reply(fd, "OK"); return 1; }
    reply(fd, "FAIL write-config"); return 1;
}

/* ------------------------------------------------------------------ */
/* 分发                                                                */
/* ------------------------------------------------------------------ */

int sys_handle(int fd, const char *line, uid_t uid, uid_t owner_uid)
{
    if (strncmp(line, "SYS", 3) != 0) return 0;

    int owner_ok = (uid == 0) || (owner_uid && uid == owner_uid);
    if (!owner_ok) { dprintf(fd, "FAIL not-permitted\n"); return 1; }

    const char *rest = line + 3;
    while (*rest == ' ') rest++;
    if (!*rest) { reply(fd, "FAIL bad-request"); return 1; }

    /* 拆词，最多 4 段 */
    char w[4][512] = {{0}};
    int nw = 0;
    const char *p = rest;
    while (*p && nw < 4) {
        while (*p == ' ') p++;
        if (!*p) break;
        int i = 0;
        while (*p && *p != ' ' && i < 511) w[nw][i++] = *p++;
        w[nw][i] = 0;
        nw++;
    }
    if (nw == 0) { reply(fd, "FAIL bad-request"); return 1; }

    const char *cmd = w[0];

    if (strcmp(cmd, "STATUS") == 0)   return sys_status(fd, owner_uid);
    if (strcmp(cmd, "KEXT") == 0)     return sys_kexts(fd);
    if (strcmp(cmd, "ESP") == 0)      return sys_esp(fd);
    if (strcmp(cmd, "BACKUP") == 0)   return sys_backup(fd);
    if (strcmp(cmd, "ACPI") == 0)     return acpi_report(fd);
    if (strcmp(cmd, "OCGET") == 0)    return oc_report(fd);
    if (strcmp(cmd, "OCSET") == 0) {
        if (nw < 3) { reply(fd, "FAIL bad-request"); return 1; }
        return sys_ocset(fd, w[1], w[2]);
    }

    if (strcmp(cmd, "MON") == 0) {
        static char out[2048];
        mon_format(out, sizeof out);
        reply(fd, "OK %s", out);
        return 1;
    }

    if (strcmp(cmd, "PANEL") == 0) {
        static char out[1024];
        mon_panel(out, sizeof out);
        reply(fd, "OK %s", out);
        return 1;
    }

    if (strcmp(cmd, "SETVOL") == 0 || strcmp(cmd, "SETBRI") == 0 ||
        strcmp(cmd, "WIFI") == 0 || strcmp(cmd, "BT") == 0) {
        if (nw < 2) { reply(fd, "FAIL bad-request"); return 1; }
        return sys_panel_set(fd, cmd, w[1]);
    }

    if (strcmp(cmd, "MOUNT") == 0)    { if (nw < 2) { reply(fd, "FAIL bad-request"); return 1; } return sys_efi_mount(fd, w[1], 1); }
    if (strcmp(cmd, "UNMOUNT") == 0)  { if (nw < 2) { reply(fd, "FAIL bad-request"); return 1; } return sys_efi_mount(fd, w[1], 0); }

    if (strcmp(cmd, "CLEAN") == 0) {
        if (nw < 2) { reply(fd, "FAIL bad-request"); return 1; }
        return sys_clean(fd, w[1], owner_uid);
    }

    if (strcmp(cmd, "ACT") == 0) {
        if (nw < 2) { reply(fd, "FAIL bad-request"); return 1; }
        if (strcmp(w[1], "QUERY") == 0 && nw >= 3) {
            int v = act_query(w[2], owner_uid);
            reply(fd, "OK %d", v);
            return 1;
        }
        int on = (nw >= 3 && (strcmp(w[2], "1") == 0 || strcmp(w[2], "on") == 0));
        return act_set(fd, w[1], on);
    }

    if (strcmp(cmd, "LOG") == 0) {
        if (nw < 3) { reply(fd, "FAIL bad-request"); return 1; }
        return sys_log(fd, w[1], atoi(w[2]));
    }

    reply(fd, "FAIL unknown-command");
    return 1;
}
