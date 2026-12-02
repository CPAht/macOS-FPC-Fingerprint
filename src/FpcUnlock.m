/*
 * FpcUnlock.m — 锁屏指纹解锁执行端（用户态 LaunchAgent）
 *
 * 架构（与 hack-touchid / ELAN / MateBookFP 一致）：
 *   1. 轮询 CGSessionCopyCurrentDictionary 判断锁屏
 *   2. 确认前台确实是 loginwindow 的锁屏界面（拿不到 AX 时以"已锁屏"为准，
 *      因为锁屏状态下键盘事件只会进 loginwindow）
 *   3. 向 fpcd 发 AUTH，等常驻会话采到并匹配成功（返回 OK <score>）
 *   4. 用 CGEvent 把登录密码打进密码框并回车
 *
 * 密码存在当前用户登录钥匙串，读不到时回落到本机 0600 文件。
 * 只有在匹配成功且屏幕仍处于锁定状态时才读取。
 */

#import <Cocoa/Cocoa.h>
#import <Security/Security.h>
#import <OpenDirectory/OpenDirectory.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <libproc.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <sys/stat.h>
#import <unistd.h>
#import <time.h>
#import <sys/sysctl.h>

static NSString *const kService = @"com.fpc.unlock";
static NSString *const kAccount = @"login-password";
static NSString *const kDefaultsEnabled = @"FpcUnlockEnabled";
static NSString *const kDefaultsSystemDialog = @"FpcSystemDialogEnabled";
/* macOS 26 Tahoe「轻触锁定」：未锁屏时轻触指纹 → 合成 Ctrl+Cmd+Q 锁屏。
 * 该特性仅在 Darwin >= 25（macOS 26+）生效，本机 15.x 只做 dormant 实现。 */
static NSString *const kDefaultsTouchLock = @"FpcTouchLockEnabled";
static NSString *const kTouchLockFlagPath = @"/Library/Application Support/FPC/touch_lock_enabled";

static void flog(NSString *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    NSDateFormatter *df = [NSDateFormatter new];
    df.dateFormat = @"HH:mm:ss";
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [df stringFromDate:[NSDate date]], msg];

    /* 同时往 stderr 写一份：登录窗代理由 launchd 托管，
     * stderr 会被收进 /var/log/fpc-loginwindow.log，重启后不必去 /var/root 翻。 */
    fputs(line.UTF8String, stderr);
    fflush(stderr);

    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/FpcUnlock.log"];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) {
        [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
        fh = [NSFileHandle fileHandleForWritingAtPath:path];
    }
    [fh seekToEndOfFile];
    [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    [fh closeFile];
}

/* ---------------- 锁屏与焦点 ---------------- */

/* 锁屏时给一点声音反馈，否则用户完全看不出发生了什么 */
static void playSound(NSString *name)
{
    @autoreleasepool {
        NSSound *s = [NSSound soundNamed:name];
        if (s) [s play];
    }
}

static void wakeDisplay(void)
{
    IOPMAssertionID aid = 0;
    IOReturn r = IOPMAssertionDeclareUserActivity(CFSTR("FpcUnlock"), kIOPMUserActiveLocal, &aid);
    if (r == kIOReturnSuccess && aid) IOPMAssertionRelease(aid);
}

static BOOL screenLocked(void)
{
    CFDictionaryRef d = CGSessionCopyCurrentDictionary();
    if (!d) return NO;
    CFTypeRef v = CFDictionaryGetValue(d, CFSTR("CGSSessionScreenIsLocked"));
    BOOL yes = v && CFGetTypeID(v) == CFBooleanGetTypeID() && CFBooleanGetValue(v);
    CFRelease(d);
    return yes;
}

/* ---------------- 通用系统认证框（合并自 hack-touchid 的思路） ----------------
 *
 * 锁屏之外的密码输入，全部由 SecurityAgent 弹出（系统设置的锁、Finder 解锁、
 * 安装器认证、磁盘工具授权……），它们的前台焦点都是一个空的 AXSecureTextField。
 *
 * 安全边界：只对白名单 bundle 生效，绝不向浏览器/网页的密码框注入本机登录
 * 密码——那等于把登录密码交给任意网站。白名单之外一律不动。
 */
static BOOL bundleAllowed(NSString *bid)
{
    static NSSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[
            @"com.apple.SecurityAgent",        /* 绝大多数系统授权对话框 */
            @"com.apple.loginwindow",          /* 锁屏/切换用户 */
            @"com.apple.systempreferences",    /* 旧版系统偏好设置 */
            @"com.apple.SystemSettings",       /* 新版系统设置 */
            @"com.apple.finder",               /* Finder 解锁 */
            @"com.apple.Installer",            /* 安装器 */
            @"com.apple.diskmanagement",       /* 磁盘工具 */
            @"com.apple.Passwords",            /* 密码 App */
            @"com.apple.keychainaccess",       /* 钥匙串访问 */
            @"com.apple.coreautha",            /* 钥匙串"机密信息"授权框 */
            @"com.apple.securityagent",        /* SecurityAgent 另一种 bundle id 写法 */
            @"com.apple.authorizationhost",    /* 授权桥接进程 */
            @"com.apple.coreauthd",            /* 授权守护进程 */
        ]];
    });
    return bid && [set containsObject:bid];
}

/* 前台焦点是不是"空的密码框"。返回 bundle id，不是则返回 nil。 */
/* 判断一个 AX 元素是不是"密码框"。
 * 原版只认 role==AXSecureTextField；但 SwiftUI / PlugInKit 面板里的安全输入框
 * 实际是 role=AXTextField + subrole=AXSecureTextField，只读 role 会漏掉
 * 系统设置、Passwords.app、钥匙串访问这些新界面。这里两种都认。 */
static BOOL elementIsSecureField(AXUIElementRef el, BOOL *emptyOut)
{
    if (!el) return NO;
    CFTypeRef role = NULL, sub = NULL;
    AXUIElementCopyAttributeValue(el, kAXRoleAttribute, &role);
    AXUIElementCopyAttributeValue(el, kAXSubroleAttribute, &sub);
    BOOL roleOK = role && CFGetTypeID(role) == CFStringGetTypeID()
               && CFEqual(role, CFSTR("AXSecureTextField"));
    BOOL subOK  = sub  && CFGetTypeID(sub)  == CFStringGetTypeID()
               && CFEqual(sub,  CFSTR("AXSecureTextField"));
    if (role) CFRelease(role);
    if (sub) CFRelease(sub);
    if (!roleOK && !subOK) return NO;

    BOOL empty = YES;
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXValueAttribute, &val) == kAXErrorSuccess && val) {
        if (CFGetTypeID(val) == CFStringGetTypeID())
            empty = (CFStringGetLength((CFStringRef)val) == 0);
        CFRelease(val);
    }
    if (emptyOut) *emptyOut = empty;
    return YES;
}

/* 焦点元素拿不到时的有界递归兜底：沿 AXChildren 找第一个安全输入框。
 * depth<=8、budget<=800 节点，避免卡在某个畸形 AX 树里。 */
#define AX_WALK_MAX_DEPTH 8
#define AX_WALK_MAX_NODES 800
static AXUIElementRef findSecureFieldRecursive(AXUIElementRef root, int depth, int *budget)
{
    if (!root || depth > AX_WALK_MAX_DEPTH || (*budget)-- <= 0) return NULL;
    BOOL empty = NO;
    if (elementIsSecureField(root, &empty)) return CFRetain(root);

    CFTypeRef kids = NULL;
    if (AXUIElementCopyAttributeValue(root, kAXChildrenAttribute, &kids) == kAXErrorSuccess
        && kids && CFGetTypeID(kids) == CFArrayGetTypeID()) {
        CFArrayRef arr = (CFArrayRef)kids;
        CFIndex n = CFArrayGetCount(arr);
        for (CFIndex i = 0; i < n && *budget > 0; i++) {
            AXUIElementRef kid = (AXUIElementRef)CFArrayGetValueAtIndex(arr, i);
            AXUIElementRef hit = findSecureFieldRecursive(kid, depth + 1, budget);
            if (hit) { CFRelease(kids); return hit; }
        }
    }
    if (kids) CFRelease(kids);
    return NULL;
}

/* 候选进程：前台 layer-0 窗口 owner + 系统级焦点 app。
 * 不读窗口标题，所以不需要屏幕录制权限。 */
static NSString *focusedSecureField(pid_t *pidOut, BOOL *emptyOut, NSString **roleOut)
{
    NSMutableArray<NSNumber *> *candidates = [NSMutableArray array];

    CFArrayRef wins = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    if (wins) {
        for (CFIndex i = 0; i < CFArrayGetCount(wins); i++) {
            CFDictionaryRef d = (CFDictionaryRef)CFArrayGetValueAtIndex(wins, i);
            CFNumberRef layerRef = CFDictionaryGetValue(d, kCGWindowLayer);
            int layer = 0;
            if (layerRef) CFNumberGetValue(layerRef, kCFNumberIntType, &layer);
            if (layer != 0) continue;
            CFNumberRef pidRef = CFDictionaryGetValue(d, kCGWindowOwnerPID);
            int p = 0;
            if (pidRef && CFNumberGetValue(pidRef, kCFNumberIntType, &p) && p > 0)
                [candidates addObject:@(p)];
        }
        CFRelease(wins);
    }

    /* coreautha 的钥匙串授权框不出现在 layer-0 窗口列表，用系统级焦点补一路 */
    AXUIElementRef sys = AXUIElementCreateSystemWide();
    CFTypeRef focusedApp = NULL;
    if (AXUIElementCopyAttributeValue(sys, kAXFocusedApplicationAttribute, &focusedApp) == kAXErrorSuccess
        && focusedApp) {
        pid_t p = 0;
        AXUIElementGetPid((AXUIElementRef)focusedApp, &p);
        if (p > 0 && ![candidates containsObject:@(p)]) [candidates addObject:@(p)];
        CFRelease(focusedApp);
    }
    CFRelease(sys);

    for (NSNumber *num in candidates) {
        pid_t pid = num.intValue;
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        NSString *bid = app.bundleIdentifier ?: @"";
        if (!bundleAllowed(bid)) continue;

        AXUIElementRef appEl = AXUIElementCreateApplication(pid);
        if (!appEl) continue;

        AXUIElementRef found = NULL;
        /* 1) 直接取焦点元素 */
        CFTypeRef focused = NULL;
        if (AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute, &focused) == kAXErrorSuccess
            && focused) {
            BOOL empty = NO;
            if (elementIsSecureField((AXUIElementRef)focused, &empty)) {
                found = CFRetain((AXUIElementRef)focused);
                if (emptyOut) *emptyOut = empty;
            }
            CFRelease(focused);
        }
        /* 2) 焦点拿不到 / 不是密码框 → 从焦点窗口递归 */
        if (!found) {
            CFTypeRef win = NULL;
            if (AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute, &win) == kAXErrorSuccess && win) {
                int budget = AX_WALK_MAX_NODES;
                found = findSecureFieldRecursive((AXUIElementRef)win, 0, &budget);
                CFRelease(win);
            }
        }
        /* 3) 还没有 → 从整个 app 递归（PlugInKit 面板可能没有 focusedWindow） */
        if (!found) {
            int budget = AX_WALK_MAX_NODES;
            found = findSecureFieldRecursive(appEl, 0, &budget);
        }
        CFRelease(appEl);

        if (found) {
            /* 递归命中时重新读一次空值 */
            if (found) {
                BOOL empty = YES;
                CFTypeRef val = NULL;
                if (AXUIElementCopyAttributeValue(found, kAXValueAttribute, &val) == kAXErrorSuccess && val) {
                    if (CFGetTypeID(val) == CFStringGetTypeID())
                        empty = (CFStringGetLength((CFStringRef)val) == 0);
                    CFRelease(val);
                }
                if (emptyOut) *emptyOut = empty;
            }
            if (roleOut) *roleOut = @"AXSecureTextField";
            if (pidOut) *pidOut = pid;
            CFRelease(found);
            return bid;
        }
    }
    return nil;
}


static pid_t loginWindowPid(void)
{
    for (NSRunningApplication *a in [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.loginwindow"])
        return a.processIdentifier;
    return 0;
}

/* 锁屏时能否安全输入：
 *   强信号 = AX 焦点元素属于 loginwindow
 *   弱信号 = loginwindow 前台 / 系统界面无法识别
 * 锁屏状态下键盘事件只可能进 loginwindow，所以弱信号也放行，
 * 但必须"确实处于锁屏"这个前提成立。 */
static BOOL canType(NSString **why)
{
    if (!screenLocked()) { if (why) *why = @"未锁屏"; return NO; }

    pid_t lw = loginWindowPid();

    AXUIElementRef sys = AXUIElementCreateSystemWide();
    CFTypeRef field = NULL;
    AXError e = AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute, &field);
    CFRelease(sys);

    if (e == kAXErrorSuccess && field) {
        pid_t pid = 0;
        AXUIElementGetPid((AXUIElementRef)field, &pid);
        CFTypeRef role = NULL;
        AXUIElementCopyAttributeValue((AXUIElementRef)field, kAXRoleAttribute, &role);
        BOOL isSecure = role && CFGetTypeID(role) == CFStringGetTypeID()
                     && CFEqual(role, CFSTR("AXSecureTextField"));
        if (role) CFRelease(role);
        CFRelease(field);

        if (why) *why = isSecure ? @"焦点=loginwindow 密码框" : @"焦点=loginwindow 界面";
        return (lw != 0 && pid == lw);
    }

    NSString *front = NSWorkspace.sharedWorkspace.frontmostApplication.bundleIdentifier;
    if (why) *why = [NSString stringWithFormat:@"AX 不可用（err=%d），前台=%@", (int)e, front ?: @"未知"];
    if (lw == 0) return NO;
    return front == nil || [front isEqualToString:@"com.apple.loginwindow"];
}

/* 锁屏初始不显示密码框：轻敲一下 Shift（不产生字符）把它唤出来 */
static void postKeyCode(CGEventTapLocation tap, CGKeyCode code, CGEventFlags flags)
{
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, code, true);
    CGEventRef up = CGEventCreateKeyboardEvent(NULL, code, false);
    if (!down || !up) {
        if (down) CFRelease(down);
        if (up) CFRelease(up);
        return;
    }
    CGEventSetFlags(down, flags);
    CGEventSetFlags(up, flags);
    CGEventPost(tap, down);
    CGEventPost(tap, up);
    CFRelease(down);
    CFRelease(up);
}

static void revealField(CGEventTapLocation tap) { postKeyCode(tap, 0x38, 0); }   /* Shift */

static void clearField(CGEventTapLocation tap)
{
    postKeyCode(tap, 0x00, kCGEventFlagMaskCommand);   /* Cmd+A */
    usleep(60000);
    postKeyCode(tap, 0x33, 0);                          /* Delete */
    usleep(60000);
}

/* ---------------- 与 fpcd 通信 ---------------- */

static int fpcAuth(int timeout_s, NSString **reply, NSString **passwordOut)
{
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    struct timeval tv;
    tv.tv_sec = timeout_s + 6;
    tv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);

    struct sockaddr_un sa;
    memset(&sa, 0, sizeof sa);
    sa.sun_family = AF_UNIX;
    strlcpy(sa.sun_path, "/var/run/fpcd.sock", sizeof sa.sun_path);

    if (connect(fd, (struct sockaddr *)&sa, sizeof sa) != 0) {
        flog(@"连接 fpcd 失败: %s", strerror(errno));
        close(fd);
        return -1;
    }

    char req[64];
    int n = snprintf(req, sizeof req, "AUTH %d\n", timeout_s);
    if (write(fd, req, (size_t)n) != n) { close(fd); return -1; }

    char buf[256] = {0};
    ssize_t r = read(fd, buf, sizeof buf - 1);
    if (r <= 0) { flog(@"fpcd 无应答"); close(fd); return -1; }

    buf[r] = 0;
    size_t len = strlen(buf);
    if (len && buf[len - 1] == '\n') buf[len - 1] = 0;
    if (reply) *reply = [NSString stringWithUTF8String:buf];

    int ok = strncmp(buf, "OK", 2) == 0;

    /* 匹配成功后，在同一条连接上取密码：服务端只认"刚刚通过指纹"的连接，
     * 密码存放在加密卷里，不再走钥匙串。 */
    if (ok && passwordOut) {
        struct timeval t2 = { .tv_sec = 3, .tv_usec = 0 };
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &t2, sizeof t2);
        if (write(fd, "PASSWORD\n", 9) == 9) {
            char pw[256] = {0};
            ssize_t pr = read(fd, pw, sizeof pw - 1);
            if (pr > 0) {
                pw[pr] = 0;
                size_t pl = strlen(pw);
                if (pl && pw[pl - 1] == '\n') pw[pl - 1] = 0;
                if (strncmp(pw, "FAIL", 4) != 0 && strlen(pw) > 0)
                    *passwordOut = [NSString stringWithUTF8String:pw];
                memset(pw, 0, sizeof pw);
            }
        }
    }

    close(fd);
    return ok ? 0 : 1;
}

/* ---------------- 键入密码 ---------------- */

static BOOL typePasswordRaw(NSString *pw, CGEventTapLocation tap)
{
    if (pw.length < 1 || pw.length > 256) return NO;

    UniChar text[256] = {0};
    [pw getCharacters:text range:NSMakeRange(0, pw.length)];

    CGEventRef down = CGEventCreateKeyboardEvent(NULL, 0, true);
    CGEventRef up   = CGEventCreateKeyboardEvent(NULL, 0, false);
    if (!down || !up) {
        if (down) CFRelease(down);
        if (up) CFRelease(up);
        memset(text, 0, sizeof text);
        return NO;
    }
    CGEventKeyboardSetUnicodeString(down, (UniCharCount)pw.length, text);
    CGEventKeyboardSetUnicodeString(up,   (UniCharCount)pw.length, text);
    CGEventSetFlags(down, 0);
    CGEventSetFlags(up, 0);

    CGEventPost(tap, down);
    CGEventPost(tap, up);
    CFRelease(down);
    CFRelease(up);
    memset(text, 0, sizeof text);

    usleep(120000);
    postKeyCode(tap, 0x24, 0);      /* Return */
    return YES;
}

static BOOL typePassword(NSString *pw, CGEventTapLocation tap)
{
    if (!AXIsProcessTrusted()) { flog(@"无辅助功能权限，无法输入"); return NO; }
    return typePasswordRaw(pw, tap);
}

/* ---------------- macOS 26 轻触锁定（Darwin>=25 门控） ---------------- */
static BOOL osIsTahoeOrNewer(void)
{
    int major = 0;
    size_t len = sizeof(major);
    if (sysctlbyname("kern.osrelease", &major, &len, NULL, 0) != 0) return NO;
    return major >= 25;
}

static BOOL touchLockEnabled(void)
{
    if (!osIsTahoeOrNewer()) return NO;
    if (![[NSUserDefaults standardUserDefaults] boolForKey:kDefaultsTouchLock]) return NO;
    return [[NSFileManager defaultManager] fileExistsAtPath:kTouchLockFlagPath];
}

/* 合成 Ctrl+Cmd+Q（系统锁屏快捷键）。需要辅助功能权限。 */
static void postLockShortcut(void)
{
    if (!AXIsProcessTrusted()) return;
    CGKeyCode q = 0x0C;
    CGEventFlags f = kCGEventFlagMaskControl | kCGEventFlagMaskCommand;
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, q, true);
    CGEventRef up   = CGEventCreateKeyboardEvent(NULL, q, false);
    if (!down || !up) { if (down) CFRelease(down); if (up) CFRelease(up); return; }
    CGEventSetFlags(down, f);
    CGEventSetFlags(up, f);
    CGEventPost(kCGSessionEventTap, down);
    CGEventPost(kCGSessionEventTap, up);
    CFRelease(down); CFRelease(up);
}

/* 等解锁，最多 seconds 秒 */
static BOOL waitUnlock(int seconds)
{
    for (int i = 0; i < seconds * 5; i++) {
        if (!screenLocked()) return YES;
        usleep(200000);
    }
    return NO;
}

/* ---------------- 密码存取 ---------------- */

static NSString *storeDir(void)
{
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/FpcUnlock"];
}

static NSString *storeFile(void) { return [storeDir() stringByAppendingPathComponent:@"pw"]; }

static NSMutableDictionary *kq(void)
{
    return [@{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
              (__bridge id)kSecAttrService: kService,
              (__bridge id)kSecAttrAccount: kAccount} mutableCopy];
}

static void saveToFile(NSString *pw)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:storeDir() withIntermediateDirectories:YES attributes:nil error:NULL];
    if ([fm fileExistsAtPath:storeFile()]) [fm removeItemAtPath:storeFile() error:NULL];
    [pw writeToFile:storeFile() atomically:NO encoding:NSUTF8StringEncoding error:NULL];
    chmod(storeFile().fileSystemRepresentation, 0600);
}

static NSString *loadFromFile(void)
{
    struct stat st;
    if (stat(storeFile().fileSystemRepresentation, &st) != 0) return nil;
    if (st.st_uid != getuid()) return nil;
    NSString *pw = [NSString stringWithContentsOfFile:storeFile() encoding:NSUTF8StringEncoding error:NULL];
    if (!pw) return nil;
    pw = [pw stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    return pw.length ? pw : nil;
}

static OSStatus savePassword(NSString *pw)
{
    NSData *data = [pw dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableDictionary *q = kq();
    OSStatus s = SecItemUpdate((__bridge CFDictionaryRef)q,
                               (__bridge CFDictionaryRef)@{ (__bridge id)kSecValueData: data });
    if (s == errSecItemNotFound) {
        q[(__bridge id)kSecValueData] = data;
        q[(__bridge id)kSecAttrLabel] = @"FPC 锁屏解锁";
        s = SecItemAdd((__bridge CFDictionaryRef)q, NULL);
    }
    saveToFile(pw);          /* 钥匙串 ACL 因重编译失效时的兜底 */
    return s;
}

static NSString *loadPassword(BOOL interactive)
{
    NSMutableDictionary *q = kq();
    q[(__bridge id)kSecReturnData] = @YES;
    q[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
    if (!interactive) q[(__bridge id)kSecUseAuthenticationUI] = (__bridge id)kSecUseAuthenticationUIFail;

    CFTypeRef d = NULL;
    OSStatus s = SecItemCopyMatching((__bridge CFDictionaryRef)q, &d);
    if (s == errSecSuccess && d) {
        NSData *data = CFBridgingRelease(d);
        NSString *pw = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (pw.length) return pw;
    }
    if (s != errSecItemNotFound) flog(@"钥匙串读取失败 status=%d，改用本机文件", (int)s);
    return loadFromFile();
}

/* ---------------- 界面 ---------------- */

@interface Controller : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property (nonatomic) NSWindow *window;
@property (nonatomic) NSTextField *status;
@property (nonatomic) NSSecureTextField *passwordField;
@property (nonatomic) NSButton *enableButton;
@property (nonatomic) NSStatusItem *item;
@property (nonatomic) NSTimer *axTimer;
@property (atomic) BOOL armed;
@property (atomic) BOOL busy;
@end

static Controller *gController;

@implementation Controller

- (void)log:(NSString *)s
{
    flog(@"%@", s);
    dispatch_async(dispatch_get_main_queue(), ^{
        self.status.stringValue = s;
    });
}

- (void)applicationDidFinishLaunching:(NSNotification *)note
{
    gController = self;

    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 560, 320)
                                              styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    self.window.title = @"FPC 指纹锁屏解锁";
    self.window.delegate = self;
    self.window.releasedWhenClosed = NO;
    [self.window center];

    NSTextField *title = [NSTextField labelWithString:@"锁屏解锁设置"];
    title.font = [NSFont boldSystemFontOfSize:15];
    title.frame = NSMakeRect(24, 268, 300, 20);
    [self.window.contentView addSubview:title];

    self.status = [NSTextField wrappingLabelWithString:@"先保存本机登录密码，再启用。"];
    self.status.frame = NSMakeRect(24, 216, 512, 44);
    [self.window.contentView addSubview:self.status];

    self.passwordField = [NSSecureTextField new];
    self.passwordField.frame = NSMakeRect(24, 178, 280, 26);
    self.passwordField.placeholderString = @"在这里输入 macOS 登录密码";
    [self.window.contentView addSubview:self.passwordField];

    NSButton *save = [NSButton buttonWithTitle:@"1. 验证并保存密码" target:self action:@selector(save:)];
    save.frame = NSMakeRect(316, 176, 200, 30);
    [self.window.contentView addSubview:save];

    self.enableButton = [NSButton buttonWithTitle:@"2. 启用锁屏解锁" target:self action:@selector(toggle:)];
    self.enableButton.frame = NSMakeRect(24, 132, 200, 32);
    [self.window.contentView addSubview:self.enableButton];

    NSButton *test = [NSButton buttonWithTitle:@"辅助功能授权" target:self action:@selector(grant:)];
    test.frame = NSMakeRect(236, 132, 160, 32);
    [self.window.contentView addSubview:test];

    NSButton *diag = [NSButton buttonWithTitle:@"3. 输入自检" target:self action:@selector(diag:)];
    diag.frame = NSMakeRect(408, 132, 128, 32);
    [self.window.contentView addSubview:diag];

    NSTextField *info = [NSTextField wrappingLabelWithString:
        @"用法一（锁屏）：锁屏后不用碰键盘，密码框会自动出现，直接轻触指纹即可。\n"
         "用法二（系统认证）：系统设置上锁、Finder 解锁、安装器认证等弹窗出现时，轻触指纹自动代填。\n"
         "只对系统认证组件生效，浏览器与网页的密码框绝不会收到本机登录密码。\n"
         "密码存在本机登录钥匙串（兜底副本 0600），仅在指纹匹配成功时读取。"];
    info.font = [NSFont systemFontOfSize:11];
    info.textColor = [NSColor secondaryLabelColor];
    info.frame = NSMakeRect(24, 16, 512, 100);
    [self.window.contentView addSubview:info];

    /* 状态栏指纹图标已移除：解锁引擎继续后台运行，不再显示菜单图标，
       也不再启动时弹设置窗口。功能入口统一由 Mac小助手的指纹页提供。 */
    /* 系统认证框代填默认开启；它是白名单受限的，不会碰网页密码框 */
    if ([[NSUserDefaults standardUserDefaults] objectForKey:kDefaultsSystemDialog] == nil)
        [[NSUserDefaults standardUserDefaults] setBool:YES forKey:kDefaultsSystemDialog];

    /* 需要设置窗口时用 FpcUnlock --settings 打开，默认不打扰 */
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"FpcShowSettingsOnLaunch"]) {
        [[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"FpcShowSettingsOnLaunch"];
        [self show:nil];
    }

    if (!AXIsProcessTrusted()) {
        [self log:@"尚未授予辅助功能权限，请点“辅助功能授权”"];
        /* 用户去系统设置勾选后不必重启本程序：这里每 2 秒自检一次，
         * 一旦授权生效就自动启用引擎。 */
        self.axTimer = [NSTimer scheduledTimerWithTimeInterval:2.0
                                                        target:self
                                                      selector:@selector(watchAX:)
                                                      userInfo:nil
                                                       repeats:YES];
    } else if ([[NSUserDefaults standardUserDefaults] boolForKey:kDefaultsEnabled]) {
        [self startEngine];
    } else {
        self.status.stringValue = @"先保存密码，再启用锁屏解锁。";
    }
}

- (void)watchAX:(NSTimer *)t
{
    if (!AXIsProcessTrusted()) return;
    [t invalidate];
    self.axTimer = nil;
    [self log:@"辅助功能权限已就绪"];
    if ([[NSUserDefaults standardUserDefaults] boolForKey:kDefaultsEnabled]) {
        [self startEngine];
    } else {
        [self log:@"已授权，请点“2. 启用锁屏解锁”"];
    }
}

- (void)show:(id)s
{
    [NSApp activateIgnoringOtherApps:YES];
    [self.window makeKeyAndOrderFront:nil];
}

- (BOOL)windowShouldClose:(NSWindow *)w
{
    [w orderOut:nil];
    return NO;
}

- (void)grant:(id)s
{
    NSDictionary *opts = @{ (__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES };
    if (AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts)) {
        [self log:@"辅助功能权限已就绪"];
    } else {
        [self log:@"请在 系统设置 › 隐私与安全性 › 辅助功能 中勾选 FpcUnlock"];
        [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:
            @"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]];
    }
}

/* 输入自检：3 秒后往当前前台窗口打一串字符，用来验证 CGEvent 是否真的有效 */
- (void)diag:(id)s
{
    if (!AXIsProcessTrusted()) { [self log:@"还没有辅助功能权限，自检无意义"]; return; }
    [self log:@"3 秒后向最前面的文本框输入 fpc-ok-123，请先点开一个可输入的窗口"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typePassword(@"fpc-ok-123", kCGSessionEventTap);
        [self log:@"已发送自检字符串；若文本框里出现 fpc-ok-123 说明输入链路正常"];
    });
}

- (void)save:(id)s
{
    NSString *pw = self.passwordField.stringValue;
    if (pw.length == 0) { [self log:@"请输入登录密码"]; return; }
    if (self.busy) { [self log:@"正在处理，请稍候"]; return; }
    self.busy = YES;
    [self log:@"正在本机验证密码…"];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *err = nil;
        ODNode *node = [ODNode nodeWithSession:[ODSession defaultSession] type:kODNodeTypeLocalNodes error:&err];
        ODRecord *rec = [node recordWithRecordType:kODRecordTypeUsers name:NSUserName() attributes:nil error:&err];
        BOOL valid = rec && [rec verifyPassword:pw error:&err];
        OSStatus st = errSecAuthFailed;
        if (valid) st = savePassword(pw);

        dispatch_async(dispatch_get_main_queue(), ^{
            self.busy = NO;
            self.passwordField.stringValue = @"";
            if (st == errSecSuccess) [self log:@"密码已验证并保存，可以启用了"];
            else if (valid) [self log:[NSString stringWithFormat:@"钥匙串写入失败 status=%d", (int)st]];
            else [self log:@"密码验证失败，请检查后重试"];
        });
    });
}

- (void)toggle:(id)s
{
    if (self.armed) { [self stopAll:nil]; return; }
    [self startEngine];
}

- (void)stopAll:(id)s
{
    self.armed = NO;
    [[NSUserDefaults standardUserDefaults] setBool:NO forKey:kDefaultsEnabled];
    self.enableButton.title = @"2. 启用锁屏解锁";
    [self log:@"已停止锁屏解锁"];
}

- (void)toggleDialog:(NSMenuItem *)mi
{
    BOOL on = ![[NSUserDefaults standardUserDefaults] boolForKey:kDefaultsSystemDialog];
    [[NSUserDefaults standardUserDefaults] setBool:on forKey:kDefaultsSystemDialog];
    mi.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    [self log:on ? @"已开启：系统认证框可用指纹代填" : @"已关闭系统认证框代填"];
    if (on && !self.armed) [self startEngine];
}

- (void)quit:(id)s
{
    self.armed = NO;
    [NSApp terminate:nil];
}

- (void)startEngine
{
    if (!AXIsProcessTrusted()) {
        NSDictionary *opts = @{ (__bridge NSString *)(kAXTrustedCheckOptionPrompt): @YES };
        AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
        [self log:@"请先在辅助功能中勾选 FpcUnlock，再点启用"];
        return;
    }

    /* 不再在启动时读钥匙串：adhoc 签名每次重建都会让钥匙串 ACL 失效，
     * 那会弹一个看不见的授权框把启动流程卡死。密码改为指纹通过后
     * 由 fpcd 从加密卷下发（见 fpcAuth 的 PASSWORD 分支）。 */
    self.armed = YES;
    [[NSUserDefaults standardUserDefaults] setBool:YES forKey:kDefaultsEnabled];
    self.enableButton.title = @"停止锁屏解锁";
    [self log:@"已启用：锁屏后密码框会自动出现，直接轻触指纹"];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self engineLoop];
    });
}

- (void)engineLoop
{
    BOOL episode = NO;
    BOOL hinted = NO;
    int failures = 0;
    int reveals = 0;

    /* 系统认证框的去重状态：同一个 pid 处理过之后冷却 6 秒，
     * 避免密码框失焦→重新聚焦时反复触发。 */
    pid_t dialogPid = 0;
    CFAbsoluteTime dialogAt = 0;
    BOOL lastLocked = NO;   /* 诊断：记录锁屏状态翻转 */

    while (self.armed) {
        @autoreleasepool {
            BOOL lockedNow = screenLocked();
            if (lockedNow != lastLocked) {
                flog(@"锁屏状态变化：%@", lockedNow ? @"已锁定" : @"已解锁");
                lastLocked = lockedNow;
            }
            if (lockedNow) {
                /* ---------------- 锁屏：保持原有已验证流程 ---------------- */
                if (!episode) {
                    episode = YES;
                    wakeDisplay();
                    flog(@"检测到锁屏，开始等待指纹");
                }

                if (failures >= 4) { usleep(500000); continue; }

                /* 锁屏后密码框默认不显示，先敲一下 Shift 顶出来（每轮最多 2 次） */
                if (reveals < 2) {
                    reveals++;
                    revealField(kCGSessionEventTap);
                    usleep(350000);
                }

                NSString *why = nil;
                if (!canType(&why)) flog(@"输入环境未确认：%@", why);

                if (!hinted) {
                    hinted = YES;
                    [self log:@"请轻触指纹…"];
                }

                NSString *reply = nil;
                NSString *stored = nil;
                int rc = fpcAuth(15, &reply, &stored);
                if (rc < 0) {
                    flog(@"与 fpcd 通信失败，1 秒后重试");
                    usleep(1000000);
                    continue;
                }
                if (rc == 1) {
                    if ([reply hasPrefix:@"FAIL no-finger"] || [reply hasPrefix:@"FAIL busy"]) {
                        usleep(300000);
                        continue;
                    }
                    failures++;
                    playSound(@"Basso");
                    [self log:[NSString stringWithFormat:@"未通过（%@），已失败 %d/4", reply, failures]];
                    continue;
                }

                flog(@"指纹匹配成功：%@", reply);
                playSound(@"Glass");

                if (!screenLocked()) { flog(@"匹配成功但已解锁，跳过输入"); continue; }

                if (!stored.length) stored = loadPassword(NO);   /* 加密卷没配密码时的兜底 */
                if (!stored) {
                    failures = 4;
                    [self log:@"密码不可读，请执行 fpctid passwd 写入密码"];
                    continue;
                }

                /* 第一轮走 session 事件流；没解锁就清空重来一次，改走 HID 事件流 */
                BOOL ok = NO;
                for (int attempt = 0; attempt < 2 && !ok; attempt++) {
                    CGEventTapLocation tap = (attempt == 0) ? kCGSessionEventTap : kCGHIDEventTap;
                    if (attempt > 0) { clearField(kCGSessionEventTap); usleep(150000); }
                    flog(@"注入密码（tap=%d）", tap);
                    if (!typePassword(stored, tap)) { flog(@"注入失败，无辅助功能权限"); break; }
                    ok = waitUnlock(5);
                    if (!ok) flog(@"tap=%d 未生效", tap);
                }
                stored = nil;

                if (ok) {
                    hinted = NO;
                    [self log:@"指纹解锁成功"];
                } else {
                    failures = 4;
                    playSound(@"Basso");
                    [self log:@"已尝试输入但系统未解锁，请手动登录"];
                }
                continue;
            }

            /* ---------------- 非锁屏 ---------------- */
            if (episode) {
                flog(@"已解锁，本轮结束");
                episode = NO;
                hinted = NO;
                failures = 0;
                reveals = 0;
            }

            /* ---------------- macOS 26 轻触锁定 ----------------
             * 未锁屏、无密码框、开关打开时：短认证窗口采到任意指纹即触发锁屏。
             * 只在 Darwin>=25 生效；本机 15.x 永远走不到这里。 */
            static CFAbsoluteTime touchLockAt = 0;
            if (touchLockEnabled() && CFAbsoluteTimeGetCurrent() - touchLockAt > 5.0) {
                NSString *tlReply = nil;
                int tlrc = fpcAuth(4, &tlReply, NULL);
                if (tlrc == 0) {
                    touchLockAt = CFAbsoluteTimeGetCurrent();
                    flog(@"轻触锁定：指纹通过(%@)，合成 Ctrl+Cmd+Q", tlReply);
                    [self log:@"轻触锁定：正在锁屏"];
                    postLockShortcut();
                    usleep(1200000);
                    if (!screenLocked()) flog(@"轻触锁定未生效，请检查辅助功能授权");
                    continue;
                }
            }

            if (![[NSUserDefaults standardUserDefaults] boolForKey:kDefaultsSystemDialog]) {
                usleep(500000);
                continue;
            }

            pid_t pid = 0;
            BOOL empty = YES;
            NSString *bid = focusedSecureField(&pid, &empty, nil);
            if (!bid || !bundleAllowed(bid) || !empty) {
                usleep(350000);
                continue;
            }

            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            if (pid == dialogPid && now - dialogAt < 6.0) { usleep(350000); continue; }

            dialogPid = pid;
            dialogAt = now;
            flog(@"检测到系统认证框：%@（pid=%d）", bid, (int)pid);
            [self log:[NSString stringWithFormat:@"%@ 正在请求密码，轻触指纹", bid]];

            NSString *reply = nil;
            NSString *stored = nil;
            int rc = fpcAuth(12, &reply, &stored);
            if (rc != 0) {
                flog(@"认证框未通过：%@", reply ?: @"超时");
                playSound(@"Basso");
                [self log:@"未通过，请手动输入密码"];
                continue;
            }

            flog(@"认证框指纹通过：%@", reply);
            playSound(@"Glass");

            /* 输入前复核：焦点仍在同一个进程的密码框上，否则宁可不输入 */
            pid_t pid2 = 0;
            BOOL empty2 = YES;
            NSString *bid2 = focusedSecureField(&pid2, &empty2, nil);
            if (pid2 != pid || !bid2 || !bundleAllowed(bid2) || !empty2) {
                flog(@"焦点/内容已变化（pid %d → %d，空=%d），放弃输入", (int)pid, (int)pid2, (int)empty2);
                continue;
            }

            if (!stored.length) stored = loadPassword(NO);
            if (!stored) {
                [self log:@"密码不可读，请执行 fpctid passwd 写入密码"];
                continue;
            }
            BOOL ok = typePassword(stored, kCGSessionEventTap);
            stored = nil;
            dialogAt = CFAbsoluteTimeGetCurrent();
            [self log:ok ? @"已代填密码" : @"输入失败，无辅助功能权限"];
            usleep(800000);
        }
    }
}

@end

/* ---------------- 登录窗代理（开机第一次解锁） ----------------
 *
 * 前提：这台机器没开 FileVault。开了 FileVault 的话，开机第一步是 EFI 里的
 * 解密阶段，那时候没有 macOS、没有用户态进程、没有 PAM，任何用户态方案
 * （包括这个）都不可能插进去，只能刷指纹固件或在 EFI 里重写驱动。
 *
 * 没开 FileVault 时，开机后就是普通 loginwindow —— 用户态进程。它和锁屏
 * 用的是同一套密码框，所以"按手指→取密码→注入"这条路成立。区别只在
 * 身份：登录窗没有用户会话，LaunchAgent 起不来，必须以 LaunchDaemon(root)
 * 常驻，并用 CGEventPostToPid 直接投递给 loginwindow（root 在系统会话里，
 * 用 kCGHIDEventTap 可能投到自己那个没有显示的会话里去）。
 */
static pid_t findLoginWindow(void)
{
    int n = proc_listallpids(NULL, 0);
    if (n > 0) {
        pid_t *pids = calloc((size_t)n + 32, sizeof(pid_t));
        if (pids) {
            n = proc_listallpids(pids, (int)(((size_t)n + 32) * sizeof(pid_t)));
            char path[PROC_PIDPATHINFO_MAXSIZE];
            for (int i = 0; i < n; i++) {
                if (proc_pidpath(pids[i], path, sizeof path) <= 0) continue;
                if (strstr(path, "loginwindow.app/Contents/MacOS/loginwindow")) {
                    pid_t p = pids[i];
                    free(pids);
                    return p;
                }
            }
            free(pids);
        }
    }
    return loginWindowPid();
}

/* /dev/console 属主是 root = 还没人登录；再排除锁屏（锁屏由用户会话里的
 * LaunchAgent 负责，两边不能抢同一个指纹令牌）。 */
static BOOL atLoginWindow(void)
{
    struct stat st;
    if (stat("/dev/console", &st) != 0) return NO;
    if (st.st_uid != 0) return NO;
    if (screenLocked()) return NO;
    return YES;
}

/* 投递一个按键序列到目标进程。
 * mode 0 = CGEventPostToPid（精准，但要求辅助功能授权）
 * mode 1 = CGEventPost 到 HID tap（登录窗阶段桌面上只有 loginwindow 有焦点，
 *          落到它身上是安全的；root 拿不到 AX 时这条路还能走）
 */
static void postKey(pid_t pid, CGKeyCode code, BOOL down, int mode)
{
    CGEventRef e = CGEventCreateKeyboardEvent(NULL, code, down);
    if (!e) return;
    if (mode == 0)      CGEventPostToPid(pid, e);
    else if (mode == 2) CGEventPost(kCGSessionEventTap, e);
    else                CGEventPost(kCGHIDEventTap, e);
    CFRelease(e);
}

static BOOL typeToPidEx(pid_t pid, NSString *pw, int mode)
{
    if (pw.length < 1 || pw.length > 256) return NO;

    UniChar text[256] = {0};
    [pw getCharacters:text range:NSMakeRange(0, pw.length)];

    CGEventRef down = CGEventCreateKeyboardEvent(NULL, 0, true);
    CGEventRef up   = CGEventCreateKeyboardEvent(NULL, 0, false);
    if (!down || !up) {
        if (down) CFRelease(down);
        if (up) CFRelease(up);
        memset(text, 0, sizeof text);
        return NO;
    }
    CGEventKeyboardSetUnicodeString(down, (UniCharCount)pw.length, text);
    CGEventKeyboardSetUnicodeString(up,   (UniCharCount)pw.length, text);
    if (mode == 0) {
        CGEventPostToPid(pid, down);
        CGEventPostToPid(pid, up);
    } else if (mode == 2) {
        CGEventPost(kCGSessionEventTap, down);
        CGEventPost(kCGSessionEventTap, up);
    } else {
        CGEventPost(kCGHIDEventTap, down);
        CGEventPost(kCGHIDEventTap, up);
    }
    CFRelease(down);
    CFRelease(up);
    memset(text, 0, sizeof text);

    usleep(150000);
    postKey(pid, 0x24, true,  mode);        /* Return */
    postKey(pid, 0x24, false, mode);
    return YES;
}

static BOOL typeToPid(pid_t pid, NSString *pw)
{
    if (pid <= 0) return NO;
    return typeToPidEx(pid, pw, 0);
}

/* Cmd+A 全选 + Delete 清空密码框，避免两次尝试把密码叠成两遍 */
static void blankFieldForPid(pid_t pid, int mode)
{
    CGEventRef a = CGEventCreateKeyboardEvent(NULL, 0x00, true);   /* 'a' */
    CGEventSetFlags(a, kCGEventFlagMaskCommand);
    CGEventRef b = CGEventCreateKeyboardEvent(NULL, 0x00, false);
    CGEventSetFlags(b, kCGEventFlagMaskCommand);
    if (mode == 0)      { CGEventPostToPid(pid, a); CGEventPostToPid(pid, b); }
    else if (mode == 2) { CGEventPost(kCGSessionEventTap, a); CGEventPost(kCGSessionEventTap, b); }
    else                { CGEventPost(kCGHIDEventTap, a); CGEventPost(kCGHIDEventTap, b); }
    CFRelease(a); CFRelease(b);

    usleep(120000);
    postKey(pid, 0x33, true,  mode);        /* Delete */
    postKey(pid, 0x33, false, mode);
    usleep(120000);
}

/* 开机登录窗没有用户会话，/dev/console 属主是 root；从登录窗偏好里取上次用户名，
 * 在"还没出现密码框"时先替用户选中账号，再输密码。 */
static NSString *loginUserName(void)
{
    NSString *u = [[NSUserDefaults standardUserDefaults] stringForKey:@"FpcLoginUser"];
    if (u.length > 0) return u;
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:
                           @"/Library/Preferences/com.apple.loginwindow.plist"];
    u = prefs[@"lastUserName"];
    if ([u isKindOfClass:[NSString class]] && u.length > 0) return u;
    return @"";
}

static void loginWindowMode(void)
{
    flog(@"登录窗代理启动 uid=%d AX=%d（AX=0 时注入可能被系统丢弃，属正常）",
         (int)getuid(), (int)AXIsProcessTrusted());

    int fails = 0;
    for (;;) {
        if (!atLoginWindow()) { fails = 0; sleep(2); continue; }
        if (fails >= 3) { sleep(10); continue; }   /* 连续注入失败就别反复试 */

        NSString *reply = nil, *pw = nil;
        int rc = fpcAuth(30, &reply, &pw);
        if (rc != 0 || pw.length == 0) { sleep(1); continue; }

        pid_t lw = findLoginWindow();
        flog(@"登录窗指纹通过（%@），loginwindow pid=%d", reply, (int)lw);
        wakeDisplay();

        /* 锁屏时密码框天然有焦点；开机登录窗可能停在选择用户那一步。
         * 先探测密码框，没有就输入上次用户名并回车，把密码框唤出来。 */
        pid_t fieldPid = 0;
        BOOL fieldEmpty = NO;
        NSString *fieldRole = nil;
        NSString *fieldBid = focusedSecureField(&fieldPid, &fieldEmpty, &fieldRole);
        flog(@"登录窗密码框探测：%@ pid=%d empty=%d",
             fieldBid ?: @"未发现", (int)fieldPid, (int)fieldEmpty);
        if (fieldBid == nil && lw > 0) {
            NSString *user = loginUserName();
            if (user.length > 0) {
                flog(@"未发现密码框，先选用户：%@", user);
                typeToPidEx(lw, user, 2);
                sleep(1);
                fieldPid = 0; fieldEmpty = NO; fieldRole = nil;
                fieldBid = focusedSecureField(&fieldPid, &fieldEmpty, &fieldRole);
                flog(@"选用户后密码框探测：%@ pid=%d empty=%d",
                     fieldBid ?: @"未发现", (int)fieldPid, (int)fieldEmpty);
            } else {
                flog(@"取不到上次用户名，无法预先选用户");
            }
        }

        /* 三条通道依次尝试：
         * 0 = 直投 loginwindow；2 = 登录窗会话事件通道（LoginWindow LaunchAgent
         *     专用，root system daemon 拿不到这个上下文）；1 = HID 兜底。
         * 每轮之间清空密码框，避免密码叠成两遍。 */
        BOOL entered = NO;
        int modes[3] = { 0, 2, 1 };   /* 直投 → 会话通道 → HID */
        for (int round = 0; round < 3 && !entered; round++) {
            if (round == 1) {
                if (lw > 0) blankFieldForPid(lw, modes[0]);
                flog(@"直投无效，改走登录窗会话事件通道重试");
            } else if (round == 2) {
                if (lw > 0) blankFieldForPid(lw, modes[1]);
                flog(@"会话事件通道无效，改走 HID 通道重试");
            }
            BOOL ok = typeToPidEx(lw, pw, modes[round]);
            if (!ok) break;

            for (int i = 0; i < 15; i++) {          /* 每轮最多等 3 秒 */
                if (!atLoginWindow()) { entered = YES; break; }
                usleep(200000);
            }
        }
        if (entered) {
            flog(@"登录窗解锁成功");
            fails = 0;
        } else {
            flog(@"注入后仍停在登录窗（密码错 / 焦点不在密码框 / 被 TCC 丢弃）");
            fails++;
        }
        sleep(1);
    }
}

/* 自检模式：FpcUnlock --type 文本 —— 3 秒后把文本打进当前前台窗口 */
static void typeMode(NSString *text)
{
    flog(@"--type 模式，3 秒后注入：%@", text);
    sleep(3);
    BOOL ok = AXIsProcessTrusted();
    printf("辅助功能权限: %s\n", ok ? "有" : "无");
    if (!ok) return;
    typePassword(text, kCGSessionEventTap);
    printf("已注入\n");
}

int main(int argc, char *argv[])
{
    @autoreleasepool {
        if (argc >= 2 && strcmp(argv[1], "--loginwindow") == 0) {
            loginWindowMode();
            return 0;
        }
        if (argc >= 3 && strcmp(argv[1], "--type") == 0) {
            typeMode([NSString stringWithUTF8String:argv[2]]);
            return 0;
        }
        /* 供安装脚本调用：只报告辅助功能授权状态，不创建任何界面。
         * 退出码 0 = 已授权，1 = 未授权。 */
        if (argc >= 2 && strcmp(argv[1], "--check-ax") == 0) {
            BOOL ok = AXIsProcessTrusted();
            printf("AX=%d\n", ok ? 1 : 0);
            return ok ? 0 : 1;
        }
        /* 触发系统自带的“打开系统设置”授权提示，让本程序出现在辅助功能列表里 */
        if (argc >= 2 && strcmp(argv[1], "--request-ax") == 0) {
            NSDictionary *opts = @{ (__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES };
            BOOL ok = AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
            printf("AX=%d\n", ok ? 1 : 0);
            return ok ? 0 : 1;
        }
        /* macOS 26 轻触锁定开关：写入开关文件 + defaults 标志。
         * 仅 Darwin>=25 生效；本机 15.x 也可写入，等升级后自动生效。 */
        if (argc >= 3 && strcmp(argv[1], "--touch-lock") == 0) {
            BOOL on = strcmp(argv[2], "on") == 0;
            NSFileManager *fm = [NSFileManager defaultManager];
            [fm createDirectoryAtPath:[kTouchLockFlagPath stringByDeletingLastPathComponent]
          withIntermediateDirectories:YES attributes:nil error:nil];
            if (on) [@"" writeToFile:kTouchLockFlagPath atomically:YES];
            else    [fm removeItemAtPath:kTouchLockFlagPath error:nil];
            [[NSUserDefaults standardUserDefaults] setBool:on forKey:kDefaultsTouchLock];
            printf("touch-lock=%s tahoe=%d\n", on ? "on" : "off", osIsTahoeOrNewer() ? 1 : 0);
            return 0;
        }
        if (argc >= 2 && strcmp(argv[1], "--touch-lock") == 0) {
            BOOL flag = [[NSFileManager defaultManager] fileExistsAtPath:kTouchLockFlagPath];
            BOOL def  = [[NSUserDefaults standardUserDefaults] boolForKey:kDefaultsTouchLock];
            printf("touch-lock=%s (flag=%d defaults=%d tahoe=%d)\n",
                   (flag && def) ? "on" : "off", flag, def, osIsTahoeOrNewer() ? 1 : 0);
            return 0;
        }
        if (argc >= 2 && strcmp(argv[1], "--settings") == 0) {
            [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"FpcShowSettingsOnLaunch"];
        }
        [NSApplication sharedApplication];
        NSApp.activationPolicy = NSApplicationActivationPolicyAccessory;
        Controller *c = [Controller new];
        NSApp.delegate = c;
        [NSApp run];
    }
    return 0;
}
