/*
 * lockinject.c — 锁屏键盘注入探针 v2
 *
 * v1 的失败原因：用 com.apple.screenIsLocked 分布式通知检测锁屏，但没有跑
 * CFRunLoop，回调永不触发，等于什么都没测。
 *
 * v2 改为轮询 CGSessionCopyCurrentDictionary()，并同时试三种注入通道：
 *   [1] CGEventPost(kCGHIDEventTap)       —— 常规会话级注入
 *   [2] CGEventPost(kCGSessionEventTap)   —— 会话专用 tap
 *   [3] CGEventPostToPid(loginwindow)     —— 直投目标进程
 *
 * 每种方法输入 3 个不同数字，密码框里的点数就是答案：
 *   0 点 = 全部被拦；3 点 = 只有 [1] 通；6 点 = [1][2] 通；9 点 = 全通
 */
#include <ApplicationServices/ApplicationServices.h>
#include <CoreFoundation/CoreFoundation.h>
#include <libproc.h>
#include <stdio.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>

/* 声明在 HIToolbox 里，不引入整个 Carbon 框架 */
extern Boolean IsSecureEventInputEnabled(void);

static void lg(const char *fmt, ...)
{
    char ts[16];
    time_t t = time(NULL);
    struct tm tm;
    localtime_r(&t, &tm);
    snprintf(ts, sizeof ts, "%02d:%02d:%02d", tm.tm_hour, tm.tm_min, tm.tm_sec);
    printf("[%s] ", ts);
    va_list ap;
    va_start(ap, fmt);
    vprintf(fmt, ap);
    va_end(ap);
    printf("\n");
    fflush(stdout);
}

static int screen_locked(void)
{
    CFDictionaryRef d = CGSessionCopyCurrentDictionary();
    if (!d) return 0;
    int locked = 0;
    CFBooleanRef b = (CFBooleanRef)CFDictionaryGetValue(d, CFSTR("CGSSessionScreenIsLocked"));
    if (b && CFGetTypeID(b) == CFBooleanGetTypeID()) locked = CFBooleanGetValue(b);
    CFRelease(d);
    return locked;
}

static pid_t pid_of(const char *want)
{
    int n = proc_listallpids(NULL, 0);
    if (n <= 0) return -1;
    int cap = n + 64;
    pid_t *pids = malloc(sizeof(pid_t) * (size_t)cap);
    if (!pids) return -1;
    n = proc_listallpids(pids, sizeof(pid_t) * cap);
    pid_t found = -1;
    for (int i = 0; i < n; i++) {
        char path[PROC_PIDPATHINFO_MAXSIZE];
        if (proc_pidpath(pids[i], path, sizeof path) <= 0) continue;
        const char *b = strrchr(path, '/');
        b = b ? b + 1 : path;
        if (strcmp(b, want) == 0) { found = pids[i]; break; }
    }
    free(pids);
    return found;
}

static void play_cue(void)
{
    if (fork() == 0) {
        execl("/usr/bin/afplay", "afplay",
              "/System/Library/Sounds/Glass.aiff", (char *)NULL);
        _exit(0);
    }
}

/* 发送一串数字：keycode 与 unicode 同时设置，避免只认其一的实现漏字 */
static void send_digits(CGEventTapLocation tap, pid_t pid, char digit, int count)
{
    CGKeyCode kc = (digit == '1') ? 0x12 : (digit == '2') ? 0x13 : 0x14;
    for (int i = 0; i < count; i++) {
        UniChar ch = (UniChar)digit;

        CGEventRef down = CGEventCreateKeyboardEvent(NULL, kc, true);
        CGEventKeyboardSetUnicodeString(down, 1, &ch);
        if (pid > 0) CGEventPostToPid(pid, down);
        else         CGEventPost(tap, down);
        CFRelease(down);
        usleep(60000);

        CGEventRef up = CGEventCreateKeyboardEvent(NULL, kc, false);
        CGEventKeyboardSetUnicodeString(up, 1, &ch);
        if (pid > 0) CGEventPostToPid(pid, up);
        else         CGEventPost(tap, up);
        CFRelease(up);
        usleep(90000);
    }
}

int main(void)
{
    freopen("/tmp/lockinject.log", "w", stdout);
    setvbuf(stdout, NULL, _IONBF, 0);

    lg("=== 锁屏注入探针 v2 ===");

    if (!AXIsProcessTrusted()) {
        lg("AX_PERMISSION=NO，正在请求授权…");
        const void *keys[] = { kAXTrustedCheckOptionPrompt };
        const void *vals[] = { kCFBooleanTrue };
        CFDictionaryRef opts = CFDictionaryCreate(NULL, keys, vals, 1,
            &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        AXIsProcessTrustedWithOptions(opts);
        CFRelease(opts);

        /* 等待用户在系统设置里勾选，最多 150 秒 */
        for (int i = 0; i < 1500 && !AXIsProcessTrusted(); i++) usleep(100000);
        if (!AXIsProcessTrusted()) {
            lg("AX_PERMISSION=NO（等待超时，退出）");
            return 1;
        }
    }
    lg("AX_PERMISSION=YES");

    lg("等待锁屏中（最多 600 秒）… 请按 ⌃⌘Q 锁屏");

    int locked_seen = 0;
    for (int i = 0; i < 3000; i++) {
        if (screen_locked()) { locked_seen = 1; break; }
        usleep(200000);
    }
    if (!locked_seen) { lg("超时，未检测到锁屏"); return 2; }

    lg("检测到锁屏，等 2.5 秒…");
    sleep(2);
    usleep(500000);

    lg("SecureInput=%s", IsSecureEventInputEnabled() ? "ON" : "OFF");

    pid_t lw = pid_of("loginwindow");
    pid_t sa = pid_of("SecurityAgent");
    lg("loginwindow pid=%d SecurityAgent pid=%d", (int)lw, (int)sa);

    play_cue();

    lg("[1/3] CGEventPost(kCGHIDEventTap) 发送 111…");
    send_digits(kCGHIDEventTap, 0, '1', 3);
    sleep(2);

    lg("[2/3] CGEventPost(kCGSessionEventTap) 发送 222…");
    send_digits(kCGSessionEventTap, 0, '2', 3);
    sleep(2);

    lg("[3/3] CGEventPostToPid(loginwindow) 发送 333…");
    if (lw > 0) send_digits(kCGHIDEventTap, lw, '3', 3);
    else        lg("    找不到 loginwindow，跳过");

    sleep(1);
    lg("已全部发送。密码框里的点数 = 生效的通道数量（3/6/9）");
    return 0;
}
