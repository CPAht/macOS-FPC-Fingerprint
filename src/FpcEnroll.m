/*
 * FpcEnroll.m — 指纹录入（多指、可视化）
 *
 * 设计目标：把"盲按 5 次"变成看得见的过程。
 *   - 左栏是两只手，10 根手指，已录入的显示模板数；
 *   - 中间大图实时显示刚才那一帧的脊线，旁边是质量/一致度；
 *   - 每按一次给方向提示（往左/往右/转正），不合格的帧不進库；
 *   - 采满 5 帧由守护进程写进加密卷，按手指分目录编号。
 *
 * 为什么不在 App 里直接写模板：模板在加密卷里，root:wheel 0700。
 * App 以用户身份运行，只能通过 fpcd 的 RECORD / ENROLL_COMMIT 让 root 代写。
 */
#import <Cocoa/Cocoa.h>
#import <math.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <sys/stat.h>
#import <unistd.h>

static NSString *const kSock  = @"/var/run/fpcd.sock";
static NSString *const kStage = @"/tmp/.fpc-enroll";

/* 手指编号：1..5 左手拇指..小指，6..10 右手。0 = 旧模板 */
static NSString *fingerName(int f)
{
    static NSString *n[11] = {
        @"旧模板", @"左手拇指", @"左手食指", @"左手中指", @"左手无名指", @"左手小指",
        @"右手拇指", @"右手食指", @"右手中指", @"右手无名指", @"右手小指"
    };
    return (f >= 0 && f <= 10) ? n[f] : @"未知";
}

static NSArray<NSString *> *splitWS(NSString *s)
{
    NSMutableArray *a = [NSMutableArray array];
    for (NSString *p in [s componentsSeparatedByCharactersInSet:
                         [NSCharacterSet whitespaceCharacterSet]])
        if (p.length) [a addObject:p];
    return a;
}

/* ---------------- 与 fpcd 通信（一行请求、一行应答） ---------------- */

static NSString *fpcSend(NSString *req, int timeoutSec)
{
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return @"FAIL socket";

    struct timeval tv = { timeoutSec, 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);

    struct sockaddr_un sa;
    memset(&sa, 0, sizeof sa);
    sa.sun_family = AF_UNIX;
    strlcpy(sa.sun_path, kSock.UTF8String, sizeof sa.sun_path);
    if (connect(fd, (struct sockaddr *)&sa, sizeof sa) != 0) {
        close(fd);
        return @"FAIL connect";
    }

    NSString *line = [req stringByAppendingString:@"\n"];
    if (write(fd, line.UTF8String, line.length) < 0) { close(fd); return @"FAIL write"; }

    NSMutableData *md = [NSMutableData data];
    char c;
    while (read(fd, &c, 1) == 1) {
        if (c == '\n') break;
        [md appendBytes:&c length:1];
        if (md.length > 900) break;
    }
    close(fd);
    NSString *s = [[NSString alloc] initWithData:md encoding:NSUTF8StringEncoding];
    return s.length ? s : @"FAIL empty";
}

/* ---------------- PGM → NSImage ---------------- */

static NSImage *imageFromPGM(NSString *path)
{
    NSData *d = [NSData dataWithContentsOfFile:path];
    if (d.length < 16) return nil;
    const unsigned char *p = d.bytes;
    NSUInteger len = d.length, i = 2;
    if (p[0] != 'P' || p[1] != '5') return nil;

    int vals[3] = {0, 0, 0};
    for (int k = 0; k < 3; k++) {
        while (i < len) {
            if (p[i] == '#') { while (i < len && p[i] != '\n') i++; }
            else if (isspace(p[i])) i++;
            else break;
        }
        int v = 0;
        while (i < len && isdigit(p[i])) { v = v * 10 + (p[i] - '0'); i++; }
        vals[k] = v;
    }
    i++;                                  /* maxval 后的单个空白 */
    int w = vals[0], h = vals[1];
    if (w <= 0 || h <= 0 || w > 4096 || h > 4096) return nil;
    if (i + (NSUInteger)w * h > len) return nil;

    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL pixelsWide:w pixelsHigh:h
        bitsPerSample:8 samplesPerPixel:1 hasAlpha:NO isPlanar:NO
        colorSpaceName:NSCalibratedWhiteColorSpace bytesPerRow:w bitsPerPixel:8];
    if (!rep) return nil;
    memcpy(rep.bitmapData, p + i, (size_t)w * h);

    NSImage *img = [[NSImage alloc] initWithSize:NSMakeSize(w, h)];
    [img addRepresentation:rep];
    return img;
}

/* ---------------- 指纹图标 ---------------- */

static void drawPrintGlyph(NSRect r, NSColor *color, CGFloat lw)
{
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    CGContextSaveGState(ctx);
    CGPoint c = CGPointMake(NSMidX(r), NSMidY(r) + NSHeight(r) * 0.06);
    [color setStroke];
    CGContextSetLineCap(ctx, kCGLineCapRound);

    CGFloat base = NSWidth(r) * 0.44;
    for (int i = 0; i < 3; i++) {
        CGFloat rad = base - i * NSWidth(r) * 0.135;
        if (rad < 1.5) break;
        CGMutablePathRef path = CGPathCreateMutable();
        CGPathAddArc(path, NULL, c.x, c.y, rad, M_PI * 0.86, M_PI * 2.14, false);
        CGContextAddPath(ctx, path);
        CGContextSetLineWidth(ctx, lw);
        CGContextStrokePath(ctx);
        CGPathRelease(path);
    }
    CGContextMoveToPoint(ctx, c.x, c.y + NSHeight(r) * 0.02);
    CGContextAddLineToPoint(ctx, c.x, c.y + NSHeight(r) * 0.30);
    CGContextSetLineWidth(ctx, lw);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
}

/* ---------------- 左栏：一根手指 ---------------- */

@interface FingerRow : NSControl
@property (nonatomic) int finger;
@property (nonatomic) int count;
@property (nonatomic) BOOL selected;
@end

@implementation FingerRow {
    NSTrackingArea *_track;
    BOOL _hover;
}

- (void)updateTrackingAreas
{
    [super updateTrackingAreas];
    if (_track) [self removeTrackingArea:_track];
    _track = [[NSTrackingArea alloc] initWithRect:self.bounds
                options:(NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow)
                owner:self userInfo:nil];
    [self addTrackingArea:_track];
}

- (void)mouseEntered:(NSEvent *)e { _hover = YES; self.needsDisplay = YES; }
- (void)mouseExited:(NSEvent *)e  { _hover = NO;  self.needsDisplay = YES; }
- (void)mouseDown:(NSEvent *)e    { [self sendAction:self.action to:self.target]; }

- (void)drawRect:(NSRect)dirty
{
    NSRect r = NSInsetRect(self.bounds, 2, 1.5);
    NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:r xRadius:8 yRadius:8];

    if (self.selected) {
        [[NSColor.controlAccentColor colorWithAlphaComponent:0.17] setFill];
        [bg fill];
        NSRect bar = NSMakeRect(NSMinX(r) + 0.5, NSMinY(r) + 7, 3, NSHeight(r) - 14);
        [NSColor.controlAccentColor setFill];
        [[NSBezierPath bezierPathWithRoundedRect:bar xRadius:1.5 yRadius:1.5] fill];
    } else if (_hover) {
        [[NSColor.labelColor colorWithAlphaComponent:0.06] setFill];
        [bg fill];
    }

    NSColor *c = self.selected ? NSColor.controlAccentColor
                : (self.count > 0 ? NSColor.labelColor : NSColor.tertiaryLabelColor);
    drawPrintGlyph(NSMakeRect(14, (NSHeight(self.bounds) - 20) / 2, 20, 20), c, 1.5);

    NSDictionary *attr = @{
        NSFontAttributeName: [NSFont systemFontOfSize:13 weight:self.selected ? NSFontWeightMedium : NSFontWeightRegular],
        NSForegroundColorAttributeName: self.count > 0 ? NSColor.labelColor : NSColor.secondaryLabelColor
    };
    [fingerName(self.finger) drawAtPoint:NSMakePoint(44, (NSHeight(self.bounds) - 17) / 2) withAttributes:attr];

    if (self.count > 0) {
        NSString *badge = [NSString stringWithFormat:@"%d", self.count];
        NSDictionary *battr = @{
            NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightSemibold],
            NSForegroundColorAttributeName: self.selected ? NSColor.controlAccentColor
                                                          : NSColor.secondaryLabelColor
        };
        NSSize bs = [badge sizeWithAttributes:battr];
        NSRect cap = NSMakeRect(NSWidth(self.bounds) - bs.width - 24,
                                (NSHeight(self.bounds) - 18) / 2, bs.width + 14, 18);
        NSBezierPath *cp = [NSBezierPath bezierPathWithRoundedRect:cap xRadius:9 yRadius:9];
        [(self.selected ? [NSColor.controlAccentColor colorWithAlphaComponent:0.16]
                        : [NSColor.labelColor colorWithAlphaComponent:0.07]) setFill];
        [cp fill];
        [badge drawAtPoint:NSMakePoint(NSMinX(cap) + 7, NSMidY(cap) - bs.height / 2)
            withAttributes:battr];
    }
}

@end

/* ---------------- 预览区 ---------------- */

@interface PreviewView : NSView
@property (nonatomic, strong) NSImage *image;
@property (nonatomic) double quality;
@property (nonatomic) BOOL hasFrame;
@end

@implementation PreviewView

- (void)drawRect:(NSRect)dirty
{
    NSRect card = NSInsetRect(self.bounds, 1, 1);
    NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:card xRadius:14 yRadius:14];
    [[NSColor.labelColor colorWithAlphaComponent:0.05] setFill];
    [bg fill];
    [[NSColor.separatorColor colorWithAlphaComponent:0.35] setStroke];
    bg.lineWidth = 1;
    [bg stroke];

    if (_image) {
        NSRect box = NSInsetRect(card, 16, 16);
        NSSize is = _image.size;
        double sx = NSWidth(box) / is.width, sy = NSHeight(box) / is.height;
        double s = MIN(sx, sy);
        NSRect dst = NSMakeRect(NSMidX(box) - is.width * s / 2,
                                NSMidY(box) - is.height * s / 2,
                                is.width * s, is.height * s);
        NSBezierPath *clip = [NSBezierPath bezierPathWithRoundedRect:dst xRadius:8 yRadius:8];
        [NSGraphicsContext saveGraphicsState];
        [clip addClip];
        [NSGraphicsContext currentContext].imageInterpolation = NSImageInterpolationHigh;
        [_image drawInRect:dst];
        [NSGraphicsContext restoreGraphicsState];

        /* 质量角标 */
        NSString *qt = [NSString stringWithFormat:@"质量 %.2f", _quality];
        NSDictionary *at = @{
            NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:10.5 weight:NSFontWeightMedium],
            NSForegroundColorAttributeName: NSColor.secondaryLabelColor
        };
        NSSize qs = [qt sizeWithAttributes:at];
        [qt drawAtPoint:NSMakePoint(NSMaxX(card) - qs.width - 14, NSMinY(card) + 10) withAttributes:at];
    } else {
        NSRect g = NSMakeRect(NSMidX(card) - 34, NSMidY(card) - 28, 68, 68);
        drawPrintGlyph(g, [NSColor.tertiaryLabelColor colorWithAlphaComponent:0.55], 2.4);

        NSString *t = self.hasFrame ? @"正在处理…" : @"等待按压";
        NSDictionary *at = @{
            NSFontAttributeName: [NSFont systemFontOfSize:12.5 weight:NSFontWeightRegular],
            NSForegroundColorAttributeName: NSColor.tertiaryLabelColor
        };
        NSSize ts = [t sizeWithAttributes:at];
        [t drawAtPoint:NSMakePoint(NSMidX(card) - ts.width / 2, NSMinY(card) + 26) withAttributes:at];
    }
}

@end

/* ---------------- 进度圆点 ---------------- */

@interface StepDots : NSView
@property (nonatomic) int total;
@property (nonatomic) int done;
@end

@implementation StepDots
- (void)setDone:(int)done { _done = done; self.needsDisplay = YES; }
- (void)setTotal:(int)total { _total = total; self.needsDisplay = YES; }

- (void)drawRect:(NSRect)dirty
{
    if (_total <= 0) return;
    CGFloat r = 5, gap = 20;
    CGFloat x = NSMidX(self.bounds) - ((_total - 1) * gap) / 2;
    CGFloat y = NSMidY(self.bounds);
    for (int i = 0; i < _total; i++) {
        NSRect c = NSMakeRect(x + i * gap - r, y - r, r * 2, r * 2);
        NSBezierPath *p = [NSBezierPath bezierPathWithOvalInRect:c];
        if (i < _done) {
            [NSColor.controlAccentColor setFill];
            [p fill];
        } else if (i == _done) {
            [NSColor.controlAccentColor setStroke];
            p.lineWidth = 2;
            [p stroke];
        } else {
            [[NSColor.tertiaryLabelColor colorWithAlphaComponent:0.45] setFill];
            [p fill];
        }
    }
}
@end

/* ---------------- 指标条 ---------------- */

@interface MeterView : NSView
@property (nonatomic, copy) NSString *title;
@property (nonatomic) double value;
@property (nonatomic, strong) NSColor *tint;
@end

@implementation MeterView
- (BOOL)isFlipped { return YES; }

- (void)setValue:(double)value
{
    _value = value;
    self.needsDisplay = YES;
}

- (void)drawRect:(NSRect)dirty
{
    NSDictionary *tat = @{
        NSFontAttributeName: [NSFont systemFontOfSize:11 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: NSColor.secondaryLabelColor
    };
    [_title drawAtPoint:NSMakePoint(0, 0) withAttributes:tat];

    NSString *vt = [NSString stringWithFormat:@"%.2f", _value];
    NSDictionary *vat = @{
        NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: _value > 0 ? NSColor.labelColor : NSColor.quaternaryLabelColor
    };
    NSSize vs = [vt sizeWithAttributes:vat];
    [vt drawAtPoint:NSMakePoint(NSWidth(self.bounds) - vs.width, 0) withAttributes:vat];

    NSRect track = NSMakeRect(0, 19, NSWidth(self.bounds), 6);
    NSBezierPath *tp = [NSBezierPath bezierPathWithRoundedRect:track xRadius:3 yRadius:3];
    [[NSColor.labelColor colorWithAlphaComponent:0.09] setFill];
    [tp fill];

    CGFloat w = MAX(0, MIN(1, _value)) * NSWidth(self.bounds);
    if (w > 0.5) {
        NSRect fill = NSMakeRect(0, 19, w, 6);
        [(_tint ?: NSColor.controlAccentColor) setFill];
        [[NSBezierPath bezierPathWithRoundedRect:fill xRadius:3 yRadius:3] fill];
    }
}
@end

/* ---------------- 主控制器 ---------------- */

@interface Controller : NSObject <NSApplicationDelegate, NSWindowDelegate>
@end

@implementation Controller {
    NSWindow *_win;
    NSMutableArray<FingerRow *> *_rows;
    FingerRow *_legacyRow;
    PreviewView *_preview;
    StepDots *_dots;
    MeterView *_qMeter, *_cMeter;
    NSTextField *_headTitle, *_headSub, *_status, *_hint;
    NSTextView *_log;
    NSButton *_btnStart, *_btnVerify, *_btnDel, *_btnMigrate;
    int _counts[11];
    int _sel;
    int _done, _target;
    BOOL _busy;
    dispatch_queue_t _q;
}

- (instancetype)init
{
    if ((self = [super init])) {
        _q = dispatch_queue_create("com.fpc.enroll.io", DISPATCH_QUEUE_SERIAL);
        _target = 5;
        _sel = 0;
        for (int i = 0; i < 11; i++) _counts[i] = 0;
    }
    return self;
}

- (void)ui:(dispatch_block_t)blk
{
    dispatch_async(dispatch_get_main_queue(), blk);
}

- (void)log:(NSString *)s
{
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm:ss";
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [df stringFromDate:[NSDate date]], s];
    dispatch_async(dispatch_get_main_queue(), ^{
        /* 第一行真实日志到来时，把开头的说明文字清掉，别让它冒充日志 */
        static NSString *const kIntro = @"这里会逐次记录按压结果：质量、一致度、丢帧原因。\n";
        NSString *cur = self->_log.string ?: @"";
        if ([cur isEqualToString:kIntro]) cur = @"";
        self->_log.string = [cur stringByAppendingString:line];
        [self->_log scrollRangeToVisible:NSMakeRange(self->_log.string.length, 0)];
    });
}

- (void)setStatus:(NSString *)s
{
    _status.stringValue = s;
}

- (void)setHint:(NSString *)s tone:(NSColor *)tone
{
    _hint.stringValue = s;
    _hint.textColor = tone ?: NSColor.secondaryLabelColor;
}

/* ---------------- 界面 ---------------- */

- (void)buildUI
{
    NSRect frame = NSMakeRect(0, 0, 900, 680);
    _win = [[NSWindow alloc] initWithContentRect:frame
             styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                        NSWindowStyleMaskMiniaturizable)
             backing:NSBackingStoreBuffered defer:NO];
    _win.title = @"FPC 指纹录入";
    _win.delegate = self;
    [_win center];
    NSView *root = _win.contentView;

    /* 左栏 */
    NSVisualEffectView *side = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, 268, 680)];
    side.material = NSVisualEffectMaterialSidebar;
    side.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    side.state = NSVisualEffectStateActive;
    [root addSubview:side];

    NSTextField *sideTitle = [self label:@"选择手指" size:15 weight:NSFontWeightSemibold color:NSColor.labelColor];
    sideTitle.frame = NSMakeRect(20, 640, 220, 20);
    [side addSubview:sideTitle];

    NSTextField *sideSub = [self label:@"已录入模板数显示在右侧" size:11 weight:NSFontWeightRegular color:NSColor.tertiaryLabelColor];
    sideSub.frame = NSMakeRect(20, 620, 230, 16);
    [side addSubview:sideSub];

    _rows = [NSMutableArray array];
    CGFloat y = 574;
    NSArray *sections = @[@"左手", @"右手"];
    for (int s = 0; s < 2; s++) {
        NSTextField *sec = [self label:sections[s] size:11 weight:NSFontWeightSemibold color:NSColor.secondaryLabelColor];
        sec.frame = NSMakeRect(22, y, 100, 16);
        [side addSubview:sec];
        y -= 42;
        for (int k = 0; k < 5; k++) {
            int fid = s * 5 + k + 1;
            FingerRow *row = [[FingerRow alloc] initWithFrame:NSMakeRect(16, y, 236, 38)];
            row.finger = fid;
            row.target = self;
            row.action = @selector(rowClicked:);
            [side addSubview:row];
            [_rows addObject:row];
            y -= 42;
        }
        y -= 8;
    }

    NSTextField *legacyLab = [self label:@"旧版模板" size:11 weight:NSFontWeightSemibold color:NSColor.secondaryLabelColor];
    legacyLab.frame = NSMakeRect(22, 78, 120, 16);
    [side addSubview:legacyLab];

    _legacyRow = [[FingerRow alloc] initWithFrame:NSMakeRect(16, 40, 236, 38)];
    _legacyRow.finger = 0;
    _legacyRow.target = self;
    _legacyRow.action = @selector(rowClicked:);
    _legacyRow.hidden = YES;
    [side addSubview:_legacyRow];

    /* 标题 */
    _headTitle = [self label:@"指纹录入" size:21 weight:NSFontWeightBold color:NSColor.labelColor];
    _headTitle.frame = NSMakeRect(292, 628, 400, 28);
    [root addSubview:_headTitle];

    _headSub = [self label:@"传感器 5.6 × 4.4 mm。每指建议 5 次，按同一位置、同一角度。"
                     size:12 weight:NSFontWeightRegular color:NSColor.secondaryLabelColor];
    _headSub.frame = NSMakeRect(292, 604, 580, 18);
    [root addSubview:_headSub];

    /* 预览 + 指标 */
    _preview = [[PreviewView alloc] initWithFrame:NSMakeRect(292, 372, 316, 216)];
    [root addSubview:_preview];

    NSTextField *curTitle = [self label:@"当前手指" size:11 weight:NSFontWeightSemibold color:NSColor.secondaryLabelColor];
    curTitle.frame = NSMakeRect(628, 566, 200, 16);
    [root addSubview:curTitle];

    NSTextField *curName = [self label:@"未选择" size:19 weight:NSFontWeightSemibold color:NSColor.labelColor];
    curName.tag = 101;
    curName.frame = NSMakeRect(628, 534, 240, 26);
    [root addSubview:curName];

    _qMeter = [[MeterView alloc] initWithFrame:NSMakeRect(628, 480, 240, 32)];
    _qMeter.title = @"图像质量";
    _qMeter.tint = NSColor.systemGreenColor;
    [root addSubview:_qMeter];

    _cMeter = [[MeterView alloc] initWithFrame:NSMakeRect(628, 436, 240, 32)];
    _cMeter.title = @"与基准帧一致度";
    _cMeter.tint = NSColor.controlAccentColor;
    [root addSubview:_cMeter];

    _hint = [self label:@"选一根手指，点「开始录入」" size:12 weight:NSFontWeightRegular color:NSColor.secondaryLabelColor];
    _hint.frame = NSMakeRect(628, 384, 240, 40);
    _hint.maximumNumberOfLines = 3;
    _hint.lineBreakMode = NSLineBreakByWordWrapping;
    [root addSubview:_hint];

    _dots = [[StepDots alloc] initWithFrame:NSMakeRect(292, 336, 316, 24)];
    _dots.total = _target;
    [root addSubview:_dots];

    _status = [self label:@"就绪：先在左边选一根手指" size:14 weight:NSFontWeightMedium color:NSColor.labelColor];
    _status.frame = NSMakeRect(292, 296, 576, 26);
    [root addSubview:_status];

    /* 日志 */
    NSScrollView *sv = [[NSScrollView alloc] initWithFrame:NSMakeRect(292, 92, 576, 192)];
    sv.hasVerticalScroller = YES;
    sv.borderType = NSNoBorder;
    sv.drawsBackground = YES;
    sv.backgroundColor = [NSColor.labelColor colorWithAlphaComponent:0.03];
    sv.wantsLayer = YES;
    sv.layer.cornerRadius = 10;
    _log = [[NSTextView alloc] initWithFrame:sv.bounds];
    _log.editable = NO;
    _log.selectable = YES;
    _log.drawsBackground = NO;
    _log.font = [NSFont monospacedSystemFontOfSize:10.5 weight:NSFontWeightRegular];
    _log.textColor = NSColor.secondaryLabelColor;
    _log.textContainerInset = NSMakeSize(12, 10);
    _log.string = @"这里会逐次记录按压结果：质量、一致度、丢帧原因。\n";
    _log.textColor = NSColor.secondaryLabelColor;
    sv.documentView = _log;
    [root addSubview:sv];

    /* 按钮 */
    _btnStart = [self button:@"开始录入" action:@selector(startEnroll) x:292 w:116 primary:YES];
    _btnVerify = [self button:@"验证一次" action:@selector(verifyOnce) x:418 w:104 primary:NO];
    _btnDel = [self button:@"删除本指" action:@selector(deleteFinger) x:532 w:104 primary:NO];
    _btnMigrate = [self button:@"迁移旧模板" action:@selector(migrateLegacy) x:646 w:116 primary:NO];

    NSButton *close = [self button:@"关闭" action:@selector(quitApp) x:774 w:94 primary:NO];
    close.keyEquivalent = @"w";

    [self refresh];
    [self updateButtons];

    for (NSView *v in _win.contentView.subviews) {
        if ([v isKindOfClass:[NSButton class]]) {
            NSButton *b = (NSButton *)v;
        }
    }
}

- (NSTextField *)label:(NSString *)s size:(CGFloat)sz weight:(NSFontWeight)w color:(NSColor *)c
{
    NSTextField *t = [[NSTextField alloc] initWithFrame:NSZeroRect];
    t.stringValue = s;
    t.bezeled = NO;
    t.drawsBackground = NO;
    t.editable = NO;
    t.selectable = NO;
    t.font = [NSFont systemFontOfSize:sz weight:w];
    t.textColor = c;
    return t;
}

- (NSButton *)button:(NSString *)title action:(SEL)sel x:(CGFloat)x w:(CGFloat)w primary:(BOOL)primary
{
    NSButton *b = [[NSButton alloc] initWithFrame:NSMakeRect(x, 40, w, 34)];
    b.title = title;
    b.target = self;
    b.action = sel;
    b.bezelStyle = NSBezelStyleRounded;
    if (primary) {
        b.keyEquivalent = @"\r";
        b.bezelColor = NSColor.controlAccentColor;
    }
    [self.window.contentView addSubview:b];
    return b;
}

- (NSWindow *)window { return _win; }

/* ---------------- 数据 ---------------- */

- (void)refresh
{
    dispatch_async(_q, ^{
        NSString *r = fpcSend(@"TPL_LIST", 6);
        int c[11] = {0};
        if ([r hasPrefix:@"OK"]) {
            NSArray *p = splitWS(r);
            for (NSUInteger i = 1; i < p.count; i++) {
                NSArray *kv = [p[i] componentsSeparatedByString:@":"];
                if (kv.count == 2) {
                    int f = [kv[0] intValue], n = [kv[1] intValue];
                    if (f >= 0 && f <= 10) c[f] = n;
                }
            }
        }
        NSMutableArray<NSNumber *> *snap = [NSMutableArray arrayWithCapacity:11];
        for (int i = 0; i < 11; i++) [snap addObject:@(c[i])];
        [self ui:^{
            for (int i = 0; i < 11; i++) self->_counts[i] = snap[i].intValue;
            for (FingerRow *row in self->_rows) row.count = self->_counts[row.finger];
            self->_legacyRow.count = self->_counts[0];
            self->_legacyRow.hidden = (self->_counts[0] == 0);
            [self updateSelectionTitle];
            [self updateButtons];
        }];
    });
}

- (void)updateSelectionTitle
{
    NSTextField *cur = [self.window.contentView viewWithTag:101];
    if (_sel == 0) {
        cur.stringValue = @"未选择";
        _headSub.stringValue = @"传感器 5.6 × 4.4 mm。每指建议 5 次，按同一位置、同一角度。";
        return;
    }
    cur.stringValue = fingerName(_sel);
    int n = _counts[_sel];
    if (n <= 0)
        _headSub.stringValue = @"还没有模板 · 建议录入 5 次（上限 8 次），每次按同一位置";
    else if (n >= 8)
        _headSub.stringValue = @"已录满 8 个模板 · 想重录请先「删除本指」";
    else
        _headSub.stringValue = [NSString stringWithFormat:@"已录入 %d 个模板 · 还可再录 %d 次（上限 8 次）", n, 8 - n];
}

- (void)updateButtons
{
    BOOL on = (_sel >= 1) && !_busy;
    _btnStart.enabled = on;
    _btnVerify.enabled = on;
    _btnDel.enabled = (_sel >= 1) && !_busy && _counts[_sel] > 0;
    _btnMigrate.enabled = !_busy && _counts[0] > 0;
}

- (void)rowClicked:(FingerRow *)row
{
    if (_busy) return;
    _sel = row.finger;
    for (FingerRow *r in _rows) r.selected = (r == row);
    _legacyRow.selected = (row == _legacyRow);
    for (FingerRow *r in _rows) r.needsDisplay = YES;
    _legacyRow.needsDisplay = YES;

    [self updateSelectionTitle];
    [self updateButtons];
    if (_sel == 0) {
        [self setStatus:@"旧模板：可迁移到某根手指，或直接删除"];
        [self setHint:@"先在上面选一根手指，再回来点「迁移旧模板」" tone:NSColor.secondaryLabelColor];
    } else {
        [self setStatus:@"就绪"];
        [self setHint:@"点「开始录入」，然后按同一位置连按 5 次" tone:NSColor.secondaryLabelColor];
    }
}

/* ---------------- 录入 ---------------- */

- (void)startEnroll
{
    if (_busy || _sel < 1) return;
    int f = _sel;

    /* 每根手指最多 8 个模板，已经有的要占额度。剩下的不够 5 次就只补差的那些。 */
    int room = 8 - _counts[f];
    if (room <= 0) {
        NSAlert *a = [[NSAlert alloc] init];
        a.messageText = [NSString stringWithFormat:@"「%@」已经有 %d 个模板", fingerName(f), _counts[f]];
        a.informativeText = @"单根手指上限是 8 个。继续录入不会有提升，先删掉本指旧模板再来。";
        [a addButtonWithTitle:@"好"];
        [a runModal];
        return;
    }
    int target = room < 5 ? room : 5;

    _busy = YES;
    _done = 0;
    _target = target;
    [_dots setTotal:_target];
    [_dots setDone:0];
    [_qMeter setValue:0];
    [_cMeter setValue:0];
    _preview.image = nil;
    _preview.hasFrame = NO;
    [_preview setNeedsDisplay:YES];
    [self updateButtons];
    [self log:[NSString stringWithFormat:@"开始录入 %@：本次需要 %d 次有效按压（已有 %d / 8）",
               fingerName(f), _target, _counts[f]]];

    __weak typeof(self) ws = self;
    dispatch_async(_q, ^{
        Controller *s = ws;
        if (!s) return;

        NSString *r = fpcSend([NSString stringWithFormat:@"ENROLL_BEGIN %d", f], 8);
        if (![r hasPrefix:@"OK"]) {
            [s failEnroll:[NSString stringWithFormat:@"无法开始录入：%@", r]];
            return;
        }

        int attempts = 0;
        int accepted = 0;
        while (accepted < s->_target && attempts < s->_target * 4) {
            attempts++;
            int need = accepted + 1;
            [s ui:^{
                [s setStatus:[NSString stringWithFormat:@"第 %d / %d 次：按下手指（保持同一位置）", need, s->_target]];
                [s setHint:@"按下去别滑，压稳一点再抬起" tone:NSColor.secondaryLabelColor];
            }];

            NSString *resp = fpcSend(@"RECORD 20", 40);
            NSArray *p = splitWS(resp);

            if ([resp hasPrefix:@"OK "] && p.count >= 8) {
                NSString *path = p[1];
                double q = [p[2] doubleValue];
                double cons = [p[4] doubleValue];
                NSImage *img = imageFromPGM(path);
                BOOL first = (accepted == 0);
                accepted++;
                int doneNow = accepted;
                [s ui:^{
                    s->_done = doneNow;
                    s->_preview.image = img;
                    s->_preview.quality = q;
                    s->_preview.hasFrame = YES;
                    [s->_preview setNeedsDisplay:YES];
                    [s->_qMeter setValue:q];
                    if (!first) [s->_cMeter setValue:cons];
                    [s->_dots setDone:s->_done];
                    [s setStatus:[NSString stringWithFormat:@"已采 %d / %d 次", s->_done, s->_target]];
                    [s setHint:first ? @"这是基准帧。接下来 4 次都按这个位置"
                                     : @"很好，保持一致"
                           tone:NSColor.systemGreenColor];
                    (void)[[NSSound soundNamed:@"Tink"] play];
                }];
                [s log:[NSString stringWithFormat:@"第 %d 帧 ok 质量=%.2f 一致度=%.2f", doneNow, q, cons]];
            } else if ([resp hasPrefix:@"FAIL weak"] && p.count >= 6) {
                double q = [p[2] doubleValue];
                double cons = [p[3] doubleValue];
                double rot = [p[4] doubleValue];
                int dx = [p[5] intValue], dy = [p[6] intValue];
                NSString *hint = [Controller hintForDx:dx dy:dy rot:rot];
                [s ui:^{
                    [s->_qMeter setValue:q];
                    [s setStatus:[NSString stringWithFormat:@"这次偏了（一致度 %.2f），没入库", cons]];
                    [s setHint:hint tone:NSColor.systemOrangeColor];
                    (void)[[NSSound soundNamed:@"Basso"] play];
                }];
                [s log:[NSString stringWithFormat:@"丢弃：一致度 %.2f dx=%d dy=%d rot=%.1f", cons, dx, dy, rot]];
            } else if ([resp hasPrefix:@"FAIL low-quality"] && p.count >= 4) {
                double q = [p[2] doubleValue];
                [s ui:^{
                    [s->_qMeter setValue:q];
                    [s setStatus:@"图像质量不够"];
                    [s setHint:@"按得再实一点、擦干手指，别蹭着按" tone:NSColor.systemOrangeColor];
                    (void)[[NSSound soundNamed:@"Basso"] play];
                }];
                [s log:[NSString stringWithFormat:@"质量不合格 %.2f", q]];
            } else if ([resp isEqualToString:@"FAIL no-finger"]) {
                [s ui:^{
                    [s setStatus:@"没检测到手指（20 秒超时）"];
                    [s setHint:@"把指尖整个压上去，停顿半秒再抬起" tone:NSColor.systemOrangeColor];
                }];
                [s log:@"超时：没抓到手指"];
            } else if ([resp hasPrefix:@"FAIL not-permitted"]) {
                [s failEnroll:@"守护进程拒绝：当前账户不是模板属主。请用安装时的账户运行，或以 root 运行。"];
                return;
            } else {
                [s log:[NSString stringWithFormat:@"未预期应答：%@", resp]];
                [s ui:^{ [s setStatus:@"重试中…"]; }];
            }
        }

        if (accepted == 0) {
            (void)fpcSend(@"ENROLL_ABORT", 6);
            [s failEnroll:@"一帧都没采到，已取消"];
            return;
        }

        NSString *c = fpcSend([NSString stringWithFormat:@"ENROLL_COMMIT %d", f], 30);
        NSArray *cp = splitWS(c);
        if ([c hasPrefix:@"OK "] && cp.count >= 3) {
            int saved = [cp[1] intValue], total = [cp[2] intValue];
            [s ui:^{
                [s setStatus:[NSString stringWithFormat:@"完成：新增 %d 个模板，%@ 共 %d 个", saved, fingerName(f), total]];
                [s setHint:@"录入完成。可以点「验证一次」现场测一下" tone:NSColor.systemGreenColor];
                [s->_preview setNeedsDisplay:YES];
                (void)[[NSSound soundNamed:@"Glass"] play];
            }];
            [s log:[NSString stringWithFormat:@"入库成功：新增 %d，本指共 %d", saved, total]];
        } else {
            [s failEnroll:[NSString stringWithFormat:@"入库失败：%@", c]];
            return;
        }

        s->_busy = NO;
        [s ui:^{ [s updateButtons]; }];
        [s refresh];
    });
}

- (void)failEnroll:(NSString *)msg
{
    _busy = NO;
    [self ui:^{
        [self setStatus:@"录入中断"];
        [self setHint:msg tone:NSColor.systemRedColor];
        [self updateButtons];
        (void)[[NSSound soundNamed:@"Basso"] play];
    }];
    [self log:msg];
}

/* dx/dy 的符号约定沿用采集端的实测：dx<0 表示这次整体偏右，要往左挪 */
+ (NSString *)hintForDx:(int)dx dy:(int)dy rot:(double)rot
{
    NSMutableString *h = [NSMutableString string];
    if (dx <= -6) [h appendString:@"往左"];
    if (dx >= 6)  [h appendString:@"往右"];
    if (dy <= -6) [h appendString:@"往上"];
    if (dy >= 6)  [h appendString:@"往下"];
    if (h.length) return [NSString stringWithFormat:@"位置偏了：%@挪一点再按", h];
    if (fabs(rot) >= 8) return [NSString stringWithFormat:@"手指转歪了（%.0f 度），按正重来", rot];
    return @"纹路对不上：换个接触面，或按压再实一点";
}

/* ---------------- 验证 ---------------- */

- (void)verifyOnce
{
    if (_busy || _sel < 1) return;
    int f = _sel;
    _busy = YES;
    [self updateButtons];
    [self setStatus:@"验证：请按一次"];
    [self setHint:@"按完等结果，和库里这根手指的模板比" tone:NSColor.secondaryLabelColor];
    [self log:@"开始验证一次"];

    __weak typeof(self) ws = self;
    dispatch_async(_q, ^{
        Controller *s = ws;
        if (!s) return;
        NSString *r = fpcSend(@"SAMPLE 20", 40);
        NSArray *p = splitWS(r);
        if (![r hasPrefix:@"OK "] || p.count < 4) {
            [s ui:^{
                s->_busy = NO;
                [s setStatus:@"验证失败：没抓到图"];
                [s setHint:r tone:NSColor.systemOrangeColor];
                [s updateButtons];
            }];
            return;
        }
        NSString *path = p[1];
        double q = [p[2] doubleValue];
        NSImage *img = imageFromPGM(path);

        NSString *v = fpcSend([NSString stringWithFormat:@"VERIFY %@ %d", path, f], 20);
        NSArray *vp = splitWS(v);
        [s ui:^{
            s->_busy = NO;
            s->_preview.image = img;
            s->_preview.quality = q;
            s->_preview.hasFrame = YES;
            [s->_preview setNeedsDisplay:YES];
            [s->_qMeter setValue:q];
            [s updateButtons];
            if ([v hasPrefix:@"OK "] && vp.count >= 3) {
                double best = [vp[1] doubleValue];
                BOOL pass = best >= 0.52;
                [s->_cMeter setValue:best];
                [s setStatus:[NSString stringWithFormat:@"匹配度 %.2f → %@", best, pass ? @"通过" : @"偏弱"]];
                [s setHint:pass ? @"这根手指的模板是可用的"
                                : @"分数偏低：可能按的位置和录入时差太多，建议补录 2 次"
                      tone:pass ? NSColor.systemGreenColor : NSColor.systemOrangeColor];
                (void)[[NSSound soundNamed:pass ? @"Glass" : @"Basso"] play];
                [s log:[NSString stringWithFormat:@"验证 %.4f（阈值 0.52）", best]];
            } else {
                [s setStatus:@"验证失败"];
                [s setHint:v tone:NSColor.systemOrangeColor];
                [s log:v];
            }
        }];
    });
}

/* ---------------- 删除 / 迁移 ---------------- */

- (void)deleteFinger
{
    if (_busy || _sel < 1) return;
    int f = _sel;
    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = [NSString stringWithFormat:@"删除「%@」的全部模板？", fingerName(f)];
    a.informativeText = [NSString stringWithFormat:@"当前有 %d 个，删掉后这根手指就不能解锁了。", _counts[f]];
    [a addButtonWithTitle:@"删除"];
    [a addButtonWithTitle:@"取消"];
    a.alertStyle = NSAlertStyleWarning;
    if ([a runModal] != NSAlertFirstButtonReturn) return;

    _busy = YES;
    [self updateButtons];
    __weak typeof(self) ws = self;
    dispatch_async(_q, ^{
        NSString *r = fpcSend([NSString stringWithFormat:@"TPL_DEL %d", f], 10);
        Controller *s = ws;
        if (!s) return;
        [s ui:^{
            s->_busy = NO;
            [s setStatus:[NSString stringWithFormat:@"已删除 %@", r]];
            [s updateButtons];
            [s refresh];
        }];
        [s log:[NSString stringWithFormat:@"删除 %@：%@", fingerName(f), r]];
    });
}

- (void)migrateLegacy
{
    if (_busy) return;
    int f = _sel;
    if (f < 1) {
        [self setHint:@"先在左边选一根手指，再迁移旧模板" tone:NSColor.systemOrangeColor];
        return;
    }
    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = [NSString stringWithFormat:@"把 %d 个旧模板归到「%@」？", _counts[0], fingerName(f)];
    a.informativeText = @"只是重命名，不改变模板内容。归好之后就能按手指单独管理、单独删除。";
    [a addButtonWithTitle:@"迁移"];
    [a addButtonWithTitle:@"取消"];
    if ([a runModal] != NSAlertFirstButtonReturn) return;

    _busy = YES;
    [self updateButtons];
    __weak typeof(self) ws = self;
    dispatch_async(_q, ^{
        NSString *r = fpcSend([NSString stringWithFormat:@"TPL_MIGRATE %d", f], 10);
        Controller *s = ws;
        if (!s) return;
        [s ui:^{
            s->_busy = NO;
            [s setStatus:[NSString stringWithFormat:@"迁移完成：%@", r]];
            [s updateButtons];
            [s refresh];
        }];
        [s log:[NSString stringWithFormat:@"迁移旧模板 → %@：%@", fingerName(f), r]];
    });
}

- (void)quitApp
{
    [NSApp terminate:nil];
}

- (BOOL)windowShouldClose:(NSWindow *)w
{
#ifdef FPC_EMBEDDED
    [w orderOut:nil];      /* 嵌入模式：关窗口只是收起来，不能把整个控制台带走 */
    return NO;
#else
    [NSApp terminate:nil];
    return YES;
#endif
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)a { return YES; }

- (void)applicationDidFinishLaunching:(NSNotification *)n
{
    [self buildUI];
    [_win makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

/* ---------------- 独立运行 / 嵌入控制台 ---------------- */

- (void)showEnrollWindow
{
    if (!_win) [self buildUI];
    [_win makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

@end

#ifndef FPC_EMBEDDED
static void buildMenu(void)
{
    NSMenu *bar = [[NSMenu alloc] init];
    NSMenuItem *appItem = [[NSMenuItem alloc] init];
    [bar addItem:appItem];
    NSMenu *app = [[NSMenu alloc] init];
    [app addItemWithTitle:@"关于 FPC 指纹录入" action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
    [app addItem:[NSMenuItem separatorItem]];
    [app addItemWithTitle:@"隐藏" action:@selector(hide:) keyEquivalent:@"h"];
    [app addItem:[NSMenuItem separatorItem]];
    [app addItemWithTitle:@"退出" action:@selector(terminate:) keyEquivalent:@"q"];
    appItem.submenu = app;
    [NSApp setMainMenu:bar];
}

int main(int argc, const char *argv[])
{
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        buildMenu();
        static Controller *ctl;
        ctl = [[Controller alloc] init];
        app.delegate = ctl;
        [app run];
    }
    return 0;
}
#else
/* 合并进「本机控制台」时，由那边调用这个函数把录入窗口叫出来 */
static Controller *g_enrollCtl = nil;

void FpcEnrollShowWindow(void)
{
    if (!g_enrollCtl) g_enrollCtl = [[Controller alloc] init];
    [g_enrollCtl showEnrollWindow];
}
#endif
