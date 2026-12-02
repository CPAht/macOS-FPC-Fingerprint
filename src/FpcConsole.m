/* FpcConsole.m —— 「本机控制台」v2.1
 *
 * 一个 App 管完这台 Ryzen 黑苹果的日常：
 *   指纹解锁 / 指纹录入 / 实时监控 / 驱动自检 / ACPI 与设备树体检
 *   EFI 挂载 / 缓存清理 / 睡眠与启动开关 / RyzenAdj 温控档位
 *
 * 界面照「Mac 管家」的路子：左导航 + 右侧卡片墙，浅紫底、白卡片、状态胶囊。
 * 所有特权动作都发给 root 守护进程 fpcd 执行，GUI 一次密码都不问。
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
#import <sys/mount.h>
#import <unistd.h>
#import <errno.h>

extern void FpcEnrollShowWindow(void);

#define FPC_SOCK     "/var/run/fpcd.sock"
#define SCRIPT_DIR   "Documents/codex/scripts"
#define RYZEN_STATE  "Library/Application Support/ryzenadj-macos"
#define kMetricsNote @"FpcMetricsChanged"

static int g_open_kext = 0;
static int g_open_hw   = 0;
static int g_open_acpi = 0;
static int g_open_efi  = 0;

/* ================================================================== */
/* 守护进程往返                                                        */
/* ================================================================== */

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
    char tmp[4096];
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

static NSString *Unescape(NSString *s)
{
    if (!s.length) return @"";
    s = [s stringByReplacingOccurrencesOfString:@"\\\\" withString:@"@@FPCBS@@"];
    s = [s stringByReplacingOccurrencesOfString:@"\\n" withString:@"\n"];
    s = [s stringByReplacingOccurrencesOfString:@"\\t" withString:@"\t"];
    s = [s stringByReplacingOccurrencesOfString:@"@@FPCBS@@" withString:@"\\"];
    return s;
}

static NSString *ReadText(NSString *rel)
{
    if (getenv("FPC_NOREAD")) return @"";
    NSString *p = [NSHomeDirectory() stringByAppendingPathComponent:rel];
    NSString *s = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:NULL];
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
}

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

static NSString *FormatBytes(unsigned long long b)
{
    if (b >= 1073741824ULL) return [NSString stringWithFormat:@"%.1f GB", (double)b / 1073741824.0];
    if (b >= 1048576ULL) return [NSString stringWithFormat:@"%.0f MB", (double)b / 1048576.0];
    if (b >= 1024ULL) return [NSString stringWithFormat:@"%.0f KB", (double)b / 1024.0];
    return [NSString stringWithFormat:@"%llu B", b];
}

static NSString *FormatRate(double v)
{
    if (v >= 1048576.0) return [NSString stringWithFormat:@"%.1f MB/s", v / 1048576.0];
    if (v >= 1024.0) return [NSString stringWithFormat:@"%.0f KB/s", v / 1024.0];
    return [NSString stringWithFormat:@"%.0f B/s", v];
}

static NSString *FormatRateShort(double v)
{
    if (v >= 1048576.0) return [NSString stringWithFormat:@"%.1fM", v / 1048576.0];
    if (v >= 1024.0) return [NSString stringWithFormat:@"%.0fK", v / 1024.0];
    return [NSString stringWithFormat:@"%.0fB", v];
}

/* ================================================================== */
/* 颜色与绘制                                                          */
/* ================================================================== */

static NSColor *SRGB(CGFloat r, CGFloat g, CGFloat b)
{
    return [NSColor colorWithSRGBRed:r green:g blue:b alpha:1.0];
}

static NSColor *SRGBA(CGFloat r, CGFloat g, CGFloat b, CGFloat a)
{
    return [NSColor colorWithSRGBRed:r green:g blue:b alpha:a];
}

static BOOL IsDarkAppearance(NSAppearance *ap)
{
    NSString *n = ap.name ?: @"";
    return [n containsString:@"Dark"];
}

static NSColor *Dyn(NSColor *light, NSColor *dark)
{
    return [NSColor colorWithName:nil dynamicProvider:^NSColor *(NSAppearance *ap) {
        return IsDarkAppearance(ap) ? dark : light;
    }];
}

static NSColor *C_BG(void)          { return Dyn(SRGB(0.966, 0.957, 0.986), SRGB(0.095, 0.092, 0.113)); }
static NSColor *C_SIDEBAR(void)     { return Dyn(SRGB(0.941, 0.925, 0.976), SRGB(0.128, 0.122, 0.150)); }
static NSColor *C_CARD(void)        { return Dyn(SRGBA(1, 1, 1, 0.94), SRGBA(0.165, 0.157, 0.192, 0.96)); }
static NSColor *C_CARD_HOVER(void)  { return Dyn(SRGBA(1, 1, 1, 1.0), SRGBA(0.190, 0.180, 0.222, 1.0)); }
static NSColor *C_BORDER(void)      { return Dyn(SRGBA(0.882, 0.863, 0.933, 0.95), SRGBA(0.255, 0.243, 0.290, 0.95)); }
static NSColor *C_SEP(void)         { return Dyn(SRGBA(0.867, 0.847, 0.918, 0.75), SRGBA(0.255, 0.243, 0.290, 0.55)); }
static NSColor *C_TEXT(void)        { return Dyn(SRGB(0.105, 0.094, 0.133), SRGB(0.945, 0.937, 0.965)); }
static NSColor *C_SUB(void)         { return Dyn(SRGB(0.404, 0.384, 0.451), SRGB(0.660, 0.643, 0.706)); }
static NSColor *C_TERT(void)        { return Dyn(SRGB(0.580, 0.557, 0.627), SRGB(0.470, 0.455, 0.514)); }
static NSColor *C_ACCENT(void)      { return Dyn(SRGB(0.478, 0.337, 0.855), SRGB(0.690, 0.600, 1.000)); }
static NSColor *C_ACCENT_SOFT(void) { return Dyn(SRGB(0.933, 0.906, 0.996), SRGB(0.205, 0.176, 0.286)); }
static NSColor *C_GREEN(void)       { return Dyn(SRGB(0.153, 0.718, 0.365), SRGB(0.290, 0.851, 0.478)); }
static NSColor *C_ORANGE(void)      { return Dyn(SRGB(0.980, 0.596, 0.090), SRGB(1.000, 0.678, 0.180)); }
static NSColor *C_RED(void)         { return Dyn(SRGB(0.937, 0.267, 0.267), SRGB(1.000, 0.376, 0.376)); }
static NSColor *C_BLUE(void)        { return Dyn(SRGB(0.176, 0.478, 0.937), SRGB(0.357, 0.647, 1.000)); }

static NSImage *SymbolImage(NSString *name, CGFloat pt)
{
    NSImage *img = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    if (!img) return nil;
    NSImageSymbolConfiguration *cfg =
        [NSImageSymbolConfiguration configurationWithPointSize:pt weight:NSFontWeightMedium];
    img = [img imageWithSymbolConfiguration:cfg];
    img.template = YES;
    return img;
}

static void DrawText(NSString *s, NSRect r, NSFont *font, NSColor *color, NSTextAlignment align)
{
    NSMutableParagraphStyle *p = [[NSMutableParagraphStyle alloc] init];
    p.alignment = align;
    p.lineBreakMode = NSLineBreakByTruncatingTail;
    NSDictionary *at = @{ NSFontAttributeName: font,
                          NSForegroundColorAttributeName: color ?: C_TEXT(),
                          NSParagraphStyleAttributeName: p };
    [s drawInRect:r withAttributes:at];
}

static void DrawTextV(NSString *s, NSRect r, NSFont *font, NSColor *color, NSTextAlignment align)
{
    NSSize sz = [s sizeWithAttributes:@{ NSFontAttributeName: font }];
    CGFloat y = r.origin.y + (r.size.height - sz.height) / 2.0;
    DrawText(s, NSMakeRect(r.origin.x, y, r.size.width, sz.height + 1), font, color, align);
}

/* 关键修复：drawRect 之外调用 NSString drawInRect 只画进临时上下文，
 * 下一次重绘就消失——这就是"卡片白茫茫一片"的原因。
 * 所有页面文字必须是真正的 NSView 子类，在 drawRect 里绘制。 */
@interface LabelView : NSView
@property (nonatomic, copy) NSString *text;
@property (nonatomic, strong) NSFont *font;
@property (nonatomic, strong) NSColor *ink;
@property (nonatomic, assign) NSTextAlignment align;
@end

@implementation LabelView
- (BOOL)isFlipped { return YES; }
- (void)drawRect:(NSRect)dirty {
    NSMutableParagraphStyle *p = [[NSMutableParagraphStyle alloc] init];
    p.alignment = self.align;
    p.lineBreakMode = NSLineBreakByTruncatingTail;
    NSDictionary *at = @{ NSFontAttributeName:self.font ?: [NSFont systemFontOfSize:11],
                          NSForegroundColorAttributeName:self.ink ?: C_TEXT(),
                          NSParagraphStyleAttributeName:p };
    [(self.text ?: @"") drawInRect:self.bounds withAttributes:at];
}
@end

static void AddLabel(NSView *parent, NSString *s, NSRect r, NSFont *font, NSColor *color, NSTextAlignment align)
{
    LabelView *v = [[LabelView alloc] initWithFrame:r];
    v.text = s; v.font = font; v.ink = color; v.align = align;
    [parent addSubview:v];
}

/* ================================================================== */
/* 指标                                                                */
/* ================================================================== */

@interface MetricSnapshot : NSObject
@property (nonatomic, assign) double cpu, memPct, diskPct, netDown, netUp, cpuTemp, power;
@property (nonatomic, assign) unsigned long long memUsed, memTotal, diskUsed, diskTotal;
@property (nonatomic, assign) int gpu, gpuClk, gpuTemp, sensorOK, battery, charging, online, daemonOK;
@property (nonatomic, strong) NSDate *at;
@end

@implementation MetricSnapshot
- (NSString *)cpuText     { return self.online ? [NSString stringWithFormat:@"%.0f%%", self.cpu] : @"—"; }
- (NSString *)gpuText     { return (self.online && self.gpu >= 0) ? [NSString stringWithFormat:@"%d%%", self.gpu] : @"—"; }
- (NSString *)ramText     { return self.online ? [NSString stringWithFormat:@"%.0f%%", self.memPct] : @"—"; }
- (NSString *)ssdText     { return self.online ? [NSString stringWithFormat:@"%.0f%%", self.diskPct] : @"—"; }
- (NSString *)tempText    { return (self.cpuTemp > 1) ? [NSString stringWithFormat:@"%.0f°", self.cpuTemp] : @"—"; }
- (NSString *)powerText   { return (self.power > 0.05) ? [NSString stringWithFormat:@"%.0fW", self.power] : @"—"; }
- (NSString *)downText    { return self.online ? FormatRate(self.netDown) : @"—"; }
- (NSString *)upText      { return self.online ? FormatRate(self.netUp) : @"—"; }
- (NSString *)downShort   { return self.online ? FormatRateShort(self.netDown) : @"—"; }
- (NSString *)upShort     { return self.online ? FormatRateShort(self.netUp) : @"—"; }
- (NSString *)memDetail   {
    if (!self.online || self.memTotal == 0) return @"—";
    return [NSString stringWithFormat:@"%.1f / %.1f GB", self.memUsed / 1073741824.0, self.memTotal / 1073741824.0];
}
- (NSString *)diskDetail  {
    if (!self.online || self.diskTotal == 0) return @"—";
    return [NSString stringWithFormat:@"可用 %.0f GB / %.0f GB",
            (self.diskTotal - self.diskUsed) / 1073741824.0, self.diskTotal / 1073741824.0];
}
- (NSString *)batteryText {
    if (self.battery <= 0) return @"—";
    return [NSString stringWithFormat:@"%d%%%@", self.battery, self.charging ? @" ⚡" : @""];
}
@end

@interface MonitorHub : NSObject
@property (nonatomic, strong) MetricSnapshot *snap;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *cpuHist, *gpuHist, *netHist;
@property (nonatomic, assign) BOOL busy;
+ (instancetype)shared;
- (void)start;
- (void)refreshNow;
@end

static uint64_t g_prevBusy, g_prevTotal;
static int g_cpuPrev;
static uint64_t g_prevRx, g_prevTx;
static struct timespec g_prevNetT;
static int g_netPrev;

@implementation MonitorHub
+ (instancetype)shared
{
    static MonitorHub *h;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        h = [[MonitorHub alloc] init];
        h.snap = [[MetricSnapshot alloc] init];
        h.snap.gpu = -1;
        h.cpuHist = [NSMutableArray array];
        h.gpuHist = [NSMutableArray array];
        h.netHist = [NSMutableArray array];
    });
    return h;
}

- (void)start
{
    [self refreshNow];
    [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *t) {
        [self refreshNow];
    }];
}

- (void)refreshNow
{
    if (self.busy) return;
    self.busy = YES;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        MetricSnapshot *s = [[MetricSnapshot alloc] init];
        s.gpu = -1;
        s.at = [NSDate date];

        NSString *err = nil;
        NSString *r = SysCall(@"MON", 1.8, &err);
        if (r) {
            s.online = 1;
            s.daemonOK = 1;
            for (NSArray *rec in SplitRecords(r)) {
                if (rec.count < 2) continue;
                NSString *k = rec[0], *v = rec[1];
                if ([k isEqualToString:@"cpu"]) s.cpu = v.doubleValue;
                else if ([k isEqualToString:@"gpu"]) s.gpu = v.intValue;
                else if ([k isEqualToString:@"gpu_clk"]) s.gpuClk = v.intValue;
                else if ([k isEqualToString:@"gpu_temp"]) s.gpuTemp = v.intValue;
                else if ([k isEqualToString:@"mem_used"]) s.memUsed = strtoull(v.UTF8String, NULL, 10);
                else if ([k isEqualToString:@"mem_total"]) s.memTotal = strtoull(v.UTF8String, NULL, 10);
                else if ([k isEqualToString:@"mem_pct"]) s.memPct = v.doubleValue;
                else if ([k isEqualToString:@"disk_used"]) s.diskUsed = strtoull(v.UTF8String, NULL, 10);
                else if ([k isEqualToString:@"disk_total"]) s.diskTotal = strtoull(v.UTF8String, NULL, 10);
                else if ([k isEqualToString:@"disk_pct"]) s.diskPct = v.doubleValue;
                else if ([k isEqualToString:@"rx"]) s.netDown = v.doubleValue;
                else if ([k isEqualToString:@"tx"]) s.netUp = v.doubleValue;
                else if ([k isEqualToString:@"cpu_temp"]) s.cpuTemp = v.doubleValue;
                else if ([k isEqualToString:@"power"]) s.power = v.doubleValue;
                else if ([k isEqualToString:@"sensor"]) s.sensorOK = v.intValue;
                else if ([k isEqualToString:@"battery"]) s.battery = v.intValue;
                else if ([k isEqualToString:@"charging"]) s.charging = v.intValue;
            }
        } else {
            /* 守护进程没起来时退回本地采样：至少 CPU/内存/磁盘/网络还能动 */
            s.online = 1;   /* 本地采样也有数据，只是 daemonOK=0 */
            [self localSample:s];
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            self.snap = s;
            if (s.online) {
                [self.cpuHist addObject:@(s.cpu)];
                [self.gpuHist addObject:@(MAX(0, s.gpu))];
                [self.netHist addObject:@(s.netDown + s.netUp)];
            } else {
                [self.cpuHist addObject:@(0)];
                [self.gpuHist addObject:@(0)];
                [self.netHist addObject:@(0)];
            }
            while (self.cpuHist.count > 60) [self.cpuHist removeObjectAtIndex:0];
            while (self.gpuHist.count > 60) [self.gpuHist removeObjectAtIndex:0];
            while (self.netHist.count > 60) [self.netHist removeObjectAtIndex:0];
            self.busy = NO;
            [[NSNotificationCenter defaultCenter] postNotificationName:kMetricsNote object:self];
        });
    });
}

- (void)localSample:(MetricSnapshot *)s
{
    natural_t ncpu = 0;
    processor_info_array_t info = NULL;
    mach_msg_type_number_t cnt = 0;
    if (host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &ncpu, &info, &cnt) == KERN_SUCCESS) {
        uint64_t busy = 0, total = 0;
        processor_cpu_load_info_t ld = (processor_cpu_load_info_t)info;
        for (natural_t i = 0; i < ncpu; i++) {
            uint64_t u = ld[i].cpu_ticks[CPU_STATE_USER];
            uint64_t n = ld[i].cpu_ticks[CPU_STATE_NICE];
            uint64_t sy = ld[i].cpu_ticks[CPU_STATE_SYSTEM];
            uint64_t id = ld[i].cpu_ticks[CPU_STATE_IDLE];
            busy += u + n + sy;
            total += u + n + sy + id;
        }
        if (g_cpuPrev && total > g_prevTotal)
            s.cpu = (double)(busy - g_prevBusy) * 100.0 / (double)(total - g_prevTotal);
        g_prevBusy = busy; g_prevTotal = total; g_cpuPrev = 1;
        vm_deallocate(mach_task_self(), (vm_address_t)info, cnt * sizeof(integer_t));
    }

    vm_statistics64_data_t vm;
    mach_msg_type_number_t vc = HOST_VM_INFO64_COUNT;
    if (host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&vm, &vc) == KERN_SUCCESS) {
        uint64_t page = 4096;
        s.memUsed = (uint64_t)(vm.active_count + vm.wire_count + vm.compressor_page_count) * page;
        s.memTotal = (uint64_t)SysctlLL("hw.memsize");
        s.memPct = s.memTotal ? (double)s.memUsed * 100.0 / (double)s.memTotal : 0;
    }

    struct statfs fs;
    if (statfs("/", &fs) == 0) {
        s.diskTotal = (uint64_t)fs.f_blocks * (uint64_t)fs.f_bsize;
        uint64_t avail = (uint64_t)fs.f_bavail * (uint64_t)fs.f_bsize;
        s.diskUsed = s.diskTotal > avail ? s.diskTotal - avail : 0;
        s.diskPct = s.diskTotal ? (double)s.diskUsed * 100.0 / (double)s.diskTotal : 0;
    }

    uint64_t rx = 0, tx = 0;
    struct ifaddrs *ifa = NULL;
    if (getifaddrs(&ifa) == 0) {
        for (struct ifaddrs *p = ifa; p; p = p->ifa_next) {
            if (!p->ifa_addr || p->ifa_addr->sa_family != AF_LINK) continue;
            if (p->ifa_flags & IFF_LOOPBACK) continue;
            struct if_data *d = (struct if_data *)p->ifa_data;
            if (!d) continue;
            rx += d->ifi_ibytes;
            tx += d->ifi_obytes;
        }
        freeifaddrs(ifa);
    }
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    if (g_netPrev) {
        double dt = (double)(now.tv_sec - g_prevNetT.tv_sec) +
                    (double)(now.tv_nsec - g_prevNetT.tv_nsec) / 1e9;
        if (dt > 0.2) {
            s.netDown = (double)(rx - g_prevRx) / dt;
            s.netUp = (double)(tx - g_prevTx) / dt;
        }
    }
    g_prevRx = rx; g_prevTx = tx; g_prevNetT = now; g_netPrev = 1;
}
@end

/* ================================================================== */
/* 基础视图                                                            */
/* ================================================================== */

@interface FlippedView : NSView
@end
@implementation FlippedView
- (BOOL)isFlipped { return YES; }
@end

@interface BackgroundView : FlippedView
@end
@implementation BackgroundView
- (void)drawRect:(NSRect)dirty {
    [C_BG() setFill];
    NSRectFill(self.bounds);
}
@end

@interface ChromeView : FlippedView
@property (nonatomic, assign) BOOL rightBorder;
@property (nonatomic, assign) BOOL bottomBorder;
@end
@implementation ChromeView
- (void)drawRect:(NSRect)dirty {
    [C_SIDEBAR() setFill];
    NSRectFill(self.bounds);
    [C_SEP() setFill];
    if (self.rightBorder) NSRectFill(NSMakeRect(self.bounds.size.width - 1, 0, 1, self.bounds.size.height));
    if (self.bottomBorder) NSRectFill(NSMakeRect(0, self.bounds.size.height - 1, self.bounds.size.width, 1));
}
@end

@interface CardView : NSView
@property (nonatomic, assign) BOOL hover;
@end
@implementation CardView {
    NSTrackingArea *_track;
}
- (BOOL)isFlipped { return YES; }
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_track) [self removeTrackingArea:_track];
    _track = [[NSTrackingArea alloc] initWithRect:self.bounds
                                          options:(NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect)
                                            owner:self userInfo:nil];
    [self addTrackingArea:_track];
}
- (void)mouseEntered:(NSEvent *)e { self.hover = YES; [self setNeedsDisplay:YES]; }
- (void)mouseExited:(NSEvent *)e  { self.hover = NO;  [self setNeedsDisplay:YES]; }
- (void)drawRect:(NSRect)dirty {
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 0.5, 0.5)
                                                      xRadius:14 yRadius:14];
    [(self.hover ? C_CARD_HOVER() : C_CARD()) setFill];
    [p fill];
    [C_BORDER() setStroke];
    p.lineWidth = 1;
    [p stroke];
}
@end

typedef NS_ENUM(NSInteger, ItemState) {
    ItemStateOK = 0,
    ItemStateWarn,
    ItemStateOff,
    ItemStateInfo,
};

@interface Pill : NSView
@property (nonatomic, copy) NSString *text;
@property (nonatomic, assign) ItemState state;
@end
@implementation Pill
- (BOOL)isFlipped { return YES; }
- (void)setText:(NSString *)text { _text = [text copy]; [self setNeedsDisplay:YES]; }
- (void)setState:(ItemState)state { _state = state; [self setNeedsDisplay:YES]; }
- (NSColor *)tint {
    switch (self.state) {
        case ItemStateOK:   return C_GREEN();
        case ItemStateWarn: return C_ORANGE();
        case ItemStateInfo: return C_ACCENT();
        default:            return C_TERT();
    }
}
- (void)drawRect:(NSRect)dirty {
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:self.bounds
                                                      xRadius:self.bounds.size.height / 2
                                                      yRadius:self.bounds.size.height / 2];
    [[self.tint colorWithAlphaComponent:0.14] setFill];
    [p fill];
    [[self.tint colorWithAlphaComponent:0.35] setStroke];
    p.lineWidth = 1;
    [p stroke];

    CGFloat d = 5;
    NSRect dot = NSMakeRect(9, (self.bounds.size.height - d) / 2, d, d);
    [self.tint setFill];
    [[NSBezierPath bezierPathWithOvalInRect:dot] fill];

    NSFont *f = [NSFont systemFontOfSize:10.5 weight:NSFontWeightMedium];
    NSSize sz = [self.text sizeWithAttributes:@{ NSFontAttributeName: f }];
    DrawText(self.text, NSMakeRect(19, (self.bounds.size.height - sz.height) / 2, self.bounds.size.width - 24, sz.height + 1),
             f, self.tint, NSTextAlignmentLeft);
}
@end

@interface BadgeView : NSView
@property (nonatomic, copy) NSString *symbol;
@property (nonatomic, strong) NSColor *tint;
@end
@implementation BadgeView {
    NSImageView *_icon;
}
- (BOOL)isFlipped { return YES; }
- (instancetype)initWithFrame:(NSRect)f symbol:(NSString *)s tint:(NSColor *)t {
    if ((self = [super initWithFrame:f])) {
        _icon = [[NSImageView alloc] initWithFrame:NSMakeRect(9, 9, f.size.width - 18, f.size.height - 18)];
        _icon.imageScaling = NSImageScaleProportionallyDown;
        [self addSubview:_icon];
        self.symbol = s;
        self.tint = t;
    }
    return self;
}
- (void)setSymbol:(NSString *)symbol {
    _symbol = [symbol copy];
    _icon.image = SymbolImage(symbol, 18);
    _icon.contentTintColor = self.tint;
}
- (void)setTint:(NSColor *)tint {
    _tint = tint;
    _icon.contentTintColor = tint;
    [self setNeedsDisplay:YES];
}
- (void)drawRect:(NSRect)dirty {
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:10 yRadius:10];
    [[self.tint colorWithAlphaComponent:0.13] setFill];
    [p fill];
}
@end

@interface NavRow : NSView
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *symbol;
@property (nonatomic, assign) BOOL selected;
@property (nonatomic, weak) id target;
@property (nonatomic, assign) SEL action;
@end
@implementation NavRow {
    NSImageView *_icon;
    NSTextField *_label;
    NSTrackingArea *_track;
    BOOL _hover;
}
- (BOOL)isFlipped { return YES; }
- (instancetype)initWithFrame:(NSRect)f {
    if ((self = [super initWithFrame:f])) {
        _icon = [[NSImageView alloc] initWithFrame:NSMakeRect(11, (f.size.height - 17) / 2, 17, 17)];
        _icon.imageScaling = NSImageScaleProportionallyDown;
        [self addSubview:_icon];
        _label = [[NSTextField alloc] initWithFrame:NSMakeRect(38, (f.size.height - 18) / 2, f.size.width - 48, 18)];
        _label.bezeled = NO; _label.drawsBackground = NO; _label.editable = NO; _label.selectable = NO;
        _label.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium];
        [_label.cell setLineBreakMode:NSLineBreakByTruncatingTail];
        [self addSubview:_label];
    }
    return self;
}
- (void)setTitle:(NSString *)title { _title = [title copy]; _label.stringValue = title; }
- (void)setSymbol:(NSString *)symbol { _symbol = [symbol copy]; _icon.image = SymbolImage(symbol, 15); }
- (void)setSelected:(BOOL)selected {
    _selected = selected;
    _label.textColor = selected ? C_ACCENT() : C_TEXT();
    _icon.contentTintColor = selected ? C_ACCENT() : C_SUB();
    [self setNeedsDisplay:YES];
}
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_track) [self removeTrackingArea:_track];
    _track = [[NSTrackingArea alloc] initWithRect:self.bounds
                                          options:(NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect)
                                            owner:self userInfo:nil];
    [self addTrackingArea:_track];
}
- (void)mouseEntered:(NSEvent *)e { _hover = YES; [self setNeedsDisplay:YES]; }
- (void)mouseExited:(NSEvent *)e  { _hover = NO;  [self setNeedsDisplay:YES]; }
- (void)mouseDown:(NSEvent *)e {
    if (self.target && self.action) {
        [NSApp sendAction:self.action to:self.target from:self];
    }
}
- (void)drawRect:(NSRect)dirty {
    if (self.selected) {
        NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 2, 1) xRadius:8 yRadius:8];
        [C_ACCENT_SOFT() setFill];
        [p fill];
        [C_ACCENT() setFill];
        NSRectFill(NSMakeRect(2, 8, 3, self.bounds.size.height - 16));
    } else if (_hover) {
        NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 2, 1) xRadius:8 yRadius:8];
        [[C_TEXT() colorWithAlphaComponent:0.05] setFill];
        [p fill];
    }
}
@end

@interface ChipView : NSView
@property (nonatomic, copy) NSString *text;
@property (nonatomic, assign) ItemState state;
@end
@implementation ChipView
- (BOOL)isFlipped { return YES; }
- (void)setText:(NSString *)text { _text = [text copy]; [self setNeedsDisplay:YES]; }
- (void)setState:(ItemState)state { _state = state; [self setNeedsDisplay:YES]; }
- (NSColor *)tint {
    if (self.state == ItemStateOK) return C_GREEN();
    if (self.state == ItemStateWarn) return C_ORANGE();
    return C_SUB();
}
- (void)drawRect:(NSRect)dirty {
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:self.bounds
                                                      xRadius:self.bounds.size.height / 2
                                                      yRadius:self.bounds.size.height / 2];
    [C_CARD() setFill];
    [p fill];
    [C_BORDER() setStroke]; p.lineWidth = 1; [p stroke];

    CGFloat d = 6;
    NSRect dot = NSMakeRect(11, (self.bounds.size.height - d) / 2, d, d);
    [self.tint setFill];
    [[NSBezierPath bezierPathWithOvalInRect:dot] fill];

    NSFont *f = [NSFont systemFontOfSize:10.5 weight:NSFontWeightMedium];
    DrawTextV(self.text, NSMakeRect(23, 0, self.bounds.size.width - 30, self.bounds.size.height),
              f, C_SUB(), NSTextAlignmentLeft);
}
@end

@interface StatTileView : NSView
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *value;
@property (nonatomic, copy) NSString *sub;
@property (nonatomic, assign) double progress;
@property (nonatomic, strong) NSColor *tint;
@property (nonatomic, copy) NSString *symbol;
@end
@implementation StatTileView {
    NSImageView *_icon;
}
- (BOOL)isFlipped { return YES; }
- (instancetype)initWithFrame:(NSRect)f {
    if ((self = [super initWithFrame:f])) {
        _icon = [[NSImageView alloc] initWithFrame:NSMakeRect(f.size.width - 38, 15, 18, 18)];
        _icon.imageScaling = NSImageScaleProportionallyDown;
        _icon.contentTintColor = C_TERT();
        [self addSubview:_icon];
        _tint = C_ACCENT();
    }
    return self;
}
- (void)setSymbol:(NSString *)symbol { _symbol = [symbol copy]; _icon.image = SymbolImage(symbol, 14); }
- (void)setTint:(NSColor *)tint { _tint = tint; _icon.contentTintColor = tint; [self setNeedsDisplay:YES]; }
- (void)setTitle:(NSString *)title { _title = [title copy]; [self setNeedsDisplay:YES]; }
- (void)setValue:(NSString *)value { _value = [value copy]; [self setNeedsDisplay:YES]; }
- (void)setSub:(NSString *)sub { _sub = [sub copy]; [self setNeedsDisplay:YES]; }
- (void)setProgress:(double)progress { _progress = progress; [self setNeedsDisplay:YES]; }
- (void)drawRect:(NSRect)dirty {
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 0.5, 0.5) xRadius:14 yRadius:14];
    [C_CARD() setFill]; [p fill];
    [C_BORDER() setStroke]; p.lineWidth = 1; [p stroke];

    DrawTextV(self.title ?: @"", NSMakeRect(16, 12, self.bounds.size.width - 60, 18),
              [NSFont systemFontOfSize:11 weight:NSFontWeightMedium], C_SUB(), NSTextAlignmentLeft);
    DrawTextV(self.value ?: @"—", NSMakeRect(16, 30, self.bounds.size.width - 32, 38),
              [NSFont systemFontOfSize:23 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
    DrawTextV(self.sub ?: @"", NSMakeRect(16, self.bounds.size.height - 38, self.bounds.size.width - 32, 16),
              [NSFont systemFontOfSize:9.5 weight:NSFontWeightRegular], C_TERT(), NSTextAlignmentLeft);

    CGFloat barY = self.bounds.size.height - 16;
    NSRect track = NSMakeRect(16, barY, self.bounds.size.width - 32, 5);
    NSBezierPath *tp = [NSBezierPath bezierPathWithRoundedRect:track xRadius:2.5 yRadius:2.5];
    [[C_TEXT() colorWithAlphaComponent:0.07] setFill]; [tp fill];
    double pr = MAX(0, MIN(1, self.progress));
    if (pr > 0) {
        NSRect fill = track;
        fill.size.width = track.size.width * pr;
        NSBezierPath *fp = [NSBezierPath bezierPathWithRoundedRect:fill xRadius:2.5 yRadius:2.5];
        [self.tint setFill]; [fp fill];
    }
}
@end

@interface SparklineView : NSView
@property (nonatomic, copy) NSArray<NSNumber *> *values;
@property (nonatomic, strong) NSColor *tint;
@property (nonatomic, assign) double maxValue;
@end
@implementation SparklineView
- (BOOL)isFlipped { return YES; }
- (instancetype)initWithFrame:(NSRect)f {
    if ((self = [super initWithFrame:f])) {
        _tint = C_ACCENT();
        _maxValue = 100;
    }
    return self;
}
- (void)setValues:(NSArray<NSNumber *> *)values { _values = [values copy]; [self setNeedsDisplay:YES]; }
- (void)setTint:(NSColor *)tint { _tint = tint; [self setNeedsDisplay:YES]; }
- (void)drawRect:(NSRect)dirty {
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    [C_SEP() setFill];
    for (int i = 1; i < 4; i++) NSRectFill(NSMakeRect(0, h * i / 4.0, w, 1));

    NSArray *v = self.values;
    if (v.count < 2) return;
    double maxv = self.maxValue > 1 ? self.maxValue : 100;
    NSBezierPath *line = [NSBezierPath bezierPath];
    NSBezierPath *area = [NSBezierPath bezierPath];
    [area moveToPoint:NSMakePoint(0, h)];
    for (NSUInteger i = 0; i < v.count; i++) {
        double val = MAX(0, MIN(maxv, [(NSNumber *)v[i] doubleValue]));
        CGFloat x = w * (CGFloat)i / (CGFloat)(v.count - 1);
        CGFloat y = h - 4 - (CGFloat)(val / maxv) * (h - 8);
        if (i == 0) [line moveToPoint:NSMakePoint(x, y)];
        else [line lineToPoint:NSMakePoint(x, y)];
        [area lineToPoint:NSMakePoint(x, y)];
    }
    [area lineToPoint:NSMakePoint(w, h)];
    [area closePath];
    [[self.tint colorWithAlphaComponent:0.13] setFill];
    [area fill];

    [self.tint setStroke];
    line.lineWidth = 2.0;
    line.lineJoinStyle = NSLineJoinStyleRound;
    [line stroke];
}
@end

@interface ActionTileView : NSView
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *sub;
@property (nonatomic, copy) NSString *symbol;
@property (nonatomic, strong) NSColor *tint;
@property (nonatomic, copy) void (^action)(void);
@end
@implementation ActionTileView {
    NSImageView *_icon;
    NSTrackingArea *_track;
    BOOL _hover;
}
- (BOOL)isFlipped { return YES; }
- (instancetype)initWithFrame:(NSRect)f {
    if ((self = [super initWithFrame:f])) {
        _icon = [[NSImageView alloc] initWithFrame:NSMakeRect(15, 18, 20, 20)];
        _icon.imageScaling = NSImageScaleProportionallyDown;
        [self addSubview:_icon];
        _tint = C_ACCENT();
    }
    return self;
}
- (void)setSymbol:(NSString *)symbol { _symbol = [symbol copy]; _icon.image = SymbolImage(symbol, 17); }
- (void)setTint:(NSColor *)tint { _tint = tint; _icon.contentTintColor = tint; [self setNeedsDisplay:YES]; }
- (void)setTitle:(NSString *)title { _title = [title copy]; [self setNeedsDisplay:YES]; }
- (void)setSub:(NSString *)sub { _sub = [sub copy]; [self setNeedsDisplay:YES]; }
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_track) [self removeTrackingArea:_track];
    _track = [[NSTrackingArea alloc] initWithRect:self.bounds
                                          options:(NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect)
                                            owner:self userInfo:nil];
    [self addTrackingArea:_track];
}
- (void)mouseEntered:(NSEvent *)e { _hover = YES; [self setNeedsDisplay:YES]; }
- (void)mouseExited:(NSEvent *)e  { _hover = NO;  [self setNeedsDisplay:YES]; }
- (void)mouseDown:(NSEvent *)e { if (self.action) self.action(); }
- (void)drawRect:(NSRect)dirty {
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 0.5, 0.5) xRadius:14 yRadius:14];
    [( _hover ? C_CARD_HOVER() : C_CARD()) setFill]; [p fill];
    [C_BORDER() setStroke]; p.lineWidth = 1; [p stroke];

    {
        NSBezierPath *b = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(12, self.bounds.size.height / 2 - 20, 40, 40)
                                                          xRadius:10 yRadius:10];
        [[self.tint colorWithAlphaComponent:0.13] setFill];
        [b fill];
    }
    _icon.frame = NSMakeRect(24, self.bounds.size.height / 2 - 10, 20, 20);

    DrawTextV(self.title ?: @"", NSMakeRect(64, self.bounds.size.height / 2 - 22, self.bounds.size.width - 90, 20),
              [NSFont systemFontOfSize:12.5 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
    DrawTextV(self.sub ?: @"", NSMakeRect(64, self.bounds.size.height / 2 + 2, self.bounds.size.width - 90, 16),
              [NSFont systemFontOfSize:10 weight:NSFontWeightRegular], C_TERT(), NSTextAlignmentLeft);

    DrawTextV(@"›", NSMakeRect(self.bounds.size.width - 26, self.bounds.size.height / 2 - 12, 16, 24),
              [NSFont systemFontOfSize:16 weight:NSFontWeightMedium], C_TERT(), NSTextAlignmentCenter);
}
@end

@interface HeroView : NSView
@property (nonatomic, strong) MetricSnapshot *snap;
@property (nonatomic, copy) NSString *titleText;
@property (nonatomic, copy) NSString *subText;
@end
@implementation HeroView
- (BOOL)isFlipped { return YES; }
- (void)setSnap:(MetricSnapshot *)snap { _snap = snap; [self setNeedsDisplay:YES]; }
- (void)drawRect:(NSRect)dirty {
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 0.5, 0.5) xRadius:18 yRadius:18];
    NSGradient *g = [[NSGradient alloc] initWithStartingColor:C_ACCENT_SOFT() endingColor:C_CARD()];
    [g drawInBezierPath:p angle:0];

    [C_BORDER() setStroke]; p.lineWidth = 1; [p stroke];

    NSImage *icon = NSApp.applicationIconImage;
    [icon drawInRect:NSMakeRect(24, h / 2 - 28, 56, 56) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1];

    DrawTextV(self.titleText ?: @"本机控制台", NSMakeRect(96, 36, 420, 28),
              [NSFont systemFontOfSize:20 weight:NSFontWeightBold], C_TEXT(), NSTextAlignmentLeft);
    DrawTextV(self.subText ?: @"", NSMakeRect(96, 66, 460, 18),
              [NSFont systemFontOfSize:11 weight:NSFontWeightRegular], C_SUB(), NSTextAlignmentLeft);

    /* 在线小胶囊 */
    BOOL online = self.snap.daemonOK;
    NSRect pill = NSMakeRect(96, 94, 72, 20);
    NSBezierPath *pp = [NSBezierPath bezierPathWithRoundedRect:pill xRadius:10 yRadius:10];
    [[(online ? C_GREEN() : C_TERT()) colorWithAlphaComponent:0.14] setFill];
    [pp fill];
    [(online ? C_GREEN() : C_TERT()) setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(105, 102, 5, 5)] fill];
    DrawTextV(online ? @"守护进程在线" : @"守护进程离线", NSMakeRect(114, 94, 54, 20),
              [NSFont systemFontOfSize:9 weight:NSFontWeightMedium], online ? C_GREEN() : C_TERT(), NSTextAlignmentLeft);

    /* 右侧四个数 */
    NSArray *vals = @[ self.snap.cpuText ?: @"—", self.snap.gpuText ?: @"—",
                       self.snap.ramText ?: @"—", self.snap.ssdText ?: @"—" ];
    NSArray *labels = @[ @"CPU", @"GPU", @"内存", @"磁盘" ];
    CGFloat blockW = 4 * 104;
    CGFloat x0 = w - blockW - 24;
    [C_SEP() setFill];
    NSRectFill(NSMakeRect(x0 - 16, 30, 1, h - 60));
    for (int i = 0; i < 4; i++) {
        CGFloat x = x0 + i * 104;
        DrawTextV(vals[i], NSMakeRect(x, 42, 96, 34),
                  [NSFont systemFontOfSize:21 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentCenter);
        DrawTextV(labels[i], NSMakeRect(x, 78, 96, 16),
                  [NSFont systemFontOfSize:10 weight:NSFontWeightMedium], C_TERT(), NSTextAlignmentCenter);
    }
}
@end

@interface ToggleSwitch : NSControl
@property (nonatomic, assign) BOOL on;
@end
@implementation ToggleSwitch
- (BOOL)isFlipped { return YES; }
- (void)setOn:(BOOL)on { _on = on; [self setNeedsDisplay:YES]; }
- (void)mouseDown:(NSEvent *)e {
    self.on = !self.on;
    [self sendAction:self.action to:self.target];
}
- (void)drawRect:(NSRect)dirty {
    CGFloat h = self.bounds.size.height, w = self.bounds.size.width;
    NSRect track = NSMakeRect(0, (h - 22) / 2, w, 22);
    NSBezierPath *tp = [NSBezierPath bezierPathWithRoundedRect:track xRadius:11 yRadius:11];
    [(self.on ? C_ACCENT() : [C_TEXT() colorWithAlphaComponent:0.14]) setFill];
    [tp fill];

    CGFloat d = 18;
    CGFloat kx = self.on ? w - d - 2 : 2;
    NSRect knob = NSMakeRect(kx, (h - d) / 2, d, d);
    [[NSColor whiteColor] setFill];
    [[NSBezierPath bezierPathWithOvalInRect:knob] fill];
    [[NSColor colorWithWhite:0 alpha:0.12] setStroke];
    NSBezierPath *kp = [NSBezierPath bezierPathWithOvalInRect:knob];
    kp.lineWidth = 0.5; [kp stroke];
}
@end

/* ================================================================== */
/* 守护进程数据模型                                                    */
/* ================================================================== */

@interface RecSet : NSObject
@property (nonatomic, strong) NSArray<NSArray<NSString *> *> *rows;
+ (instancetype)with:(NSString *)raw;
- (NSArray *)row:(NSInteger)i;
- (NSString *)get:(NSInteger)i key:(NSString *)k;
@end
@implementation RecSet
+ (instancetype)with:(NSString *)raw {
    RecSet *r = [RecSet new];
    r.rows = SplitRecords(raw ?: @"");
    return r;
}
- (NSArray *)row:(NSInteger)i { return (i >= 0 && i < (NSInteger)self.rows.count) ? self.rows[i] : nil; }
- (NSString *)get:(NSInteger)i key:(NSString *)k {
    for (NSArray *r in self.rows) if (r.count >= 2 && [r[0] isEqualToString:k]) return r[1];
    return nil;
}
@end

@interface ACPIReport : NSObject
@property (nonatomic, copy) NSString *cfgPath, *model, *bootargs;
@property (nonatomic, assign) int hasCfg, acpiEnabled, acpiTotal, kextEnabled, kextTotal;
@property (nonatomic, strong) NSArray *tables, *nodes, *checks, *pci;
+ (instancetype)parse:(NSString *)raw;
@end
@implementation ACPIReport
+ (instancetype)parse:(NSString *)raw {
    ACPIReport *r = [ACPIReport new];
    r.tables = @[]; r.nodes = @[]; r.checks = @[]; r.pci = @[];
    NSArray *sec = [(raw ?: @"") componentsSeparatedByString:@"##"];
    if (sec.count) {
        NSArray *first = SplitRecords(sec[0]);
        if (first.count && ((NSArray *)first[0]).count >= 8) {
            NSArray *c = (NSArray *)first[0];
            r.cfgPath = c[0]; r.model = c[1]; r.bootargs = c[2];
            r.hasCfg = [c[3] intValue]; r.acpiEnabled = [c[4] intValue]; r.acpiTotal = [c[5] intValue];
            r.kextEnabled = [c[6] intValue]; r.kextTotal = [c[7] intValue];
        }
    }
    for (NSInteger s = 1; s < (NSInteger)sec.count; s++) {
        NSMutableArray *out = [NSMutableArray array];
        for (NSArray *row in SplitRecords(sec[s])) {
            if (row.count < 2) continue;
            NSString *tag = row[0];
            if ([tag isEqualToString:@"T"] || [tag isEqualToString:@"N"] ||
                [tag isEqualToString:@"C"] || [tag isEqualToString:@"P"]) [out addObject:row];
        }
        if (s == 1) r.tables = out;
        else if (s == 2) r.nodes = out;
        else if (s == 3) r.pci = out;
        else if (s == 4) r.checks = out;
    }
    return r;
}
@end

typedef NS_ENUM(NSInteger, PageID) {
    PageOverview = 0, PageMonitor, PageKext, PageAcpi,
    PageEfi, PageFinger, PageClean, PageSwitch, PageOC
};

/* ================================================================== */
/* 主控制器                                                            */
/* ================================================================== */

@interface ConsoleController : NSObject <NSWindowDelegate>
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) BackgroundView *content;
@property (nonatomic, strong) NSScrollView *scroll;
@property (nonatomic, strong) NSMutableArray<NavRow *> *navRows;
@property (nonatomic, assign) PageID page;
@property (nonatomic, strong) RecSet *status;
@property (nonatomic, strong) ACPIReport *acpi;
@property (nonatomic, strong) NSString *kextRaw, *espRaw, *ocRaw;
@property (nonatomic, assign) BOOL loading;
@property (nonatomic, strong) NSStatusItem *barItem;
@property (nonatomic, strong) NSPopover *barPopover;
@property (nonatomic, assign) CGFloat contentW;
- (void)showPage:(PageID)p;
- (void)refresh;
@end

/* 面板数据：SYS PANEL 一次拿全，和 MON 分开（PANEL 有 osascript，较慢） */
@interface PanelState : NSObject
@property (nonatomic, assign) int vol, bri, wifi, bt, vpn, battery, charging;
@property (nonatomic, copy) NSString *wifiName;
+ (instancetype)shared;
- (void)refresh;
@end

/* 页面渲染与状态栏 */
@interface ConsoleController (Pages)
- (void)renderKext:(CGFloat)w;
- (void)renderAcpi:(CGFloat)w;
- (void)renderEfi:(CGFloat)w;
- (void)renderFinger:(CGFloat)w;
- (void)renderClean:(CGFloat)w;
- (void)renderSwitch:(CGFloat)w;
- (void)renderOC:(CGFloat)w;
- (void)quickAction:(NSString *)key;
- (void)efiAction:(NSString *)key dev:(NSString *)dev;
- (void)buildStatusBar;
- (void)updateStatusBar;
@end

@class PanelState, NetStrip;
@interface StatusPanelView : FlippedView
@end

@implementation ConsoleController

- (void)windowDidLoad {
    NSRect frame = NSMakeRect(120, 100, 1080, 740);
    NSWindow *w = [[NSWindow alloc] initWithContentRect:frame
        styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable)
          backing:NSBackingStoreBuffered defer:NO];
    w.title = @"本机控制台";
    w.minSize = NSMakeSize(900, 600);
    w.delegate = self;
    [w center];
    [w makeKeyAndOrderFront:nil];
    self.window = w;

    NSView *root = [[FlippedView alloc] initWithFrame:w.contentView.frame];
    w.contentView = root;

    /* 左侧导航 */
    ChromeView *side = [[ChromeView alloc] initWithFrame:NSMakeRect(0, 0, 202, frame.size.height)];
    side.rightBorder = YES;
    side.autoresizingMask = NSViewHeightSizable;
    [root addSubview:side];

    NSImageView *logo = [[NSImageView alloc] initWithFrame:NSMakeRect(22, 24, 38, 38)];
    logo.image = NSApp.applicationIconImage;
    logo.imageScaling = NSImageScaleProportionallyUpOrDown;
    [side addSubview:logo];
    AddLabel(side, @"本机控制台", NSMakeRect(68, 28, 120, 20),
              [NSFont systemFontOfSize:14 weight:NSFontWeightBold], C_TEXT(), NSTextAlignmentLeft);
    AddLabel(side, @"Ryzen · Hackintosh", NSMakeRect(68, 48, 125, 16),
              [NSFont systemFontOfSize:9.5 weight:NSFontWeightRegular], C_TERT(), NSTextAlignmentLeft);

    self.navRows = [NSMutableArray array];
    NSArray *groups = @[
        @{ @"title": @"概览", @"rows": @[ @{@"t":@"总览",@"s":@"square.grid.2x2"},
                                        @{@"t":@"实时监控",@"s":@"waveform.path.ecg"} ] },
        @{ @"title": @"系统", @"rows": @[ @{@"t":@"驱动自检",@"s":@"puzzlepiece.extension"},
                                        @{@"t":@"ACPI 体检",@"s":@"cpu"},
                                        @{@"t":@"EFI 分区",@"s":@"externaldrive"} ] },
        @{ @"title": @"工具", @"rows": @[ @{@"t":@"指纹管理",@"s":@"touchid"},
                                        @{@"t":@"垃圾清理",@"s":@"trash"},
                                        @{@"t":@"系统开关",@"s":@"switch.2"},
                                        @{@"t":@"OC / 菜单栏",@"s":@"gearshape.2"} ] },
    ];
    CGFloat y = 92;
    for (NSDictionary *g in groups) {
        AddLabel(side, g[@"title"], NSMakeRect(24, y, 160, 16),
                  [NSFont systemFontOfSize:9.5 weight:NSFontWeightSemibold], C_TERT(), NSTextAlignmentLeft);
        y += 20;
        for (NSDictionary *item in g[@"rows"]) {
            NavRow *row = [[NavRow alloc] initWithFrame:NSMakeRect(10, y, 182, 36)];
            row.title = item[@"t"];
            row.symbol = item[@"s"];
            row.target = self;
            row.action = @selector(navClicked:);
            [side addSubview:row];
            [self.navRows addObject:row];
            y += 38;
        }
        y += 16;
    }

    AddLabel(side, @"v2.1 · 零密码", NSMakeRect(24, frame.size.height - 40, 160, 18),
              [NSFont systemFontOfSize:9.5 weight:NSFontWeightRegular], C_TERT(), NSTextAlignmentLeft);

    /* 右侧内容 */
    NSScrollView *sv = [[NSScrollView alloc] initWithFrame:NSMakeRect(202, 0, frame.size.width - 202, frame.size.height)];
    sv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    sv.drawsBackground = NO;
    sv.hasVerticalScroller = YES;
    sv.automaticallyAdjustsContentInsets = NO;
    sv.contentInsets = NSEdgeInsetsMake(0, 0, 0, 0);
    BackgroundView *cv = [[BackgroundView alloc] initWithFrame:NSMakeRect(0, 0, sv.contentView.bounds.size.width, 700)];
    sv.documentView = cv;
    [root addSubview:sv];
    self.scroll = sv;
    self.content = cv;

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(metricsChanged:)
                                                 name:kMetricsNote object:nil];
    [self showPage:PageOverview];
    [self refresh];
    [self buildStatusBar];
    /* 调试/自动化：FPC_PAGE=8 直接打开 OC 页 */
    const char *envPage = getenv("FPC_PAGE");
    if (envPage) {
        int p = atoi(envPage);
        if (p >= 0 && p <= PageOC) [self showPage:(PageID)p];
    }
}

- (void)dealloc { [[NSNotificationCenter defaultCenter] removeObserver:self]; }

- (void)navClicked:(NavRow *)sender {
    NSInteger i = [self.navRows indexOfObject:sender];
    if (i < 0) return;
    /* 8 个页面按导航顺序一一对应 */
    [self showPage:(PageID)i];
}

- (void)metricsChanged:(NSNotification *)n {
    [self updateStatusBar];
    if (self.page == PageOverview || self.page == PageMonitor) [self renderPage];
}

- (void)refresh {
    if (self.loading) return;
    self.loading = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *st = SysCall(@"STATUS", 2.5, nil);
        NSString *kx = SysCall(@"KEXT",   4.0, nil);
        NSString *ac = SysCall(@"ACPI",   4.0, nil);
        NSString *es = SysCall(@"ESP",    2.5, nil);
        NSString *oc = SysCall(@"OCGET",  3.0, nil);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.status  = [RecSet with:st];
            self.kextRaw = kx ?: @"";
            self.acpi    = [ACPIReport parse:ac];
            self.espRaw  = es ?: @"";
            self.ocRaw   = oc ?: @"";
            self.loading = NO;
            [self renderPage];
        });
    });
}

- (void)showPage:(PageID)p {
    self.page = p;
    for (NSInteger i = 0; i < (NSInteger)self.navRows.count; i++) self.navRows[i].selected = (i == (NSInteger)p);
    [self renderPage];
    [self.scroll.documentView scrollPoint:NSMakePoint(0, 0)];
}

- (CGFloat)newContent {
    for (NSView *v in [self.content.subviews copy]) [v removeFromSuperview];
    CGFloat w = self.scroll.contentView.bounds.size.width;
    if (w < 500) w = 860;
    self.contentW = w;
    return w;
}

- (void)finishContent:(CGFloat)h {
    h = MAX(h + 24, self.scroll.contentView.bounds.size.height);
    self.content.frame = NSMakeRect(0, 0, self.contentW, h);
}

- (CardView *)card:(NSRect)r {
    CardView *v = [[CardView alloc] initWithFrame:r];
    [self.content addSubview:v];
    return v;
}

- (void)heading:(NSString *)title sub:(NSString *)sub y:(CGFloat)y w:(CGFloat)w {
    AddLabel(self.content, title, NSMakeRect(0, y, w - 100, 26),
              [NSFont systemFontOfSize:16 weight:NSFontWeightBold], C_TEXT(), NSTextAlignmentLeft);
    AddLabel(self.content, sub, NSMakeRect(0, y + 27, w - 100, 18),
              [NSFont systemFontOfSize:10.5 weight:NSFontWeightRegular], C_SUB(), NSTextAlignmentLeft);
}

- (void)renderPage {
    CGFloat w = [self newContent];
    switch (self.page) {
        case PageOverview: [self renderOverview:w]; break;
        case PageMonitor:  [self renderMonitor:w];  break;
        case PageKext:     [self renderKext:w];     break;
        case PageAcpi:     [self renderAcpi:w];     break;
        case PageEfi:      [self renderEfi:w];      break;
        case PageFinger:   [self renderFinger:w];   break;
        case PageClean:    [self renderClean:w];    break;
        case PageSwitch:   [self renderSwitch:w];   break;
        case PageOC:       [self renderOC:w];       break;
    }
}

/* ---------- 总览 ---------- */
- (void)renderOverview:(CGFloat)w {
    MetricSnapshot *s = [MonitorHub shared].snap;
    [self heading:@"总览" sub:@"这台机器的状态，一眼看完" y:24 w:w];

    HeroView *hero = [[HeroView alloc] initWithFrame:NSMakeRect(0, 64, w - 8, 130)];
    hero.snap = s;
    hero.titleText = [NSString stringWithFormat:@"你好，%@", NSFullUserName()];
    NSDateFormatter *df = [NSDateFormatter new];
    df.dateStyle = NSDateFormatterLongStyle; df.timeStyle = NSDateFormatterNoStyle;
    hero.subText = [NSString stringWithFormat:@"%@  ·  %@", self.acpi.model ?: @"MacBookPro16,2", [df stringFromDate:[NSDate date]]];
    [self.content addSubview:hero];

    CGFloat y = 208;
    NSArray *tiles = @[
        @{ @"t":@"CPU 占用", @"v":s.cpuText, @"s":s.online ? [NSString stringWithFormat:@"%.0f%% · 温度 %@", s.cpu, s.tempText] : @"离线",
           @"p":@(s.cpu/100.0), @"i":@"cpu", @"c":C_ACCENT() },
        @{ @"t":@"GPU 占用", @"v":s.gpuText, @"s":s.gpuClk > 0 ? [NSString stringWithFormat:@"%d MHz · %d°", s.gpuClk, s.gpuTemp] : @"NootedRed",
           @"p":@(MAX(0,s.gpu)/100.0), @"i":@"cpu", @"c":C_BLUE() },
        @{ @"t":@"内存", @"v":s.ramText, @"s":s.memDetail, @"p":@(s.memPct/100.0), @"i":@"memorychip", @"c":C_GREEN() },
        @{ @"t":@"磁盘", @"v":s.ssdText, @"s":s.diskDetail, @"p":@(s.diskPct/100.0), @"i":@"internaldrive", @"c":C_ORANGE() },
    ];
    CGFloat gap = 14, tw = (w - 8 - 3 * gap) / 4;
    for (int i = 0; i < 4; i++) {
        NSDictionary *d = tiles[i];
        StatTileView *t = [[StatTileView alloc] initWithFrame:NSMakeRect(i * (tw + gap), y, tw, 110)];
        t.title = d[@"t"]; t.value = d[@"v"]; t.sub = d[@"s"];
        t.progress = [d[@"p"] doubleValue]; t.tint = d[@"c"]; t.symbol = d[@"i"];
        [self.content addSubview:t];
    }
    y += 126;

    AddLabel(self.content, @"快捷操作", NSMakeRect(0, y, w, 22),
              [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
    y += 28;
    NSArray *acts = @[
        @{ @"t":@"录入指纹", @"s":@"打开录入窗口", @"i":@"touchid", @"c":C_ACCENT(), @"a":@"enroll" },
        @{ @"t":@"EFI 分区", @"s":self.espRaw.length ? @"已识别 EFI 分区" : @"未识别", @"i":@"externaldrive", @"c":C_BLUE(), @"a":@"efi" },
        @{ @"t":@"驱动自检", @"s":[NSString stringWithFormat:@"%d / %d 已加载", self.acpi.kextEnabled, self.acpi.kextTotal], @"i":@"puzzlepiece.extension", @"c":C_GREEN(), @"a":@"kext" },
        @{ @"t":@"一键清理", @"s":@"清理用户缓存与日志", @"i":@"sparkles", @"c":C_ORANGE(), @"a":@"clean" },
    ];
    CGFloat aw = (w - 8 - 3 * gap) / 4;
    for (int i = 0; i < 4; i++) {
        NSDictionary *d = acts[i];
        ActionTileView *a = [[ActionTileView alloc] initWithFrame:NSMakeRect(i * (aw + gap), y, aw, 76)];
        a.title = d[@"t"]; a.sub = d[@"s"]; a.symbol = d[@"i"]; a.tint = d[@"c"];
        NSString *key = d[@"a"];
        a.action = ^{ [self quickAction:key]; };
        [self.content addSubview:a];
    }
    y += 92;

    CardView *stat = [self card:NSMakeRect(0, y, w - 8, 118)];
    (void)stat;
    NSArray *chips = @[
        @{ @"t":[NSString stringWithFormat:@"指纹模板 %@", [self.status get:0 key:@"tpl"] ?: @"—"], @"s":@(ItemStateInfo) },
        @{ @"t":[NSString stringWithFormat:@"守护进程 %@", [[self.status get:0 key:@"fpcd"] isEqualToString:@"1"] ? @"在线" : @"离线"], @"s":@(ItemStateOK) },
        @{ @"t":[NSString stringWithFormat:@"登录窗解锁 %@", [[self.status get:0 key:@"loginwin"] isEqualToString:@"1"] ? @"已启用" : @"未启用"], @"s":@(ItemStateInfo) },
        @{ @"t":[NSString stringWithFormat:@"睡眠优化 %@", [[self.status get:0 key:@"sleep"] isEqualToString:@"1"] ? @"已开启" : @"已关闭"], @"s":@(ItemStateInfo) },
        @{ @"t":[NSString stringWithFormat:@"温度 %@", s.tempText], @"s":@(s.cpuTemp > 85 ? ItemStateWarn : ItemStateOK) },
        @{ @"t":[NSString stringWithFormat:@"功耗 %@", s.powerText], @"s":@(ItemStateInfo) },
    ];
    CGFloat cx = 16, cy = 16;
    for (NSDictionary *c in chips) {
        NSString *t = c[@"t"];
        CGFloat cw = [t sizeWithAttributes:@{NSFontAttributeName:[NSFont systemFontOfSize:10.5 weight:NSFontWeightMedium]}].width + 34;
        if (cx + cw > w - 24) { cx = 16; cy += 30; }
        Pill *p = [[Pill alloc] initWithFrame:NSMakeRect(cx, cy, cw, 24)];
        p.text = t; p.state = [c[@"s"] intValue];
        [stat addSubview:p];
        cx += cw + 8;
    }
    [self finishContent:y + 118];
}

/* ---------- 实时监控 ---------- */
- (void)renderMonitor:(CGFloat)w {
    MetricSnapshot *s = [MonitorHub shared].snap;
    [self heading:@"实时监控" sub:@"每 2 秒采样一次 · 数据由 root 守护进程统一采集" y:24 w:w];

    CGFloat gap = 14, y = 74;
    NSArray *tiles = @[
        @{ @"t":@"CPU", @"v":s.cpuText, @"s":[NSString stringWithFormat:@"温度 %@", s.tempText], @"p":@(s.cpu/100.0), @"i":@"cpu", @"c":C_ACCENT() },
        @{ @"t":@"GPU", @"v":s.gpuText, @"s":s.gpuClk > 0 ? [NSString stringWithFormat:@"%d MHz", s.gpuClk] : @"NootedRed", @"p":@(MAX(0,s.gpu)/100.0), @"i":@"rectangle.on.rectangle.angled", @"c":C_BLUE() },
        @{ @"t":@"内存", @"v":s.ramText, @"s":s.memDetail, @"p":@(s.memPct/100.0), @"i":@"memorychip", @"c":C_GREEN() },
        @{ @"t":@"磁盘", @"v":s.ssdText, @"s":s.diskDetail, @"p":@(s.diskPct/100.0), @"i":@"internaldrive", @"c":C_ORANGE() },
    ];
    CGFloat tw = (w - 8 - 3 * gap) / 4;
    for (int i = 0; i < 4; i++) {
        NSDictionary *d = tiles[i];
        StatTileView *t = [[StatTileView alloc] initWithFrame:NSMakeRect(i*(tw+gap), y, tw, 110)];
        t.title = d[@"t"]; t.value = d[@"v"]; t.sub = d[@"s"];
        t.progress = [d[@"p"] doubleValue]; t.tint = d[@"c"]; t.symbol = d[@"i"];
        [self.content addSubview:t];
    }
    y += 126;

    CardView *c1 = [self card:NSMakeRect(0, y, (w-8-gap)/2, 168)];
    AddLabel(self.content, @"CPU 走势", NSMakeRect(16, 12, 200, 20),
              [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
    SparklineView *sp = [[SparklineView alloc] initWithFrame:NSMakeRect(12, 38, c1.bounds.size.width-24, 118)];
    sp.values = [MonitorHub shared].cpuHist; sp.tint = C_ACCENT(); sp.maxValue = 100;
    [c1 addSubview:sp];

    CardView *c2 = [self card:NSMakeRect((w-8-gap)/2+gap, y, (w-8-gap)/2, 168)];
    AddLabel(self.content, @"网络流量", NSMakeRect(16, 12, 200, 20),
              [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
    AddLabel(self.content, [NSString stringWithFormat:@"↓ %@   ↑ %@", s.downText, s.upText], NSMakeRect(16, 34, c2.bounds.size.width-32, 18),
              [NSFont systemFontOfSize:10.5 weight:NSFontWeightRegular], C_SUB(), NSTextAlignmentLeft);
    SparklineView *sp2 = [[SparklineView alloc] initWithFrame:NSMakeRect(12, 58, c2.bounds.size.width-24, 98)];
    sp2.values = [MonitorHub shared].netHist; sp2.tint = C_GREEN();
    sp2.maxValue = MAX(1, [[[MonitorHub shared].netHist valueForKeyPath:@"@max.self"] doubleValue] * 1.3);
    [c2 addSubview:sp2];
    y += 184;

    CardView *c3 = [self card:NSMakeRect(0, y, w - 8, 128)];
    NSArray *rows = @[
        @{ @"k":@"处理器", @"v":SysctlStr("machdep.cpu.brand_string") },
        @{ @"k":@"内存", @"v":[NSString stringWithFormat:@"%.0f GB", (double)s.memTotal/1073741824.0] },
        @{ @"k":@"机型", @"v":self.acpi.model ?: @"MacBookPro16,2" },
        @{ @"k":@"传感器", @"v":s.sensorOK ? @"ZenMaster 可用" : @"未检测到（温度/功耗来自 SMC）" },
        @{ @"k":@"电池", @"v":s.batteryText },
        @{ @"k":@"启动参数", @"v":self.acpi.bootargs.length ? self.acpi.bootargs : @"—" },
    ];
    CGFloat ry = 14;
    for (NSDictionary *d in rows) {
        AddLabel(self.content, d[@"k"], NSMakeRect(16, ry, 80, 16),
                  [NSFont systemFontOfSize:10.5 weight:NSFontWeightMedium], C_SUB(), NSTextAlignmentLeft);
        AddLabel(self.content, d[@"v"], NSMakeRect(100, ry, w - 130, 16),
                  [NSFont systemFontOfSize:10.5 weight:NSFontWeightRegular], C_TEXT(), NSTextAlignmentLeft);
        ry += 18;
    }
    [self finishContent:y + 128];
}
@end

/* 页面与状态栏的其余部分 */
@implementation ConsoleController (Pages)

- (void)runSys:(NSString *)cmd then:(void (^)(NSString *r, NSString *err))block {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *err = nil;
        NSString *r = SysCall(cmd, 8.0, &err);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (block) block(r, err);
        });
    });
}

- (void)toast:(NSString *)title msg:(NSString *)msg {
    NSAlert *a = [NSAlert new];
    a.messageText = title;
    a.informativeText = msg;
    [a addButtonWithTitle:@"好"];
    [a beginSheetModalForWindow:self.window completionHandler:nil];
}

/* ---------- 驱动自检 ---------- */
- (void)renderKext:(CGFloat)w {
    [self heading:@"驱动自检" sub:@"kext 加载状态 · 必需项缺失会导致黑屏 / 无声音 / 触控板失效" y:24 w:w];
    RecSet *loaded = [RecSet with:self.kextRaw];
    NSMutableSet *names = [NSMutableSet set];
    for (NSArray *r in loaded.rows) if (r.count) [names addObject:r[0]];

    NSInteger needOK = 0, needTotal = 0;
    for (NSArray *c in self.acpi.checks) {
        if (c.count < 6) continue;
        NSString *level = c[5];
        if ([level isEqualToString:@"must"] || [level isEqualToString:@"rec"]) {
            needTotal++;
            if ([c[1] intValue] == 2) needOK++;
        }
    }
    CardView *sum = [self card:NSMakeRect(0, 74, w - 8, 86)];
    NSString *verdict = needOK == needTotal ? [NSString stringWithFormat:@"%ld 项 · 齐全", (long)needTotal]
                                            : [NSString stringWithFormat:@"缺 %ld 项", (long)(needTotal - needOK)];
    AddLabel(self.content, verdict, NSMakeRect(20, 14, 260, 32),
              [NSFont systemFontOfSize:22 weight:NSFontWeightBold], needOK == needTotal ? C_GREEN() : C_ORANGE(), NSTextAlignmentLeft);
    AddLabel(self.content, [NSString stringWithFormat:@"已加载 %ld 个 kext · 必需 / 推荐项 %ld / %ld 正常",
               (long)loaded.rows.count, (long)needOK, (long)needTotal],
              NSMakeRect(20, 50, w - 60, 18),
              [NSFont systemFontOfSize:10.5 weight:NSFontWeightRegular], C_SUB(), NSTextAlignmentLeft);
    (void)sum;

    CGFloat y = 176;
    AddLabel(self.content, @"子系统体检", NSMakeRect(0, y, w, 22),
              [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
    y += 28;
    NSArray *levels = @[ @"must", @"rec", @"opt", @"info" ];
    NSDictionary *levelName = @{ @"must":@"必需", @"rec":@"推荐", @"opt":@"可选", @"info":@"信息" };
    for (NSArray *c in self.acpi.checks) {
        if (c.count < 6) continue;
        NSString *lv = c[5];
        if (![levels containsObject:lv]) continue;
        int st = [c[1] intValue];
        CardView *row = [self card:NSMakeRect(0, y, w - 8, 60)];
        BadgeView *b = [[BadgeView alloc] initWithFrame:NSMakeRect(12, 10, 40, 40)
                                                 symbol:st == 2 ? @"checkmark.circle.fill" : @"exclamationmark.circle.fill"
                                                   tint:st == 2 ? C_GREEN() : C_ORANGE()];
        [row addSubview:b];
        AddLabel(self.content, c[2], NSMakeRect(62, 8, 260, 20),
                  [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
        AddLabel(self.content, [NSString stringWithFormat:@"%@ · %@", levelName[lv], c[4]],
                  NSMakeRect(62, 30, w - 100, 18),
                  [NSFont systemFontOfSize:9.5 weight:NSFontWeightRegular], C_SUB(), NSTextAlignmentLeft);
        Pill *p = [[Pill alloc] initWithFrame:NSMakeRect(w - 92, 18, 76, 24)];
        p.text = st == 2 ? @"正常" : (st == 3 ? @"未加载" : @"注意");
        p.state = st == 2 ? ItemStateOK : (st == 3 ? ItemStateWarn : ItemStateInfo);
        [row addSubview:p];
        y += 68;
    }

    y += 8;
    AddLabel(self.content, @"已加载 kext", NSMakeRect(0, y, w, 22),
              [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
    y += 28;
    NSArray *sorted = [loaded.rows sortedArrayUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) {
        return [a[0] compare:b[0] options:NSCaseInsensitiveSearch];
    }];
    NSInteger perCol = (sorted.count + 1) / 2;
    CGFloat listH = 34 + (CGFloat)perCol * 19;
    CardView *all = [self card:NSMakeRect(0, y, w - 8, listH)];
    AddLabel(self.content, [NSString stringWithFormat:@"已加载 kext  (%ld)", (long)sorted.count],
              NSMakeRect(16, 10, 300, 20),
              [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
    CGFloat colW = (w - 8 - 32) / 2;
    for (NSInteger i = 0; i < (NSInteger)sorted.count; i++) {
        NSArray *r = sorted[i];
        if (r.count < 2) continue;
        NSInteger col = i / perCol, row = i % perCol;
        CGFloat kx = 16 + col * (colW + 8), ky = 36 + row * 19;
        AddLabel(self.content, r[0], NSMakeRect(kx, ky, colW - 90, 16),
                  [NSFont systemFontOfSize:10 weight:NSFontWeightMedium], C_TEXT(), NSTextAlignmentLeft);
        AddLabel(self.content, r[1], NSMakeRect(kx + colW - 88, ky, 76, 16),
                  [NSFont systemFontOfSize:9.5 weight:NSFontWeightRegular], C_SUB(), NSTextAlignmentRight);
    }
    [self finishContent:y + listH];
}

/* ---------- ACPI 与设备树 ---------- */
- (void)renderAcpi:(CGFloat)w {
    [self heading:@"ACPI 与设备树" sub:@"OpenCore 配置 · SSDT 表 · 设备节点 · 子系统对应关系" y:24 w:w];
    ACPIReport *a = self.acpi;
    CGFloat y = 74, gap = 14;

    CardView *cfg = [self card:NSMakeRect(0, y, w - 8, 128)];
    AddLabel(self.content, @"OpenCore 配置", NSMakeRect(16, 12, 240, 20),
              [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
    NSArray *info = @[
        @{ @"k":@"机型", @"v":a.model ?: @"—" },
        @{ @"k":@"ACPI 表", @"v":[NSString stringWithFormat:@"启用 %d / 共 %d", a.acpiEnabled, a.acpiTotal] },
        @{ @"k":@"Kext", @"v":[NSString stringWithFormat:@"启用 %d / 共 %d", a.kextEnabled, a.kextTotal] },
        @{ @"k":@"配置路径", @"v":a.cfgPath ?: @"未找到" },
    ];
    for (int i = 0; i < 4; i++) {
        CGFloat iy = 38 + (i / 2) * 38, ix = 16 + (i % 2) * ((w - 40) / 2);
        AddLabel(self.content, info[i][@"k"], NSMakeRect(ix, iy, 56, 16),
                  [NSFont systemFontOfSize:9.5 weight:NSFontWeightMedium], C_TERT(), NSTextAlignmentLeft);
        AddLabel(self.content, info[i][@"v"], NSMakeRect(ix + 58, iy, (w - 40) / 2 - 70, 16),
                  [NSFont systemFontOfSize:10 weight:NSFontWeightRegular], C_TEXT(), NSTextAlignmentLeft);
    }
    AddLabel(self.content, [NSString stringWithFormat:@"boot-args: %@", a.bootargs.length ? a.bootargs : @"—"],
              NSMakeRect(16, 106, w - 40, 16),
              [NSFont systemFontOfSize:9 weight:NSFontWeightRegular], C_TERT(), NSTextAlignmentLeft);
    y += 142;

    /* SSDT 表 */
    CardView *tc = [self card:NSMakeRect(0, y, w - 8, 74 + (CGFloat)a.tables.count * 22)];
    AddLabel(self.content, [NSString stringWithFormat:@"SSDT / ACPI 表  (%ld)", (long)a.tables.count],
              NSMakeRect(16, 12, 300, 20),
              [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
    CGFloat ty = 38;
    for (NSArray *t in a.tables) {
        if (t.count < 4) continue;
        BOOL on = [t[2] intValue] == 1;
        AddLabel(self.content, (on ? @"● " : @"○ "), NSMakeRect(18, ty, 20, 16),
                  [NSFont systemFontOfSize:10 weight:NSFontWeightRegular], on ? C_GREEN() : C_TERT(), NSTextAlignmentLeft);
        AddLabel(self.content, t[1], NSMakeRect(38, ty, 260, 16),
                  [NSFont systemFontOfSize:10 weight:NSFontWeightMedium], C_TEXT(), NSTextAlignmentLeft);
        AddLabel(self.content, [NSString stringWithFormat:@"%lld B · %@", [t[3] longLongValue], on ? @"已启用" : @"未启用"],
                  NSMakeRect(310, ty, 300, 16),
                  [NSFont systemFontOfSize:9.5 weight:NSFontWeightRegular], C_SUB(), NSTextAlignmentLeft);
        ty += 22;
    }
    CGFloat tableH = 74 + (CGFloat)a.tables.count * 22;
    y += tableH + gap;

    /* 两列：设备节点 + 子系统体检 */
    CGFloat colW = (w - 8 - gap) / 2;
    CGFloat nodeH = 60 + (CGFloat)a.nodes.count * 19;
    CardView *nc = [self card:NSMakeRect(0, y, colW, nodeH)];
    AddLabel(self.content, [NSString stringWithFormat:@"设备树节点  (%ld)", (long)a.nodes.count],
              NSMakeRect(14, 10, colW - 28, 20),
              [NSFont systemFontOfSize:11.5 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
    CGFloat ny = 36;
    for (NSArray *n in a.nodes) {
        if (n.count < 3) continue;
        AddLabel(self.content, n[1], NSMakeRect(14, ny, 78, 16),
                  [NSFont systemFontOfSize:9.5 weight:NSFontWeightMedium], C_ACCENT(), NSTextAlignmentLeft);
        AddLabel(self.content, n[2], NSMakeRect(96, ny, colW - 120, 16),
                  [NSFont systemFontOfSize:9 weight:NSFontWeightRegular], C_TERT(), NSTextAlignmentLeft);
        AddLabel(self.content, ((NSString *)n[3]).length ? n[3] : @"—", NSMakeRect(14, ny + 12, colW - 28, 12),
                  [NSFont systemFontOfSize:8.5 weight:NSFontWeightRegular], C_TERT(), NSTextAlignmentLeft);
        ny += 19;
    }

    CGFloat chkH = 60 + (CGFloat)a.checks.count * 38;
    CardView *cc = [self card:NSMakeRect(colW + gap, y, colW, chkH)];
    AddLabel(self.content, [NSString stringWithFormat:@"子系统体检  (%ld)", (long)a.checks.count],
              NSMakeRect(14, 10, colW - 28, 20),
              [NSFont systemFontOfSize:11.5 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
    CGFloat cy = 36;
    for (NSArray *c in a.checks) {
        if (c.count < 6) continue;
        int st = [c[1] intValue];
        NSColor *tc = st == 2 ? C_GREEN() : (st == 3 ? C_ORANGE() : C_TERT());
        AddLabel(self.content, (st == 2 ? @"●" : @"○"), NSMakeRect(14, cy, 16, 16),
                  [NSFont systemFontOfSize:10 weight:NSFontWeightRegular], tc, NSTextAlignmentLeft);
        AddLabel(self.content, c[2], NSMakeRect(30, cy, 90, 16),
                  [NSFont systemFontOfSize:9.5 weight:NSFontWeightMedium], C_TEXT(), NSTextAlignmentLeft);
        AddLabel(self.content, c[3], NSMakeRect(30, cy + 15, colW - 46, 14),
                  [NSFont systemFontOfSize:8.5 weight:NSFontWeightRegular], C_SUB(), NSTextAlignmentLeft);
        AddLabel(self.content, c[4], NSMakeRect(30, cy + 28, colW - 46, 14),
                  [NSFont systemFontOfSize:8 weight:NSFontWeightRegular], C_TERT(), NSTextAlignmentLeft);
        cy += 38;
    }
    y += MAX(nodeH, chkH) + gap;

    /* PCI 设备表：名称 / IOName / vendor:device / IOService 路径
     * 照 Hackintool 的信息组织方式，排驱动时对着 vendor:device 查 kext。 */
    if (a.pci.count) {
        CGFloat pciH = 44 + (CGFloat)a.pci.count * 20;
        CardView *pc = [self card:NSMakeRect(0, y, w - 8, pciH)];
        AddLabel(self.content, [NSString stringWithFormat:@"PCI 设备  (%ld) · vendor:device 可对着 kext 的 IOPCIMatch 查",
                   (long)a.pci.count],
                  NSMakeRect(16, 10, w - 40, 20),
                  [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
        AddLabel(self.content, @"名称", NSMakeRect(16, 32, 130, 14),
                  [NSFont systemFontOfSize:8.5 weight:NSFontWeightSemibold], C_TERT(), NSTextAlignmentLeft);
        AddLabel(self.content, @"IOName", NSMakeRect(150, 32, 90, 14),
                  [NSFont systemFontOfSize:8.5 weight:NSFontWeightSemibold], C_TERT(), NSTextAlignmentLeft);
        AddLabel(self.content, @"vendor:device", NSMakeRect(244, 32, 90, 14),
                  [NSFont systemFontOfSize:8.5 weight:NSFontWeightSemibold], C_TERT(), NSTextAlignmentLeft);
        AddLabel(self.content, @"IOService 路径", NSMakeRect(340, 32, w - 360, 14),
                  [NSFont systemFontOfSize:8.5 weight:NSFontWeightSemibold], C_TERT(), NSTextAlignmentLeft);
        CGFloat py = 48;
        for (NSArray *d in a.pci) {
            if (d.count < 5) continue;
            AddLabel(self.content, d[1], NSMakeRect(16, py, 130, 16),
                      [NSFont systemFontOfSize:9 weight:NSFontWeightMedium], C_ACCENT(), NSTextAlignmentLeft);
            AddLabel(self.content, d[2], NSMakeRect(150, py, 90, 16),
                      [NSFont systemFontOfSize:9 weight:NSFontWeightRegular], C_SUB(), NSTextAlignmentLeft);
            AddLabel(self.content, d[3], NSMakeRect(244, py, 90, 16),
                      [NSFont systemFontOfSize:9 weight:NSFontWeightMedium], C_TEXT(), NSTextAlignmentLeft);
            AddLabel(self.content, d[4], NSMakeRect(340, py, w - 360, 16),
                      [NSFont systemFontOfSize:8.5 weight:NSFontWeightRegular], C_TERT(), NSTextAlignmentLeft);
            py += 20;
        }
        y += pciH + gap;
    }
    [self finishContent:y];
}

/* ---------- EFI 分区 ---------- */
- (void)renderEfi:(CGFloat)w {
    [self heading:@"EFI 分区" sub:@"挂载 / 卸载 / 备份 OpenCore 所在分区" y:24 w:w];
    NSArray *f = [self.espRaw componentsSeparatedByString:@"|"];
    NSString *dev = f.count > 0 ? f[0] : @"—";
    NSString *mp  = f.count > 1 ? f[1] : @"—";
    NSString *label = f.count > 2 ? f[2] : @"—";
    long long bytes = f.count > 3 ? [f[3] longLongValue] : 0;
    BOOL mounted = f.count > 4 && [f[4] isEqualToString:@"1"];

    CardView *hero = [self card:NSMakeRect(0, 74, w - 8, 132)];
    BadgeView *b = [[BadgeView alloc] initWithFrame:NSMakeRect(18, 18, 52, 52)
                                             symbol:@"externaldrive" tint:C_BLUE()];
    [hero addSubview:b];
    AddLabel(self.content, mounted ? @"EFI 已挂载" : @"EFI 未挂载", NSMakeRect(88, 18, 300, 26),
              [NSFont systemFontOfSize:18 weight:NSFontWeightBold], mounted ? C_GREEN() : C_ORANGE(), NSTextAlignmentLeft);
    AddLabel(self.content, [NSString stringWithFormat:@"%@  ·  %@  ·  %@", dev, label, FormatBytes((unsigned long long)bytes)],
              NSMakeRect(88, 50, w - 120, 18),
              [NSFont systemFontOfSize:10.5 weight:NSFontWeightRegular], C_SUB(), NSTextAlignmentLeft);
    AddLabel(self.content, mounted ? mp : @"点「挂载」后可在访达中打开", NSMakeRect(88, 72, w - 120, 18),
              [NSFont systemFontOfSize:10 weight:NSFontWeightRegular], C_TERT(), NSTextAlignmentLeft);
    Pill *p = [[Pill alloc] initWithFrame:NSMakeRect(88, 96, 110, 24)];
    p.text = mounted ? @"已挂载" : @"未挂载";
    p.state = mounted ? ItemStateOK : ItemStateWarn;
    [hero addSubview:p];

    CGFloat y = 222, gap = 14, bw = (w - 8 - gap) / 3;
    NSArray *btns = @[
        @{ @"t":mounted ? @"卸载 EFI" : @"挂载 EFI", @"s":mounted ? @"SYS UNMOUNT" : @"SYS MOUNT",
           @"i":mounted ? @"eject" : @"folder", @"c":C_ACCENT(), @"a":mounted ? @"unmount" : @"mount" },
        @{ @"t":@"备份 EFI", @"s":@"打包到用户目录", @"i":@"archivebox", @"c":C_BLUE(), @"a":@"backup" },
        @{ @"t":@"重新识别", @"s":@"刷新分区状态", @"i":@"arrow.clockwise", @"c":C_GREEN(), @"a":@"efi-refresh" },
    ];
    for (int i = 0; i < 3; i++) {
        NSDictionary *d = btns[i];
        ActionTileView *a = [[ActionTileView alloc] initWithFrame:NSMakeRect(i*(bw+gap), y, bw, 76)];
        a.title = d[@"t"]; a.sub = d[@"s"]; a.symbol = d[@"i"]; a.tint = d[@"c"];
        NSString *key = d[@"a"];
        a.action = ^{ [self efiAction:key dev:dev]; };
        [self.content addSubview:a];
    }
    y += 100;

    CardView *tip = [self card:NSMakeRect(0, y, w - 8, 106)];
    AddLabel(self.content, @"说明", NSMakeRect(16, 12, 120, 20),
              [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
    NSArray *lines = @[
        @"• 识别逻辑按 EFI 特性定位分区，已挂载时直接复用挂载点，不再误报整块磁盘。",
        @"• 挂载 / 卸载 / 备份全部由 root 守护进程执行，界面不会弹密码。",
        @"• 改 config.plist 前建议先点「备份 EFI」，出问题可直接回滚。",
    ];
    CGFloat ly = 38;
    for (NSString *line in lines) {
        AddLabel(self.content, line, NSMakeRect(16, ly, w - 44, 16),
                  [NSFont systemFontOfSize:9.5 weight:NSFontWeightRegular], C_SUB(), NSTextAlignmentLeft);
        ly += 20;
    }
    [self finishContent:y + 106];
}

- (void)efiAction:(NSString *)key dev:(NSString *)dev {
    if ([key isEqualToString:@"efi-refresh"]) { [self refresh]; return; }
    NSString *cmd = nil;
    if ([key isEqualToString:@"mount"]) cmd = [NSString stringWithFormat:@"MOUNT %@", dev];
    else if ([key isEqualToString:@"unmount"]) cmd = [NSString stringWithFormat:@"UNMOUNT %@", dev];
    else if ([key isEqualToString:@"backup"]) cmd = @"BACKUP";
    if (!cmd) return;
    [self runSys:cmd then:^(NSString *r, NSString *err) {
        if (r) [self toast:@"操作完成" msg:r];
        else [self toast:@"操作失败" msg:err ?: @"守护进程无应答"];
        [self refresh];
    }];
}

/* ---------- 指纹管理 ---------- */
- (void)renderFinger:(CGFloat)w {
    [self heading:@"指纹管理" sub:@"录入 · 解锁代理 · 登录窗自动解锁" y:24 w:w];
    NSString *tpl = [self.status get:0 key:@"tpl"] ?: @"0";
    NSString *lw  = [self.status get:0 key:@"loginwin"] ?: @"0";
    NSString *loop = [self.status get:0 key:@"loop"] ?: @"0";

    CardView *hero = [self card:NSMakeRect(0, 74, w - 8, 120)];
    BadgeView *b = [[BadgeView alloc] initWithFrame:NSMakeRect(18, 20, 56, 56) symbol:@"touchid" tint:C_ACCENT()];
    [hero addSubview:b];
    AddLabel(self.content, @"指纹识别", NSMakeRect(92, 18, 260, 26),
              [NSFont systemFontOfSize:18 weight:NSFontWeightBold], C_TEXT(), NSTextAlignmentLeft);
    AddLabel(self.content, [NSString stringWithFormat:@"已录入 %@ 枚模板 · 锁屏 / 登录窗自动解锁", tpl],
              NSMakeRect(92, 48, w - 130, 18),
              [NSFont systemFontOfSize:10.5 weight:NSFontWeightRegular], C_SUB(), NSTextAlignmentLeft);
    Pill *p = [[Pill alloc] initWithFrame:NSMakeRect(92, 76, 130, 24)];
    p.text = [loop isEqualToString:@"1"] ? @"采集服务运行中" : @"采集服务待机";
    p.state = [loop isEqualToString:@"1"] ? ItemStateOK : ItemStateInfo;
    [hero addSubview:p];

    CGFloat y = 210, gap = 14, bw = (w - 8 - gap) / 2;
    ActionTileView *enroll = [[ActionTileView alloc] initWithFrame:NSMakeRect(0, y, bw, 76)];
    enroll.title = @"录入新指纹"; enroll.sub = @"打开录入窗口，8 次采集";
    enroll.symbol = @"plus.circle"; enroll.tint = C_ACCENT();
    enroll.action = ^{ FpcEnrollShowWindow(); };
    [self.content addSubview:enroll];

    ActionTileView *log = [[ActionTileView alloc] initWithFrame:NSMakeRect(bw + gap, y, bw, 76)];
    log.title = @"查看解锁日志"; log.sub = @"/var/log/fpc-loginwindow.log";
    log.symbol = @"doc.text.magnifyingglass"; log.tint = C_BLUE();
    log.action = ^{ [self runSys:@"LOG /var/log/fpc-loginwindow.log 30" then:^(NSString *r, NSString *err) {
        [self toast:@"解锁日志" msg:r ?: err ?: @"无内容"];
    }]; };
    [self.content addSubview:log];
    y += 100;

    CardView *sw = [self card:NSMakeRect(0, y, w - 8, 140)];
    AddLabel(self.content, @"解锁行为", NSMakeRect(16, 12, 240, 20),
              [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
    AddLabel(self.content, @"登录窗指纹解锁", NSMakeRect(16, 46, 180, 20),
              [NSFont systemFontOfSize:11 weight:NSFontWeightMedium], C_TEXT(), NSTextAlignmentLeft);
    AddLabel(self.content, @"在锁屏与登录窗自动注入密码", NSMakeRect(16, 66, 300, 16),
              [NSFont systemFontOfSize:9.5 weight:NSFontWeightRegular], C_SUB(), NSTextAlignmentLeft);
    ToggleSwitch *tg = [[ToggleSwitch alloc] initWithFrame:NSMakeRect(w - 86, 46, 56, 26)];
    tg.on = [lw isEqualToString:@"1"];
    tg.target = self; tg.action = @selector(toggleLoginwin:);
    [sw addSubview:tg];
    AddLabel(self.content, @"采集服务", NSMakeRect(16, 100, 180, 20),
              [NSFont systemFontOfSize:11 weight:NSFontWeightMedium], C_TEXT(), NSTextAlignmentLeft);
    AddLabel(self.content, @"由守护进程常驻，指纹随按随识别", NSMakeRect(16, 120, 300, 16),
              [NSFont systemFontOfSize:9.5 weight:NSFontWeightRegular], C_SUB(), NSTextAlignmentLeft);
    [self finishContent:y + 140];
}

/* ---------- 垃圾清理 ---------- */
- (void)renderClean:(CGFloat)w {
    [self heading:@"垃圾清理" sub:@"全部由 root 守护进程执行，不弹密码" y:24 w:w];
    CGFloat y = 74, gap = 14, bw = (w - 8 - 2 * gap) / 3;
    NSArray *items = @[
        @{ @"t":@"用户缓存", @"s":@"~/Library/Caches", @"i":@"folder", @"a":@"ucache" },
        @{ @"t":@"用户日志", @"s":@"~/Library/Logs", @"i":@"doc.text", @"a":@"ulogs" },
        @{ @"t":@"系统缓存", @"s":@"/Library/Caches", @"i":@"folder.badge.gearshape", @"a":@"lcache" },
        @{ @"t":@"废纸篓", @"s":@"~/.Trash", @"i":@"trash", @"a":@"trash" },
        @{ @"t":@"诊断报告", @"s":@"~/Library/Logs/DiagnosticReports", @"i":@"exclamationmark.triangle", @"a":@"diag" },
        @{ @"t":@"Xcode 派生数据", @"s":@"~/Library/Developer/Xcode/DerivedData", @"i":@"hammer", @"a":@"xcode" },
        @{ @"t":@"系统日志", @"s":@"/var/log", @"i":@"doc.badge.gearshape", @"a":@"syslog" },
        @{ @"t":@"时间机器快照", @"s":@"本地 APFS 快照", @"i":@"clock.arrow.circlepath", @"a":@"snap" },
        @{ @"t":@"睡眠镜像", @"s":@"/var/vm/sleepimage", @"i":@"moon", @"a":@"sleepimage" },
    ];
    for (int i = 0; i < (int)items.count; i++) {
        NSDictionary *d = items[i];
        int col = i % 3, row = i / 3;
        ActionTileView *a = [[ActionTileView alloc] initWithFrame:NSMakeRect(col*(bw+gap), y + row*90, bw, 76)];
        a.title = d[@"t"]; a.sub = d[@"s"]; a.symbol = d[@"i"]; a.tint = C_ORANGE();
        NSString *key = d[@"a"];
        a.action = ^{ [self cleanOne:key]; };
        [self.content addSubview:a];
    }
    y += 3 * 90 + 6;

    ActionTileView *all = [[ActionTileView alloc] initWithFrame:NSMakeRect(0, y, w - 8, 76)];
    all.title = @"一键清理"; all.sub = @"用户缓存 + 日志 + 废纸篓 + 诊断报告";
    all.symbol = @"sparkles"; all.tint = C_ACCENT();
    all.action = ^{ [self cleanAll]; };
    [self.content addSubview:all];
    [self finishContent:y + 76];
}

- (void)cleanOne:(NSString *)key {
    [self runSys:[NSString stringWithFormat:@"CLEAN %@", key] then:^(NSString *r, NSString *err) {
        NSString *msg = r ? [NSString stringWithFormat:@"已释放 %@", FormatBytes([r longLongValue] * 1024ULL)] : (err ?: @"无应答");
        [self toast:@"清理完成" msg:msg];
    }];
}

- (void)cleanAll {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSArray *ids = @[ @"ucache", @"ulogs", @"trash", @"diag" ];
        unsigned long long total = 0;
        for (NSString *i in ids) {
            NSString *r = SysCall([NSString stringWithFormat:@"SYS CLEAN %@", i], 20.0, nil);
            total += [r longLongValue] * 1024ULL;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [self toast:@"一键清理完成" msg:[NSString stringWithFormat:@"共释放 %@", FormatBytes(total)]];
        });
    });
}

/* ---------- 系统开关 ---------- */
- (void)renderSwitch:(CGFloat)w {
    [self heading:@"系统开关" sub:@"睡眠 / 启动 / 更新相关的高级设置" y:24 w:w];
    NSArray *items = @[
        @{ @"k":@"sleep", @"t":@"睡眠唤醒优化", @"s":@"hibernatemode 0 · 关 standby / powernap，避免唤醒黑屏", @"v":[self.status get:0 key:@"sleep"] },
        @{ @"k":@"fastboot", @"t":@"快速启动", @"s":@"去掉 boot-args 里的 -v，减少开机日志", @"v":[self.status get:0 key:@"fast"] },
        @{ @"k":@"noupdate", @"t":@"屏蔽系统更新弹窗", @"s":@"关闭自动更新检查", @"v":[self.status get:0 key:@"upd"] },
        @{ @"k":@"gva", @"t":@"显卡虚拟化", @"s":@"GVA，黑苹果上通常保持关闭", @"v":[self.status get:0 key:@"gva"] },
    ];
    CGFloat y = 74;
    for (NSDictionary *d in items) {
        CardView *row = [self card:NSMakeRect(0, y, w - 8, 76)];
        AddLabel(self.content, d[@"t"], NSMakeRect(16, 14, 240, 20),
                  [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
        AddLabel(self.content, d[@"s"], NSMakeRect(16, 38, w - 110, 18),
                  [NSFont systemFontOfSize:9.5 weight:NSFontWeightRegular], C_SUB(), NSTextAlignmentLeft);
        ToggleSwitch *tg = [[ToggleSwitch alloc] initWithFrame:NSMakeRect(w - 86, 24, 56, 26)];
        tg.on = [[d[@"v"] description] isEqualToString:@"1"];
        tg.target = self; tg.action = @selector(toggleAct:);
        // 用关联值带 id
        objc_setAssociatedObject(tg, "fpc.key", d[@"k"], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [row addSubview:tg];
        y += 88;
    }
    [self finishContent:y];
}

- (void)toggleAct:(ToggleSwitch *)tg {
    NSString *key = objc_getAssociatedObject(tg, "fpc.key") ?: @"";
    BOOL on = tg.on;
    [self runSys:[NSString stringWithFormat:@"ACT %@ %@", key, on ? @"1" : @"0"] then:^(NSString *r, NSString *err) {
        if (!r) [self toast:@"设置失败" msg:err ?: @"无应答"];
        [self refresh];
    }];
}

- (void)toggleLoginwin:(ToggleSwitch *)tg {
    BOOL on = tg.on;
    [self runSys:[NSString stringWithFormat:@"ACT loginwin %@", on ? @"1" : @"0"] then:^(NSString *r, NSString *err) {
        if (!r) [self toast:@"设置失败" msg:err ?: @"无应答"];
        [self refresh];
    }];
}

/* ---------- OpenCore Configurator + Sheer ---------- */
- (void)ocAction:(ActionTileView *)tile {
    NSString *cmd = objc_getAssociatedObject(tile, "fpc.cmd") ?: @"";
    [self runSys:cmd then:^(NSString *r, NSString *err) {
        if (!r) [self toast:@"写入失败" msg:err ?: @"无应答"];
        else    [self toast:@"已写入" msg:@"config.plist 已自动备份，重启生效"];
        [self refresh];
    }];
}

- (void)renderOC:(CGFloat)w {
    [self heading:@"OC / 菜单栏" sub:@"OpenCore Configurator 配置读写 · Sheer 透明菜单栏" y:24 w:w];

    RecSet *oc = [RecSet with:self.ocRaw];
    NSString *path = [oc get:0 key:@"path"] ?: @"未找到 EFI 分区里的 config.plist";
    NSString *boot = [oc get:0 key:@"bootargs"] ?: @"—";
    NSString *sip  = [oc get:0 key:@"sip"] ?: @"—";
    NSString *secure = [oc get:0 key:@"secureboot"] ?: @"—";

    CardView *card = [self card:NSMakeRect(0, 74, w - 8, 142)];
    (void)card;
    AddLabel(self.content, @"OpenCore 配置", NSMakeRect(16, 88, 240, 20),
              [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
    NSArray *info = @[
        @{ @"k":@"boot-args", @"v":boot }, @{ @"k":@"SIP", @"v":sip },
        @{ @"k":@"SecureBoot", @"v":secure }, @{ @"k":@"配置文件", @"v":path }
    ];
    for (int i = 0; i < (int)info.count; i++) {
        CGFloat iy = 116 + i * 22;
        AddLabel(self.content, info[i][@"k"], NSMakeRect(16, iy, 90, 16),
                  [NSFont systemFontOfSize:10 weight:NSFontWeightMedium], C_TERT(), NSTextAlignmentLeft);
        AddLabel(self.content, info[i][@"v"], NSMakeRect(108, iy, w - 140, 16),
                  [NSFont systemFontOfSize:10 weight:NSFontWeightRegular], C_TEXT(), NSTextAlignmentLeft);
    }

    CGFloat y = 230;
    AddLabel(self.content, @"快捷修改（写入前自动备份）", NSMakeRect(0, y, w, 22),
              [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
    y += 30;
    CGFloat gap = 12, bw = (w - 8 - 3 * gap) / 4;
    NSMutableArray *acts = [NSMutableArray array];
    NSString *newBoot = [boot stringByReplacingOccurrencesOfString:@"-v" withString:@""];
    newBoot = [newBoot stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    [acts addObject:@{ @"t":@"去掉 -v", @"s":@"减少开机日志", @"c":@"OCSET bootargs ", @"a":newBoot }];
    [acts addObject:@{ @"t":@"关闭 SIP", @"s":@"csr-active-config 0x77", @"c":@"OCSET sip 0x77", @"a":@"" }];
    [acts addObject:@{ @"t":@"开启 SIP", @"s":@"csr-active-config 0x00", @"c":@"OCSET sip 0x00", @"a":@"" }];
    [acts addObject:@{ @"t":@"关 SecureBoot", @"s":@"SecureBootModel Disabled", @"c":@"OCSET secureboot Disabled", @"a":@"" }];
    for (int i = 0; i < (int)acts.count; i++) {
        NSDictionary *d = acts[i];
        ActionTileView *tile = [[ActionTileView alloc] initWithFrame:NSMakeRect(i * (bw + gap), y, bw, 72)];
        tile.title = d[@"t"]; tile.sub = d[@"s"];
        tile.symbol = @"wrench.and.screwdriver"; tile.tint = C_ACCENT();
        NSString *cmd = [d[@"c"] stringByAppendingString:d[@"a"]];
        objc_setAssociatedObject(tile, "fpc.cmd", cmd, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        __weak ActionTileView *weakTile = tile;
        tile.action = ^{ if (weakTile) [self ocAction:weakTile]; };
        [self.content addSubview:tile];
    }
    y += 92;

    AddLabel(self.content, @"Kext 开关（按 config.plist 里的顺序）", NSMakeRect(0, y, w, 22),
              [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
    y += 30;
    NSString *kexts = [oc get:0 key:@"kexts"] ?: @"";
    NSArray *list = [kexts componentsSeparatedByString:@","];
    int shown = 0;
    for (NSString *ent in list) {
        NSArray *kv = [ent componentsSeparatedByString:@":"];
        if (kv.count < 2 || ![(NSString *)kv[0] length]) continue;
        CardView *row = [self card:NSMakeRect(0, y, w - 8, 52)];
        (void)row;
        AddLabel(self.content, kv[0], NSMakeRect(16, y + 10, w - 180, 20),
                  [NSFont systemFontOfSize:11 weight:NSFontWeightMedium], C_TEXT(), NSTextAlignmentLeft);
        AddLabel(self.content, [kv[1] isEqualToString:@"1"] ? @"已启用" : @"已停用",
                  NSMakeRect(w - 170, y + 12, 70, 16),
                  [NSFont systemFontOfSize:10 weight:NSFontWeightRegular], C_SUB(), NSTextAlignmentRight);
        ActionTileView *btn = [[ActionTileView alloc] initWithFrame:NSMakeRect(w - 92, y + 8, 72, 36)];
        btn.title = [kv[1] isEqualToString:@"1"] ? @"停用" : @"启用";
        btn.sub = @""; btn.symbol = @"switch.2"; btn.tint = C_BLUE();
        NSString *cmd = [NSString stringWithFormat:@"OCSET kext%d %@", shown,
                         [kv[1] isEqualToString:@"1"] ? @"0" : @"1"];
        objc_setAssociatedObject(btn, "fpc.cmd", cmd, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        __weak ActionTileView *weakBtn = btn;
        btn.action = ^{ if (weakBtn) [self ocAction:weakBtn]; };
        [self.content addSubview:btn];
        y += 60;
        if (++shown >= 12) break;
    }

    CardView *sheer = [self card:NSMakeRect(0, y + 6, w - 8, 96)];
    (void)sheer;
    AddLabel(self.content, @"Sheer · 透明菜单栏", NSMakeRect(16, y + 16, 260, 20),
              [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
    AddLabel(self.content, @"状态栏按 Sheer 的 template-mask 方式绘制：文字随菜单栏底色自动变白 / 变黑，无需彩色图标。",
              NSMakeRect(16, y + 40, w - 40, 16),
              [NSFont systemFontOfSize:9.5 weight:NSFontWeightRegular], C_SUB(), NSTextAlignmentLeft);
    ActionTileView *launch = [[ActionTileView alloc] initWithFrame:NSMakeRect(16, y + 60, 140, 34)];
    launch.title = @"打开 Sheer"; launch.sub = @""; launch.symbol = @"app.badge"; launch.tint = C_ACCENT();
    launch.action = ^{
        NSURL *u = [NSURL fileURLWithPath:@"/Applications/Sheer.app"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:u.path]) [[NSWorkspace sharedWorkspace] openURL:u];
        else [self toast:@"未安装" msg:@"系统里没有 Sheer.app"];
    };
    [self.content addSubview:launch];
    [self finishContent:y + 118];
}

- (void)quickAction:(NSString *)key {
    if ([key isEqualToString:@"enroll"]) { FpcEnrollShowWindow(); return; }
    if ([key isEqualToString:@"efi"])   { [self showPage:PageEfi]; return; }
    if ([key isEqualToString:@"kext"])  { [self showPage:PageKext]; return; }
    if ([key isEqualToString:@"clean"]) { [self showPage:PageClean]; return; }
}

/* ---------- 状态栏：照 Status Trio 的 template-mask 方案 ---------- */
/* 关键点（来自 status-trio/MenuBarInstanceRenderer.swift）：
 *   状态栏文字画进 NSImage，isTemplate = YES，系统按菜单栏背景自动着色——
 *   深色菜单栏是白字，浅色菜单栏是黑字，永远不会出现"白字看不见"。
 *   两行：上行 9pt 标签，下行 13pt 数值，列间距 3pt，紧凑不 spacer。 */
static NSImage *BarTemplateImage(NSArray<NSDictionary *> *cells)
{
    /* 先量每列宽度 */
    NSMutableArray<NSNumber *> *widths = [NSMutableArray array];
    CGFloat totalW = 0;
    for (NSDictionary *c in cells) {
        NSString *label = c[@"l"], *value = c[@"v"] ?: @"—";
        NSDictionary *la = @{ NSFontAttributeName:[NSFont systemFontOfSize:9 weight:NSFontWeightMedium] };
        NSDictionary *va = @{ NSFontAttributeName:[NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightSemibold] };
        CGFloat w = MAX([label sizeWithAttributes:la].width, [value sizeWithAttributes:va].width) + 6;
        [widths addObject:@(w)];
        totalW += w;
    }
    CGFloat gap = 3;
    totalW += gap * (cells.count - 1);

    NSSize size = NSMakeSize(ceil(totalW), 32);
    NSImage *img = [[NSImage alloc] initWithSize:size];
    [img lockFocusFlipped:YES];
    /* 用黑色画：template image 会把它当成 alpha mask，颜色被系统替换 */
    NSColor *ink = [NSColor blackColor];
    CGFloat x = 0;
    for (NSInteger i = 0; i < (NSInteger)cells.count; i++) {
        NSDictionary *c = cells[i];
        CGFloat w = [widths[i] doubleValue];
        NSString *label = c[@"l"];
        NSString *value = c[@"v"] ?: @"—";
        NSMutableParagraphStyle *p = [NSMutableParagraphStyle new];
        p.alignment = NSTextAlignmentCenter;
        [label drawInRect:NSMakeRect(x, 0, w, 12)
           withAttributes:@{ NSFontAttributeName:[NSFont systemFontOfSize:9 weight:NSFontWeightMedium],
                             NSForegroundColorAttributeName:ink, NSParagraphStyleAttributeName:p }];
        [value drawInRect:NSMakeRect(x, 13, w, 18)
           withAttributes:@{ NSFontAttributeName:[NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightSemibold],
                             NSForegroundColorAttributeName:ink, NSParagraphStyleAttributeName:p }];
        x += w + gap;
    }
    [img unlockFocus];
    img.template = YES;
    return img;
}

- (void)buildStatusBar {
    self.barItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    self.barItem.button.target = self;
    self.barItem.button.action = @selector(showBarPanel:);
    self.barItem.button.toolTip = @"点开查看控制面板";
    [self updateStatusBar];
}

- (void)updateStatusBar {
    if (!self.barItem) return;
    MetricSnapshot *s = [MonitorHub shared].snap;
    /* 标签与参考图一致：CPU / dGPU / RAM / SSD / 温度功耗 / 网速。
     * 全部走 template image，不再用彩色 attributedTitle。 */
    NSArray *cells = @[
        @{ @"l":@"CPU",   @"v":s.cpuText },
        @{ @"l":@"dGPU",  @"v":s.gpuText },
        @{ @"l":@"RAM",   @"v":s.ramText },
        @{ @"l":@"SSD",   @"v":s.ssdText },
        @{ @"l":@"TEMP",  @"v":[NSString stringWithFormat:@"%@ %@", s.tempText, s.powerText] },
        @{ @"l":@"NET",   @"v":[NSString stringWithFormat:@"%@ %@", s.downShort, s.upShort] },
    ];
    self.barItem.button.image = BarTemplateImage(cells);
    self.barItem.button.attributedTitle = nil;
}

- (void)showBarPanel:(id)sender {
    if (!self.barPopover) {
        NSViewController *vc = [NSViewController new];
        StatusPanelView *v = [[StatusPanelView alloc] initWithFrame:NSMakeRect(0, 0, 320, 510)];
        vc.view = v;
        self.barPopover = [NSPopover new];
        self.barPopover.contentViewController = vc;
        self.barPopover.behavior = NSPopoverBehaviorTransient;
    }
    [[PanelState shared] refresh];
    [self.barPopover showRelativeToRect:self.barItem.button.bounds ofView:self.barItem.button preferredEdge:NSRectEdgeMinY];
}

@end

/* ================================================================== */
/* 状态栏弹出面板：Status Trio 式控制中心                              */
/* ================================================================== */

@implementation PanelState
+ (instancetype)shared {
    static PanelState *p; static dispatch_once_t once;
    dispatch_once(&once, ^{ p = [PanelState new]; p.wifiName = @"-"; });
    return p;
}
- (void)refresh {
    static BOOL busy = NO;
    if (busy) return;
    busy = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *r = SysCall(@"PANEL", 3.0, nil);
        if (r) {
            for (NSArray *rec in SplitRecords(r)) {
                if (rec.count < 2) continue;
                NSString *k = rec[0];
                if      ([k isEqualToString:@"vol"])      self.vol = [rec[1] intValue];
                else if ([k isEqualToString:@"bri"])      self.bri = [rec[1] intValue];
                else if ([k isEqualToString:@"wifi"])     self.wifi = [rec[1] intValue];
                else if ([k isEqualToString:@"wifi_name"])self.wifiName = rec[1];
                else if ([k isEqualToString:@"bt"])       self.bt = [rec[1] intValue];
                else if ([k isEqualToString:@"vpn"])      self.vpn = [rec[1] intValue];
                else if ([k isEqualToString:@"battery"])  self.battery = [rec[1] intValue];
                else if ([k isEqualToString:@"charging"]) self.charging = [rec[1] intValue];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            busy = NO;
            [[NSNotificationCenter defaultCenter] postNotificationName:kMetricsNote object:self];
        });
    });
}
@end

/* 环形仪表：外圈灰底 + 内圈彩色进度 + 中间大数值 + 单位 + 底部标签 */
@interface RingGauge : NSView
@property (nonatomic, copy) NSString *value, *unit, *label, *sub;
@property (nonatomic, assign) double progress;
@property (nonatomic, strong) NSColor *tint;
@end
@implementation RingGauge
- (BOOL)isFlipped { return YES; }
- (void)setValue:(NSString *)v { _value = [v copy]; [self setNeedsDisplay:YES]; }
- (void)setUnit:(NSString *)v { _unit = [v copy]; [self setNeedsDisplay:YES]; }
- (void)setLabel:(NSString *)v { _label = [v copy]; [self setNeedsDisplay:YES]; }
- (void)setSub:(NSString *)v { _sub = [v copy]; [self setNeedsDisplay:YES]; }
- (void)setProgress:(double)v { _progress = v; [self setNeedsDisplay:YES]; }
- (void)drawRect:(NSRect)dirty {
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    /* 卡片底 */
    NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 0.5, 0.5) xRadius:14 yRadius:14];
    [C_CARD() setFill]; [bg fill];
    [C_BORDER() setStroke]; bg.lineWidth = 1; [bg stroke];

    /* 圆环：圆心在卡片水平中央，纵向偏上 */
    CGFloat d = 62;
    NSRect ring = NSMakeRect((w - d) / 2, 8, d, d);
    NSBezierPath *track = [NSBezierPath bezierPathWithOvalInRect:ring];
    [[C_TEXT() colorWithAlphaComponent:0.10] setStroke];
    track.lineWidth = 6; [track stroke];

    double pr = MAX(0, MIN(1, self.progress));
    if (pr > 0.001) {
        NSBezierPath *arc = [NSBezierPath bezierPath];
        /* 从 12 点顺时针 */
        CGFloat cx = ring.origin.x + d / 2, cy = ring.origin.y + d / 2, r = d / 2 - 3;
        [arc appendBezierPathWithArcWithCenter:NSMakePoint(cx, cy) radius:r startAngle:90 endAngle:90 - 360 * pr clockwise:YES];
        [self.tint setStroke]; arc.lineWidth = 6; arc.lineCapStyle = NSLineCapStyleRound; [arc stroke];
    }

    /* 中间数值 */
    NSString *val = self.value ?: @"—";
    NSString *text = self.unit.length ? [NSString stringWithFormat:@"%@\n%@", val, self.unit] : val;
    NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
    ps.alignment = NSTextAlignmentCenter; ps.paragraphSpacing = 0;
    NSMutableAttributedString *a = [[NSMutableAttributedString alloc] initWithString:text attributes:@{
        NSFontAttributeName:[NSFont systemFontOfSize:19 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName:C_TEXT(), NSParagraphStyleAttributeName:ps }];
    if (self.unit.length) {
        NSRange ur = [text rangeOfString:self.unit];
        if (ur.location != NSNotFound)
            [a addAttributes:@{ NSFontAttributeName:[NSFont systemFontOfSize:9 weight:NSFontWeightMedium],
                                NSForegroundColorAttributeName:C_SUB() } range:ur];
    }
    [a drawInRect:NSMakeRect(0, ring.origin.y + 15, w, 34)];

    DrawTextV(self.label ?: @"", NSMakeRect(0, 74, w, 16),
              [NSFont systemFontOfSize:10 weight:NSFontWeightSemibold], C_SUB(), NSTextAlignmentCenter);
    if (self.sub.length)
        DrawTextV(self.sub, NSMakeRect(0, 89, w, 14),
                  [NSFont systemFontOfSize:8.5 weight:NSFontWeightRegular], C_TERT(), NSTextAlignmentCenter);
}
@end

/* 面板里的网络条：↓ / ↑ / ⚡ 三段 */
@interface NetStrip : CardView
@property (nonatomic, copy) NSString *down, *up, *total;
@end
@implementation NetStrip
- (void)setDown:(NSString *)v { _down = [v copy]; [self setNeedsDisplay:YES]; }
- (void)setUp:(NSString *)v { _up = [v copy]; [self setNeedsDisplay:YES]; }
- (void)setTotal:(NSString *)v { _total = [v copy]; [self setNeedsDisplay:YES]; }
- (void)drawRect:(NSRect)dirty {
    [super drawRect:dirty];
    DrawTextV(@"↓", NSMakeRect(12, 11, 16, 18), [NSFont systemFontOfSize:12 weight:NSFontWeightMedium], C_SUB(), NSTextAlignmentLeft);
    DrawTextV(self.down ?: @"—", NSMakeRect(32, 11, 70, 18), [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
    [C_SEP() setFill]; NSRectFill(NSMakeRect(112, 12, 1, 16));
    DrawTextV(@"↑", NSMakeRect(124, 11, 16, 18), [NSFont systemFontOfSize:12 weight:NSFontWeightMedium], C_SUB(), NSTextAlignmentLeft);
    DrawTextV(self.up ?: @"—", NSMakeRect(144, 11, 70, 18), [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
    [C_SEP() setFill]; NSRectFill(NSMakeRect(224, 12, 1, 16));
    DrawTextV(@"⚡", NSMakeRect(236, 11, 16, 18), [NSFont systemFontOfSize:11 weight:NSFontWeightRegular], C_SUB(), NSTextAlignmentLeft);
    DrawTextV(self.total ?: @"—", NSMakeRect(254, 11, 56, 18), [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold], C_TEXT(), NSTextAlignmentLeft);
}
@end

/* 控制中心行：图标 + 标题/副标题 + 右侧控件 + 齿轮 */
@interface ControlRow : NSView
@property (nonatomic, copy) NSString *symbol, *title, *sub, *detail;
@property (nonatomic, strong) NSColor *tint;
@property (nonatomic, assign) BOOL on, showToggle, showGear;
@property (nonatomic, copy) void (^onToggle)(BOOL on);
@property (nonatomic, copy) void (^onSlider)(int v);
@property (nonatomic, assign) int slider;
@end
@implementation ControlRow {
    NSImageView *_icon, *_gear;
    NSTrackingArea *_track;
    BOOL _hover;
}
- (BOOL)isFlipped { return YES; }
- (instancetype)initWithFrame:(NSRect)f {
    if ((self = [super initWithFrame:f])) {
        _icon = [[NSImageView alloc] initWithFrame:NSMakeRect(12, 13, 22, 22)];
        _icon.imageScaling = NSImageScaleProportionallyDown;
        [self addSubview:_icon];
        _gear = [[NSImageView alloc] initWithFrame:NSMakeRect(f.size.width - 30, 17, 16, 16)];
        _gear.image = SymbolImage(@"gearshape", 12);
        _gear.contentTintColor = C_TERT();
        [self addSubview:_gear];
        _tint = C_ACCENT();
    }
    return self;
}
- (void)setSymbol:(NSString *)s { _symbol = [s copy]; _icon.image = SymbolImage(s, 17); _icon.contentTintColor = self.tint; }
- (void)setTint:(NSColor *)t { _tint = t; _icon.contentTintColor = t; }
- (void)setShowGear:(BOOL)g { _showGear = g; _gear.hidden = !g; }
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_track) [self removeTrackingArea:_track];
    _track = [[NSTrackingArea alloc] initWithRect:self.bounds
        options:(NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect)
        owner:self userInfo:nil];
    [self addTrackingArea:_track];
}
- (void)mouseEntered:(NSEvent *)e { _hover = YES; [self setNeedsDisplay:YES]; }
- (void)mouseExited:(NSEvent *)e  { _hover = NO;  [self setNeedsDisplay:YES]; }
- (void)mouseDown:(NSEvent *)e {
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    /* 开关区域：右侧靠齿轮左边 44pt */
    CGFloat toggleX = self.bounds.size.width - (_showGear ? 52 : 38);
    if (self.showToggle && p.x >= toggleX - 6 && p.x <= toggleX + 38 && p.y >= 12 && p.y <= 38) {
        self.on = !self.on;
        if (self.onToggle) self.onToggle(self.on);
        return;
    }
    /* 滑块区域 */
    if (self.onSlider && p.x >= 100 && p.x <= self.bounds.size.width - 40) {
        int v = (int)((p.x - 100) / (self.bounds.size.width - 140) * 100);
        self.slider = MAX(0, MIN(100, v));
        if (self.onSlider) self.onSlider(self.slider);
    }
}
- (void)drawRect:(NSRect)dirty {
    if (_hover) {
        [[C_TEXT() colorWithAlphaComponent:0.04] setFill];
        NSRectFill(self.bounds);
    }
    [C_SEP() setFill];
    NSRectFill(NSMakeRect(44, self.bounds.size.height - 1, self.bounds.size.width - 44, 1));

    DrawTextV(self.title ?: @"", NSMakeRect(44, 8, 180, 18),
              [NSFont systemFontOfSize:12 weight:NSFontWeightMedium], C_TEXT(), NSTextAlignmentLeft);
    DrawTextV(self.sub ?: @"", NSMakeRect(44, 25, 200, 14),
              [NSFont systemFontOfSize:9.5 weight:NSFontWeightRegular], C_SUB(), NSTextAlignmentLeft);

    CGFloat right = self.bounds.size.width - (_showGear ? 40 : 26);
    if (self.showToggle) {
        CGFloat tw = 34, th = 20;
        NSRect tr = NSMakeRect(right - tw - 4, 15, tw, th);
        NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:tr xRadius:10 yRadius:10];
        [(self.on ? SRGB(0.25, 0.56, 1.0) : [C_TEXT() colorWithAlphaComponent:0.16]) setFill];
        [p fill];
        CGFloat d = 16;
        NSRect knob = NSMakeRect(self.on ? tr.origin.x + tw - d - 2 : tr.origin.x + 2, tr.origin.y + 2, d, d);
        [[NSColor whiteColor] setFill];
        [[NSBezierPath bezierPathWithOvalInRect:knob] fill];
    } else if (self.onSlider) {
        CGFloat sx = 100, sw = self.bounds.size.width - 140;
        NSRect sr = NSMakeRect(sx, 21, sw, 6);
        NSBezierPath *tp = [NSBezierPath bezierPathWithRoundedRect:sr xRadius:3 yRadius:3];
        [[C_TEXT() colorWithAlphaComponent:0.12] setFill]; [tp fill];
        CGFloat fw = sw * MAX(0, MIN(1, (double)self.slider / 100.0));
        if (fw > 0) {
            NSBezierPath *fp = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(sx, 21, fw, 6) xRadius:3 yRadius:3];
            [C_ACCENT() setFill]; [fp fill];
        }
        [[NSColor whiteColor] setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(sx + fw - 6, 19, 10, 10)] fill];
        if (self.detail.length)
            DrawTextV(self.detail, NSMakeRect(right - 42, 10, 40, 16),
                      [NSFont systemFontOfSize:10 weight:NSFontWeightMedium], C_SUB(), NSTextAlignmentRight);
    } else if (self.detail.length) {
        DrawTextV(self.detail, NSMakeRect(right - 90, 15, 88, 16),
                  [NSFont systemFontOfSize:10 weight:NSFontWeightRegular], C_SUB(), NSTextAlignmentRight);
    }
}
@end

/* 面板主体 */
@implementation StatusPanelView {
    NSMutableArray<RingGauge *> *_gauges;
    NetStrip *_netStrip;
    ControlRow *_volRow, *_briRow, *_wifiRow, *_btRow;
}
- (instancetype)initWithFrame:(NSRect)f {
    if ((self = [super initWithFrame:f])) {
        [self buildUI];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(metricsChanged:)
                                                     name:kMetricsNote object:nil];
        [[PanelState shared] refresh];
    }
    return self;
}
- (void)dealloc { [[NSNotificationCenter defaultCenter] removeObserver:self]; }

- (void)buildUI {
    CGFloat w = self.bounds.size.width;
    /* 顶部四个环形仪表 */
    _gauges = [NSMutableArray array];
    CGFloat gap = 8, gx = 12, gw = (w - 24 - 3 * gap) / 4;
    NSColor *colors[] = { C_GREEN(), C_GREEN(), C_ACCENT(), C_BLUE() };
    for (int i = 0; i < 4; i++) {
        RingGauge *g = [[RingGauge alloc] initWithFrame:NSMakeRect(gx + i * (gw + gap), 12, gw, 108)];
        g.tint = colors[i];
        [self addSubview:g];
        [_gauges addObject:g];
    }

    /* 网络条 */
    _netStrip = [[NetStrip alloc] initWithFrame:NSMakeRect(12, 130, w - 24, 40)];
    [self addSubview:_netStrip];

    /* 分组行 */
    CGFloat y = 184;
    NSArray *rows = @[
        @{ @"k":@"battery", @"i":@"battery.100.bolt", @"t":@"电池", @"s":@"", @"c":C_GREEN() },
        @{ @"k":@"wifi",    @"i":@"wifi",             @"t":@"Wi-Fi", @"s":@"", @"c":C_BLUE() },
        @{ @"k":@"vpn",     @"i":@"lock.shield",      @"t":@"VPN", @"s":@"未连接", @"c":C_ACCENT() },
        @{ @"k":@"bt",      @"i":@"bluetooth",        @"t":@"蓝牙", @"s":@"没有已连接设备", @"c":C_BLUE() },
        @{ @"k":@"vol",     @"i":@"speaker.wave.2",   @"t":@"内建输出", @"s":@"", @"c":C_ACCENT() },
        @{ @"k":@"bri",     @"i":@"sun.max",          @"t":@"内建视网膜显示器", @"s":@"", @"c":C_ORANGE() },
    ];
    for (NSDictionary *d in rows) {
        ControlRow *r = [[ControlRow alloc] initWithFrame:NSMakeRect(12, y, w - 24, 52)];
        r.symbol = d[@"i"]; r.tint = d[@"c"];
        r.title = d[@"t"]; r.sub = d[@"s"];
        r.showGear = YES;
        NSString *key = d[@"k"];
        if ([key isEqualToString:@"wifi"] || [key isEqualToString:@"bt"] || [key isEqualToString:@"vpn"]) {
            r.showToggle = YES;
            __weak ControlRow *wr = r;
            r.onToggle = ^(BOOL on) {
                if ([key isEqualToString:@"vpn"]) { wr.on = !on; return; } /* VPN 由系统控制 */
                NSString *cmd = [NSString stringWithFormat:@"SYS %@ %@", [key isEqualToString:@"wifi"] ? @"WIFI" : @"BT", on ? @"1" : @"0"];
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    SysCall([cmd substringFromIndex:4], 8.0, nil);
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        [[PanelState shared] refresh];
                    });
                });
            };
            if      ([key isEqualToString:@"wifi"]) _wifiRow = r;
            else if ([key isEqualToString:@"bt"])   _btRow = r;
        } else if ([key isEqualToString:@"vol"] || [key isEqualToString:@"bri"]) {
            (void)r;
            __weak ControlRow *wr = r;
            r.onSlider = ^(int v) {
                wr.slider = v; wr.detail = [NSString stringWithFormat:@"%d%%", v];
                NSString *cmd = [key isEqualToString:@"vol"] ? [NSString stringWithFormat:@"SETVOL %d", v]
                                                             : [NSString stringWithFormat:@"SETBRI %d", v];
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    SysCall(cmd, 8.0, nil);
                });
            };
            if      ([key isEqualToString:@"vol"]) _volRow = r;
            else if ([key isEqualToString:@"bri"]) _briRow = r;
        }
        [self addSubview:r];
        y += 54;
    }

    /* 底部设置栏 */
    CardView *foot = [[CardView alloc] initWithFrame:NSMakeRect(12, y + 4, w - 24, 40)];
    [self addSubview:foot];
    DrawTextV(@"⚙", NSMakeRect(24, 11, 18, 18), [NSFont systemFontOfSize:12 weight:NSFontWeightRegular], C_SUB(), NSTextAlignmentLeft);
    DrawTextV(@"设置...", NSMakeRect(46, 11, 80, 18), [NSFont systemFontOfSize:11 weight:NSFontWeightMedium], C_TEXT(), NSTextAlignmentLeft);
    DrawTextV(@"v2.1", NSMakeRect(w - 90, 11, 50, 18), [NSFont systemFontOfSize:10 weight:NSFontWeightRegular], C_TERT(), NSTextAlignmentRight);
    DrawTextV(@"⋯", NSMakeRect(w - 38, 11, 20, 18), [NSFont systemFontOfSize:14 weight:NSFontWeightMedium], C_SUB(), NSTextAlignmentCenter);
}

- (void)metricsChanged:(NSNotification *)n {
    MetricSnapshot *s = [MonitorHub shared].snap;
    PanelState *p = [PanelState shared];
    NSArray *vals = @[
        @{ @"v":s.cpuText, @"u":@"", @"l":@"CPU", @"s":@"", @"p":@(s.cpu/100.0) },
        @{ @"v":s.gpuText, @"u":@"", @"l":@"GPU", @"s":@"", @"p":@(MAX(0,s.gpu)/100.0) },
        @{ @"v":[NSString stringWithFormat:@"%.0f", s.memUsed/1073741824.0], @"u":@"GB", @"l":@"RAM", @"s":[NSString stringWithFormat:@"%.0f%%",s.memPct], @"p":@(s.memPct/100.0) },
        @{ @"v":[NSString stringWithFormat:@"%.0f", s.diskUsed/1073741824.0], @"u":@"GB", @"l":@"SSD", @"s":[NSString stringWithFormat:@"%.0f%%",s.diskPct], @"p":@(s.diskPct/100.0) },
    ];
    for (int i = 0; i < 4 && i < (int)_gauges.count; i++) {
        RingGauge *g = _gauges[i];
        g.value = vals[i][@"v"]; g.unit = vals[i][@"u"];
        g.label = vals[i][@"l"]; g.sub = vals[i][@"s"];
        g.progress = [vals[i][@"p"] doubleValue];
    }
    _volRow.slider = p.vol; _volRow.detail = [NSString stringWithFormat:@"%d%%", p.vol];
    _briRow.slider = p.bri; _briRow.detail = [NSString stringWithFormat:@"%d%%", p.bri];
    _wifiRow.on = p.wifi;
    _wifiRow.title = p.wifi && ![p.wifiName isEqualToString:@"-"] ? p.wifiName : @"Wi-Fi";
    _wifiRow.sub = p.wifi ? (p.wifiName.length && ![p.wifiName isEqualToString:@"-"] ? @"已连接" : @"已开启") : @"已关闭";
    _btRow.on = p.bt;
    _btRow.sub = p.bt ? @"没有已连接设备" : @"已关闭";
    _netStrip.down = s.downShort; _netStrip.up = s.upShort;
    _netStrip.total = s.powerText;
    [self setNeedsDisplay:YES];
}
@end

/* ================================================================== */
/* App 代理                                                            */
/* ================================================================== */
@interface ConsoleAppDelegate : NSObject <NSApplicationDelegate>
@property (nonatomic, strong) ConsoleController *controller;
@end
@implementation ConsoleAppDelegate
/* 用户要求"状态栏合成一个"：Stats / Status Trio 会另外画一组同样的 CPU/GPU/
 * RAM 指标，挤在菜单栏右侧。这里默认接管，把重复的状态项关掉；
 * 想恢复它们：defaults write com.fpc.console ExclusiveMenuBar -bool NO */
- (void)takeOverMenuBar:(NSTimer *)t {
    if (![[NSUserDefaults standardUserDefaults] boolForKey:@"ExclusiveMenuBar"]) return;
    for (NSString *bid in @[ @"eu.exelban.Stats", @"com.lingsmbp.StatusTrio" ]) {
        for (NSRunningApplication *a in [NSRunningApplication runningApplicationsWithBundleIdentifier:bid])
            [a terminate];
    }
}
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{ @"ExclusiveMenuBar":@YES }];
    [NSTimer scheduledTimerWithTimeInterval:2.0 target:self selector:@selector(takeOverMenuBar:) userInfo:nil repeats:NO];
    [NSTimer scheduledTimerWithTimeInterval:30.0 target:self selector:@selector(takeOverMenuBar:) userInfo:nil repeats:YES];
    self.controller = [ConsoleController new];
    /* --panel: 只弹控制面板，用于截图 / 调试，不显示主窗口 */
    BOOL panelOnly = NO;
    for (NSString *a in [[NSProcessInfo processInfo] arguments])
        if ([a isEqualToString:@"--panel"]) panelOnly = YES;
    if (!panelOnly) {
        [self.controller windowDidLoad];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        [NSApp activateIgnoringOtherApps:YES];
    } else {
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    }
    [[MonitorHub shared] start];
    if (panelOnly) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            /* 调试窗口：直接把面板视图放进一个无标题栏窗口，便于截图验证 */
            NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(400, 200, 320, 510)
                styleMask:(NSWindowStyleMaskBorderless) backing:NSBackingStoreBuffered defer:NO];
            w.level = NSFloatingWindowLevel;
            w.opaque = NO;
            StatusPanelView *v = [[StatusPanelView alloc] initWithFrame:NSMakeRect(0, 0, 320, 510)];
            w.contentView = v;
            [w makeKeyAndOrderFront:nil];
            [NSApp activateIgnoringOtherApps:YES];
            objc_setAssociatedObject(self, "paneldebug", w, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        });
    }
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender { return NO; }
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender { return NSTerminateNow; }
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        ConsoleAppDelegate *d = [ConsoleAppDelegate new];
        app.delegate = d;
        [app run];
    }
    return 0;
}

