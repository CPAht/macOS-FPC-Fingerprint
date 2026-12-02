#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>

// Two visuals:
//  - App icon: squircle-clipped gradient badge, concentric fingerprint arcs + central bolt.
//  - Menu bar template: TRANSPARENT background, outline strokes only (arcs + bolt).
//    macOS tints every non-transparent pixel with the menu bar text color, so we
//    draw in solid black and leave the rest fully transparent.

static const CGFloat kRadii[5] = {0.355, 0.295, 0.235, 0.175, 0.115};

static void strokeArcs(CGContextRef c, CGFloat S, CGPoint center) {
    CGContextSetLineCap(c, kCGLineCapRound);
    CGContextSetLineWidth(c, S*0.052);
    for (int i = 0; i < 5; i++) {
        CGFloat r = S * kRadii[i];
        CGFloat start = (-215.0 + i*3.0) * M_PI / 180.0;
        CGFloat end   = (35.0 - i*3.0) * M_PI / 180.0;
        CGContextBeginPath(c);
        CGContextAddArc(c, center.x, center.y, r, start, end, 0);
        CGContextStrokePath(c);
    }
    CGContextSetLineWidth(c, S*0.056);
    CGContextBeginPath(c);
    CGContextAddArc(c, center.x, center.y + S*0.010, S*0.055, 200*M_PI/180, 340*M_PI/180, 0);
    CGContextStrokePath(c);
}

static void boltPath(CGContextRef c, CGPoint center, CGFloat S) {
    CGContextBeginPath(c);
    CGContextMoveToPoint(c,    center.x + S*0.055, center.y - S*0.120);
    CGContextAddLineToPoint(c, center.x - S*0.075, center.y + S*0.015);
    CGContextAddLineToPoint(c, center.x - S*0.005, center.y + S*0.015);
    CGContextAddLineToPoint(c, center.x - S*0.050, center.y + S*0.125);
    CGContextAddLineToPoint(c, center.x + S*0.080, center.y - S*0.020);
    CGContextAddLineToPoint(c, center.x + S*0.005, center.y - S*0.020);
    CGContextClosePath(c);
}

// ---------------- App icon (unchanged look) ----------------
static void drawAppIcon(CGContextRef c, CGFloat S) {
    CGRect full = CGRectMake(0, 0, S, S);
    CGContextSetAllowsAntialiasing(c, true);
    CGContextSetInterpolationQuality(c, kCGInterpolationHigh);

    CGFloat inset = S * 0.030;
    CGRect box = CGRectInset(full, inset, inset);
    CGFloat radius = S * 0.235;
    CGMutablePathRef squircle = CGPathCreateMutable();
    CGPathAddRoundedRect(squircle, NULL, box, radius, radius);
    CGContextSaveGState(c);
    CGContextAddPath(c, squircle);
    CGContextClip(c);

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGFloat comps[8] = {
        0.055, 0.090, 0.180, 1.0,
        0.075, 0.420, 0.520, 1.0
    };
    CGFloat locs[2] = {0.0, 1.0};
    CGGradientRef g = CGGradientCreateWithColorComponents(cs, comps, locs, 2);
    CGContextDrawLinearGradient(c, g, CGPointMake(0, S), CGPointMake(S, 0), 0);
    CGGradientRelease(g);

    CGFloat glow[12] = {
        0.36, 0.78, 1.0, 0.0,
        0.36, 0.78, 1.0, 0.16,
        0.36, 0.78, 1.0, 0.0
    };
    CGFloat glowLocs[3] = {0.0, 0.55, 1.0};
    CGGradientRef rg = CGGradientCreateWithColorComponents(cs, glow, glowLocs, 3);
    CGContextDrawRadialGradient(c, rg, CGPointMake(S*0.24, S*0.20), 0,
                                CGPointMake(S*0.42, S*0.36), S*0.72, 0);
    CGGradientRelease(rg);
    CGColorSpaceRelease(cs);
    CGContextRestoreGState(c);

    CGContextSaveGState(c);
    CGContextAddPath(c, squircle);
    CGContextClip(c);

    CGPoint center = CGPointMake(S*0.5, S*0.505);
    CGContextSetRGBStrokeColor(c, 0.92, 0.97, 1.0, 0.94);
    strokeArcs(c, S, center);

    CGContextSetRGBFillColor(c, 0.035, 0.075, 0.135, 0.88);
    CGContextBeginPath(c);
    CGContextAddArc(c, center.x, center.y, S*0.135, 0, 2*M_PI, 0);
    CGContextFillPath(c);

    CGContextSetLineJoin(c, kCGLineJoinRound);
    boltPath(c, center, S);
    CGContextSetRGBFillColor(c, 1.0, 0.84, 0.28, 1.0);
    CGContextFillPath(c);
    CGContextSetRGBStrokeColor(c, 1.0, 0.98, 0.80, 0.9);
    CGContextSetLineWidth(c, S*0.009);
    CGContextStrokePath(c);
    CGContextRestoreGState(c);
    CGPathRelease(squircle);
}

// ---------------- Menu bar template (transparent outline) ----------------
static void drawMenuTemplate(CGContextRef c, CGFloat S) {
    CGContextSetAllowsAntialiasing(c, true);
    // No background fill at all -> fully transparent except the strokes below.
    CGContextSetRGBStrokeColor(c, 0, 0, 0, 1);
    CGContextSetRGBFillColor(c, 0, 0, 0, 1);
    CGPoint center = CGPointMake(S*0.5, S*0.505);

    // Wider spacing than the app icon: leave a clear center so the bolt reads at 22pt.
    CGContextSetLineCap(c, kCGLineCapRound);
    CGContextSetLineWidth(c, S*0.055);
    const CGFloat menuRadii[4] = {0.375, 0.315, 0.255, 0.195};
    for (int i = 0; i < 4; i++) {
        CGFloat r = S * menuRadii[i];
        CGFloat start = (-212.0 + i*2.5) * M_PI / 180.0;
        CGFloat end   = (32.0 - i*2.5) * M_PI / 180.0;
        CGContextBeginPath(c);
        CGContextAddArc(c, center.x, center.y, r, start, end, 0);
        CGContextStrokePath(c);
    }

    // a small solid disc + bolt punched in the middle for a crisp focal point
    CGContextSetLineJoin(c, kCGLineJoinRound);
    CGContextBeginPath(c);
    CGContextAddArc(c, center.x, center.y, S*0.115, 0, 2*M_PI, 0);
    CGContextFillPath(c);
    // carve the bolt out of the disc using destination-out, then it reads as a cut-out
    CGContextSetBlendMode(c, kCGBlendModeDestinationOut);
    boltPath(c, center, S);
    CGContextFillPath(c);
    CGContextSetBlendMode(c, kCGBlendModeNormal);
}

static void writePNG(CGImageRef img, NSString *path) {
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:img];
    NSDictionary *props = @{};
    NSData *data = [rep representationUsingType:NSBitmapImageFileTypePNG properties:props];
    if (![data writeToFile:path atomically:YES]) fprintf(stderr, "write failed: %s\n", path.UTF8String);
}

static CGContextRef newContext(NSInteger px) {
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef c = CGBitmapContextCreate(NULL, px, px, 8, 0, cs,
                                           kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    return c;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSString *outDir = [NSString stringWithUTF8String:argv[1]];
        [[NSFileManager defaultManager] createDirectoryAtPath:outDir
                                  withIntermediateDirectories:YES attributes:nil error:nil];

        for (NSNumber *n in @[@16, @32, @64, @128, @256, @512, @1024]) {
            NSInteger px = n.integerValue;
            CGContextRef c = newContext(px);
            drawAppIcon(c, (CGFloat)px);
            CGImageRef img = CGBitmapContextCreateImage(c);
            writePNG(img, [outDir stringByAppendingPathComponent:
                           [NSString stringWithFormat:@"app_%ld.png", (long)px]]);
            CGImageRelease(img);
            CGContextRelease(c);
        }

        for (NSNumber *n in @[@22, @44, @66]) {
            NSInteger px = n.integerValue;
            CGContextRef c = newContext(px);
            drawMenuTemplate(c, (CGFloat)px);
            CGImageRef img = CGBitmapContextCreateImage(c);
            writePNG(img, [outDir stringByAppendingPathComponent:
                           [NSString stringWithFormat:@"menu_%ld.png", (long)px]]);
            CGImageRelease(img);
            CGContextRelease(c);
        }
        printf("icons written to %s\n", outDir.UTF8String);
    }
    return 0;
}
