/* FpcUnlock —— 锁屏指纹解锁的执行端
 *
 * 职责很窄：
 *   1. 轮询系统锁屏状态（CGSessionCopyCurrentDictionary）
 *   2. 锁屏后向 fpcd 请求一次指纹认证（AUTH 命令）
 *   3. 认证通过就把登录密码键入密码框并回车
 *
 * --test 模式：不连 fpcd，锁屏后直接键入 "abc"，用于验证"锁屏密码框到底
 * 接不接受合成按键"。这一步不过，整个方案作废。
 *
 * 位置固定：/Applications/FpcUnlock.app，二进制一旦授予辅助功能权限后
 * 不能再重编译（TCC 记忆的是签名指纹），所以功能一次写全。
 */
#include <ApplicationServices/ApplicationServices.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <unistd.h>
#include <time.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <sys/un.h>

#define SOCK_PATH   "/var/run/fpcd.sock"
#define PWD_PATH    "/usr/local/etc/fpcprint/login.pwd"
#define LOG_PATH    "/tmp/fpcunlock.log"

static FILE *g_log = NULL;

static void lg(const char *fmt, ...)
{
    if (!g_log) return;
    time_t t = time(NULL);
    struct tm tm;
    localtime_r(&t, &tm);
    fprintf(g_log, "[%02d:%02d:%02d] ", tm.tm_hour, tm.tm_min, tm.tm_sec);
    va_list ap;
    va_start(ap, fmt);
    vfprintf(g_log, fmt, ap);
    va_end(ap);
    fputc('\n', g_log);
    fflush(g_log);
}

static int screen_locked(void)
{
    int locked = 0;
    CFDictionaryRef d = CGSessionCopyCurrentDictionary();
    if (d) {
        CFBooleanRef b = (CFBooleanRef)CFDictionaryGetValue(d, CFSTR("CGSSessionScreenIsLocked"));
        if (b && CFGetTypeID(b) == CFBooleanGetTypeID())
            locked = CFBooleanGetValue(b) ? 1 : 0;
        CFRelease(d);
    }
    return locked;
}

/* 用一个键盘事件携带 Unicode 串，绕开键盘布局差异 */
static void type_char(UniChar c)
{
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, 0, true);
    if (down) {
        CGEventKeyboardSetUnicodeString(down, 1, &c);
        CGEventPost(kCGHIDEventTap, down);
        CFRelease(down);
    }
    usleep(15000);
    CGEventRef up = CGEventCreateKeyboardEvent(NULL, 0, false);
    if (up) {
        CGEventKeyboardSetUnicodeString(up, 1, &c);
        CGEventPost(kCGHIDEventTap, up);
        CFRelease(up);
    }
    usleep(25000);
}

static void press_return(void)
{
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)36, true);
    if (down) { CGEventPost(kCGHIDEventTap, down); CFRelease(down); }
    usleep(30000);
    CGEventRef up = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)36, false);
    if (up) { CGEventPost(kCGHIDEventTap, up); CFRelease(up); }
}

static void type_text(const char *s)
{
    /* 逐字节按 UTF-8 处理：密码基本是 ASCII，非 ASCII 也能过 */
    const unsigned char *p = (const unsigned char *)s;
    while (*p) {
        UniChar c = *p++;
        type_char(c);
    }
}

/* 向 fpcd 请求一次认证，返回 1 表示通过 */
static int ask_fpcd(int timeout_s)
{
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return 0;
    struct sockaddr_un sa;
    memset(&sa, 0, sizeof sa);
    sa.sun_family = AF_UNIX;
    strlcpy(sa.sun_path, SOCK_PATH, sizeof sa.sun_path);
    if (connect(fd, (struct sockaddr *)&sa, sizeof sa) != 0) {
        lg("连接 fpcd 失败: %s", strerror(errno));
        close(fd);
        return 0;
    }
    char req[64], resp[128];
    int n = snprintf(req, sizeof req, "AUTH %d\n", timeout_s);
    if (write(fd, req, (size_t)n) != n) { close(fd); return 0; }

    ssize_t r = read(fd, resp, sizeof resp - 1);
    close(fd);
    if (r <= 0) { lg("fpcd 无应答"); return 0; }
    resp[r] = 0;
    if (resp[r - 1] == '\n') resp[r - 1] = 0;
    lg("fpcd 应答: %s", resp);
    return strncmp(resp, "OK", 2) == 0;
}

static char *read_password(void)
{
    FILE *f = fopen(PWD_PATH, "r");
    if (!f) return NULL;
    static char buf[512];
    if (!fgets(buf, sizeof buf, f)) { fclose(f); return NULL; }
    fclose(f);
    size_t L = strlen(buf);
    while (L && (buf[L - 1] == '\n' || buf[L - 1] == '\r')) buf[--L] = 0;
    return L ? buf : NULL;
}

int main(int argc, char **argv)
{
    /* open -a 传 --args 不可靠，测试模式改用标记文件 */
    int test_mode = (access("/tmp/.fpcunlock-test", F_OK) == 0);
    for (int i = 1; i < argc; i++)
        if (strcmp(argv[i], "--test") == 0) test_mode = 1;

    g_log = fopen(LOG_PATH, "a");
    if (g_log) setvbuf(g_log, NULL, _IONBF, 0);
    lg("=== FpcUnlock 启动 pid=%d 测试模式=%d ===", (int)getpid(), test_mode);

    const void *keys[] = { kAXTrustedCheckOptionPrompt };
    const void *vals[] = { kCFBooleanTrue };
    CFDictionaryRef opts = CFDictionaryCreate(kCFAllocatorDefault, keys, vals, 1,
                                              &kCFTypeDictionaryKeyCallBacks,
                                              &kCFTypeDictionaryValueCallBacks);
    Boolean trusted = AXIsProcessTrustedWithOptions(opts);
    if (opts) CFRelease(opts);
    lg("辅助功能权限 AX_TRUSTED=%d", trusted ? 1 : 0);

    int handled = 0;
    int was_locked = 0;

    for (;;) {
        int lk = screen_locked();

        if (lk && !was_locked) { lg("检测到锁屏"); handled = 0; }
        if (!lk && was_locked) { lg("已离开锁屏"); handled = 0; }
        was_locked = lk;

        if (lk && !handled) {
            handled = 1;
            usleep(1200000);   /* 等锁屏界面渲染完 */

            if (test_mode) {
                lg("测试模式：向密码框注入 abc");
                type_text("abc");
                usleep(200000);
                press_return();
                lg("注入结束（应看到 3 个圆点）");
            } else {
                lg("请求指纹认证（8 秒窗口）");
                if (ask_fpcd(8)) {
                    char *pw = read_password();
                    if (pw) {
                        lg("认证通过，注入密码（%zu 字符）", strlen(pw));
                        type_text(pw);
                        usleep(150000);
                        press_return();
                        lg("密码已提交");
                    } else {
                        lg("认证通过但 %s 不存在，无法注入", PWD_PATH);
                    }
                } else {
                    lg("指纹未通过，不干扰密码框");
                }
            }
        }

        usleep(250000);
    }
    return 0;
}
