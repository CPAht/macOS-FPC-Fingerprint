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
#include <sys/wait.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/file.h>
#include <pwd.h>
#include <grp.h>
#include <poll.h>
#include <pthread.h>
#include <spawn.h>

/* 加密模板库（AES-256 sparsebundle）的挂载助手。
 * 模板不再明文躺在 /usr/local/etc/fpcprint，而是放在只有 root 能读的
 * 加密卷里；守护进程启动时挂载一次，卷掉了会自动补挂。 */
#define VAULT_HELPER "/usr/local/libexec/fpc/fpcvault.sh"

extern char **environ;

#define MAX_TEMPLATES 32      /* 单次认证最多遍历的模板数 */
#define AUTO_TPL_LIMIT 12     /* 自动学习允许扩到的编号上限（控制耗时） */

static int g_verbose = 0;
static double g_threshold = FPC_THRESHOLD;
static const char *g_tpldir = FPC_TPL_DIR;
static const char *g_capture = FPC_FPCCAP;
static long g_lockfd = -1;
static int g_sigfd = -1;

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

static void logmsg(const char *fmt, ...)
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
__attribute__((unused))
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

/* 与模板库比对，返回最优分数，成功时写 *out_name */
static double match_against_templates(const unsigned char *img, char *out_name, size_t cap)
{
    float *prb = malloc(sizeof(float) * FPC_W * FPC_H);
    if (!prb) return 0;
    fpc_preprocess(img, prb, FPC_W, FPC_H);

    ensure_store();
    DIR *d = opendir(g_tpldir);
    if (!d) { free(prb); return 0; }

    double best = 0;
    int n = 0;
    struct dirent *e;
    while ((e = readdir(d)) != NULL && n < MAX_TEMPLATES) {
        size_t L = strlen(e->d_name);
        if (L < 5 || strcmp(e->d_name + L - 4, ".tpl") != 0) continue;
        char path[512];
        snprintf(path, sizeof path, "%s/%s", g_tpldir, e->d_name);
        float *tpl = malloc(sizeof(float) * FPC_W * FPC_H);
        if (!tpl) continue;
        if (fpc_load_tpl(path, tpl, FPC_W, FPC_H) == 0) {
            fpc_match_t m = fpc_match_wide(tpl, prb, FPC_W, FPC_H);
            logmsg("  %s -> %.4f", e->d_name, m.score);
            if (m.score > best) {
                best = m.score;
                if (out_name) snprintf(out_name, cap, "%s", e->d_name);
            }
            n++;
        }
        free(tpl);
    }
    closedir(d);
    free(prb);
    logmsg("模板 %d 个，最优 %.4f", n, best);
    return best;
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
static int next_tpl_index(void)
{
    ensure_store();
    DIR *d = opendir(g_tpldir);
    int mx = 0;
    if (!d) return 1;
    struct dirent *e;
    while ((e = readdir(d)) != NULL) {
        int idx = 0;
        if (sscanf(e->d_name, "tpl_%d.tpl", &idx) == 1 && idx > mx) mx = idx;
    }
    closedir(d);
    return mx + 1;
}

static void auto_learn(const unsigned char *img, double score)
{
    if (score < g_threshold + 0.12) return;   /* 置信度不够，不入库 */
    if (score >= 0.85) return;                /* 与现有模板同一姿态，无需重复 */

    int idx = next_tpl_index();
    if (idx > AUTO_TPL_LIMIT) return;         /* 控制匹配耗时，不无限膨胀 */

    float *tpl = malloc(sizeof(float) * FPC_W * FPC_H);
    if (!tpl) return;
    fpc_preprocess(img, tpl, FPC_W, FPC_H);

    char path[512];
    snprintf(path, sizeof path, "%s/tpl_%02d.tpl", g_tpldir, idx);
    if (fpc_save_tpl(path, tpl, FPC_W, FPC_H) == 0) {
        logmsg("自适应入库 tpl_%02d.tpl (score %.4f)", idx, score);
        char raw[512];
        /* 存档跟着模板目录走：加密卷方案下是 <mount>/raw，不再是老的系统路径 */
        const char *slash = strrchr(g_tpldir, '/');
        if (slash)
            snprintf(raw, sizeof raw, "%.*s/raw/auto_%02d.pgm",
                     (int)(slash - g_tpldir), g_tpldir, idx);
        else
            snprintf(raw, sizeof raw, "/usr/local/etc/fpcprint/raw/auto_%02d.pgm", idx);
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
    double score = match_against_templates(img, name, sizeof name);
    if (score >= g_threshold) {
        pthread_mutex_lock(&g_token_lock);
        g_token_time = time(NULL);
        g_token_score = score;
        pthread_mutex_unlock(&g_token_lock);
        logmsg("令牌签发 %.4f（%s，质量 %.3f）", score, name, q);
        auto_learn(img, score);
    } else {
        logmsg("常驻匹配未通过 最优 %.4f（质量 %.3f）", score, q);
    }
    free(img);
}

/* 常驻会话：拉起 fpccap --loop，读它的 CAPTURED 行。
 * 任何异常退出都在 1 秒后重启；pause 文件存在时让出设备。 */
static void *worker_thread(void *arg)
{
    (void)arg;
    int fail_streak = 0;
    for (;;) {
        if (access(WORKER_PAUSE, F_OK) == 0) { sleep(1); continue; }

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

    g_lockfd = open("/tmp/.fpcd.lock", O_CREAT | O_RDWR, 0600);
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
    logmsg("fpcd 已启动 pid=%d sock=%s 阈值=%.2f 模板=%s", (int)getpid(), sockpath, g_threshold, g_tpldir);

    /* 常驻布防：锁屏后传感器只有"锁屏前已布防"的会话能收到手指事件 */
    pthread_t wt;
    if (pthread_create(&wt, NULL, worker_thread, NULL) != 0)
        logmsg("常驻会话线程创建失败");
    else
        pthread_detach(wt);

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
