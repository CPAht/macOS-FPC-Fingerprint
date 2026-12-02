/*
 * fpcimg.c — 图像处理与匹配实现
 */
#define _GNU_SOURCE
#include "fpcimg.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <math.h>


/* ---------------------------------------------------------------- PGM IO */

static int read_token(FILE *f, char *buf, int cap)
{
    int c, n = 0;
    /* 跳过空白与注释 */
    for (;;) {
        c = fgetc(f);
        if (c == EOF) return -1;
        if (c == '#') { while (c != '\n' && c != EOF) c = fgetc(f); continue; }
        if (!isspace(c)) break;
    }
    while (c != EOF && !isspace(c)) {
        if (n < cap - 1) buf[n++] = (char)c;
        c = fgetc(f);
    }
    buf[n] = 0;
    return n > 0 ? 0 : -1;
}

int fpc_read_pgm(const char *path, unsigned char *dst, int w, int h)
{
    FILE *f = fopen(path, "rb");
    if (!f) { perror(path); return -1; }

    char tok[64];
    if (read_token(f, tok, sizeof tok) != 0 || strcmp(tok, "P5") != 0) {
        fprintf(stderr, "%s: 不是 P5 PGM\n", path);
        fclose(f);
        return -1;
    }
    int gw, gh, maxv;
    if (read_token(f, tok, sizeof tok) != 0) { fclose(f); return -1; }
    gw = atoi(tok);
    if (read_token(f, tok, sizeof tok) != 0) { fclose(f); return -1; }
    gh = atoi(tok);
    if (read_token(f, tok, sizeof tok) != 0) { fclose(f); return -1; }
    maxv = atoi(tok);

    if (gw != w || gh != h) {
        fprintf(stderr, "%s: 尺寸 %dx%d，期望 %dx%d\n", path, gw, gh, w, h);
        fclose(f);
        return -1;
    }
    if (maxv != 255) {
        fprintf(stderr, "%s: maxval=%d 不支持（需 255）\n", path, maxv);
        fclose(f);
        return -1;
    }
    /* read_token 已吃掉了 maxval 后的分隔空白，直接读像素 */
    size_t need = (size_t)w * h;
    if (fread(dst, 1, need, f) != need) {
        fprintf(stderr, "%s: 数据不足\n", path);
        fclose(f);
        return -1;
    }
    fclose(f);
    return 0;
}


/* --------------------------------------------------------- 预处理与质量 */

/* 盒式模糊（可分离，半径 r），float 输入 */
static void box_blur_f(const float *src, float *dst, int w, int h, int r)
{
    float *tmp = malloc(sizeof(float) * w * h);
    if (!tmp) { memset(dst, 0, sizeof(float) * w * h); return; }

    /* 横向 */
    for (int y = 0; y < h; y++) {
        double acc = 0;
        int cnt = 0;
        for (int x = -r; x <= r; x++) {
            int xx = x < 0 ? 0 : (x >= w ? w - 1 : x);
            acc += src[y * w + xx];
            cnt++;
        }
        for (int x = 0; x < w; x++) {
            tmp[y * w + x] = (float)(acc / cnt);
            int out = x - r, in = x + r + 1;
            int xo = out < 0 ? 0 : (out >= w ? w - 1 : out);
            int xi = in < 0 ? 0 : (in >= w ? w - 1 : in);
            acc += src[y * w + xi] - src[y * w + xo];
        }
    }
    /* 纵向 */
    for (int x = 0; x < w; x++) {
        double acc = 0;
        int cnt = 0;
        for (int y = -r; y <= r; y++) {
            int yy = y < 0 ? 0 : (y >= h ? h - 1 : y);
            acc += tmp[yy * w + x];
            cnt++;
        }
        for (int y = 0; y < h; y++) {
            dst[y * w + x] = (float)(acc / cnt);
            int out = y - r, in = y + r + 1;
            int yo = out < 0 ? 0 : (out >= h ? h - 1 : out);
            int yi = in < 0 ? 0 : (in >= h ? h - 1 : in);
            acc += tmp[yi * w + x] - tmp[yo * w + x];
        }
    }
    free(tmp);
}

/* 一级：去背景（半径 4）；二级：再压低频（半径 2）→ 带通，突出脊线 */
static void bandpass(const unsigned char *src, float *dst, int w, int h)
{
    int n = w * h;
    float *f = malloc(sizeof(float) * n);
    float *bg = malloc(sizeof(float) * n);
    float *bg2 = malloc(sizeof(float) * n);
    if (!f || !bg || !bg2) { free(f); free(bg); free(bg2); memset(dst, 0, sizeof(float) * n); return; }

    for (int i = 0; i < n; i++) f[i] = (float)src[i];
    box_blur_f(f, bg, w, h, 4);
    for (int i = 0; i < n; i++) bg[i] = f[i] - bg[i];      /* 高通 */

    box_blur_f(bg, bg2, w, h, 2);
    for (int i = 0; i < n; i++) dst[i] = bg[i] - bg2[i];    /* 带通 */

    free(f); free(bg); free(bg2);
}

void fpc_preprocess(const unsigned char *src, float *dst, int w, int h)
{
    int n = w * h;
    bandpass(src, dst, w, h);

    double mean = 0;
    for (int i = 0; i < n; i++) mean += dst[i];
    mean /= n;

    double var = 0;
    for (int i = 0; i < n; i++) {
        dst[i] -= (float)mean;
        var += (double)dst[i] * dst[i];
    }
    double sd = sqrt(var / n);
    if (sd < 1e-6) sd = 1e-6;
    for (int i = 0; i < n; i++) dst[i] = (float)(dst[i] / sd);
}

double fpc_quality(const unsigned char *src, int w, int h, double *out_std)
{
    int n = w * h;
    float *bp = malloc(sizeof(float) * n);
    if (!bp) return 0;
    bandpass(src, bp, w, h);

    double m = 0;
    for (int i = 0; i < n; i++) m += bp[i];
    m /= n;
    double v = 0;
    for (int i = 0; i < n; i++) {
        double d = bp[i] - m;
        v += d * d;
    }
    double sd = sqrt(v / n);
    if (out_std) *out_std = sd;

    /* 分块结构张量：真指纹在每个 16x16 块内脊线方向高度一致 */
    const int B = 16, S = 8;
    int total = 0, good = 0;
    double coh_good = 0;
    double sx = 0, sy = 0;
    for (int by = 0; by + B <= h; by += S) {
        for (int bx = 0; bx + B <= w; bx += S) {
            double Jxx = 0, Jyy = 0, Jxy = 0;
            for (int y = by + 1; y < by + B - 1; y++) {
                for (int x = bx + 1; x < bx + B - 1; x++) {
                    double gx = (bp[y * w + x + 1] - bp[y * w + x - 1]) / 2.0;
                    double gy = (bp[(y + 1) * w + x] - bp[(y - 1) * w + x]) / 2.0;
                    Jxx += gx * gx; Jyy += gy * gy; Jxy += gx * gy;
                }
            }
            total++;
            double tr = Jxx + Jyy;
            if (tr < 1e-6) continue;
            double det = Jxx * Jyy - Jxy * Jxy;
            double disc = sqrt(fmax(0.0, tr * tr / 4 - det));
            double l1 = tr / 2 + disc, l2 = tr / 2 - disc;
            double coh = (l1 + l2) > 0 ? (l1 - l2) / (l1 + l2) : 0;
            double energy = sqrt(tr);
            double theta = 0.5 * atan2(2 * Jxy, Jxx - Jyy);
            sx += cos(2 * theta) * energy;
            sy += sin(2 * theta) * energy;
            if (coh > 0.55 && energy > 4.0) { good++; coh_good += coh; }
        }
    }
    double cov = total ? (double)good / total : 0;
    double coh = good ? coh_good / good : 0;
    double R = (fabs(sx) + fabs(sy)) > 1e-9 ? hypot(sx, sy) / (double)(total ? total : 1) : 0;

    free(bp);

    double s_std = fmin(1.0, sd / 16.0);
    double s_coh = fmin(1.0, fmax(0.0, (coh - 0.50) / 0.35));
    double s_cov = fmin(1.0, cov / 0.70);
    double s_ori = fmin(1.0, fmax(0.0, (R - 0.20) / 0.55));
    return 0.30 * s_std + 0.25 * s_coh + 0.30 * s_cov + 0.15 * s_ori;
}

/* --------------------------------------------------------------- 匹配 */

/* 双线性采样；返回 0 表示越界 */
static inline int sample_bilinear(const float *img, int w, int h,
                                  double x, double y, float *out)
{
    if (x < 0 || y < 0 || x > w - 1.001 || y > h - 1.001) return 0;
    int x0 = (int)x, y0 = (int)y;
    int x1 = x0 + 1, y1 = y0 + 1;
    if (x1 >= w) x1 = w - 1;
    if (y1 >= h) y1 = h - 1;
    double fx = x - x0, fy = y - y0;
    double v = img[y0 * w + x0] * (1 - fx) * (1 - fy)
             + img[y0 * w + x1] * fx * (1 - fy)
             + img[y1 * w + x0] * (1 - fx) * fy
             + img[y1 * w + x1] * fx * fy;
    *out = (float)v;
    return 1;
}

/* 把 probe 按其中心旋转 rot 度，写入 buf，同时输出有效掩码 */
static void rotate_image(const float *src, float *dst, unsigned char *mask,
                         int w, int h, double rot_deg)
{
    double rad = rot_deg * M_PI / 180.0;
    double cs = cos(rad), sn = sin(rad);
    double cx = (w - 1) / 2.0, cy = (h - 1) / 2.0;

    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            double dx = x - cx, dy = y - cy;
            /* 逆映射：旋转 -rot */
            double sx = cx + dx * cs + dy * sn;
            double sy = cy - dx * sn + dy * cs;
            float v;
            if (sample_bilinear(src, w, h, sx, sy, &v)) {
                dst[y * w + x] = v;
                if (mask) mask[y * w + x] = 1;
            } else {
                dst[y * w + x] = 0;
                if (mask) mask[y * w + x] = 0;
            }
        }
    }
}

/* 给定已旋转的 probe（带掩码），在平移 (dx,dy) 处算皮尔逊相关 */
static double corr_shift(const float *T, const float *P, const unsigned char *mask,
                         int w, int h, int dx, int dy, int *out_n)
{
    int x0 = dx > 0 ? dx : 0;
    int y0 = dy > 0 ? dy : 0;
    int x1 = (w + dx) < w ? (w + dx) : w;
    int y1 = (h + dy) < h ? (h + dy) : h;
    if (x1 <= x0 || y1 <= y0) { if (out_n) *out_n = 0; return 0; }

    double st = 0, sp = 0, stt = 0, spp = 0, stp = 0;
    int n = 0;
    for (int y = y0; y < y1; y++) {
        const float *Trow = T + (size_t)y * w;
        const float *Prow = P + (size_t)(y - dy) * w - dx;
        const unsigned char *Mrow = mask ? mask + (size_t)(y - dy) * w - dx : NULL;
        for (int x = x0; x < x1; x++) {
            if (Mrow && !Mrow[x]) continue;
            double t = Trow[x], p = Prow[x];
            st += t; sp += p; stt += t * t; spp += p * p; stp += t * p;
            n++;
        }
    }
    if (out_n) *out_n = n;
    if (n < 200) return 0;

    double cov = stp - st * sp / n;
    double vt = stt - st * st / n;
    double vp = spp - sp * sp / n;
    if (vt <= 1e-9 || vp <= 1e-9) return 0;
    double r = cov / sqrt(vt * vp);
    return fabs(r);
}

double fpc_match_at(const float *tpl, const float *prb, int w, int h,
                    double rot_deg, int dx, int dy, int *overlap)
{
    float *rot = malloc(sizeof(float) * w * h);
    unsigned char *mask = malloc(w * h);
    if (!rot || !mask) { free(rot); free(mask); return 0; }
    rotate_image(prb, rot, mask, w, h, rot_deg);
    double s = corr_shift(tpl, rot, mask, w, h, dx, dy, overlap);
    free(rot); free(mask);
    return s;
}

fpc_match_t fpc_match(const float *tpl, const float *prb, int w, int h)
{
    fpc_match_t best = { 0, 0, 0, 0, 0 };
    int n = w * h;

    /* 带通信号对 1px 相位极敏感（7.5px 周期下 3px ≈ 145° 相移），
       所以粗搜必须用低通版本，精搜才用带通原图。 */
    float *lo_t = malloc(sizeof(float) * n);
    float *lo_p = malloc(sizeof(float) * n);
    float *lo_r = malloc(sizeof(float) * n);
    float *rot  = malloc(sizeof(float) * n);
    unsigned char *mask = malloc(n);
    if (!lo_t || !lo_p || !lo_r || !rot || !mask) {
        free(lo_t); free(lo_p); free(lo_r); free(rot); free(mask);
        return best;
    }

    box_blur_f(tpl, lo_t, w, h, 3);
    box_blur_f(prb, lo_p, w, h, 3);

    const int ROTS[] = { -16, -12, -8, -4, 0, 4, 8, 12, 16 };
    const int NROT = (int)(sizeof(ROTS) / sizeof(ROTS[0]));
    const int RANGE = 12;
    const int min_ov = (n * 72) / 100;

    /* 阶段一：低通 + 步长 2，逐角度算最高分 */
    double rot_score[16];
    for (int ri = 0; ri < NROT; ri++) rot_score[ri] = 0;
    for (int ri = 0; ri < NROT; ri++) {
        rotate_image(lo_p, lo_r, mask, w, h, ROTS[ri]);
        for (int dy = -RANGE; dy <= RANGE; dy += 2) {
            for (int dx = -RANGE; dx <= RANGE; dx += 2) {
                int cnt;
                double sc = corr_shift(lo_t, lo_r, mask, w, h, dx, dy, &cnt);
                if (cnt < min_ov) sc *= 0.80;
                if (sc > rot_score[ri]) rot_score[ri] = sc;
            }
        }
    }

    /* 选前三个角度 */
    int order[16];
    for (int i = 0; i < NROT; i++) order[i] = i;
    for (int i = 0; i < NROT; i++)
        for (int j = i + 1; j < NROT; j++)
            if (rot_score[order[j]] > rot_score[order[i]]) {
                int t = order[i]; order[i] = order[j]; order[j] = t;
            }

    /* 阶段二：三个候选角度，步长 1 全平移搜索 */
    fpc_match_t fine = { 0, 0, 0, 0, 0 };
    for (int a = 0; a < 3; a++) {
        double th = ROTS[order[a]];
        rotate_image(prb, rot, mask, w, h, th);
        for (int dy = -RANGE; dy <= RANGE; dy++) {
            for (int dx = -RANGE; dx <= RANGE; dx++) {
                int cnt;
                double sc = corr_shift(tpl, rot, mask, w, h, dx, dy, &cnt);
                if (cnt < min_ov) sc *= 0.80;
                if (sc > fine.score) {
                    fine.score = sc; fine.rot = th;
                    fine.dx = dx; fine.dy = dy; fine.overlap = cnt;
                }
            }
        }
    }

    /* 阶段三：角度精修 1° → 0.5° */
    for (int pass = 0; pass < 2; pass++) {
        double step = pass == 0 ? 1.0 : 0.5;
        double base_th = fine.rot;
        for (int k = -2; k <= 2; k++) {
            double th = base_th + step * k;
            rotate_image(prb, rot, mask, w, h, th);
            int cnt;
            double sc = corr_shift(tpl, rot, mask, w, h, fine.dx, fine.dy, &cnt);
            if (cnt < min_ov) sc *= 0.80;
            if (sc > fine.score) { fine.score = sc; fine.rot = th; fine.overlap = cnt; }
        }
    }

    free(lo_t); free(lo_p); free(lo_r); free(rot); free(mask);
    return fine;
}

/* ----------------------------------------------------------- 模板存取 */

static const char TPL_MAGIC[4] = { 'F', 'P', 'C', 'T' };

int fpc_save_tpl(const char *path, const float *tpl, int w, int h)
{
    FILE *f = fopen(path, "wb");
    if (!f) { perror(path); return -1; }
    unsigned char hdr[16];
    memset(hdr, 0, sizeof hdr);
    memcpy(hdr, TPL_MAGIC, 4);
    hdr[4] = 1;                    /* 版本 */
    hdr[8]  = (unsigned char)(w & 0xff);
    hdr[9]  = (unsigned char)(w >> 8);
    hdr[10] = (unsigned char)(h & 0xff);
    hdr[11] = (unsigned char)(h >> 8);
    fwrite(hdr, 1, sizeof hdr, f);
    fwrite(tpl, sizeof(float), (size_t)w * h, f);
    fclose(f);
    return 0;
}

int fpc_load_tpl(const char *path, float *tpl, int w, int h)
{
    FILE *f = fopen(path, "rb");
    if (!f) return -1;
    unsigned char hdr[16];
    if (fread(hdr, 1, sizeof hdr, f) != sizeof hdr) { fclose(f); return -1; }
    if (memcmp(hdr, TPL_MAGIC, 4) != 0) { fclose(f); return -1; }
    int tw = hdr[8] | (hdr[9] << 8);
    int th = hdr[10] | (hdr[11] << 8);
    if (tw != w || th != h) { fclose(f); return -1; }
    size_t need = (size_t)w * h;
    if (fread(tpl, sizeof(float), need, f) != need) { fclose(f); return -1; }
    fclose(f);
    return 0;
}

/* ------------------------------------------------- 宽范围匹配（小面积传感器）
 *
 * 112x88 的传感器只覆盖指尖 5.6x4.4mm，按压位置偏差 2~4mm 就是 40~80 像素，
 * 旧的 ±12 像素搜索必然失配。这里改成：
 *   半尺度粗搜（平移 ±36、旋转 ±16° 步长 4）→ 三个候选
 *   → 全尺度精修（±6 像素步长 1、角度 ±3° 步长 1）→ 0.5° 精修
 * 重叠下限降到 30%，因为位置偏移本来就是常态。
 */

static void downsample2(const float *src, float *dst, int w, int h)
{
    int hw = w / 2, hh = h / 2;
    for (int y = 0; y < hh; y++) {
        for (int x = 0; x < hw; x++) {
            int sx = x * 2, sy = y * 2;
            dst[y * hw + x] = 0.25f * (src[sy * w + sx] + src[sy * w + sx + 1]
                                     + src[(sy + 1) * w + sx] + src[(sy + 1) * w + sx + 1]);
        }
    }
}

fpc_match_t fpc_match_wide(const float *tpl, const float *prb, int w, int h)
{
    fpc_match_t best = { 0, 0, 0, 0, 0 };
    if (w < 40 || h < 40) return best;

    int n = w * h, hw = w / 2, hh = h / 2, hn = hw * hh;
    float *dt = malloc(sizeof(float) * hn);
    float *dp = malloc(sizeof(float) * hn);
    float *rot = malloc(sizeof(float) * n);
    unsigned char *mask = malloc((size_t)n);
    if (!dt || !dp || !rot || !mask) {
        free(dt); free(dp); free(rot); free(mask);
        return best;
    }

    downsample2(tpl, dt, w, h);
    downsample2(prb, dp, w, h);

    const int ROTS[] = { -16, -12, -8, -4, 0, 4, 8, 12, 16 };
    const int NROT = (int)(sizeof(ROTS) / sizeof(ROTS[0]));
    const char *env_r = getenv("FPC_CRANGE");
    const int CRANGE = env_r ? atoi(env_r) : 18;  /* 半尺度，全尺度 = 2x */
    const int min_ov_h = (hn * 30) / 100;

    double rot_score[16];
    int rot_dx[16], rot_dy[16];
    for (int i = 0; i < NROT; i++) { rot_score[i] = 0; rot_dx[i] = rot_dy[i] = 0; }

    for (int ri = 0; ri < NROT; ri++) {
        rotate_image(dp, rot, mask, hw, hh, ROTS[ri]);
        for (int dy = -CRANGE; dy <= CRANGE; dy += 2) {
            for (int dx = -CRANGE; dx <= CRANGE; dx += 2) {
                int cnt;
                double sc = corr_shift(dt, rot, mask, hw, hh, dx, dy, &cnt);
                if (cnt < min_ov_h) continue;
                if (sc > rot_score[ri]) { rot_score[ri] = sc; rot_dx[ri] = dx; rot_dy[ri] = dy; }
            }
        }
    }

    int order[16];
    for (int i = 0; i < NROT; i++) order[i] = i;
    for (int i = 0; i < NROT; i++)
        for (int j = i + 1; j < NROT; j++)
            if (rot_score[order[j]] > rot_score[order[i]]) { int t = order[i]; order[i] = order[j]; order[j] = t; }

    const int min_ov = (n * 30) / 100;
    fpc_match_t fine = { 0, 0, 0, 0, 0 };
    for (int a = 0; a < 3; a++) {
        int ri = order[a];
        if (rot_score[ri] <= 0) continue;
        int cx = rot_dx[ri] * 2, cy = rot_dy[ri] * 2;
        for (int da = -3; da <= 3; da++) {
            double th = ROTS[ri] + da;
            rotate_image(prb, rot, mask, w, h, th);
            for (int dy = -6; dy <= 6; dy++) {
                for (int dx = -6; dx <= 6; dx++) {
                    int cnt;
                    double sc = corr_shift(tpl, rot, mask, w, h, cx + dx, cy + dy, &cnt);
                    if (cnt < min_ov) continue;
                    if (sc > fine.score) {
                        fine.score = sc; fine.rot = th;
                        fine.dx = cx + dx; fine.dy = cy + dy; fine.overlap = cnt;
                    }
                }
            }
        }
    }

    /* 角度 0.5° 精修 */
    for (int k = -2; k <= 2; k++) {
        double th = fine.rot + 0.5 * k;
        rotate_image(prb, rot, mask, w, h, th);
        int cnt;
        double sc = corr_shift(tpl, rot, mask, w, h, fine.dx, fine.dy, &cnt);
        if (cnt < min_ov) continue;
        if (sc > fine.score) { fine.score = sc; fine.rot = th; fine.overlap = cnt; }
    }

    free(dt); free(dp); free(rot); free(mask);
    return fine;
}
