/* mkicon.m —— 生成本机控制台的 App 图标（1024 PNG）
 *
 * 设计：深色圆角底 + 系统 Touch ID 符号（白色）+ 底部一点暖橙辉光。
 * 用系统符号而不是手画弧线，是因为手画的同心圆一眼看过去像 Wi-Fi。
 *
 * 用法：mkicon <输出目录>   →  写出 16..1024 的 png
 */

#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>

static void drawIcon(CGContextRef ctx, CGFloat S)
{
    CGFloat k = S / 1024.0;

    CGFloat inset = 62 * k;
    CGRect box = CGRectMake(inset, inset, S - inset * 2, S - inset * 2);
    CGFloat radius = 186 * k;
    CGPathRef rounded = CGPathCreateWithRoundedRect(box, radius, radius, NULL);

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();

    /* ---- 底：低调的深蓝灰渐变 ---- */
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, rounded);
    CGContextClip(ctx);

    CGFloat cols[8] = { 0.196, 0.227, 0.286, 1.0,      /* #323A49 */
                        0.067, 0.075, 0.094, 1.0 };    /* #111318 */
    CGFloat locs[2] = { 0.0, 1.0 };
    CGGradientRef g = CGGradientCreateWithColorComponents(cs, cols, locs, 2);
    CGContextDrawLinearGradient(ctx, g, CGPointMake(0, CGRectGetMaxY(box)),
                                CGPointMake(0, CGRectGetMinY(box)), 0);
    CGGradientRelease(g);

    /* 顶部一层极淡的高光 + 四周压暗，让深色底有体积感，不糊 */
    CGFloat hi[8] = { 1, 1, 1, 0.07, 1, 1, 1, 0.0 };
    CGGradientRef gh = CGGradientCreateWithColorComponents(cs, hi, locs, 2);
    CGContextDrawRadialGradient(ctx, gh,
                                CGPointMake(S * 0.5, S * 0.95), 0,
                                CGPointMake(S * 0.5, S * 0.95), S * 0.85, 0);
    CGGradientRelease(gh);

    /* 暗角：内圈完全透明，只在边缘慢慢压下去，不能出现硬边圆 */
    CGFloat vg[8] = { 0, 0, 0, 0.0, 0, 0, 0, 0.30 };
    CGGradientRef gv = CGGradientCreateWithColorComponents(cs, vg, locs, 2);
    CGContextDrawRadialGradient(ctx, gv,
                                CGPointMake(S * 0.5, S * 0.5), S * 0.46,
                                CGPointMake(S * 0.5, S * 0.5), S * 0.86, 0);
    CGGradientRelease(gv);
    CGContextRestoreGState(ctx);

    /* ---- 主体：系统 Touch ID 符号 ---- */
    NSImage *sym = [NSImage imageWithSystemSymbolName:@"touchid" accessibilityDescription:nil];
    if (sym) {
        sym = [sym imageWithSymbolConfiguration:
               [NSImageSymbolConfiguration configurationWithPointSize:760 weight:NSFontWeightRegular]];

        NSImage *white = [NSImage imageWithSize:sym.size flipped:NO drawingHandler:^BOOL(NSRect r) {
            [sym drawInRect:r];
            [[NSColor colorWithWhite:1.0 alpha:0.97] set];
            NSRectFillUsingOperation(r, NSCompositingOperationSourceAtop);
            return YES;
        }];

        NSGraphicsContext *gc = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:NO];
        [NSGraphicsContext saveGraphicsState];
        [NSGraphicsContext setCurrentContext:gc];

        NSSize s = white.size;
        CGFloat maxW = S * 0.62, maxH = S * 0.62;
        CGFloat scale = MIN(maxW / s.width, maxH / s.height);
        CGFloat w = s.width * scale, h = s.height * scale;
        NSRect dst = NSMakeRect((S - w) / 2, (S - h) / 2 - S * 0.01, w, h);

        /* 一点点阴影，让它从深底上浮起来 */
        NSShadow *sh = [[NSShadow alloc] init];
        sh.shadowColor = [NSColor colorWithWhite:0 alpha:0.55];
        sh.shadowBlurRadius = 26 * k;
        sh.shadowOffset = NSMakeSize(0, -8 * k);
        [sh set];

        [white drawInRect:dst fromRect:NSZeroRect
                operation:NSCompositingOperationSourceOver fraction:1.0
                  respectFlipped:YES hints:nil];

        [NSGraphicsContext restoreGraphicsState];
    }

    /* ---- 外描边 ---- */
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, rounded);
    CGContextSetLineWidth(ctx, 3 * k);
    CGContextSetRGBStrokeColor(ctx, 1, 1, 1, 0.10);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);

    CGPathRelease(rounded);
    CGColorSpaceRelease(cs);
}

static BOOL writePNG(CGFloat px, NSString *path)
{
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, (size_t)px, (size_t)px, 8, 0, cs,
                                             kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!ctx) return NO;

    CGContextSetAllowsAntialiasing(ctx, true);
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    drawIcon(ctx, px);

    CGImageRef img = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!img) return NO;

    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:img];
    CGImageRelease(img);
    NSData *d = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    return [d writeToFile:path atomically:YES];
}

int main(int argc, const char *argv[])
{
    @autoreleasepool {
        NSString *dir = argc > 1 ? [NSString stringWithUTF8String:argv[1]] : @".";
        NSArray *sizes = @[@16, @32, @64, @128, @256, @512, @1024];
        for (NSNumber *n in sizes) {
            NSString *p = [dir stringByAppendingPathComponent:
                           [NSString stringWithFormat:@"icon_%@.png", n]];
            if (!writePNG(n.doubleValue, p)) {
                fprintf(stderr, "写 %s 失败\n", p.UTF8String);
                return 1;
            }
        }
        printf("图标已生成：%s\n", dir.UTF8String);
    }
    return 0;
}
