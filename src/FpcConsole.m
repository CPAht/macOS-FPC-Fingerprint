/* FpcConsole.m —— 「本机控制台」
 *
 * 把三样东西合到一个 App 里：
 *   1. 指纹解锁（锁屏 / 开机登录窗，后台代理，这里管状态和开关）
 *   2. 指纹录入（直接复用 FpcEnroll.m 的窗口，编译时 -DFPC_EMBEDDED）
 *   3. RyzenAdj 温控档位（原来那个 RyzenAdjMenu 的菜单搬进来）
 *
 * 界面照「Mac 管家」那种路子做：左边导航，右边分组卡片墙。
 * 同时常驻状态栏，点一下出菜单。
 */

#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>
#import <libproc.h>
#import <sys/sysctl.h>
#import <mach/mach.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <sys/stat.h>
#import <unistd.h>
#import <errno.h>

/* 录入窗口由 FpcEnroll.m 提供（那边用 FPC_EMBEDDED 编译，不带自己的 main） */
extern void FpcEnrollShowWindow(void);

static int g_open_kext = 0;        /* --ui-kext：启动后直接打开驱动自检 */
static int g_open_hw   = 0;        /* --ui-hw：启动后直接打开硬件概览 */

#define FPC_SOCK     "/var/run/fpcd.sock"
#define SCRIPT_DIR   "Documents/codex/scripts"
#define RYZEN_STATE  "Library/Application Support/ryzenadj-macos"

/* ================= 守护进程一句话往返 ================= */

static NSString *FPSend(NSString *req, double timeoutSec)
{
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return nil;

    struct sockaddr_un a;
    memset(&a, 0, sizeof a);
    a.sun_family = AF_UNIX;
    strncpy(a.sun_path, FPC_SOCK, sizeof(a.sun_path) - 1);

    if (connect(fd, (struct sockaddr *)&a, sizeof a) != 0) { close(fd); return nil; }

    NSString *line = [req stringByAppendingString:@"\n"];
    const char *p = line.UTF8String;
    size_t left = strlen(p);
    while (left > 0) {
        ssize_t w = write(fd, p, left);
        if (w <= 0) { close(fd); return nil; }
        p += w; left -= (size_t)w;
    }

    NSMutableData *buf = [NSMutableData data];
    char tmp[1024];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeoutSec];
    while (1) {
        struct timeval tv = {0, 200000};
        fd_set rs;
        FD_ZERO(&rs); FD_SET(fd, &rs);
        int r = select(fd + 1, &rs, NULL, NULL, &tv);
        if (r < 0) break;
        if (r == 0) {
            if ([deadline timeIntervalSinceNow] < 0) break;
            continue;
        }
        ssize_t n = read(fd, tmp, sizeof tmp);
        if (n <= 0) break;
        [buf appendBytes:tmp length:(NSUInteger)n];
        if (memchr(tmp, '\n', (size_t)n)) break;
    }
    close(fd);

    NSString *s = [[NSString alloc] initWithData:buf encoding:NSUTF8StringEncoding];
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

/* 特权操作统一入口：交给 root 守护进程做，界面永远不弹密码。
 * 返回 "OK ..." 的负载（不含前缀），失败返回 nil 并把原因写进 *err。 */
static NSString *SysCall(NSString *cmd, double timeoutSec, NSString **err)
{
    NSString *r = FPSend([@"SYS " stringByAppendingString:cmd], timeoutSec);
    if (err) *err = nil;
    if (!r) { if (err) *err = @"守护进程无应答"; return nil; }
    if ([r hasPrefix:@"OK"]) {
        if (r.length <= 2) return @"";
        return [r substringFromIndex:3];
    }
    if ([r hasPrefix:@"FAIL "]) { if (err) *err = [r substringFromIndex:5]; return nil; }
    if (err) *err = r;
    return nil;
}

/* "a|b;;c|d" → @[ @[@"a",@"b"], @[@"c",@"d"] ] */
static NSArray<NSArray<NSString *> *> *SplitRecords(NSString *s)
{
    NSMutableArray *out = [NSMutableArray array];
    if (s.length == 0) return out;
    for (NSString *rec in [s componentsSeparatedByString:@";;"]) {
        if (rec.length == 0) continue;
        [out addObject:[rec componentsSeparatedByString:@"|"]];
    }
    return out;
}

static NSString *ReadText(NSString *rel)
{
    if (getenv("FPC_NOREAD")) return @"";
    NSString *p = [NSHomeDirectory() stringByAppendingPathComponent:rel];
    NSString *s = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:NULL];
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
}

/* 直接问内核要进程表，不起子进程。
 * 之前用 NSTask 跑 pgrep，在这台机器上会莫名弹「MiConsole 想要进行更改」的授权框
 * （4 秒一次、每次两个子进程，纯属自找麻烦），换 libproc 之后世界清静。 */
static BOOL ProcessWithPathContains(const char *needle)
{
    if (getenv("FPC_NOPROC")) return NO;
    int cap = proc_listallpids(NULL, 0);
    if (cap <= 0) return NO;
    cap += 32;
    pid_t *pids = calloc((size_t)cap, sizeof(pid_t));
    if (!pids) return NO;

    int n = proc_listallpids(pids, cap * (int)sizeof(pid_t));
    BOOL found = NO;
    char path[PROC_PIDPATHINFO_MAXSIZE];
    for (int i = 0; i < n && !found; i++) {
        if (pids[i] <= 0) continue;
        if (proc_pidpath(pids[i], path, sizeof path) <= 0) continue;
        if (strstr(path, needle)) found = YES;
    }
    free(pids);
    return found;
}

/* ================= 颜色 ================= */

static NSColor *DynColor(CGFloat wl, CGFloat al, CGFloat wd, CGFloat ad)
{
    return [NSColor colorWithName:nil dynamicProvider:^NSColor *(NSAppearance *ap) {
        BOOL dark = [ap.name isEqual:NSAppearanceNameDarkAqua] ||
                    [ap.name isEqual:NSAppearanceNameVibrantDark];
        return dark ? [NSColor colorWithWhite:wd alpha:ad] : [NSColor colorWithWhite:wl alpha:al];
    }];
}

static NSColor *AccentPurple(void)
{
    return [NSColor colorWithName:nil dynamicProvider:^NSColor *(NSAppearance *ap) {
        BOOL dark = [ap.name isEqual:NSAppearanceNameDarkAqua] ||
                    [ap.name isEqual:NSAppearanceNameVibrantDark];
        return dark ? [NSColor colorWithRed:0.72 green:0.64 blue:1.00 alpha:1.0]
                    : [NSColor colorWithRed:0.45 green:0.33 blue:0.85 alpha:1.0];
    }];
}

/* ================= 数据模型 ================= */

typedef NS_ENUM(NSInteger, ItemState) {
    ItemStateOK = 0,       /* 绿：已启用 / 正常 */
    ItemStateWarn,         /* 橙：需要注意 */
    ItemStateOff,          /* 灰：未启用 / 不支持 */
};

@class Pill;

@interface Item : NSObject
@property (nonatomic, copy) NSString *group;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *desc;
@property (nonatomic, copy) NSString *symbol;
@property (nonatomic, copy) NSString *statusText;
@property (nonatomic, assign) ItemState state;
@property (nonatomic, copy) NSString *buttonTitle;
@property (nonatomic, copy) void (^action)(void);
@property (nonatomic, assign) BOOL isToggle;
@property (nonatomic, assign) BOOL toggleOn;
@property (nonatomic, copy) void (^toggleAction)(BOOL on);
@property (nonatomic, weak) Pill *pill;            /* 原地更新用 */
@property (nonatomic, weak) NSTextField *descField;
@property (nonatomic, assign) NSString *key;   /* 供状态刷新定位 */
@end

@implementation Item
@end

/* ================= 卡片 ================= */

@interface CardView : NSView
@property (nonatomic, strong) Item *item;
@property (nonatomic, weak) id host;
@end

@implementation CardView

- (void)drawRect:(NSRect)dirty
{
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 0.5, 0.5)
                                                      xRadius:12 yRadius:12];
    [DynColor(1.0, 0.86, 1.0, 0.055) setFill];
    [p fill];
    [DynColor(0.0, 0.055, 1.0, 0.06) setStroke];
    p.lineWidth = 1;
    [p stroke];
}
@end

/* 状态小胶囊 */
@interface Pill : NSView
@property (nonatomic, copy) NSString *text;
@property (nonatomic, assign) ItemState state;
@end

@implementation Pill
- (void)setState:(ItemState)state { _state = state; [self setNeedsDisplay:YES]; }
- (void)setText:(NSString *)text { _text = [text copy]; [self setNeedsDisplay:YES]; }

- (NSColor *)tint
{
    switch (self.state) {
        case ItemStateOK:   return [NSColor systemGreenColor];
        case ItemStateWarn: return [NSColor systemOrangeColor];
        default:            return [NSColor tertiaryLabelColor];
    }
}

- (void)drawRect:(NSRect)dirty
{
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:self.bounds
                                                      xRadius:self.bounds.size.height / 2
                                                      yRadius:self.bounds.size.height / 2];
    [[self.tint colorWithAlphaComponent:0.15] setFill];
    [p fill];
    [self.tint setStroke];
    p.lineWidth = 1;
    [p stroke];

    /* 左边一个小圆点 */
    CGFloat d = 6;
    NSRect dot = NSMakeRect(9, (self.bounds.size.height - d) / 2, d, d);
    [self.tint setFill];
    [[NSBezierPath bezierPathWithOvalInRect:dot] fill];

    NSDictionary *at = @{ NSFontAttributeName: [NSFont systemFontOfSize:11 weight:NSFontWeightMedium],
                          NSForegroundColorAttributeName: self.tint };
    NSSize sz = [self.text sizeWithAttributes:at];
    [self.text drawAtPoint:NSMakePoint(21, (self.bounds.size.height - sz.height) / 2)
            withAttributes:at];
}

- (NSSize)intrinsicContentSize
{
    NSDictionary *at = @{ NSFontAttributeName: [NSFont systemFontOfSize:11 weight:NSFontWeightMedium] };
    NSSize sz = [self.text sizeWithAttributes:at];
    return NSMakeSize(sz.width + 30, 22);
}
@end

/* ================= 控制台 ================= */

@interface Console : NSObject <NSApplicationDelegate, NSMenuDelegate>
@property (nonatomic, strong) NSStatusItem *status;
@property (nonatomic, strong) NSWindow *win;
@property (nonatomic, strong) NSView *content;        /* 右侧滚动区里的容器 */
@property (nonatomic, strong) NSScrollView *scroll;
@property (nonatomic, copy)   NSString *filter;       /* nil = 全部 */
@property (nonatomic, copy)   NSString *searchText;
@property (nonatomic, strong) NSMutableArray<Item *> *items;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) NSTextField *headTitle;
@property (nonatomic, strong) NSTextField *headSub;
@property (nonatomic, copy)   NSString *lastSig;
@property (nonatomic, strong) NSMutableArray<NSWindow *> *extraWindows;
@property (nonatomic, strong) NSTimer *monTimer;
@property (nonatomic, assign) double cpuPct, memPct, netDown, netUp;
@property (nonatomic, assign) unsigned long long prevBusy, prevTotal, prevRx, prevTx;
@property (nonatomic, strong) NSDate *prevNetTime;

@property (nonatomic, assign) NSInteger tplTotal;
@property (nonatomic, assign) NSInteger tplFingers;
@property (nonatomic, assign) BOOL fpOK;
@property (nonatomic, assign) BOOL loopRunning;
@property (nonatomic, assign) BOOL paused;
@property (nonatomic, assign) BOOL loginRunning;   /* 注意：不要叫 loginAgent，会和方法 setLoginAgent: 撞名 */
@property (nonatomic, assign) NSInteger ryzenIdx;
@property (nonatomic, copy)   NSString *ryzenName;
@end

@implementation Console

/* ---------- 状态采集 ---------- */

- (void)refreshState
{
    if (getenv("FPC_NOSTATE")) return;

    static CFAbsoluteTime last = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - last < 1.0) return;
    last = now;
    NSString *pong = getenv("FPC_NOPING") ? nil : FPSend(@"PING", 1.2);
    BOOL ok = [pong isEqualToString:@"OK"];

    NSInteger total = 0, fingers = 0;
    NSString *list = ok ? FPSend(@"TPL_LIST", 1.8) : nil;
    if ([list hasPrefix:@"OK "]) {
        for (NSString *kv in [[list substringFromIndex:3] componentsSeparatedByString:@" "]) {
            if (kv.length == 0) continue;
            NSArray *p = [kv componentsSeparatedByString:@":"];
            if (p.count != 2) continue;
            NSInteger n = [p[1] integerValue];
            total += n;
            if ([p[0] integerValue] > 0 && n > 0) fingers++;
        }
    }

    /* 服务状态问守护进程，别自己扫进程 —— root 副本的路径和用户态那份不同，
     * 扫进程容易误判，守护进程的 launchctl 判断才是准的。 */
    BOOL loop = NO, login = NO;
    NSString *st = ok ? FPSend(@"SYS STATUS", 2.5) : nil;
    if ([st hasPrefix:@"OK "]) {
        for (NSArray *rec in SplitRecords([st substringFromIndex:3])) {
            if (rec.count < 2) continue;
            if ([rec[0] isEqualToString:@"loop"])     loop  = [rec[1] isEqualToString:@"1"];
            if ([rec[0] isEqualToString:@"loginwin"]) login = [rec[1] isEqualToString:@"1"];
        }
    }
    BOOL paused = (access("/tmp/.fpc.pause", F_OK) == 0);

    NSString *prof = ReadText([NSString stringWithFormat:@"%s/active-profile", RYZEN_STATE]);
    NSString *args = ReadText([NSString stringWithFormat:@"%s/active-args", RYZEN_STATE]);
    NSInteger idx = 0;
    if ([prof hasPrefix:@"autoscale"]) idx = 0;
    else if ([args containsString:@"tctl-temp=85"]) idx = 3;
    else if ([args containsString:@"tctl-temp=55"]) idx = 2;
    else if ([args containsString:@"tctl-temp=60"]) idx = 1;

    dispatch_async(dispatch_get_main_queue(), ^{
        self.fpOK = ok;
        self.tplTotal = total;
        self.tplFingers = fingers;
        self.loopRunning = loop;
        self.paused = paused;
        self.loginRunning = login;
        self.ryzenIdx = idx;
        self.ryzenName = @[@"自适应", @"静音 60℃", @"续航 55℃", @"性能 85℃"][idx];

        /* 只有状态真的变了才重建卡片墙，否则每 12 秒重画一次会把滚动位置顶回去 */
        NSString *sig = [NSString stringWithFormat:@"%d/%ld/%ld/%d/%d/%d/%ld",
                         ok, (long)total, (long)fingers, loop, paused, login, (long)idx];
        if (!getenv("FPC_NOREBUILD") && ![sig isEqualToString:self.lastSig ?: @""]) {
            self.lastSig = sig;
            [self rebuildItems];
        }
    });
}

/* ---------- 条目定义 ---------- */

- (Item *)addItem:(NSString *)group title:(NSString *)t desc:(NSString *)d symbol:(NSString *)s
{
    Item *i = [[Item alloc] init];
    i.group = group; i.title = t; i.desc = d; i.symbol = s;
    [self.items addObject:i];
    return i;
}

- (void)sampleSystem
{
    /* CPU：取两次读数的 busy/total 差值，避免上电以来的平均值误导 */
    natural_t ncpu = 0;
    processor_info_array_t info = NULL;
    mach_msg_type_number_t infoCnt = 0;
    if (host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &ncpu, &info, &infoCnt) == KERN_SUCCESS) {
        unsigned long long busy = 0, total = 0;
        processor_cpu_load_info_t ld = (processor_cpu_load_info_t)info;
        for (natural_t i = 0; i < ncpu; i++) {
            unsigned long long u = ld[i].cpu_ticks[CPU_STATE_USER];
            unsigned long long n = ld[i].cpu_ticks[CPU_STATE_NICE];
            unsigned long long sy = ld[i].cpu_ticks[CPU_STATE_SYSTEM];
            unsigned long long id = ld[i].cpu_ticks[CPU_STATE_IDLE];
            busy += u + n + sy;
            total += u + n + sy + id;
        }
        if (self.prevTotal && total > self.prevTotal)
            self.cpuPct = (double)(busy - self.prevBusy) * 100.0 / (double)(total - self.prevTotal);
        self.prevBusy = busy;
        self.prevTotal = total;
        vm_deallocate(mach_task_self(), (vm_address_t)info, infoCnt * sizeof(integer_t));
    }

    /* 内存 */
    vm_statistics64_data_t vm;
    mach_msg_type_number_t cnt = HOST_VM_INFO64_COUNT;
    if (host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&vm, &cnt) == KERN_SUCCESS) {
        double page = 4096.0;
        double used = (vm.active_count + vm.wire_count + vm.compressor_page_count) * page;
        double all = (double)SysctlLL("hw.memsize");
        if (all > 0) self.memPct = used * 100.0 / all;
    }

    /* 网络：累计字节数求速率 */
    unsigned long long rx = 0, tx = 0;
    struct ifaddrs *ifa = NULL;
    if (getifaddrs(&ifa) == 0) {
        for (struct ifaddrs *p = ifa; p; p = p->ifa_next) {
            if (!p->ifa_addr || p->ifa_addr->sa_family != AF_LINK) continue;
            if (strncmp(p->ifa_name, "en", 2) != 0) continue;
            struct if_data *d = (struct if_data *)p->ifa_data;
            if (!d) continue;
            rx += d->ifi_ibytes;
            tx += d->ifi_obytes;
        }
        freeifaddrs(ifa);
    }
    NSDate *now = [NSDate date];
    if (self.prevNetTime) {
        double dt = [now timeIntervalSinceDate:self.prevNetTime];
        if (dt > 0.2) {
            self.netDown = (double)(rx - self.prevRx) / dt;
            self.netUp   = (double)(tx - self.prevTx) / dt;
        }
    }
    self.prevRx = rx; self.prevTx = tx; self.prevNetTime = now;
}

/* 只改数字，不重建卡片 — 避免每 2 秒闪一下 */
- (void)updateMonitor
{
    if (!self.win.isVisible) return;
    if (self.filter && ![self.filter isEqualToString:@"实时监控"]) return;

    [self sampleSystem];

    long long memTotal = SysctlLL("hw.memsize");
    NSString *down = self.netDown > 1048576 ? [NSString stringWithFormat:@"%.1f MB/s", self.netDown / 1048576]
                    : [NSString stringWithFormat:@"%.0f KB/s", self.netDown / 1024];
    NSString *up   = self.netUp > 1048576 ? [NSString stringWithFormat:@"%.1f MB/s", self.netUp / 1048576]
                    : [NSString stringWithFormat:@"%.0f KB/s", self.netUp / 1024];

    struct statfs fs;
    double usedPct = 0, freeGB = 0;
    if (statfs("/", &fs) == 0) {
        double total = (double)fs.f_blocks * fs.f_bsize;
        double avail = (double)fs.f_bavail * fs.f_bsize;
        usedPct = total > 0 ? (total - avail) * 100.0 / total : 0;
        freeGB = avail / 1073741824.0;
    }

    for (Item *it in self.items) {
        if ([it.title isEqualToString:@"CPU 占用"]) {
            it.pill.text = [NSString stringWithFormat:@"%.0f%%", self.cpuPct];
            it.pill.state = self.cpuPct > 85 ? ItemStateWarn : ItemStateOK;
            it.descField.stringValue = [NSString stringWithFormat:@"%lld 逻辑核心 · 刚刚 1 秒的平均占用", SysctlLL("hw.ncpu")];
        } else if ([it.title isEqualToString:@"内存占用"]) {
            it.pill.text = [NSString stringWithFormat:@"%.0f%%", self.memPct];
            it.pill.state = self.memPct > 90 ? ItemStateWarn : ItemStateOK;
            it.descField.stringValue = [NSString stringWithFormat:@"共 %.1f GB",
                                        memTotal / 1073741824.0];
        } else if ([it.title isEqualToString:@"网络速率"]) {
            it.pill.text = [NSString stringWithFormat:@"↓%@", down];
            it.pill.state = ItemStateOK;
            it.descField.stringValue = [NSString stringWithFormat:@"上传 %@ · 累计 en* 网卡", up];
        } else if ([it.title isEqualToString:@"磁盘占用"]) {
            it.pill.text = [NSString stringWithFormat:@"%.0f%%", usedPct];
            it.pill.state = usedPct > 92 ? ItemStateWarn : ItemStateOK;
            it.descField.stringValue = [NSString stringWithFormat:@"可用 %.0f GB", freeGB];
        }
    }
}

- (BOOL)actOn:(NSString *)a
{
    NSString *r = SysCall([NSString stringWithFormat:@"ACT QUERY %@", a], 3, NULL);
    return [r isEqualToString:@"1"];
}

- (void)rebuildItems
{
    NSString *prev = self.filter;
    self.items = [NSMutableArray array];

    /* ---- 实时监控 ---- */
    Item *m1 = [self addItem:@"实时监控" title:@"CPU 占用"
                       desc:@"正在采样…" symbol:@"cpu"];
    m1.statusText = @"—";
    m1.state = ItemStateOK;

    Item *m2 = [self addItem:@"实时监控" title:@"内存占用"
                       desc:@"正在采样…" symbol:@"memorychip"];
    m2.statusText = @"—";
    m2.state = ItemStateOK;

    Item *m3 = [self addItem:@"实时监控" title:@"网络速率"
                       desc:@"正在采样…" symbol:@"network"];
    m3.statusText = @"—";
    m3.state = ItemStateOK;

    Item *m4 = [self addItem:@"实时监控" title:@"磁盘占用"
                       desc:@"正在采样…" symbol:@"internaldrive"];
    m4.statusText = @"—";
    m4.state = ItemStateOK;

    /* ---- 指纹与解锁 ---- */
    Item *i1 = [self addItem:@"指纹与解锁" title:@"指纹解锁"
                        desc:@"锁屏、系统认证框用指纹代填密码" symbol:@"lock.shield"];
    i1.statusText = self.fpOK ? @"已启用" : @"守护进程无应答";
    i1.state = self.fpOK ? ItemStateOK : ItemStateWarn;
    i1.buttonTitle = @"测试一次";
    i1.action = ^{ [self verifyOnce:nil]; };

    Item *i2 = [self addItem:@"指纹与解锁" title:@"指纹模板"
                        desc:[NSString stringWithFormat:@"%ld 根手指 · %ld 个模板 · 单指上限 8",
                              (long)self.tplFingers, (long)self.tplTotal]
                        symbol:@"touchid"];
    i2.statusText = self.tplTotal > 0 ? @"已录入" : @"空";
    i2.state = self.tplTotal > 0 ? ItemStateOK : ItemStateWarn;
    i2.buttonTitle = @"录入指纹";
    i2.action = ^{ FpcEnrollShowWindow(); };

    Item *i3 = [self addItem:@"指纹与解锁" title:@"指纹传感器"
                        desc:@"FPC 10a5:9200 · 112×88 @508dpi" symbol:@"sensor.tag.radiowaves.forward"];
    i3.statusText = self.fpOK ? @"硬件就位" : @"未连接";
    i3.state = self.fpOK ? ItemStateOK : ItemStateOff;
    i3.buttonTitle = @"查看日志";
    i3.action = ^{ [self openLog:nil]; };

    Item *i4 = [self addItem:@"指纹与解锁" title:@"开机指纹解锁"
                        desc:@"登录窗按指纹自动登录（需未开 FileVault）" symbol:@"power"];
    i4.statusText = self.loginRunning ? @"运行中" : @"未启用";
    i4.state = self.loginRunning ? ItemStateOK : ItemStateOff;
    i4.isToggle = YES;
    i4.toggleOn = self.loginRunning;
    i4.toggleAction = ^(BOOL on) { [self setLoginAgent:on]; };

    Item *i5 = [self addItem:@"指纹与解锁" title:@"常驻布防"
                        desc:@"开机就握手，锁屏时才收得到手指" symbol:@"dot.radiowaves.left.and.right"];
    i5.statusText = self.loopRunning ? (self.paused ? @"已暂停" : @"布防中") : @"未运行";
    i5.state = self.loopRunning ? (self.paused ? ItemStateWarn : ItemStateOK) : ItemStateOff;
    i5.buttonTitle = @"重启服务";
    i5.action = ^{ [self restartService:nil]; };

    /* ---- 硬件与驱动 ---- */
    Item *h1 = [self addItem:@"硬件与驱动" title:@"硬件概览"
                        desc:@"CPU / 内存 / 存储 / 系统版本" symbol:@"cpu"];
    h1.statusText = @"可读取";
    h1.state = ItemStateOK;
    h1.buttonTitle = @"查看";
    h1.action = ^{ [self showHardware:nil]; };

    Item *h2 = [self addItem:@"硬件与驱动" title:@"驱动自检"
                        desc:@"对照这台机器该有的 Kext，标出哪些没加载、怎么补"
                        symbol:@"puzzlepiece.extension"];
    NSString *kx = [self kextSummary];
    h2.statusText = kx;
    h2.state = [kx containsString:@"缺少"] ? ItemStateWarn : ItemStateOK;
    h2.buttonTitle = @"查看详情";
    h2.action = ^{ [self showKextDetail:nil]; };

    Item *h3 = [self addItem:@"硬件与驱动" title:@"图形授权框"
                        desc:@"带挂锁的弹窗走密码栈，指纹插不进去" symbol:@"key.horizontal"];
    h3.statusText = @"不支持";
    h3.state = ItemStateOff;

    /* ---- 清理与空间 ---- */
    Item *c1 = [self addItem:@"清理与空间" title:@"用户缓存"
                        desc:@"~/Library/Caches，可再生的应用缓存" symbol:@"internaldrive"];
    c1.statusText = @"可清理";
    c1.state = ItemStateWarn;
    c1.buttonTitle = @"清理";
    c1.action = ^{ [self cleanTarget:@"ucache" title:@"用户缓存"]; };

    Item *c2 = [self addItem:@"清理与空间" title:@"系统缓存"
                        desc:@"/Library/Caches，全局缓存" symbol:@"internaldrive.fill"];
    c2.statusText = @"可清理";
    c2.state = ItemStateWarn;
    c2.buttonTitle = @"清理";
    c2.action = ^{ [self cleanTarget:@"lcache" title:@"系统缓存"]; };

    Item *c3 = [self addItem:@"清理与空间" title:@"日志与诊断"
                        desc:@"用户日志 + 崩溃报告" symbol:@"doc.text.magnifyingglass"];
    c3.statusText = @"可清理";
    c3.state = ItemStateWarn;
    c3.buttonTitle = @"清理";
    c3.action = ^{ [self cleanTarget:@"diag" title:@"日志与诊断"]; };

    Item *c4 = [self addItem:@"清理与空间" title:@"废纸篓"
                        desc:@"清空 ~/.Trash" symbol:@"trash"];
    c4.statusText = @"可清理";
    c4.state = ItemStateWarn;
    c4.buttonTitle = @"清空";
    c4.action = ^{ [self cleanTarget:@"trash" title:@"废纸篓"]; };

    Item *c5 = [self addItem:@"清理与空间" title:@"Xcode 缓存"
                        desc:@"DerivedData / 旧版 iOS DeviceSupport" symbol:@"hammer"];
    c5.statusText = @"可清理";
    c5.state = ItemStateOff;
    c5.buttonTitle = @"清理";
    c5.action = ^{ [self cleanTarget:@"xcode" title:@"Xcode 缓存"]; };

    Item *c6 = [self addItem:@"清理与空间" title:@"时间机器快照"
                        desc:@"本地快照占空间，删了不影响备份" symbol:@"clock.arrow.circlepath"];
    c6.statusText = @"可清理";
    c6.state = ItemStateOff;
    c6.buttonTitle = @"删除";
    c6.action = ^{ [self cleanTarget:@"snap" title:@"本地快照"]; };

    Item *c7 = [self addItem:@"清理与空间" title:@"睡眠镜像"
                        desc:@"/private/var/vm/sleepimage，关掉休眠后就没用" symbol:@"moon.zzz"];
    c7.statusText = @"可清理";
    c7.state = ItemStateOff;
    c7.buttonTitle = @"删除";
    c7.action = ^{ [self cleanTarget:@"sleepimage" title:@"睡眠镜像"]; };

    /* ---- 高级功能 ---- */
    BOOL sleepOn = [self actOn:@"sleep"];
    Item *a1 = [self addItem:@"高级功能" title:@"睡眠唤醒修复"
                        desc:@"关休眠镜像与 standby，缓解睡眠后黑屏、唤醒卡死" symbol:@"moon.stars"];
    a1.statusText = sleepOn ? @"已生效" : @"未启用";
    a1.state = sleepOn ? ItemStateOK : ItemStateOff;
    a1.isToggle = YES;
    a1.toggleOn = sleepOn;
    a1.toggleAction = ^(BOOL on) { [self setAct:@"sleep" on:on]; };

    BOOL fastOn = [self actOn:@"fastboot"];
    Item *a2 = [self addItem:@"高级功能" title:@"精简启动参数"
                        desc:@"去掉 boot-args 里的 -v，开机不再刷一屏日志" symbol:@"hare"];
    a2.statusText = fastOn ? @"已精简" : @"带 -v";
    a2.state = fastOn ? ItemStateOK : ItemStateWarn;
    a2.isToggle = YES;
    a2.toggleOn = fastOn;
    a2.toggleAction = ^(BOOL on) { [self setAct:@"fastboot" on:on]; };

    BOOL updOn = [self actOn:@"noupdate"];
    Item *a3 = [self addItem:@"高级功能" title:@"暂停自动更新"
                        desc:@"关掉系统自动检查与大版本预下载" symbol:@"arrow.down.circle"];
    a3.statusText = updOn ? @"已暂停" : @"正常检查";
    a3.state = updOn ? ItemStateOK : ItemStateOff;
    a3.isToggle = YES;
    a3.toggleOn = updOn;
    a3.toggleAction = ^(BOOL on) { [self setAct:@"noupdate" on:on]; };

    BOOL gvaOn = [self actOn:@"gva"];
    Item *a4 = [self addItem:@"高级功能" title:@"核显硬解码"
                        desc:@"打开 AppleGVA 文件解码；本机受 APFS 压缩页影响，可能仍失败"
                        symbol:@"play.rectangle"];
    a4.statusText = gvaOn ? @"已开启" : @"未开启";
    a4.state = gvaOn ? ItemStateOK : ItemStateOff;
    a4.isToggle = YES;
    a4.toggleOn = gvaOn;
    a4.toggleAction = ^(BOOL on) { [self setAct:@"gva" on:on]; };

    Item *a5 = [self addItem:@"高级功能" title:@"内存回收"
                        desc:@"purge 一把，把可回收页还给系统" symbol:@"memorychip"];
    a5.statusText = @"随时可用";
    a5.state = ItemStateOK;
    a5.buttonTitle = @"立即回收";
    a5.action = ^{ [self setAct:@"purge" on:YES]; };

    Item *a6 = [self addItem:@"高级功能" title:@"重启音频服务"
                        desc:@"开机没声音、外放不响时用" symbol:@"speaker.wave.2"];
    a6.statusText = @"随时可用";
    a6.state = ItemStateOK;
    a6.buttonTitle = @"重启";
    a6.action = ^{ [self setAct:@"audio" on:YES]; };

    Item *a7 = [self addItem:@"高级功能" title:@"重启摄像头"
                        desc:@"相机黑屏、打不开时重启 VDCAssistant" symbol:@"camera"];
    a7.statusText = @"随时可用";
    a7.state = ItemStateOK;
    a7.buttonTitle = @"重启";
    a7.action = ^{ [self setAct:@"camera" on:YES]; };

    Item *a8 = [self addItem:@"高级功能" title:@"重连 WiFi"
                        desc:@"en0 down/up，掉线后不用重启" symbol:@"wifi"];
    a8.statusText = @"随时可用";
    a8.state = ItemStateOK;
    a8.buttonTitle = @"重连";
    a8.action = ^{ [self setAct:@"wifi" on:YES]; };

    /* ---- 性能与输入 ---- */
    Item *p1 = [self addItem:@"性能与输入" title:@"温控档位"
                        desc:@"PPT / STAPM / 温度墙，插电与电池各一套" symbol:@"thermometer.medium"];
    p1.statusText = self.ryzenName ?: @"自适应";
    p1.state = ItemStateOK;
    p1.buttonTitle = @"切换…";
    p1.action = ^{ [self showRyzenMenu]; };

    Item *p2 = [self addItem:@"性能与输入" title:@"实时状态"
                        desc:@"当前功耗、温度、频率" symbol:@"bolt.fill"];
    p2.statusText = @"可读取";
    p2.state = ItemStateOK;
    p2.buttonTitle = @"查看";
    p2.action = ^{ [self showStatusText:nil]; };

    /* ---- EFI 与备份 ---- */
    Item *e1 = [self addItem:@"EFI 与备份" title:@"挂载 EFI 分区"
                        desc:@"改 config.plist / Kexts 前先挂载，改完卸载" symbol:@"externaldrive.badge.checkmark"];
    e1.statusText = @"随时可用";
    e1.state = ItemStateOK;
    e1.buttonTitle = @"管理…";
    e1.action = ^{ [self efiPanel:nil]; };

    Item *e2 = [self addItem:@"EFI 与备份" title:@"备份模板库"
                        desc:@"把加密卷里的指纹模板复制出来" symbol:@"externaldrive"];
    e2.statusText = @"建议";
    e2.state = ItemStateWarn;
    e2.buttonTitle = @"备份";
    e2.action = ^{ [self backupTemplates:nil]; };

    Item *e3 = [self addItem:@"EFI 与备份" title:@"重置录入进度"
                        desc:@"放弃当前暂存帧，恢复布防" symbol:@"arrow.counterclockwise"];
    e3.statusText = @"随时可用";
    e3.state = ItemStateOff;
    e3.buttonTitle = @"重置";
    e3.action = ^{ [self abortEnroll:nil]; };

    [self buildContent];
    self.filter = prev;
}

/* 驱动自检的一句话结论，卡片上直接看 */
- (NSString *)kextSummary
{
    if (!self.fpOK) return @"守护进程无应答";
    static NSString *cached = nil;
    static NSDate *cachedAt = nil;
    if (cached && cachedAt && -[cachedAt timeIntervalSinceNow] < 30) return cached;

    NSString *raw = SysCall(@"KEXT", 8, NULL);
    if (!raw) return @"读取失败";

    NSMutableSet *loaded = [NSMutableSet set];
    for (NSArray *rec in SplitRecords(raw)) if (rec.count >= 1) [loaded addObject:rec[0]];

    NSInteger ok = 0, missMust = 0;
    for (NSArray *row in KextCatalog()) {
        if ([loaded containsObject:row[0]]) ok++;
        else if (row.count > 3 && [row[3] isEqualToString:@"必需"]) missMust++;
    }
    cached = missMust == 0
        ? [NSString stringWithFormat:@"%ld 项 · 齐全", (long)ok]
        : [NSString stringWithFormat:@"缺 %ld 项必需", (long)missMust];
    cachedAt = [NSDate date];
    return cached;
}


/* ---------- 动作 ---------- */

- (void)openWindow:(id)sender
{
    if (!self.win) [self buildWindow];
    [self.win makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [self refreshState];
}

- (void)log:(NSString *)s { NSLog(@"[console] %@", s); }

/* 以前这里走 `sudo -n` + /etc/sudoers.d 白名单，但那个目录在部分系统上写不进去，
 * 于是每次点按钮都退化成弹密码框。现在所有特权动作都交给 fpcd 执行：
 * 它本身就是 root LaunchDaemon，GUI 只发一行文本，**一次密码都不用输**。 */

- (void)alertTitle:(NSString *)title body:(NSString *)body
{
    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = title;
    a.informativeText = body.length ? body : @"（无输出）";
    [a addButtonWithTitle:@"好"];
    [a runModal];
}

- (void)verifyOnce:(id)sender
{
    NSAlert *al = [[NSAlert alloc] init];
    al.messageText = @"验证一次指纹";
    al.informativeText = @"抓一帧和模板库比对，大约两秒。请在提示后按住传感器。";
    [al addButtonWithTitle:@"开始"];
    [al addButtonWithTitle:@"取消"];
    if ([al runModal] != NSAlertFirstButtonReturn) return;

    /* 采样和比对都在守护进程里做（需要独占传感器），这里只读结果 */
    NSString *err = nil;
    NSString *sample = SysCall(@"SAMPLE 20", 40, &err);
    if (!sample) { [self alertTitle:@"取图失败" body:err ?: @"没等到手指"]; return; }

    NSArray *f = [sample componentsSeparatedByString:@" "];
    if (f.count < 3) { [self alertTitle:@"取图失败" body:sample]; return; }
    NSString *path = f[0];

    NSString *verr = nil;
    NSString *res = SysCall([NSString stringWithFormat:@"VERIFY %@ 0", path], 40, &verr);
    if (!res) { [self alertTitle:@"比对失败" body:verr ?: @"无模板"]; return; }

    NSArray *v = [res componentsSeparatedByString:@" "];
    double score = v.count > 0 ? [v[0] doubleValue] : 0;
    NSString *tpl = v.count > 1 ? v[1] : @"-";
    NSString *finger = v.count > 2 ? v[2] : @"0";

    NSArray *names = @[@"旧版模板", @"左手拇指", @"左手食指", @"左手中指", @"左手无名指", @"左手小指",
                       @"右手拇指", @"右手食指", @"右手中指", @"右手无名指", @"右手小指"];
    NSInteger fi = [finger integerValue];
    NSString *fname = (fi >= 0 && fi < (NSInteger)names.count) ? names[fi] : @"未知";

    NSString *verdict = score >= 0.52 ? @"通过" : @"未通过";
    [self alertTitle:[NSString stringWithFormat:@"%@　%.3f", verdict, score]
                body:[NSString stringWithFormat:
                      @"匹配模板：%@\n对应手指：%@\n图像质量：%@\n标准差：%@",
                      tpl, fname, f.count > 1 ? f[1] : @"-", f.count > 2 ? f[2] : @"-"]];
}

- (void)openLog:(id)sender
{
    NSString *err = nil;
    NSString *txt = SysCall(@"LOG /var/log/fpcd.log 60", 6, &err);
    if (!txt) txt = err ?: @"读不到日志";

    NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 760, 480)
        styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable)
        backing:NSBackingStoreBuffered defer:NO];
    w.title = @"fpcd.log（最近 60 行）";
    w.releasedWhenClosed = NO;
    [w center];
    if (!self.extraWindows) self.extraWindows = [NSMutableArray array];
    [self.extraWindows addObject:w];

    NSScrollView *sv = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 760, 480)];
    sv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    sv.hasVerticalScroller = YES;
    NSTextView *tv = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 760, 480)];
    tv.editable = NO;
    tv.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    tv.string = txt;
    [tv scrollToEndOfDocument:nil];
    sv.documentView = tv;
    w.contentView = sv;
    [w makeKeyAndOrderFront:nil];
}

- (void)restartService:(id)sender
{
    NSString *err = nil;
    SysCall(@"ACT restart_fpcd", 4, &err);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [self refreshState]; });
}

- (void)setLoginAgent:(BOOL)on
{
    NSString *err = nil;
    SysCall([NSString stringWithFormat:@"ACT loginwin %d", on ? 1 : 0], 15, &err);
    if (err) [self alertTitle:@"切换开机解锁失败" body:err];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [self refreshState]; });
}

/* 通用开关：id 见 fpcsys.c 的 act_set */
- (void)setAct:(NSString *)act on:(BOOL)on
{
    NSString *err = nil;
    NSString *r = SysCall([NSString stringWithFormat:@"ACT %@ %d", act, on ? 1 : 0], 90, &err);
    if (err) {
        NSString *msg = err;
        if ([err isEqualToString:@"need-reboot"]) msg = @"已写入，需要重启后生效";
        else if ([err isEqualToString:@"irreversible"]) msg = @"这个开关只能开、不能关";
        else if ([err isEqualToString:@"nvram-failed"]) msg = @"写 NVRAM 失败，检查 SIP / 权限";
        [self alertTitle:@"操作未完成" body:msg];
    } else if (r && r.length) {
        NSLog(@"[console] %@ -> %@", act, r);
    }
    [self refreshState];
}

/* 清理：返回释放的 MB；失败弹一次原因 */
- (void)cleanTarget:(NSString *)target title:(NSString *)title
{
    NSString *err = nil;
    NSString *r = SysCall([NSString stringWithFormat:@"CLEAN %@", target], 120, &err);
    if (!r) { [self alertTitle:[NSString stringWithFormat:@"%@ 未能清理", title] body:err ?: @"未知原因"]; return; }
    double kb = r.doubleValue;
    NSString *amount = kb >= 1024 ? [NSString stringWithFormat:@"%.1f MB", kb / 1024]
                                  : [NSString stringWithFormat:@"%.0f KB", kb];
    [self alertTitle:[NSString stringWithFormat:@"%@ 完成", title]
                body:[NSString stringWithFormat:@"释放约 %@", amount]];
}

- (void)showRyzenMenu
{
    NSMenu *m = [[NSMenu alloc] init];
    NSArray *names = @[@"自适应调度（推荐）", @"静音 60℃", @"续航 55℃", @"性能 85℃"];
    for (NSUInteger i = 0; i < names.count; i++) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:names[i]
                                                    action:@selector(pickRyzen:)
                                             keyEquivalent:@""];
        it.target = self;
        it.tag = (NSInteger)i;
        it.state = ((NSInteger)i == self.ryzenIdx) ? NSControlStateValueOn : NSControlStateValueOff;
        [m addItem:it];
    }
    [m popUpMenuPositioningItem:nil atLocation:NSMakePoint(NSWidth(self.win.contentView.bounds) - 260, 260)
                      inView:self.win.contentView];
}

- (void)pickRyzen:(NSMenuItem *)sender
{
    NSArray *scripts = @[@"run_ryzenadj_autoscale.sh",
                         @"run_ryzenadj_performance60.sh",
                         @"run_ryzenadj_endurance.sh",
                         @"run_ryzenadj_performance.sh"];
    NSInteger i = sender.tag;
    if (i < 0 || i >= (NSInteger)scripts.count) return;
    [self runScript:scripts[i]];
}

- (void)runScript:(NSString *)name
{
    NSString *p = [[NSHomeDirectory() stringByAppendingPathComponent:@SCRIPT_DIR]
                   stringByAppendingPathComponent:name];
    if (![[NSFileManager defaultManager] fileExistsAtPath:p]) { NSBeep(); return; }
    NSTask *t = [[NSTask alloc] init];
    t.launchPath = @"/bin/zsh";
    t.arguments = @[p];
    t.standardOutput = [NSPipe pipe];
    t.standardError = [NSPipe pipe];
    @try { [t launch]; } @catch (NSException *e) { NSBeep(); return; }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [self refreshState]; });
}

- (void)showStatusText:(id)sender
{
    NSString *p = [[NSHomeDirectory() stringByAppendingPathComponent:@SCRIPT_DIR]
                   stringByAppendingPathComponent:@"show_ryzenadj_status.sh"];
    NSTask *t = [[NSTask alloc] init];
    t.launchPath = @"/bin/zsh";
    t.arguments = @[p];
    NSPipe *pipe = [NSPipe pipe];
    t.standardOutput = pipe;
    t.standardError = pipe;
    @try { [t launch]; } @catch (NSException *e) { return; }
    NSData *d = [pipe.fileHandleForReading readDataToEndOfFile];
    [t waitUntilExit];

    NSAlert *al = [[NSAlert alloc] init];
    al.messageText = @"RyzenAdj 当前状态";
    al.informativeText = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"无输出";
    [al addButtonWithTitle:@"好"];
    [al runModal];
}

- (void)backupTemplates:(id)sender
{
    NSString *err = nil;
    NSString *out = SysCall(@"BACKUP", 45, &err);
    if (!out) { [self alertTitle:@"备份失败" body:err ?: @"未知原因"]; return; }

    NSArray *f = [out componentsSeparatedByString:@"|"];
    NSString *dir = f.count > 0 ? f[0] : @"";
    NSString *n = f.count > 1 ? f[1] : @"?";

    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = @"模板已备份";
    a.informativeText = [NSString stringWithFormat:@"位置：%@\n共 %@ 个文件", dir, n];
    [a addButtonWithTitle:@"在访达里打开"];
    [a addButtonWithTitle:@"好"];
    if ([a runModal] == NSAlertFirstButtonReturn)
        [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:dir]];
}

- (void)abortEnroll:(id)sender
{
    NSString *r = FPSend(@"ENROLL_ABORT", 3);
    if (![r isEqualToString:@"OK"]) NSBeep();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [self refreshState]; });
}

/* ---------- 详情窗口 ---------- */

- (void)showText:(NSString *)title body:(NSString *)text
{
    NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 820, 560)
        styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable)
        backing:NSBackingStoreBuffered defer:NO];
    w.title = title;
    w.releasedWhenClosed = NO;
    [w center];
    if (!self.extraWindows) self.extraWindows = [NSMutableArray array];
    [self.extraWindows addObject:w];

    NSScrollView *sv = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 820, 560)];
    sv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    sv.hasVerticalScroller = YES;
    sv.drawsBackground = YES;

    NSTextView *tv = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 820, 560)];
    tv.editable = NO;
    tv.selectable = YES;
    tv.font = [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightRegular];
    tv.textContainerInset = NSMakeSize(18, 16);
    tv.string = text;
    sv.documentView = tv;
    w.contentView = sv;
    [w makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

/* ---------- 驱动自检 ---------- */

/* 这台机器该有的那一套。缺哪个、缺了会怎样、怎么补，都写在这里，
 * 免得每次都要去翻 OpenCore 的 Kexts 目录。 */
static NSArray<NSArray<NSString *> *> *KextCatalog(void)
{
    /* 四列：名字 / 作用 / 怎么补 / 等级
     * 等级决定"缺了算不算问题"：必需 > 推荐 > 可选 > 二选一。
     * 这台机器装了 NootedRed，WhateverGreen 反而不能一起上（两者抢核显），
     * 所以标成"二选一"，缺了不算缺。 */
    return @[
      @[@"Lilu",              @"所有补丁的加载器，缺了什么都没有", @"Kexts 里放 Lilu.kext，加载顺序排第一", @"必需"],
      @[@"VirtualSMC",        @"SMC 模拟，缺了风扇/温度/电池全乱", @"放 VirtualSMC.kext，紧跟 Lilu", @"必需"],
      @[@"NootedRed",         @"AMD 核显（Cezanne）驱动，本机显示靠它", @"放 NootedRed.kext；与 WhateverGreen 二选一", @"必需"],
      @[@"WhateverGreen",     @"Intel/AMD 通用显卡补丁", @"NootedRed 已接管核显时不要再装，会冲突", @"二选一"],
      @[@"AppleALC",          @"声卡（ALC 系列）", @"放 AppleALC.kext，boot-args 加 alcid=<布局>", @"必需"],
      @[@"SMCBatteryManager", @"电池电量与充电状态", @"放 SMCBatteryManager.kext", @"推荐"],
      @[@"VoodooI2C",         @"I2C 触控板总线", @"放 VoodooI2C.kext", @"推荐"],
      @[@"VoodooI2CHID",      @"I2C HID 设备（触控板）", @"放 VoodooI2CHID.kext", @"推荐"],
      @[@"AirportItlwm",      @"Intel 无线网卡（AX210）", @"放对应 macOS 版本的 AirportItlwm.kext", @"必需"],
      @[@"IntelBluetoothFirmware", @"Intel 蓝牙固件", @"配 IntelBTPatcher + IntelBluetoothFirmware", @"推荐"],
      @[@"SMCProcessor",      @"CPU 温度传感器", @"放 SMCProcessor.kext", @"可选"],
      @[@"SMCSuperIO",        @"风扇转速", @"放 SMCSuperIO.kext", @"可选"],
      @[@"VoodooPS2Controller", @"PS/2 键盘与触控板", @"本机是 I2C 触控板时不必装", @"可选"],
      @[@"USBToolBox",        @"USB 端口映射", @"放 USBToolBox.kext + UTBMap.kext", @"可选"],
      @[@"UTBMap",            @"USB 端口表", @"由 USBToolBox 生成，跟着机型走", @"可选"],
      @[@"NVMeFix",           @"NVMe 电源管理 / 兼容性", @"放 NVMeFix.kext", @"可选"],
      @[@"RestrictEvents",    @"屏蔽无关的 CPU 型号告警", @"放 RestrictEvents.kext", @"可选"],
      @[@"CPUFriend",         @"自定义 CPU 电源曲线", @"放 CPUFriend + CPUFriendDataProvider", @"可选"],
      @[@"HibernationFixup",  @"休眠兼容（S3/S4）", @"放 HibernationFixup.kext", @"可选"],
      @[@"BrightnessKeys",    @"亮度快捷键", @"放 BrightnessKeys.kext", @"可选"],
      @[@"RealtekRTL8111",    @"有线网卡", @"本机没这个网卡就不用装", @"可选"],
      @[@"itlwm",             @"Intel 无线网卡（以太网方式）", @"与 AirportItlwm 二选一，另配 HeliPort", @"二选一"],
    ];
}

- (NSString *)kextReport
{
    NSString *err = nil;
    NSString *raw = SysCall(@"KEXT", 12, &err);
    if (!raw) return [NSString stringWithFormat:@"读不到驱动列表：%@", err ?: @"kmutil 调用失败"];

    NSMutableDictionary<NSString *, NSString *> *loaded = [NSMutableDictionary dictionary];
    for (NSArray *rec in SplitRecords(raw)) {
        if (rec.count >= 2) loaded[rec[0]] = rec.count > 1 ? rec[1] : @"";
    }

    NSMutableString *s = [NSMutableString string];
    NSInteger ok = 0, miss = 0, missMust = 0;
    NSMutableString *missingFix = [NSMutableString string];

    [s appendString:@"驱动自检（对照这台机器应该有的那一套）\n"];
    [s appendString:@"──────────────────────────────────────────────\n\n"];

    for (NSArray<NSString *> *row in KextCatalog()) {
        NSString *name = row[0], *why = row[1], *fix = row[2], *level = row[3];
        NSString *ver = loaded[name];
        if (ver) {
            ok++;
            [s appendFormat:@"✅ %-20s %-9s %@ · %@\n", name.UTF8String,
                           ver.length ? ver.UTF8String : "-", level, why];
        } else {
            miss++;
            if ([level isEqualToString:@"必需"]) missMust++;
            [s appendFormat:@"%@ %-20s %-9s %@ · %@\n      修：%@\n",
                           [level isEqualToString:@"必需"] ? @"❌" : @"○", name.UTF8String,
                           "-", level, why, fix];
            if ([level isEqualToString:@"必需"])
                [missingFix appendFormat:@"· %@ —— %@\n", name, fix];
        }
    }

    [s appendFormat:@"\n──────────────────────────────────────────────\n"
                   @"已加载 %ld 个 · 未加载 %ld 个 · 其中必需项缺 %ld 个\n",
                   (long)ok, (long)miss, (long)missMust];

    if (missMust == 0) {
        [s appendString:@"\n必需的那几样都在。下面标 ○ 的是可选件，本机没对应硬件就不用管。\n"];
    } else {
        [s appendString:@"\n下面这些是必需项，缺了会有功能直接不可用：\n"];
        [s appendString:missingFix];
        [s appendString:@"\n补完记得清一次 NVRAM 再开机，OpenCore 才会重新注入。\n"];
    }
    [s appendString:@"\n另外两点经验：\n"
                  "· NootedRed 与 WhateverGreen 抢核显，只留一个\n"
                  "· 声卡型号对得上但没声音，先查 boot-args 里的 alcid\n"];

    [s appendString:@"\n── 原始加载列表 ──\n"];
    for (NSArray *rec in SplitRecords(raw)) {
        if (rec.count >= 3) [s appendFormat:@"%-26s %-10s idx=%s\n",
                             [rec[0] UTF8String], [rec[1] UTF8String], [rec[2] UTF8String]];
    }

    /* 顺手把结论写进日志，方便以后翻 */
    NSLog(@"[kext] loaded=%ld missing=%ld", (long)ok, (long)miss);
    return s;
}

- (void)showKextDetail:(id)sender
{
    NSString *rep = [self kextReport];
    if ([rep hasPrefix:@"读不到驱动列表"]) { [self alertTitle:@"驱动自检" body:rep]; return; }
    [self showText:@"硬件与驱动 · 自检" body:rep];
}

/* ---------- 硬件概览 ---------- */

static NSString *SysctlStr(const char *key)
{
    char buf[512] = {0};
    size_t len = sizeof buf;
    if (sysctlbyname(key, buf, &len, NULL, 0) != 0) return @"-";
    return [NSString stringWithUTF8String:buf] ?: @"-";
}

static long long SysctlLL(const char *key)
{
    long long v = 0;
    size_t len = sizeof v;
    if (sysctlbyname(key, &v, &len, NULL, 0) != 0) return 0;
    return v;
}

- (void)showHardware:(id)sender
{
    NSMutableString *s = [NSMutableString string];

    NSString *cpu = SysctlStr("machdep.cpu.brand_string");
    long long ncpu = SysctlLL("hw.ncpu");
    long long nphys = SysctlLL("hw.physicalcpu");
    long long mem = SysctlLL("hw.memsize");

    [s appendString:@"处理器\n"];
    [s appendFormat:@"  型号      %@\n", cpu];
    [s appendFormat:@"  核心      %lld 物理 / %lld 逻辑\n", nphys, ncpu];
    [s appendFormat:@"  架构      %@\n", SysctlStr("hw.machine")];
    [s appendFormat:@"  缓存行    %lld 字节\n\n", SysctlLL("hw.cachelinesize")];

    [s appendString:@"内存\n"];
    [s appendFormat:@"  容量      %.1f GB\n", mem / 1073741824.0];
    vm_statistics64_data_t vm;
    mach_msg_type_number_t cnt = HOST_VM_INFO64_COUNT;
    if (host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&vm, &cnt) == KERN_SUCCESS) {
        double page = 4096.0;
        double free_mb = vm.free_count * page / 1048576.0;
        double active_mb = vm.active_count * page / 1048576.0;
        double wired_mb = vm.wire_count * page / 1048576.0;
        double comp_mb = vm.compressor_page_count * page / 1048576.0;
        [s appendFormat:@"  空闲      %.0f MB\n", free_mb];
        [s appendFormat:@"  活跃      %.0f MB\n", active_mb];
        [s appendFormat:@"  联动      %.0f MB\n", wired_mb];
        [s appendFormat:@"  压缩      %.0f MB\n\n", comp_mb];
    }

    [s appendString:@"存储\n"];
    struct statfs fs;
    if (statfs("/", &fs) == 0) {
        double total = (double)fs.f_blocks * fs.f_bsize / 1073741824.0;
        double freeb = (double)fs.f_bavail * fs.f_bsize / 1073741824.0;
        [s appendFormat:@"  宗卷      %s\n", fs.f_mntonname];
        [s appendFormat:@"  文件系统  %s\n", fs.f_fstypename];
        [s appendFormat:@"  容量      %.0f GB（可用 %.0f GB，已用 %.0f%%）\n\n",
                       total, freeb, total > 0 ? (total - freeb) / total * 100 : 0];
    }

    [s appendString:@"显示与网络\n"];
    [s appendFormat:@"  系统      macOS %@（%@）\n",
                   [[NSProcessInfo processInfo] operatingSystemVersionString],
                   SysctlStr("kern.osversion")];

    NSString *sp = ReadText(@"");   /* 占位，避免编译器抱怨未使用 */
    (void)sp;

    [self showText:@"硬件概览" body:s];
}

/* ---------- EFI ---------- */

- (void)efiPanel:(id)sender
{
    NSString *err = nil;
    NSString *raw = SysCall(@"ESP", 20, &err);
    if (!raw) { [self alertTitle:@"找不到 EFI 分区" body:err ?: @"diskutil 失败"]; return; }

    NSArray *recs = SplitRecords(raw);
    if (recs.count == 0) { [self alertTitle:@"没有 EFI 分区" body:@"diskutil 没列出 EFI System Partition"]; return; }

    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = @"EFI 分区";
    NSMutableString *info = [NSMutableString string];
    for (NSArray *r in recs) {
        NSString *disk = r.count > 0 ? r[0] : @"";
        NSString *mnt = r.count > 1 ? r[1] : @"-";
        [info appendFormat:@"%@   %@\n", disk, [mnt isEqualToString:@"-"] ? @"（未挂载）" : mnt];
    }
    [info appendString:@"\n挂载后可以直接在访达里改 config.plist 和 Kexts。\n"
                       "改完记得先在 OpenCore 里保存，再点「卸载」。"];
    a.informativeText = info;
    [a addButtonWithTitle:@"挂载"];
    [a addButtonWithTitle:@"卸载"];
    [a addButtonWithTitle:@"取消"];

    NSModalResponse r = [a runModal];
    if (r == NSAlertThirdButtonReturn) return;

    NSString *disk = [recs.firstObject[0] copy];
    NSString *e2 = nil;
    if (r == NSAlertFirstButtonReturn) {
        NSString *mnt = SysCall([NSString stringWithFormat:@"MOUNT %@", disk], 30, &e2);
        if (!mnt) { [self alertTitle:@"挂载失败" body:e2 ?: @"未知原因"]; return; }
        [self alertTitle:@"EFI 已挂载" body:mnt];
        [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:mnt]];
    } else {
        NSString *ok = SysCall([NSString stringWithFormat:@"UNMOUNT %@", disk], 30, &e2);
        [self alertTitle:(ok ? @"已卸载" : @"卸载失败") body:(ok ? disk : (e2 ?: @"未知原因"))];
    }
}


/* ---------- 状态栏 ---------- */

- (void)buildStatusItem
{
    self.status = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    NSImage *img = [NSImage imageWithSystemSymbolName:@"touchid" accessibilityDescription:@"本机控制台"];
    if (!img) img = [NSImage imageWithSystemSymbolName:@"hand.point.up.left" accessibilityDescription:@"本机控制台"];
    img.template = YES;
    self.status.button.image = img;
    self.status.button.toolTip = @"本机控制台";

    NSMenu *m = [[NSMenu alloc] init];
    m.delegate = self;

    NSMenuItem *head = [[NSMenuItem alloc] initWithTitle:@"本机控制台" action:nil keyEquivalent:@""];
    head.enabled = NO;
    [m addItem:head];
    [m addItem:[NSMenuItem separatorItem]];

    [m addItem:[self menuItem:@"打开控制台…" action:@selector(openWindow:) key:@"o"]];
    [m addItem:[self menuItem:@"录入指纹…" action:@selector(enrollFromMenu:) key:@"e"]];
    [m addItem:[NSMenuItem separatorItem]];

    NSMenuItem *ry = [[NSMenuItem alloc] initWithTitle:@"温控档位" action:nil keyEquivalent:@""];
    NSMenu *sub = [[NSMenu alloc] init];
    NSArray *names = @[@"自适应调度（推荐）", @"静音 60℃", @"续航 55℃", @"性能 85℃"];
    for (NSUInteger i = 0; i < names.count; i++) {
        NSMenuItem *it = [self menuItem:names[i] action:@selector(pickRyzen:) key:@""];
        it.tag = (NSInteger)i;
        [sub addItem:it];
    }
    [sub addItem:[NSMenuItem separatorItem]];
    [sub addItem:[self menuItem:@"查看当前状态…" action:@selector(showStatusText:) key:@""]];
    ry.submenu = sub;
    [m addItem:ry];

    [m addItem:[NSMenuItem separatorItem]];
    [m addItem:[self menuItem:@"退出" action:@selector(quit:) key:@"q"]];

    self.status.menu = m;
}

- (NSMenuItem *)menuItem:(NSString *)title action:(SEL)sel key:(NSString *)key
{
    NSMenuItem *i = [[NSMenuItem alloc] initWithTitle:title action:sel keyEquivalent:key];
    i.target = self;
    return i;
}

- (void)enrollFromMenu:(id)s { FpcEnrollShowWindow(); }
- (void)quit:(id)s           { [NSApp terminate:nil]; }

- (void)menuWillOpen:(NSMenu *)menu
{
    [self refreshState];
    /* 勾选当前温控档 */
    NSMenu *sub = [[menu itemAtIndex:5] submenu];
    for (NSMenuItem *it in sub.itemArray)
        if (it.action == @selector(pickRyzen:))
            it.state = (it.tag == self.ryzenIdx) ? NSControlStateValueOn : NSControlStateValueOff;
}

/* ---------- 界面 ---------- */

- (NSTextField *)label:(NSString *)s frame:(NSRect)f font:(CGFloat)sz weight:(NSFontWeight)w color:(NSColor *)c
{
    NSTextField *t = [[NSTextField alloc] initWithFrame:f];
    t.stringValue = s;
    t.font = [NSFont systemFontOfSize:sz weight:w];
    t.textColor = c ?: NSColor.labelColor;
    t.bezeled = NO;
    t.drawsBackground = NO;
    t.editable = NO;
    t.selectable = NO;
    return t;
}

- (void)buildWindow
{
    NSRect frame = NSMakeRect(0, 0, 1120, 760);
    self.win = [[NSWindow alloc] initWithContentRect:frame
        styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                   NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable)
        backing:NSBackingStoreBuffered defer:NO];
    self.win.title = @"本机控制台";
    self.win.releasedWhenClosed = NO;
    self.win.minSize = NSMakeSize(940, 620);
    [self.win center];

    NSView *root = self.win.contentView;

    /* ---- 左栏 ---- */
    NSVisualEffectView *side = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, 236, 760)];
    side.material = NSVisualEffectMaterialSidebar;
    side.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    side.autoresizingMask = NSViewHeightSizable;
    [root addSubview:side];

    NSImageView *logo = [[NSImageView alloc] initWithFrame:NSMakeRect(18, 700, 34, 34)];
    logo.image = NSApp.applicationIconImage;
    logo.imageScaling = NSImageScaleProportionallyUpOrDown;
    [side addSubview:logo];
    [side addSubview:[self label:@"本机控制台" frame:NSMakeRect(60, 712, 160, 18)
                            font:14 weight:NSFontWeightSemibold color:nil]];
    [side addSubview:[self label:@"控制中心 · v2.0" frame:NSMakeRect(60, 696, 160, 14)
                            font:10 weight:NSFontWeightRegular color:NSColor.secondaryLabelColor]];

    /* 搜索框（只做样子，点着能过滤） */
    NSSearchField *search = [[NSSearchField alloc] initWithFrame:NSMakeRect(14, 654, 208, 26)];
    search.placeholderString = @"搜索功能";
    search.target = self;
    search.action = @selector(searchChanged:);
    [side addSubview:search];

    /* 导航 */
    NSArray *nav = @[ @"总览", @"实时监控", @"指纹解锁", @"硬件与驱动", @"清理与空间", @"高级功能", @"性能温控", @"EFI 与备份" ];
    NSArray *keys = @[ @"", @"实时监控", @"指纹与解锁", @"硬件与驱动", @"清理与空间", @"高级功能", @"性能与输入", @"EFI 与备份" ];
    CGFloat y = 610;
    NSMutableArray *btns = [NSMutableArray array];
    for (NSUInteger i = 0; i < nav.count; i++) {
        NSButton *b = [NSButton buttonWithTitle:nav[i] target:self action:@selector(navClicked:)];
        b.frame = NSMakeRect(14, y, 208, 30);
        b.bezelStyle = NSBezelStyleRecessed;
        b.tag = (NSInteger)i;
        b.alignment = NSTextAlignmentLeft;
        b.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
        [side addSubview:b];
        [btns addObject:b];
        y -= 34;
    }

    /* 底部状态 */
    [side addSubview:[self label:@"● 指纹服务" frame:NSMakeRect(18, 40, 180, 14)
                            font:10 weight:NSFontWeightRegular color:NSColor.secondaryLabelColor]];
    [side addSubview:[self label:@"开机自启 · 常驻状态栏" frame:NSMakeRect(18, 22, 200, 14)
                            font:10 weight:NSFontWeightRegular color:NSColor.tertiaryLabelColor]];

    /* ---- 右侧 ---- */
    NSScrollView *sc = [[NSScrollView alloc] initWithFrame:NSMakeRect(236, 0, 884, 760)];
    sc.hasVerticalScroller = YES;
    sc.drawsBackground = NO;
    sc.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [root addSubview:sc];
    self.scroll = sc;

    NSView *doc = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 884, 100)];
    doc.autoresizingMask = NSViewWidthSizable;
    sc.documentView = doc;
    self.content = doc;

    /* 顶部标题区（不滚动） */
    NSView *head = [[NSView alloc] initWithFrame:NSMakeRect(236, 660, 884, 100)];
    head.autoresizingMask = NSViewWidthSizable;
    [root addSubview:head];
    self.headTitle = [self label:@"总览" frame:NSMakeRect(28, 52, 460, 30)
                           font:22 weight:NSFontWeightBold color:nil];
    [head addSubview:self.headTitle];
    self.headSub = [self label:@"指纹 · 驱动 · 清理 · 系统开关" frame:NSMakeRect(28, 32, 460, 16)
                         font:11 weight:NSFontWeightRegular color:NSColor.secondaryLabelColor];
    [head addSubview:self.headSub];
    sc.frame = NSMakeRect(236, 0, 884, 660);

    [self buildContent];
}

- (void)navClicked:(NSButton *)sender
{
    NSArray *keys = @[ @"", @"实时监控", @"指纹与解锁", @"硬件与驱动", @"清理与空间",
                       @"高级功能", @"性能与输入", @"EFI 与备份" ];
    NSArray *subs = @[ @"指纹 · 驱动 · 清理 · 系统开关",
                       @"CPU / 内存 / 网络 / 磁盘，2 秒刷新",
                       @"传感器状态、模板库、开机解锁",
                       @"硬件信息，以及 Kext 加载情况与补救方法",
                       @"缓存、日志、快照，删的都是可再生内容",
                       @"睡眠、启动、更新、音频摄像头这类开关",
                       @"RyzenAdj 的功耗与温度墙档位",
                       @"挂载 EFI、备份模板、恢复录入" ];
    NSInteger i = sender.tag;
    if (i < 0 || i >= (NSInteger)keys.count) return;
    NSString *k = keys[i];
    self.filter = k.length ? k : nil;
    self.headTitle.stringValue = sender.title;
    self.headSub.stringValue = subs[i];
    [self buildContent];
    [self scrollTop];
}

- (void)scrollTop
{
    CGFloat h = NSHeight(self.scroll.contentView.bounds);
    CGFloat total = NSHeight(self.content.frame);
    [self.scroll.contentView scrollToPoint:NSMakePoint(0, MAX(0, total - h))];
    [self.scroll reflectScrolledClipView:self.scroll.contentView];
}

- (void)searchChanged:(NSSearchField *)f
{
    self.searchText = f.stringValue;
    [self buildContent];
    [self scrollTop];
}

/* 按模型生成卡片墙 */
- (void)buildContent
{
    /* 记住"离顶部多远"，重建后还原，免得刷新一下就把人顶回顶部 */
    CGFloat keepFromTop = 0;
    BOOL hadLayout = (NSHeight(self.content.frame) > 1);
    if (hadLayout) {
        NSRect vis = self.scroll.contentView.bounds;
        keepFromTop = MAX(0, NSHeight(self.content.frame) - NSMaxY(vis));
    }

    for (NSView *v in [self.content.subviews copy]) [v removeFromSuperview];

    CGFloat W = self.scroll.bounds.size.width;
    if (W < 400) W = 884;
    CGFloat pad = 28, gap = 14;
    CGFloat cardW = (W - pad * 2 - gap) / 2;
    CGFloat cardH = 84;

    NSMutableArray *groups = [NSMutableArray array];
    for (Item *it in self.items) {
        if (self.filter && ![it.group isEqualToString:self.filter]) continue;
        if (self.searchText.length) {
            NSString *hay = [it.title stringByAppendingString:it.desc];
            if ([hay rangeOfString:self.searchText options:NSCaseInsensitiveSearch].location == NSNotFound)
                continue;
        }
        if (![groups containsObject:it.group]) [groups addObject:it.group];
    }

    CGFloat y = 0;   /* 先按 top-down 累加，最后整体翻转 */
    NSMutableArray *placed = [NSMutableArray array];

    for (NSString *g in groups) {
        NSTextField *h = [self label:g frame:NSMakeRect(pad, 0, 400, 18)
                               font:13 weight:NSFontWeightSemibold color:NSColor.secondaryLabelColor];
        [placed addObject:@[h, @(y)]];
        y += 26;

        NSInteger col = 0;
        for (Item *it in self.items) {
            if (![it.group isEqualToString:g]) continue;
            if (self.filter && ![it.group isEqualToString:self.filter]) continue;
            if (self.searchText.length) {
                NSString *hay = [it.title stringByAppendingString:it.desc];
                if ([hay rangeOfString:self.searchText options:NSCaseInsensitiveSearch].location == NSNotFound)
                    continue;
            }

            CGFloat x = pad + (cardW + gap) * (col % 2);
            CardView *card = [self cardFor:it frame:NSMakeRect(x, 0, cardW, cardH)];
            [placed addObject:@[card, @(y)]];
            if (col % 2 == 1) y += cardH + gap;
            col++;
        }
        if (col % 2 == 1) y += cardH + gap;
        y += 10;
    }

    CGFloat total = y + 20;
    CGFloat visH = NSHeight(self.scroll.contentView.bounds);
    if (total < visH) total = visH;      /* 内容少时贴顶，不要沉到底部 */
    self.content.frame = NSMakeRect(0, 0, W, total);

    /* 新内容默认停在顶部；已有布局则回到原来的位置 */
    CGFloat wantY = total - visH - (hadLayout ? keepFromTop : 0);
    wantY = MAX(0, MIN(wantY, MAX(0, total - visH)));

    for (NSArray *pair in placed) {
        NSView *v = pair[0];
        CGFloat top = [pair[1] floatValue];
        NSRect f = v.frame;
        f.origin.y = total - top - f.size.height;
        v.frame = f;
        [self.content addSubview:v];
    }

    [self.scroll.contentView scrollToPoint:NSMakePoint(0, wantY)];
    [self.scroll reflectScrolledClipView:self.scroll.contentView];
}

- (CardView *)cardFor:(Item *)it frame:(NSRect)f
{
    CardView *card = [[CardView alloc] initWithFrame:f];

    NSImageView *ic = [[NSImageView alloc] initWithFrame:NSMakeRect(16, f.size.height - 52, 36, 36)];
    NSImage *sym = [NSImage imageWithSystemSymbolName:it.symbol accessibilityDescription:nil];
    if (sym) {
        sym = [sym imageWithSymbolConfiguration:
               [NSImageSymbolConfiguration configurationWithPointSize:19 weight:NSFontWeightMedium]];
        sym.template = YES;
    }
    ic.image = sym;
    NSColor *tint = (it.state == ItemStateOff) ? [NSColor tertiaryLabelColor] : AccentPurple();
    ic.contentTintColor = tint;
    ic.imageScaling = NSImageScaleProportionallyDown;
    [card addSubview:ic];

    [card addSubview:[self label:it.title frame:NSMakeRect(62, f.size.height - 40, 170, 18)
                            font:13 weight:NSFontWeightSemibold color:nil]];
    NSTextField *d = [self label:it.desc frame:NSMakeRect(62, f.size.height - 60, f.size.width - 200, 15)
                            font:11 weight:NSFontWeightRegular color:NSColor.secondaryLabelColor];
    d.lineBreakMode = NSLineBreakByTruncatingTail;
    [card addSubview:d];

    /* 右侧：状态胶囊 + 按钮/开关 */
    Pill *pill = [[Pill alloc] initWithFrame:NSMakeRect(f.size.width - 118, f.size.height - 44, 100, 22)];
    pill.text = it.statusText ?: @"—";
    pill.state = it.state;
    pill.autoresizingMask = NSViewMinXMargin;
    [card addSubview:pill];
    it.pill = pill;
    it.descField = d;

    if (it.isToggle) {
        NSSwitch *sw = [[NSSwitch alloc] initWithFrame:NSMakeRect(f.size.width - 62, 14, 44, 24)];
        sw.state = it.toggleOn ? NSControlStateValueOn : NSControlStateValueOff;
        sw.target = self;
        sw.action = @selector(toggleChanged:);
        sw.autoresizingMask = NSViewMinXMargin;
        objc_setAssociatedObject(sw, "item", it, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [card addSubview:sw];
    } else if (it.buttonTitle.length) {
        NSButton *b = [NSButton buttonWithTitle:it.buttonTitle target:self action:@selector(cardAction:)];
        b.frame = NSMakeRect(f.size.width - 110, 12, 92, 26);
        b.bezelStyle = NSBezelStyleRounded;
        b.font = [NSFont systemFontOfSize:11 weight:NSFontWeightRegular];
        b.autoresizingMask = NSViewMinXMargin;
        objc_setAssociatedObject(b, "item", it, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [card addSubview:b];
    }
    return card;
}

- (void)cardAction:(NSButton *)b
{
    Item *it = objc_getAssociatedObject(b, "item");
    if (it.action) it.action();
}

- (void)toggleChanged:(NSSwitch *)s
{
    Item *it = objc_getAssociatedObject(s, "item");
    if (it.toggleAction) it.toggleAction(s.state == NSControlStateValueOn);
}

/* ---------- App 生命周期 ---------- */

- (void)applicationDidFinishLaunching:(NSNotification *)n
{
    self.filter = nil;
    self.searchText = @"";
    if (!getenv("FPC_NOSTATUS")) [self buildStatusItem];
    if (!getenv("FPC_NOWIN")) [self buildWindow];
    [self.win makeKeyAndOrderFront:nil];

    /* 便于截图 / 排查：FPC_PAGE=硬件与驱动 直接落到那一页 */
    if (getenv("FPC_PAGE")) {
        NSArray *keys = @[ @"", @"实时监控", @"指纹与解锁", @"硬件与驱动", @"清理与空间",
                           @"高级功能", @"性能与输入", @"EFI 与备份" ];
        NSString *want = @(getenv("FPC_PAGE"));
        NSUInteger idx = [keys indexOfObject:want];
        if (idx != NSNotFound) {
            self.filter = idx == 0 ? nil : keys[idx];
            self.headTitle.stringValue = idx == 0 ? @"总览" : want;
            NSArray *subs = @[ @"指纹 · 驱动 · 清理 · 系统开关",
                               @"CPU / 内存 / 网络 / 磁盘，2 秒刷新",
                               @"传感器状态、模板库、开机解锁",
                               @"硬件信息，以及 Kext 加载情况与补救方法",
                               @"缓存、日志、快照，删的都是可再生内容",
                               @"睡眠、启动、更新、音频摄像头这类开关",
                               @"RyzenAdj 的功耗与温度墙档位",
                               @"挂载 EFI、备份模板、恢复录入" ];
            if (idx < subs.count) self.headSub.stringValue = subs[idx];
        }
    }
    [NSApp activateIgnoringOtherApps:YES];

    /* 只在窗口可见时轻量刷新一次状态：全部走本地 socket，不起子进程、不弹授权框。
     * 窗口收起后停手，不占 CPU。 */
    __weak Console *ws = self;
    self.timer = [NSTimer scheduledTimerWithTimeInterval:12.0 repeats:YES block:^(NSTimer *t) {
        Console *s = ws;
        if (!s) return;
        if (!s.win.isVisible) return;
        [s refreshState];
    }];

    /* 监控页 2 秒一次，只在那一页可见时跑；其余页面不采样 */
    __weak Console *wm = self;
    self.monTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *t) {
        [wm updateMonitor];
    }];

    /* 先按默认值把卡片画出来，别等第一次采集完才显示窗口内容 */
    [self rebuildItems];
    [self refreshState];

    if (g_open_kext) [self showKextDetail:nil];
    if (g_open_hw)   [self showHardware:nil];

    /* 自检用：FPC_ACTION=kext|hw|efi 启动后直接打开对应面板 */
    if (getenv("FPC_ACTION")) {
        NSString *a = @(getenv("FPC_ACTION"));
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if ([a isEqualToString:@"kext"]) [self showKextDetail:nil];
            else if ([a isEqualToString:@"hw"]) [self showHardware:nil];
            else if ([a isEqualToString:@"efi"]) [self efiPanel:nil];
        });
    }
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)a { return NO; }
- (void)applicationWillTerminate:(NSNotification *)n
{
    [self.timer invalidate];
    [self.monTimer invalidate];
}

@end

static void buildMenuBar(void)
{
    NSMenu *bar = [[NSMenu alloc] init];
    NSMenuItem *appItem = [[NSMenuItem alloc] init];
    [bar addItem:appItem];
    NSMenu *app = [[NSMenu alloc] init];
    [app addItemWithTitle:@"关于本机控制台" action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
    [app addItem:[NSMenuItem separatorItem]];
    [app addItemWithTitle:@"隐藏" action:@selector(hide:) keyEquivalent:@"h"];
    [app addItem:[NSMenuItem separatorItem]];
    [app addItemWithTitle:@"退出" action:@selector(terminate:) keyEquivalent:@"q"];
    appItem.submenu = app;

    NSMenuItem *editItem = [[NSMenuItem alloc] init];
    [bar addItem:editItem];
    NSMenu *edit = [[NSMenu alloc] initWithTitle:@"编辑"];
    [edit addItemWithTitle:@"拷贝" action:@selector(copy:) keyEquivalent:@"c"];
    [edit addItemWithTitle:@"全选" action:@selector(selectAll:) keyEquivalent:@"a"];
    editItem.submenu = edit;

    [NSApp setMainMenu:bar];
}

int main(int argc, const char *argv[])
{
    @autoreleasepool {
        /* 命令行模式：不弹窗，直接把自检报告打到 stdout，方便贴到 issue 里 */
        for (int i = 1; i < argc; i++) {
            if (strcmp(argv[i], "--kext") == 0) {
                Console *c = [[Console alloc] init];
                printf("%s\n", [[c kextReport] UTF8String]);
                return 0;
            }
            if (strcmp(argv[i], "--ui-kext") == 0) g_open_kext = 1;
            if (strcmp(argv[i], "--ui-hw") == 0)   g_open_hw = 1;
        }

        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        buildMenuBar();
        static Console *c;
        c = [[Console alloc] init];
        app.delegate = c;
        [app run];
    }
    return 0;
}
