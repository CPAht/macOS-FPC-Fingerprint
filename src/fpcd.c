/*
 * fpcd.c — 指纹认证守护进程
 *
 * 独占指纹传感器，向 PAM 模块与命令行提供 AUTH 服务。
 * 设计要点：
 *   - 单实例串行处理（传感器同一时刻只能有一个会话）
 *   - 只接受 root 与登录用户（getpeereid 校验），拒绝其他本地账户
 *   - 取图通过子进程 fpccap 完成，守护进程不直接碰 USB，崩了也不影响系统
 *   - 匹配在进程内完成（链接 fpcimg.c），无外部依赖
 */
#include "fpcproto.h"
#include "fpcimg.h"
#include "fpcsys.h"
#include "fpcmon.h"

#include <stdio.h>
#include <stdlib.h>
#include <stdarg.h>
#include <dirent.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <signal.h>
#include <time.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/file.h>
#include <pwd.h>
#include <grp.h>
#include <poll.h>
#include <pthread.h>
#include <spawn.h>
#include <IOKit/IOMessage.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <CoreFoundation/CoreFoundation.h>

/* 加密模板库（AES-256 sparsebundle）的挂载助手。
 * 模板不再明文躺在 /usr/local/etc/fpcprint，而是放在只有 root 能读的
 * 加密卷里；守护进程启动时挂载一次，卷掉了会自动补挂。 */
#define VAULT_HELPER "/usr/local/libexec/fpc/fpcvault.sh"

extern char **environ;

#define MAX_TEMPLATES     64   /* 单次认证最多遍历的模板数（并行匹配，见 match_tpls） */
#define PER_FINGER_LIMIT   8   /* 单根手指自动学习后的上限（含手动录入的 5 帧） */
#define GLOBAL_TPL_LIMIT  56   /* 全库上限：再多匹配耗时就压不住了 */
#define STAGE_DIR "/tmp/.fpc-enroll"   /* 录入会话的暂存帧（root 建、0644 可读） */

static int g_verbose = 0;
static double g_threshold = FPC_THRESHOLD;
static const char *g_tpldir = FPC_TPL_DIR;
static const char *g_capture = FPC_FPCCAP;
static long g_lockfd = -1;
static int g_sigfd = -1;

/* 模板属主：只有 root 与这个账户能录入/删除指纹。
 * 不校验的话，机器上任何本地账户都能给自己录一根手指，然后解锁
 * 别人的会话并拿到加密卷里的登录密码——那是提权。 */
static uid_t g_owner_uid = 0;

/* 录入会话状态：ENROLL_BEGIN 之后的连续 RECORD 共用同一份参考帧，
 * 用来给"这次按的位置跟第一次差多少"打分并提示方向。 */
static int g_enroll_active = 0;
static int g_enroll_finger = 0;
static unsigned char *g_enroll_ref = NULL;

/* ---------------------------------------------- 常驻布防 + 认证令牌
 *
 * 实测结论（2026-12-01）：这颗 FPC 传感器在锁屏状态下，只有"锁屏之前就
 * 已经完成握手并布防"的会话才能收到手指事件；锁屏之后再去握手布防，按住
 * 手指也不上报。所以守护进程必须常驻持有设备，让它一直处于待命状态。
 *
 * 常驻会话每次抓到图就匹配一次，命中就在内存里签发一个"令牌"；PAM 模块
 * 来的 AUTH 请求只需要等令牌，不需要自己去抢设备开窗，因此锁屏界面不会
 * 被长时间阻塞。
 */
#define CAP_PATH      "/tmp/.fpcd-cap.pgm"
#define WORKER_PAUSE  "/tmp/.fpc.pause"      /* 存在此文件时让出设备（录入/调试用） */

static pthread_mutex_t g_token_lock = PTHREAD_MUTEX_INITIALIZER;
static time_t g_token_time = 0;
static double g_token_score = 0;
static volatile pid_t g_worker_pid = 0;

/* 异步信号安全：只 write，不打日志 */
static void siglog(int sig)
{
    char b[96];
    int n = snprintf(b, sizeof b, "pid=%d 收到信号 %d (128+%d)，退出\n",
                     (int)getpid(), sig, sig);
    if (g_sigfd >= 0) { ssize_t w = write(g_sigfd, b, (size_t)n); (void)w; }
    _exit(128 + sig);
}

void logmsg(const char *fmt, ...)
{
    if (!g_verbose) return;
    va_list ap;
    va_start(ap, fmt);
    char buf[512];
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    time_t t = time(NULL);
    struct tm tm;
    localtime_r(&t, &tm);
    fprintf(stderr, "[%02d:%02d:%02d] %s\n", tm.tm_hour, tm.tm_min, tm.tm_sec, buf);
}

/* 取一张图到 path，成功返回 0。
 * 常驻会话上线后此函数仅作为手动调试后备，正常路径不再调用。 */
static int capture_to(const char *path, int timeout_s)
{
    /* 每次取图前记一行，锁屏卡住时能定位到具体阶段 */
    FILE *hdr = fopen("/var/log/fpccap_child.log", "a");
    if (hdr) {
        time_t t = time(NULL);
        struct tm tm;
        localtime_r(&t, &tm);
        fprintf(hdr, "\n[%02d:%02d:%02d] ===== 取图开始 timeout=%d =====\n",
                tm.tm_hour, tm.tm_min, tm.tm_sec, timeout_s);
        fclose(hdr);
    }

    pid_t pid = fork();
    if (pid < 0) return -1;
    if (pid == 0) {
        int lg = open("/var/log/fpccap_child.log", O_WRONLY | O_APPEND | O_CREAT, 0644);
        if (lg >= 0) { dup2(lg, 1); dup2(lg, 2); }
        char ts[16];
        snprintf(ts, sizeof ts, "%d", timeout_s);
        execl(g_capture, g_capture, path, ts, "-v", (char *)NULL);
        _exit(127);
    }
    int status = 0;
    /* 硬截止：超时后先 SIGTERM，1 秒后再 SIGKILL，绝不让客户端先超时 */
    int deadline = (timeout_s + 8) * 10;
    for (int i = 0; i < deadline; i++) {
        pid_t r = waitpid(pid, &status, WNOHANG);
        if (r == pid) {
            int ok = (WIFEXITED(status) && WEXITSTATUS(status) == 0);
            FILE *f = fopen("/var/log/fpccap_child.log", "a");
            if (f) {
                fprintf(f, "----- 取图结束 rc=%d 退出码=%d 信号=%d -----\n",
                        ok ? 0 : -1,
                        WIFEXITED(status) ? WEXITSTATUS(status) : -1,
                        WIFSIGNALED(status) ? WTERMSIG(status) : 0);
                fclose(f);
            }
            return ok ? 0 : -1;
        }
        usleep(100000);
    }
    kill(pid, SIGTERM);
    for (int i = 0; i < 10; i++) {
        if (waitpid(pid, &status, WNOHANG) == pid) goto killed;
        usleep(100000);
    }
    kill(pid, SIGKILL);
    waitpid(pid, &status, 0);
killed:
    {
        FILE *f = fopen("/var/log/fpccap_child.log", "a");
        if (f) { fprintf(f, "----- 取图被强杀（%d 秒未结束）-----\n", timeout_s + 8); fclose(f); }
    }
    return -1;
}

/* 确保模板目录可用：目录不在就是加密卷没挂载，调助手挂上。
 * 幂等，已挂载时只做一次 stat。 */
static void ensure_store(void)
{
    struct stat st;
    if (stat(g_tpldir, &st) == 0 && S_ISDIR(st.st_mode)) return;

    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0);
    char *argv[] = { "/bin/bash", (char *)VAULT_HELPER, "mount", NULL };
    pid_t pid = 0;
    int rc = posix_spawn(&pid, "/bin/bash", &fa, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    if (rc == 0) { int ws = 0; waitpid(pid, &ws, 0); }

    if (stat(g_tpldir, &st) != 0)
        logmsg("加密模板库不可用（%s）：%s", g_tpldir, strerror(errno));
    else
        logmsg("加密模板库已挂载：%s", g_tpldir);
}

/* ---------------------------------------------- 模板库（多指）
 *
 * 命名：f<手指>_<序号>.tpl，手指 1..5 = 左手拇指..小指，6..10 = 右手。
 * 兼容旧库：tpl_XX.tpl 记为手指 0（"旧模板"），照常参与匹配，
 * 只是自动学习不会往它里面加，避免归属混乱。
 */
static const char *finger_zh(int f)
{
    static const char *n[11] = {
        "旧模板", "左手拇指", "左手食指", "左手中指", "左手无名指", "左手小指",
        "右手拇指", "右手食指", "右手中指", "右手无名指", "右手小指"
    };
    return (f >= 0 && f <= 10) ? n[f] : "未知";
}

static int tpl_finger(const char *name)
{
    int f = 0, k = 0;
    if (sscanf(name, "f%d_%d.tpl", &f, &k) == 2 && f >= 1 && f <= 10 && k >= 1) return f;
    if (strncmp(name, "tpl_", 4) == 0 && strstr(name, ".tpl")) return 0;
    return -1;
}

typedef struct { char path[640]; int finger; } tplref;

static int collect_tpls(tplref *out, int max)
{
    ensure_store();
    DIR *d = opendir(g_tpldir);
    if (!d) return 0;
    int n = 0;
    struct dirent *e;
    while ((e = readdir(d)) != NULL && n < max) {
        size_t L = strlen(e->d_name);
        if (L < 5 || strcmp(e->d_name + L - 4, ".tpl") != 0) continue;
        int f = tpl_finger(e->d_name);
        if (f < 0) continue;
        snprintf(out[n].path, sizeof out[n].path, "%s/%s", g_tpldir, e->d_name);
        out[n].finger = f;
        n++;
    }
    closedir(d);
    return n;
}

/* 64 个模板 × 约 110ms 串行就是 7 秒，没法用。这里按模板并行，
 * 每线程自己加载一份模板（39KB），用互斥量取任务。 */
typedef struct {
    const float *probe;
    tplref *list;
    int n, next;
    double best;
    int best_i;
    pthread_mutex_t mu;
} mjob;

static void *mworker(void *p)
{
    mjob *j = p;
    float *tpl = malloc(sizeof(float) * FPC_W * FPC_H);
    if (!tpl) return NULL;
    for (;;) {
        pthread_mutex_lock(&j->mu);
        int i = j->next++;
        pthread_mutex_unlock(&j->mu);
        if (i >= j->n) break;
        if (fpc_load_tpl(j->list[i].path, tpl, FPC_W, FPC_H) != 0) continue;
        fpc_match_t m = fpc_match_wide(tpl, j->probe, FPC_W, FPC_H);
        logmsg("  %-14s -> %.4f", strrchr(j->list[i].path, '/') + 1, m.score);
        pthread_mutex_lock(&j->mu);
        if (m.score > j->best) { j->best = m.score; j->best_i = i; }
        pthread_mutex_unlock(&j->mu);
    }
    free(tpl);
    return NULL;
}

static double match_tpls(const unsigned char *img, tplref *list, int n,
                         char *out_name, size_t cap, int *out_finger)
{
    if (n <= 0) return 0;
    float *prb = malloc(sizeof(float) * FPC_W * FPC_H);
    if (!prb) return 0;
    fpc_preprocess(img, prb, FPC_W, FPC_H);

    mjob j;
    memset(&j, 0, sizeof j);
    j.probe = prb;
    j.list = list;
    j.n = n;
    j.best_i = -1;
    pthread_mutex_init(&j.mu, NULL);

    long nc = sysconf(_SC_NPROCESSORS_ONLN);
    int nt = (int)(nc < 1 ? 1 : (nc > 8 ? 8 : nc));
    if (nt > n) nt = n;
    pthread_t th[8];
    int started = 0;
    for (int i = 0; i < nt; i++)
        if (pthread_create(&th[i], NULL, mworker, &j) == 0) started++;
    for (int i = 0; i < started; i++) pthread_join(th[i], NULL);
    pthread_mutex_destroy(&j.mu);
    free(prb);

    if (j.best_i >= 0) {
        if (out_name) snprintf(out_name, cap, "%s", strrchr(list[j.best_i].path, '/') + 1);
        if (out_finger) *out_finger = list[j.best_i].finger;
    }
    logmsg("模板 %d 个 / %d 线程，最优 %.4f", n, started, j.best);
    return j.best;
}

/* 与整个模板库比对，返回最优分数，成功时写 *out_name / *out_finger */
static double match_against_templates(const unsigned char *img, char *out_name,
                                      size_t cap, int *out_finger)
{
    tplref *l = malloc(sizeof(tplref) * MAX_TEMPLATES);
    if (!l) return 0;
    int n = collect_tpls(l, MAX_TEMPLATES);
    double best = match_tpls(img, l, n, out_name, cap, out_finger);
    free(l);
    return best;
}

static int count_finger(int finger)
{
    tplref *l = malloc(sizeof(tplref) * MAX_TEMPLATES);
    if (!l) return 0;
    int n = collect_tpls(l, MAX_TEMPLATES), c = 0;
    for (int i = 0; i < n; i++) if (l[i].finger == finger) c++;
    free(l);
    return c;
}

static int next_tpl_index(int finger)
{
    tplref *l = malloc(sizeof(tplref) * MAX_TEMPLATES);
    if (!l) return 1;
    int n = collect_tpls(l, MAX_TEMPLATES), mx = 0;
    for (int i = 0; i < n; i++) {
        if (l[i].finger != finger) continue;
        int f = 0, k = 0;
        if (sscanf(strrchr(l[i].path, '/') + 1, "f%d_%d.tpl", &f, &k) == 2 && k > mx) mx = k;
    }
    free(l);
    return mx + 1;
}

/* ---------------------------------------------- 自适应学习（在线扩充模板库）
 *
 * 传感器只有 5.6x4.4mm，用户每次按的位置必然有 1~3mm 漂移，固定 5 帧模板
 * 覆盖不到全部姿态，会导致本人被拒。这里在认证成功时判断：如果这一帧属于
 * "新姿态"（与现有模板最高分 < 0.85），且置信度足够高（>= 阈值+0.12），
 * 就把它也存成模板。这样系统越用越贴合本人的按压习惯。
 *
 * 安全边界：只有明显高于阈值的成功帧才入库，冒充者拿不到这个分数；
 * 库存上限 MAX_TEMPLATES，不会无限膨胀。
 */
/* 安全边界：只有明显高于阈值的成功帧才入库，冒充者拿不到这个分数；
 * 单指上限 PER_FINGER_LIMIT、全库上限 GLOBAL_TPL_LIMIT，不会无限膨胀。 */
static void auto_learn(const unsigned char *img, double score, int finger)
{
    if (score < g_threshold + 0.12) return;   /* 置信度不够，不入库 */
    if (score >= 0.85) return;                /* 与现有模板同一姿态，无需重复 */
    if (finger < 1) return;                   /* 旧模板不扩张，避免归属混乱 */

    tplref *l = malloc(sizeof(tplref) * MAX_TEMPLATES);
    if (!l) return;
    int total = collect_tpls(l, MAX_TEMPLATES);
    free(l);
    if (total >= GLOBAL_TPL_LIMIT) return;
    if (count_finger(finger) >= PER_FINGER_LIMIT) return;

    int idx = next_tpl_index(finger);
    float *tpl = malloc(sizeof(float) * FPC_W * FPC_H);
    if (!tpl) return;
    fpc_preprocess(img, tpl, FPC_W, FPC_H);

    char path[512];
    snprintf(path, sizeof path, "%s/f%02d_%02d.tpl", g_tpldir, finger, idx);
    if (fpc_save_tpl(path, tpl, FPC_W, FPC_H) == 0) {
        logmsg("自适应入库 f%02d_%02d.tpl（%s，score %.4f）", finger, idx, finger_zh(finger), score);
        char raw[512];
        /* 存档跟着模板目录走：加密卷方案下是 <mount>/raw，不再是老的系统路径 */
        const char *slash = strrchr(g_tpldir, '/');
        if (slash)
            snprintf(raw, sizeof raw, "%.*s/raw/auto_f%02d_%02d.pgm",
                     (int)(slash - g_tpldir), g_tpldir, finger, idx);
        else
            snprintf(raw, sizeof raw, "/usr/local/etc/fpcprint/raw/auto_f%02d_%02d.pgm", finger, idx);
        FILE *f = fopen(raw, "wb");
        if (f) {
            fprintf(f, "P5\n%d %d\n255\n", FPC_W, FPC_H);
            size_t w = fwrite(img, 1, (size_t)FPC_W * FPC_H, f);
            (void)w;
            fclose(f);
        }
    }
    free(tpl);
}

/* 常驻会话抓到一帧：存档 -> 质量门 -> 匹配 -> 命中则签发令牌 */
static void handle_capture(const char *path)
{
    unsigned char *img = malloc((size_t)FPC_W * FPC_H);
    if (!img) return;
    if (fpc_read_pgm(path, img, FPC_W, FPC_H) != 0) { free(img); return; }

    double sd = 0;
    double q = fpc_quality(img, FPC_W, FPC_H, &sd);

    /* 存档，便于离线标定 */
    {
        time_t tt = time(NULL);
        struct tm tmv;
        localtime_r(&tt, &tmv);
        char arc[256];
        snprintf(arc, sizeof arc, "/var/log/fpccap/%04d%02d%02d-%02d%02d%02d-live.pgm",
                 tmv.tm_year + 1900, tmv.tm_mon + 1, tmv.tm_mday,
                 tmv.tm_hour, tmv.tm_min, tmv.tm_sec);
        /* 必须真拷贝：/tmp/.fpcd-cap.pgm 是常驻会话反复覆盖的同一个文件，
         * 用 link() 做"存档"会让所有历史帧指向同一 inode，事后全部变成
         * 最后一帧的内容（2026-12-02 实测发现，离线标定因此失真）。 */
        {
            FILE *src = fopen(path, "rb"), *dst = fopen(arc, "wb");
            if (src && dst) {
                char buf[4096]; size_t n;
                while ((n = fread(buf, 1, sizeof buf, src)) > 0) fwrite(buf, 1, n, dst);
            }
            if (src) fclose(src);
            if (dst) fclose(dst);
        }
    }

    if (q < 0.40) {
        logmsg("常驻取图质量过低 %.3f 对比度 %.1f，丢弃", q, sd);
        free(img);
        return;
    }

    char name[256] = "";
    int finger = 0;
    double score = match_against_templates(img, name, sizeof name, &finger);
    if (score >= g_threshold) {
        pthread_mutex_lock(&g_token_lock);
        g_token_time = time(NULL);
        g_token_score = score;
        pthread_mutex_unlock(&g_token_lock);
        logmsg("令牌签发 %.4f（%s，%s，质量 %.3f）", score, name, finger_zh(finger), q);
        auto_learn(img, score, finger);
    } else {
        logmsg("常驻匹配未通过 最优 %.4f（质量 %.3f）", score, q);
    }
    free(img);
}

/* ---------------------------------------------- 睡眠 / 唤醒：正确让出 USB
 *
 * 背景（2026-12-02 实测）：入睡阶段 FPC 传感器 endpoint 0x82 连续 36 次
 * timeout（0xe00002d6），拖住电源状态切换。根因是常驻 fpccap --loop 在
 * 系统睡眠时仍持有 USB 独占，内核在设备断电后还在等它的 pending 读。
 *
 * 做法：注册系统电源通知，睡眠前让常驻采集进程正常退出并释放 USB，
 * 唤醒后删掉 pause 文件让 worker_thread 自动重新布防。全程用户态，
 * 不加载 kext、不碰内核，不会引入 kernel panic。
 *
 * 复用WORKER_PAUSE：录入会话也用它让出设备，语义一致（"此刻不要占着传感器"），
 * 且 worker_thread 已有 5 分钟过期回收兜底，不会因一次漏删而永久瘫痪。
 */
static io_connect_t g_powerNotifier = IO_OBJECT_NULL;
static io_object_t  g_powerNotifObj = IO_OBJECT_NULL;   /* IORegisterForSystemPower 要求非 NULL 出参，传 NULL 会崩 */

static void powerCallback(void *refcon, io_service_t service,
                          natural_t messageType, void *messageArgument)
{
    (void)refcon; (void)service;

    switch (messageType) {
        case kIOMessageSystemWillSleep: {
            logmsg("系统即将睡眠：让出 FPC USB 设备");
            /* 建 pause 文件：worker_thread 内层循环每 500ms 检查一次，
             * 会立即 kill 常驻 fpccap 并停在外层，睡眠期间不再重启。 */
            FILE *p = fopen(WORKER_PAUSE, "w");
            if (p) { fputs("sleep\n", p); fclose(p); }

            /* 主动 SIGTERM 结束常驻采集进程，给 1.5s 宽限后 SIGKILL。
             * fpccap 没有 SIGTERM handler，进程退出时内核会回收它持有的
             * IOUSBHost user client——USB 独占一定被释放，无需它自己 close。
             * ECHILD = worker_thread 已抢先回收，同样说明进程已退出。 */
            pid_t wp = g_worker_pid;
            if (wp > 0) {
                kill(wp, SIGTERM);
                for (int i = 0; i < 30; i++) {
                    int st = 0;
                    pid_t r = waitpid(wp, &st, WNOHANG);
                    if (r == wp || (r < 0 && errno == ECHILD)) { wp = 0; break; }
                    usleep(50000);
                }
                if (wp > 0) kill(wp, SIGKILL);
            }
            IOAllowPowerChange(g_powerNotifier, (long)messageArgument);
            break;
        }
        case kIOMessageSystemWillPowerOn:
        case kIOMessageSystemHasPoweredOn:
            logmsg("系统已唤醒：恢复 FPC 常驻布防");
            unlink(WORKER_PAUSE);   /* worker_thread 检测到后 1 秒内重新拉起 */
            break;
        default:
            break;
    }
}

static void *power_thread(void *arg)
{
    (void)arg;
    /* 标准顺序：IORegisterForSystemPower 填充 notify 端口，
     * 再把它的 runloop source 挂到本线程，最后跑 CFRunLoop 等回调。 */
    IONotificationPortRef notify = NULL;
    g_powerNotifier = IORegisterForSystemPower(NULL, &notify, powerCallback, &g_powerNotifObj);
    if (!g_powerNotifier || !notify) {
        logmsg("系统电源通知注册失败（睡眠期 USB 超时问题仍会存在）");
        return NULL;
    }
    CFRunLoopAddSource(CFRunLoopGetCurrent(),
                       IONotificationPortGetRunLoopSource(notify),
                       kCFRunLoopDefaultMode);
    logmsg("系统电源通知已注册：睡眠让出 USB / 唤醒重新布防");
    CFRunLoopRun();   /* 常驻，回调在此线程串行执行 */
    return NULL;
}

/* 常驻会话：拉起 fpccap --loop，读它的 CAPTURED 行。
 * 任何异常退出都在 1 秒后重启；pause 文件存在时让出设备。 */
static void *worker_thread(void *arg)
{
    (void)arg;
    int fail_streak = 0;
    for (;;) {
        if (access(WORKER_PAUSE, F_OK) == 0) {
            /* 录入会话崩了会把 pause 文件留下，那认证就永远瘫了。
             * 5 分钟后自动回收（正常录入一次不会超过 2 分钟）。 */
            struct stat st;
            if (stat(WORKER_PAUSE, &st) == 0 && time(NULL) - st.st_mtime > 300) {
                logmsg("pause 文件已过期，自动回收");
                unlink(WORKER_PAUSE);
            } else {
                sleep(1);
                continue;
            }
        }

        int fds[2];
        if (pipe(fds) != 0) { sleep(1); continue; }

        pid_t pid = fork();
        if (pid == 0) {
            close(fds[0]);
            dup2(fds[1], 1);
            dup2(fds[1], 2);
            close(fds[1]);
            execl(g_capture, g_capture, CAP_PATH, "3600", "--loop", (char *)NULL);
            _exit(127);
        }
        close(fds[1]);
        if (pid < 0) { close(fds[0]); sleep(1); continue; }

        g_worker_pid = pid;
        time_t started = time(NULL);
        logmsg("常驻布防已启动 pid=%d", (int)pid);

        char buf[8192];
        size_t blen = 0;
        for (;;) {
            struct pollfd pf = { fds[0], POLLIN, 0 };
            int pr = poll(&pf, 1, 500);

            if (access(WORKER_PAUSE, F_OK) == 0) { kill(pid, SIGKILL); break; }

            if (pr > 0) {
                if (blen + 1 >= sizeof buf) blen = 0;
                ssize_t r = read(fds[0], buf + blen, sizeof buf - blen - 1);
                if (r <= 0) break;
                blen += (size_t)r;
                buf[blen] = 0;

                char *nl;
                while ((nl = strchr(buf, '\n')) != NULL) {
                    *nl = 0;
                    if (strncmp(buf, "CAPTURED ", 9) == 0) handle_capture(buf + 9);
                    size_t rest = strlen(nl + 1);
                    memmove(buf, nl + 1, rest + 1);
                    blen = rest;
                }
            } else if (pr == 0) {
                int st = 0;
                if (waitpid(pid, &st, WNOHANG) == pid) break;
            } else if (errno != EINTR) {
                break;
            }
        }

        close(fds[0]);
        int st = 0;
        waitpid(pid, &st, 0);
        g_worker_pid = 0;
        int lived = (int)(time(NULL) - started);
        /* 秒退通常是设备被占/正在换二进制，退避重试，别把日志刷爆 */
        if (lived < 5) fail_streak++; else fail_streak = 0;
        int delay = 1;
        for (int i = 1; i < fail_streak && delay < 10; i++) delay *= 2;
        if (delay > 10) delay = 10;
        logmsg("常驻布防退出（退出码 %d，存活 %ds），%d 秒后重启",
               WIFEXITED(st) ? WEXITSTATUS(st) : -1, lived, delay);
        sleep((unsigned)delay);
    }
    return NULL;
}

/* 等一个"本次请求之后"产生的令牌；返回分数，超时返回 -1。
 * 只认请求开始之后签发的令牌，避免锁屏瞬间被旧令牌直接放行。
 * client_fd 用来感知客户端提前退出（比如用户直接开始敲密码），
 * 免得一个已经断开的连接还占着等待线程空转 10 秒。 */
static double wait_token(time_t since, int timeout_s, int client_fd)
{
    time_t deadline = time(NULL) + timeout_s;
    for (;;) {
        pthread_mutex_lock(&g_token_lock);
        if (g_token_time >= since && g_token_score >= g_threshold) {
            double sc = g_token_score;
            g_token_time = 0;
            g_token_score = 0;
            pthread_mutex_unlock(&g_token_lock);
            return sc;
        }
        pthread_mutex_unlock(&g_token_lock);
        if (time(NULL) >= deadline) return -1;

        if (client_fd >= 0) {
            struct pollfd pf = { .fd = client_fd, .events = POLLIN };
            int pr = poll(&pf, 1, 100);
            if (pr > 0 && (pf.revents & (POLLHUP | POLLERR))) return -1;
            if (pr > 0 && (pf.revents & POLLIN)) {
                /* 客户端不该在认证期间再发东西；收到就当作要走了 */
                return -1;
            }
        }
        if (client_fd < 0) usleep(100000);
    }
}

/* 从加密卷读取登录密码（与模板同一个卷）。
 * 只有刚刚通过指纹的同一连接才能拿到，见 handle() 的 PASSWORD 分支。 */
static int read_vault_password(char *out, size_t cap)
{
    char path[512];
    const char *slash = strrchr(g_tpldir, '/');
    if (slash) {
        size_t dlen = (size_t)(slash - g_tpldir);
        snprintf(path, sizeof path, "%.*s/password.txt", (int)dlen, g_tpldir);
    } else {
        snprintf(path, sizeof path, "/private/var/db/fpctid/store/password.txt");
    }

    FILE *f = fopen(path, "r");
    if (!f) return -1;
    size_t n = fread(out, 1, cap - 1, f);
    fclose(f);
    if (n == 0) return -1;
    /* 去掉可能的行尾换行，避免把换行一起敲进去 */
    while (n > 0 && (out[n - 1] == '\n' || out[n - 1] == '\r')) n--;
    out[n] = 0;
    return (int)n;
}

/* ---------------------------------------------- 录入控制（给 GUI 用）
 *
 * 为什么走守护进程而不是让 App 直接写模板目录：
 *   模板在加密卷里，属主 root:wheel 0700。App 是普通用户，够不到。
 *   让 fpcd（root、且持卷）代写，既能保持权限模型，也不用给卷放权。
 *
 * 设备占用：常驻会话一直持有 USB，录入时必须让它让出设备。
 * ENROLL_BEGIN 建 pause 文件并等常驻会话退出，COMMIT/ABORT 再放开；
 * 这样连续按 5 次不用反复重启常驻会话。
 */
static int capture_exclusive(const char *out, int timeout_s, int hold)
{
    int pf = open(WORKER_PAUSE, O_CREAT | O_WRONLY, 0600);
    if (pf >= 0) close(pf);
    for (int i = 0; i < 100 && g_worker_pid != 0; i++) usleep(50000);
    int rc = capture_to(out, timeout_s);
    if (!hold) unlink(WORKER_PAUSE);
    return rc;
}

static int cmp_names(const void *a, const void *b)
{
    return strcmp(*(char *const *)a, *(char *const *)b);
}

static void stage_clear(void)
{
    DIR *d = opendir(STAGE_DIR);
    if (!d) return;
    struct dirent *e;
    while ((e = readdir(d)) != NULL) {
        if (strncmp(e->d_name, "frame_", 6) != 0) continue;
        char p[600];
        snprintf(p, sizeof p, "%s/%s", STAGE_DIR, e->d_name);
        unlink(p);
    }
    closedir(d);
}

static int stage_count(void)
{
    DIR *d = opendir(STAGE_DIR);
    if (!d) return 0;
    int n = 0;
    struct dirent *e;
    while ((e = readdir(d)) != NULL)
        if (strncmp(e->d_name, "frame_", 6) == 0) n++;
    closedir(d);
    return n;
}

/* RECORD <超时秒数>
 * 抓一帧、评质量、和本次录入的第一帧比一致度，把方向偏移一起回给 GUI。
 * 应答：OK <路径> <质量> <对比度> <一致度> <角度> <dx> <dy>
 *       FAIL no-finger / low-quality <q> <std> / bad-image
 */
static void cmd_record(int fd, int timeout_s)
{
    mkdir(STAGE_DIR, 0755);
    chmod(STAGE_DIR, 0755);

    int idx = stage_count() + 1;
    char path[600];
    snprintf(path, sizeof path, "%s/frame_%02d.pgm", STAGE_DIR, idx);

    if (capture_exclusive(path, timeout_s, g_enroll_active) != 0) {
        dprintf(fd, "FAIL no-finger\n");
        return;
    }
    if (g_enroll_active) utimes(WORKER_PAUSE, NULL);   /* 刷新暂停计时，避免中途被回收 */

    unsigned char *img = malloc((size_t)FPC_W * FPC_H);
    if (!img || fpc_read_pgm(path, img, FPC_W, FPC_H) != 0) {
        free(img);
        unlink(path);
        dprintf(fd, "FAIL bad-image\n");
        return;
    }

    double sd = 0;
    double q = fpc_quality(img, FPC_W, FPC_H, &sd);
    if (q < 0.40) {
        free(img);
        unlink(path);
        dprintf(fd, "FAIL low-quality %.3f %.1f\n", q, sd);
        return;
    }

    double cons = 0, rot = 0;
    int dx = 0, dy = 0;
    int fresh = 0;              /* 本帧刚被立为基准帧，不能拿它和自己比 */
    if (g_enroll_ref) {
        float *a = malloc(sizeof(float) * FPC_W * FPC_H);
        float *b = malloc(sizeof(float) * FPC_W * FPC_H);
        if (a && b) {
            fpc_preprocess(g_enroll_ref, a, FPC_W, FPC_H);
            fpc_preprocess(img, b, FPC_W, FPC_H);
            fpc_match_t m = fpc_match_wide(a, b, FPC_W, FPC_H);
            cons = m.score; rot = m.rot; dx = m.dx; dy = m.dy;
        }
        free(a); free(b);
    } else {
        g_enroll_ref = malloc((size_t)FPC_W * FPC_H);
        if (g_enroll_ref) {
            memcpy(g_enroll_ref, img, (size_t)FPC_W * FPC_H);
            fresh = 1;
        }
    }

    /* 和第一帧差太远 = 换位置/换角度了。这帧不能进库，否则模板互相打架，
     * 直接把方向信息回给界面，让用户往对应方向挪。
     * fresh 帧是基准帧本身，cons 无意义，必须放行。 */
    if (!fresh && g_enroll_ref && cons < 0.42) {
        unlink(path);
        dprintf(fd, "FAIL weak %.3f %.4f %+.1f %d %d\n", q, cons, rot, dx, dy);
        free(img);
        return;
    }

    chmod(path, 0644);
    dprintf(fd, "OK %s %.3f %.1f %.4f %+.1f %d %d\n", path, q, sd, cons, rot, dx, dy);
    free(img);
}

/* SAMPLE <超时> —— 抓一张只用于验证的图，不进入录入队列 */
static void cmd_sample(int fd, int timeout_s)
{
    mkdir(STAGE_DIR, 0755);
    chmod(STAGE_DIR, 0755);
    char path[600];
    snprintf(path, sizeof path, "%s/sample.pgm", STAGE_DIR);
    unlink(path);
    if (capture_exclusive(path, timeout_s, 0) != 0) {
        dprintf(fd, "FAIL no-finger\n");
        return;
    }
    unsigned char *img = malloc((size_t)FPC_W * FPC_H);
    double sd = 0, q = 0;
    if (img && fpc_read_pgm(path, img, FPC_W, FPC_H) == 0)
        q = fpc_quality(img, FPC_W, FPC_H, &sd);
    free(img);
    chmod(path, 0644);
    dprintf(fd, "OK %s %.3f %.1f\n", path, q, sd);
}

/* ENROLL_COMMIT <手指> —— 把暂存帧转成模板写进加密卷 */
static void cmd_commit(int fd, int finger)
{
    ensure_store();

    char *names[64];
    int n = 0;
    DIR *d = opendir(STAGE_DIR);
    if (d) {
        struct dirent *e;
        while ((e = readdir(d)) != NULL && n < 64) {
            if (strncmp(e->d_name, "frame_", 6) != 0) continue;
            names[n++] = strdup(e->d_name);
        }
        closedir(d);
    }
    qsort(names, n, sizeof names[0], cmp_names);

    int saved = 0;
    int idx = next_tpl_index(finger);
    for (int i = 0; i < n; i++) {
        char p[700];
        snprintf(p, sizeof p, "%s/%s", STAGE_DIR, names[i]);
        unsigned char *img = malloc((size_t)FPC_W * FPC_H);
        if (img && fpc_read_pgm(p, img, FPC_W, FPC_H) == 0) {
            double sd = 0;
            double q = fpc_quality(img, FPC_W, FPC_H, &sd);
            if (q >= 0.40) {
                float *tpl = malloc(sizeof(float) * FPC_W * FPC_H);
                if (tpl) {
                    fpc_preprocess(img, tpl, FPC_W, FPC_H);
                    char out[700];
                    snprintf(out, sizeof out, "%s/f%02d_%02d.tpl", g_tpldir, finger, idx);
                    if (fpc_save_tpl(out, tpl, FPC_W, FPC_H) == 0) {
                        logmsg("录入入库 %s（%s，质量 %.3f）", out, finger_zh(finger), q);
                        idx++;
                        saved++;
                    }
                    free(tpl);
                }
            }
        }
        free(img);
        unlink(p);
        free(names[i]);
    }

    free(g_enroll_ref);
    g_enroll_ref = NULL;
    g_enroll_active = 0;
    unlink(WORKER_PAUSE);

    if (saved > 0) dprintf(fd, "OK %d %d\n", saved, count_finger(finger));
    else           dprintf(fd, "FAIL nothing\n");
}

static void cmd_abort(int fd)
{
    stage_clear();
    free(g_enroll_ref);
    g_enroll_ref = NULL;
    g_enroll_active = 0;
    unlink(WORKER_PAUSE);
    dprintf(fd, "OK\n");
}

/* TPL_LIST -> OK 0:12 7:5 8:5 */
static void cmd_list(int fd)
{
    tplref *l = malloc(sizeof(tplref) * MAX_TEMPLATES);
    int n = l ? collect_tpls(l, MAX_TEMPLATES) : 0;
    int cnt[11] = {0};
    for (int i = 0; i < n; i++)
        if (l[i].finger >= 0 && l[i].finger <= 10) cnt[l[i].finger]++;

    char buf[512];
    int off = snprintf(buf, sizeof buf, "OK");
    for (int f = 0; f <= 10; f++)
        if (cnt[f]) off += snprintf(buf + off, sizeof buf - off, " %d:%d", f, cnt[f]);
    snprintf(buf + off, sizeof buf - off, "\n");
    dprintf(fd, "%s", buf);
    free(l);
}

/* TPL_DEL <手指> —— 0 表示旧模板 */
static void cmd_del(int fd, int finger)
{
    tplref *l = malloc(sizeof(tplref) * MAX_TEMPLATES);
    int n = l ? collect_tpls(l, MAX_TEMPLATES) : 0, gone = 0;
    for (int i = 0; i < n; i++) {
        if (l[i].finger != finger) continue;
        if (unlink(l[i].path) == 0) gone++;
    }
    free(l);
    logmsg("删除 %s 的 %d 个模板", finger_zh(finger), gone);
    dprintf(fd, "OK %d\n", gone);
}

/* TPL_MIGRATE <手指> —— 把旧的 tpl_XX.tpl 归到某根手指名下 */
static void cmd_migrate(int fd, int finger)
{
    tplref *l = malloc(sizeof(tplref) * MAX_TEMPLATES);
    int n = l ? collect_tpls(l, MAX_TEMPLATES) : 0, moved = 0;
    int idx = next_tpl_index(finger);
    for (int i = 0; i < n; i++) {
        if (l[i].finger != 0) continue;
        char out[700];
        snprintf(out, sizeof out, "%s/f%02d_%02d.tpl", g_tpldir, finger, idx);
        if (rename(l[i].path, out) == 0) { idx++; moved++; }
    }
    free(l);
    logmsg("迁移 %d 个旧模板到 %s", moved, finger_zh(finger));
    dprintf(fd, "OK %d\n", moved);
}

/* VERIFY <路径> <手指> —— 拿刚抓的一帧和某根手指的模板比 */
static void cmd_verify(int fd, const char *path, int finger)
{
    unsigned char *img = malloc((size_t)FPC_W * FPC_H);
    if (!img || fpc_read_pgm(path, img, FPC_W, FPC_H) != 0) {
        free(img);
        dprintf(fd, "FAIL bad-image\n");
        return;
    }
    tplref *l = malloc(sizeof(tplref) * MAX_TEMPLATES);
    int n = l ? collect_tpls(l, MAX_TEMPLATES) : 0, kept = 0;
    for (int i = 0; i < n; i++)
        if (finger <= 0 || l[i].finger == finger) l[kept++] = l[i];

    char name[256] = "";
    int got = -1;
    double best = match_tpls(img, l, kept, name, sizeof name, &got);
    free(l);
    free(img);

    if (kept == 0) { dprintf(fd, "FAIL no-template\n"); return; }
    dprintf(fd, "OK %.4f %s %d\n", best, name[0] ? name : "-", got);
}

/* 控制类命令统一入口。返回 1 表示已处理。 */
static int cmd_control(int fd, const char *line, uid_t uid)
{
    int owner_ok = (uid == 0) || (g_owner_uid && uid == g_owner_uid);

    if (strcmp(line, "TPL_LIST") == 0) { cmd_list(fd); return 1; }
    if (strcmp(line, "ENROLL_ABORT") == 0) {
        if (!owner_ok) { dprintf(fd, "FAIL not-permitted\n"); return 1; }
        cmd_abort(fd);
        return 1;
    }

    if (strncmp(line, "SAMPLE", 6) == 0) {
        if (!owner_ok) { dprintf(fd, "FAIL not-permitted\n"); return 1; }
        int t = 20;
        const char *sp = strchr(line, ' ');
        if (sp) { int v = atoi(sp + 1); if (v >= 3 && v <= 60) t = v; }
        cmd_sample(fd, t);
        return 1;
    }

    if (strncmp(line, "RECORD", 6) == 0) {
        if (!owner_ok) { dprintf(fd, "FAIL not-permitted\n"); return 1; }
        int t = 20;
        const char *sp = strchr(line, ' ');
        if (sp) { int v = atoi(sp + 1); if (v >= 3 && v <= 60) t = v; }
        cmd_record(fd, t);
        return 1;
    }

    if (strncmp(line, "ENROLL_BEGIN", 12) == 0) {
        if (!owner_ok) { dprintf(fd, "FAIL not-permitted\n"); return 1; }
        int f = atoi(line + 12);
        if (f < 1 || f > 10) { dprintf(fd, "FAIL bad-finger\n"); return 1; }
        stage_clear();
        free(g_enroll_ref);
        g_enroll_ref = NULL;
        g_enroll_active = 1;
        g_enroll_finger = f;
        /* 先让常驻会话让出设备，后面的 RECORD 就不用反复暂停 */
        int pf = open(WORKER_PAUSE, O_CREAT | O_WRONLY, 0600);
        if (pf >= 0) close(pf);
        for (int i = 0; i < 100 && g_worker_pid != 0; i++) usleep(50000);
        logmsg("录入会话开始：%s", finger_zh(f));
        dprintf(fd, "OK\n");
        return 1;
    }

    if (strncmp(line, "ENROLL_COMMIT", 13) == 0) {
        if (!owner_ok) { dprintf(fd, "FAIL not-permitted\n"); return 1; }
        int f = atoi(line + 13);
        if (f < 1 || f > 10) { dprintf(fd, "FAIL bad-finger\n"); return 1; }
        cmd_commit(fd, f);
        return 1;
    }

    if (strncmp(line, "TPL_DEL", 7) == 0) {
        if (!owner_ok) { dprintf(fd, "FAIL not-permitted\n"); return 1; }
        cmd_del(fd, atoi(line + 7));
        return 1;
    }

    if (strncmp(line, "TPL_MIGRATE", 11) == 0) {
        if (!owner_ok) { dprintf(fd, "FAIL not-permitted\n"); return 1; }
        int f = atoi(line + 11);
        if (f < 1 || f > 10) { dprintf(fd, "FAIL bad-finger\n"); return 1; }
        cmd_migrate(fd, f);
        return 1;
    }

    if (strncmp(line, "VERIFY", 6) == 0) {
        char path[600] = "";
        int f = 0;
        if (sscanf(line + 6, " %599s %d", path, &f) == 2 &&
            strncmp(path, STAGE_DIR "/", sizeof(STAGE_DIR)) == 0) cmd_verify(fd, path, f);
        else dprintf(fd, "FAIL bad-request\n");
        return 1;
    }

    return 0;
}

static void handle(int fd)
{
    uid_t uid = 0; gid_t gid = 0;
    if (getpeereid(fd, &uid, &gid) != 0) { close(fd); return; }
    logmsg("新连接 uid=%d gid=%d", (int)uid, (int)gid);

    /* 只放行 root 与 UID < 1000 的登录账户；拒绝其他系统账户 */
    if (uid != 0 && uid < 501) {
        logmsg("拒绝 uid=%d 的连接", (int)uid);
        dprintf(fd, "FAIL not-permitted\n");
        close(fd);
        return;
    }

    char line[256];
    size_t n = 0;
    while (n + 1 < sizeof line) {
        char c;
        ssize_t r = read(fd, &c, 1);
        if (r <= 0) { close(fd); return; }
        if (c == '\n') break;
        line[n++] = c;
    }
    line[n] = 0;

    if (strcmp(line, "PING") == 0) {
        dprintf(fd, "OK\n");
        close(fd);
        return;
    }

    /* 录入 / 模板管理（只有 root 与模板属主可用） */
    if (cmd_control(fd, line, uid)) { close(fd); return; }

    /* 系统管理（清垃圾 / EFI / 驱动 / 开关 / 服务）：同样只认 root 与机主。
     * 放在这里做的原因见文件头 —— 图形界面从此不需要任何密码。 */
    if (sys_handle(fd, line, uid, g_owner_uid)) { close(fd); return; }

    /* AUTH <等待秒数> [回看秒数]
     *   等待秒数 0 表示"只查现成令牌、立刻返回"，用于 sudo 的零打扰快速命中；
     *   回看秒数允许把"刚刚（默认 5 秒内）按过的手指"算作本次认证。 */
    int timeout = 12;
    int lookback = 5;
    if (strncmp(line, "AUTH", 4) == 0) {
        char *sp = strchr(line, ' ');
        if (sp) {
            int t = atoi(sp + 1);
            if (t >= 0 && t <= 60) timeout = t;
            char *sp2 = strchr(sp + 1, ' ');
            if (sp2) {
                int lb = atoi(sp2 + 1);
                if (lb >= 0 && lb <= 60) lookback = lb;
            }
        }
    } else {
        dprintf(fd, "FAIL bad-request\n");
        close(fd);
        return;
    }

    /* 常驻会话已经持有设备，这里只等令牌，不再自己开窗取图，
       锁屏时密码框因此不会被阻塞数秒。 */
    /* 允许范围内的旧令牌：锁屏下"先按手指、再按回车"也能命中 */
    time_t since = time(NULL) - lookback;
    double got = wait_token(since, timeout, fd);
    if (got > 0) {
        logmsg("请求 AUTH timeout=%d -> OK %.4f（常驻会话）", timeout, got);
        dprintf(fd, "OK %.4f\n", got);

        /* 同一条连接上可以紧接 PASSWORD：只有"刚刚通过指纹"的这个客户端
         * 才拿得到密码，PAM 模块从不发这条命令。密码存在加密卷里，
         * 不再依赖登录钥匙串（adhoc 签名每次重建都会让钥匙串 ACL 失效）。 */
        struct pollfd pfd = { .fd = fd, .events = POLLIN };
        if (poll(&pfd, 1, 700) > 0) {
            char cmd[64];
            size_t m = 0;
            while (m + 1 < sizeof cmd) {
                char c;
                ssize_t r = read(fd, &c, 1);
                if (r <= 0 || c == '\n') break;
                cmd[m++] = c;
            }
            cmd[m] = 0;

            if (strcmp(cmd, "PASSWORD") == 0) {
                char pw[256];
                int pl = read_vault_password(pw, sizeof pw);
                if (pl > 0) {
                    dprintf(fd, "%s\n", pw);
                    logmsg("已下发登录密码（%d 字节）", pl);
                } else {
                    dprintf(fd, "FAIL no-password\n");
                    logmsg("加密卷里没有 password.txt，先执行 fpctid passwd");
                }
                memset(pw, 0, sizeof pw);
            } else if (m > 0) {
                dprintf(fd, "FAIL bad-request\n");
            }
        }
    } else {
        logmsg("请求 AUTH timeout=%d -> 无令牌（%s）", timeout,
               g_worker_pid ? "超时内没匹配到指纹" : "常驻会话未运行");
        dprintf(fd, "FAIL no-finger\n");
    }
    close(fd);
}

int main(int argc, char **argv)
{
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "-v")) g_verbose = 1;
        else if (!strcmp(argv[i], "-t") && i + 1 < argc) g_threshold = atof(argv[++i]);
        else if (!strcmp(argv[i], "-d") && i + 1 < argc) g_tpldir = argv[++i];
        else if (!strcmp(argv[i], "-c") && i + 1 < argc) g_capture = argv[++i];
        else if (!strcmp(argv[i], "-o") && i + 1 < argc) g_owner_uid = (uid_t)atoi(argv[++i]);
    }

    signal(SIGPIPE, SIG_IGN);

    g_sigfd = open("/var/log/fpcd.sig.log", O_WRONLY | O_APPEND | O_CREAT, 0644);
    mkdir("/var/log/fpccap", 0755);
    {
        int sigs[] = { SIGTERM, SIGINT, SIGHUP, SIGQUIT,
                       SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE };
        for (size_t k = 0; k < sizeof sigs / sizeof sigs[0]; k++)
            signal(sigs[k], siglog);
    }

    /* 允许非 root 前台调试 */
    const char *sockpath = getenv("FPC_SOCK");
    if (!sockpath) sockpath = FPC_SOCK_PATH;

    /* lock 路径允许环境变量覆盖，便于隔离测试；生产默认不变 */
    const char *lockpath = getenv("FPC_LOCK");
    if (!lockpath || !*lockpath) lockpath = "/tmp/.fpcd.lock";
    g_lockfd = open(lockpath, O_CREAT | O_RDWR, 0600);
    if (g_lockfd < 0) { perror("lock"); return 1; }

    unlink(sockpath);
    int srv = socket(AF_UNIX, SOCK_STREAM, 0);
    if (srv < 0) { perror("socket"); return 1; }

    struct sockaddr_un sa;
    memset(&sa, 0, sizeof sa);
    sa.sun_family = AF_UNIX;
    strlcpy(sa.sun_path, sockpath, sizeof sa.sun_path);

    mode_t old = umask(0);
    int rc = bind(srv, (struct sockaddr *)&sa, sizeof sa);
    umask(old);
    if (rc != 0) { perror("bind"); return 1; }
    chmod(sockpath, 0660);
    {
        struct group *gr = getgrnam("staff");
        if (gr) chown(sockpath, 0, gr->gr_gid);
    }
    if (listen(srv, 8) != 0) { perror("listen"); return 1; }

    g_verbose = 1;
    ensure_store();
    logmsg("fpcd 已启动 pid=%d sock=%s 阈值=%.2f 模板=%s 属主=%d", (int)getpid(), sockpath, g_threshold, g_tpldir, (int)g_owner_uid);

    /* 状态栏要的 CPU/GPU/温度/功耗：放在守护进程里采样，GUI 零密码 */
    mon_start(g_owner_uid);

    /* 常驻布防：锁屏后传感器只有"锁屏前已布防"的会话能收到手指事件 */
    pthread_t wt;
    if (pthread_create(&wt, NULL, worker_thread, NULL) != 0)
        logmsg("常驻会话线程创建失败");
    else
        pthread_detach(wt);

    /* 睡眠/唤醒：睡眠前让常驻采集进程释放 USB，唤醒后自动重新布防 */
    pthread_t pt;
    if (pthread_create(&pt, NULL, power_thread, NULL) != 0)
        logmsg("电源通知线程创建失败（睡眠期 USB 超时问题仍会存在）");
    else
        pthread_detach(pt);

    for (;;) {
        int fd = accept(srv, NULL, NULL);
        if (fd < 0) {
            if (errno == EINTR) continue;
            perror("accept");
            continue;
        }
        /* 单线程串行处理，简化传感器独占 */
        handle(fd);
    }
}
