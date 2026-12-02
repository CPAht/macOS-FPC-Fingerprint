/*
 * pam_fpc.c — PAM 认证模块（指纹）
 *
 * 用法（/etc/pam.d/sudo_local）：
 *     auth  sufficient  /usr/local/lib/pam/pam_fpc.so timeout=10
 *
 * 行为：
 *   - 传感器守护进程未运行  → PAM_IGNORE（不干扰密码登录）
 *   - 指纹通过              → PAM_SUCCESS（跳过密码）
 *   - 指纹失败/超时         → PAM_IGNORE（回落到密码）
 *
 * sudo 场景的三个关键体验（2026-12-02 重做）：
 *   1) 先在终端上打一行明确提示，否则用户只会看到 Password: 就直接敲密码；
 *   2) 只要用户开始敲键盘，立刻让位给密码输入（不吞字符、不拖延）；
 *   3) 15 秒内按过手指的话，连提示都不打，直接放行。
 *
 * 可选参数：timeout=N（秒，默认 10）、tries=N、lookback=N、
 *           quiet、chime、probe、debug、forceok
 */
#include <security/pam_modules.h>
#include <security/pam_appl.h>

#include <AudioToolbox/AudioServices.h>

#include <stdio.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <time.h>
#include <signal.h>
#include <termios.h>
#include <poll.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <spawn.h>

extern char **environ;

#include "fpcproto.h"

/* 无条件记录，便于排查 PAM 是否被调用（sudo 会吞掉 stderr） */
static void plog(const char *fmt, ...)
{
    int fd = open("/var/log/pam_fpc.log", O_WRONLY | O_APPEND | O_CREAT, 0644);
    if (fd < 0) return;
    char buf[512];
    time_t t = time(NULL);
    struct tm tm;
    localtime_r(&t, &tm);
    int n = snprintf(buf, sizeof buf, "[%02d:%02d:%02d] ", tm.tm_hour, tm.tm_min, tm.tm_sec);
    va_list ap;
    va_start(ap, fmt);
    n += vsnprintf(buf + n, sizeof buf - (size_t)n, fmt, ap);
    va_end(ap);
    if (n < (int)sizeof buf - 1) { buf[n++] = '\n'; }
    ssize_t w = write(fd, buf, (size_t)n);
    (void)w;
    close(fd);
}

static long long now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* 提示音：锁屏时界面上没有任何可写的提示，声音是唯一可靠的“该按了”信号 */
static pid_t g_cue_pid = 0;

static void play_cue(void)
{
    /* 通道一：系统提示音（在 SecurityAgent 上下文可能被静音） */
    AudioServicesPlaySystemSound(kSystemSoundID_UserPreferredAlert);

    /* 通道二：afplay，作为独立进程走正常 CoreAudio 路径 */
    if (g_cue_pid > 0) { waitpid(g_cue_pid, NULL, WNOHANG); g_cue_pid = 0; }

    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0);
    char *argv[] = { "/usr/bin/afplay",
                     "/System/Library/Sounds/Glass.aiff", NULL };
    pid_t pid = 0;
    if (posix_spawn(&pid, "/usr/bin/afplay", &fa, NULL, argv, environ) == 0)
        g_cue_pid = pid;
    posix_spawn_file_actions_destroy(&fa);
}

/* ---------------------------------------------------------------- 终端接管
 *
 * sudo 走的是真终端，这是我们唯一能“说话”的地方。
 * 关掉 ECHO 让用户提前敲的密码不会显示在屏幕上；保留 ICANON，
 * 这样 Ctrl-C、退格等按键行为保持原样（用 FIONREAD 探测是否有按键，
 * 不必把终端切到非规范模式）。
 *
 * 进程被 Ctrl-C 杀掉时终端可能停在“输入不显示”的状态，所以临时接管
 * SIGINT/SIGTERM/SIGHUP：先恢复终端属性，再按原处理方式重新投递信号。
 */
static int  g_tty = -1;
static struct termios g_tio_saved;
static volatile sig_atomic_t g_tio_active = 0;
static struct sigaction g_sa_int, g_sa_term, g_sa_hup;

static void tio_restore(void)
{
    if (g_tio_active && g_tty >= 0) {
        tcsetattr(g_tty, TCSANOW, &g_tio_saved);
        g_tio_active = 0;
    }
}

static void sig_fixup(int sig)
{
    tio_restore();
    switch (sig) {
    case SIGINT:  sigaction(SIGINT,  &g_sa_int,  NULL); break;
    case SIGTERM: sigaction(SIGTERM, &g_sa_term, NULL); break;
    case SIGHUP:  sigaction(SIGHUP,  &g_sa_hup,  NULL); break;
    default: break;
    }
    raise(sig);
}

static void tty_begin(void)
{
    if (g_tty >= 0) return;
    int fd = open("/dev/tty", O_RDWR | O_NOCTTY | O_NONBLOCK);
    if (fd < 0) return;
    if (!isatty(fd)) { close(fd); return; }

    if (tcgetattr(fd, &g_tio_saved) == 0) {
        struct termios t = g_tio_saved;
        t.c_lflag &= ~(tcflag_t)ECHO;
        if (tcsetattr(fd, TCSANOW, &t) == 0) {
            g_tio_active = 1;
            struct sigaction sa;
            memset(&sa, 0, sizeof sa);
            sa.sa_handler = sig_fixup;
            sigemptyset(&sa.sa_mask);
            sigaction(SIGINT,  &sa, &g_sa_int);
            sigaction(SIGTERM, &sa, &g_sa_term);
            sigaction(SIGHUP,  &sa, &g_sa_hup);
        }
    }
    g_tty = fd;
}

static void tty_end(void)
{
    if (g_tty < 0) return;
    if (g_tio_active) {
        sigaction(SIGINT,  &g_sa_int,  NULL);
        sigaction(SIGTERM, &g_sa_term, NULL);
        sigaction(SIGHUP,  &g_sa_hup,  NULL);
    }
    tio_restore();
    close(g_tty);
    g_tty = -1;
}

static void tty_line(const char *s)
{
    if (g_tty < 0) return;
    char buf[256];
    int n = snprintf(buf, sizeof buf, "%s\n", s);
    if (n > 0) {
        ssize_t w = write(g_tty, buf, (size_t)n);
        (void)w;
    }
}

/* 终端输入队列里是否已经有按键（规范模式下也能看到，无需 read） */
static int tty_pending(void)
{
    if (g_tty < 0) return 0;
    int n = 0;
    if (ioctl(g_tty, FIONREAD, &n) != 0) return 0;
    return n > 0;
}

/* ---------------------------------------------------------------- 通信
 *
 * 同时盯着“守护进程的应答”和“用户有没有开始敲键盘”。
 * 返回 0=收到一行应答  -2=用户开始打字  -1=超时/出错
 */
static int wait_reply(int fd, char *resp, size_t cap, int total_ms)
{
    long long deadline = now_ms() + total_ms;
    size_t n = 0;

    for (;;) {
        if (tty_pending()) { resp[n] = 0; return -2; }

        long long left = deadline - now_ms();
        if (left <= 0) { resp[n] = 0; return n ? 0 : -1; }

        struct pollfd pf = { .fd = fd, .events = POLLIN };
        int pr = poll(&pf, 1, (int)(left > 120 ? 120 : left));
        if (pr < 0) {
            if (errno == EINTR) continue;
            resp[n] = 0;
            return -1;
        }
        if (pr == 0) continue;

        if (pf.revents & (POLLIN | POLLHUP | POLLERR)) {
            char c;
            ssize_t r = read(fd, &c, 1);
            if (r <= 0) { resp[n] = 0; return n ? 0 : -1; }
            if (c == '\n') { resp[n] = 0; return 0; }
            if (n + 1 < cap) resp[n++] = c;
        }
    }
}

static int send_line(int fd, const char *s)
{
    char buf[128];
    int n = snprintf(buf, sizeof buf, "%s\n", s);
    if (n <= 0 || n >= (int)sizeof buf) return -1;
    return write(fd, buf, (size_t)n) == n ? 0 : -1;
}

PAM_EXTERN int pam_sm_authenticate(pam_handle_t *pamh, int flags,
                                   int argc, const char **argv)
{
    int timeout = 10;
    int debug = 0;
    int max_try = 2;
    int lookback = 5;
    int probe = 0;
    int chime = 0;
    int quiet = 0;
    int forceok = 0;
    for (int i = 0; i < argc; i++) {
        if (strncmp(argv[i], "timeout=", 8) == 0) {
            int t = atoi(argv[i] + 8);
            if (t >= 3 && t <= 30) timeout = t;
        } else if (strncmp(argv[i], "tries=", 6) == 0) {
            int t = atoi(argv[i] + 6);
            if (t >= 1 && t <= 3) max_try = t;
        } else if (strncmp(argv[i], "lookback=", 9) == 0) {
            int t = atoi(argv[i] + 9);
            if (t >= 0 && t <= 60) lookback = t;
        } else if (strcmp(argv[i], "probe") == 0) {
            probe = 1;
        } else if (strcmp(argv[i], "chime") == 0) {
            chime = 1;
        } else if (strcmp(argv[i], "quiet") == 0) {
            quiet = 1;
        } else if (strcmp(argv[i], "forceok") == 0) {
            forceok = 1;
        } else if (strcmp(argv[i], "debug") == 0) {
            debug = 1;
        }
    }

    /* 诊断模式：只要哨兵文件存在就立刻成功，用来单独验证"PAM 成功能否真的解锁屏幕" */
    if (forceok) {
        struct stat st;
        if (stat("/tmp/fpc_force_ok", &st) == 0) {
            plog("FORCEOK 生效，直接返回成功 uid=%d", (int)getuid());
            return PAM_SUCCESS;
        }
    }

    /* probe 模式：只记录"哪个 PAM 服务调用了我们"，立即放行，零延迟、零风险 */
    if (probe) {
        const void *svc0 = NULL;
        pam_get_item(pamh, PAM_SERVICE, &svc0);
        plog("PROBE 服务=%s uid=%d", svc0 ? (const char *)svc0 : "?", (int)getuid());
        return PAM_IGNORE;
    }

    const void *svc = NULL;
    pam_get_item(pamh, PAM_SERVICE, &svc);
    const char *service = svc ? (const char *)svc : "?";
    int is_sudo = strcmp(service, "sudo") == 0;
    (void)flags;

    plog("认证开始 服务=%s uid=%d timeout=%d 提示音=%d",
         service, (int)getuid(), timeout, chime);

    /* 锁屏界面无法显示文字提示，响一声告诉用户"现在按手指" */
    if (chime) play_cue();

    /* 第一阶段：sudo 的"零打扰快速命中"。
     * 常驻会话一直在匹配，如果 15 秒内刚按过手指，这里直接成功，
     * 连提示行都不打——"先按手指、再敲 sudo"这种用法体验最好。
     * 锁屏（screensaver_*）不走这条路：旧令牌绝不能用来解锁屏幕。 */
    if (is_sudo) {
        int fd0 = fpc_connect(700);
        if (fd0 >= 0) {
            char r0[128];
            if (fpc_roundtrip(fd0, "AUTH 0 15", r0, sizeof r0) == 0 &&
                strncmp(r0, "OK", 2) == 0) {
                close(fd0);
                plog("sudo 快速命中（%s），未打扰终端", r0);
                return PAM_SUCCESS;
            }
            close(fd0);
        }
    }

    /* 第二阶段：真正等一次手指，同时在终端上说清楚现在能干什么。
     * 没有终端（脚本、管道、GUI 弹窗）不阻塞，只做一次令牌查探；
     * sudo -S 这类把 stdin 重定向的用法同样不阻塞，免得把脚本卡住 10 秒。 */
    int wait = timeout;
    if (is_sudo && !isatty(STDIN_FILENO)) wait = 0;

    tty_begin();
    if (is_sudo && g_tty < 0) wait = 0;

    if (wait > 0 && g_tty >= 0 && !quiet)
        tty_line("[指纹] 按手指直接通过，或直接输入密码");

    int result = PAM_IGNORE;

    for (int attempt = 0; attempt < max_try; attempt++) {
        int w = (attempt == 0) ? wait : 8;
        if (attempt > 0 && g_tty < 0 && is_sudo) break;

        int fd = fpc_connect((w + 6) * 1000);
        if (fd < 0) {
            plog("连接守护进程失败: %s", strerror(errno));
            if (debug) fprintf(stderr, "pam_fpc: 守护进程不可用 (%s)\n", strerror(errno));
            result = PAM_IGNORE;
            break;
        }

        char req[64], resp[256];
        snprintf(req, sizeof req, "AUTH %d %d", w, lookback);
        if (send_line(fd, req) != 0) {
            close(fd);
            result = PAM_IGNORE;
            break;
        }

        int wr = wait_reply(fd, resp, sizeof resp, (w + 2) * 1000 + 500);
        close(fd);

        if (wr == -2) {
            /* 用户已经动手敲密码了：立刻退场，让 pam_opendirectory 接手。
             * 敲进去的字符留在终端缓冲里，不会丢。 */
            plog("检测到键盘输入，让位给密码（第 %d 次尝试）", attempt + 1);
            result = PAM_IGNORE;
            break;
        }
        if (wr != 0) {
            plog("第 %d 次尝试无应答: %s", attempt + 1, resp);
            result = PAM_IGNORE;
            break;
        }

        plog("守护进程应答: %s", resp);
        if (debug) fprintf(stderr, "pam_fpc: 应答 %s\n", resp);

        if (strncmp(resp, "OK", 2) == 0) {
            result = PAM_SUCCESS;
            break;
        }
        if (strncmp(resp, "FAIL no-finger", 14) == 0) {
            /* 没按手指（超时）→ 重试无意义，直接回落密码 */
            result = PAM_IGNORE;
            break;
        }
        if (strncmp(resp, "FAIL busy", 9) == 0 ||
            strncmp(resp, "FAIL not-permitted", 18) == 0) {
            result = PAM_IGNORE;
            break;
        }

        /* mismatch / poor-quality：用户按了但没对上，给第二次机会 */
        if (attempt + 1 < max_try && g_tty >= 0)
            tty_line("[指纹] 没对上，请把手指挪正一点再按一次");
    }

    if (result == PAM_SUCCESS && g_tty >= 0) tty_line("[指纹] 通过");
    tty_end();
    return result;
}

PAM_EXTERN int pam_sm_setcred(pam_handle_t *pamh, int flags,
                              int argc, const char **argv)
{
    (void)pamh; (void)flags; (void)argc; (void)argv;
    return PAM_IGNORE;
}

PAM_EXTERN int pam_sm_acct_mgmt(pam_handle_t *pamh, int flags,
                                int argc, const char **argv)
{
    (void)pamh; (void)flags; (void)argc; (void)argv;
    return PAM_IGNORE;
}

PAM_EXTERN int pam_sm_open_session(pam_handle_t *pamh, int flags,
                                   int argc, const char **argv)
{
    (void)pamh; (void)flags; (void)argc; (void)argv;
    return PAM_IGNORE;
}

PAM_EXTERN int pam_sm_close_session(pam_handle_t *pamh, int flags,
                                    int argc, const char **argv)
{
    (void)pamh; (void)flags; (void)argc; (void)argv;
    return PAM_IGNORE;
}

PAM_EXTERN int pam_sm_chauthtok(pam_handle_t *pamh, int flags,
                                int argc, const char **argv)
{
    (void)pamh; (void)flags; (void)argc; (void)argv;
    return PAM_IGNORE;
}
