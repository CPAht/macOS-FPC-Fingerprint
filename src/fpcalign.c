/* fpcalign.c — 宽范围对齐实验：验证"同指不同按"到底能不能对上
 * 思路：粗搜用低通图（对相位不敏感）+ 大范围旋转/平移，再用带通图精修。
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include "fpcimg.h"

static int load_pgm(const char *p, int *w, int *h, unsigned char **buf)
{
    FILE *f = fopen(p, "rb");
    if (!f) { perror(p); return -1; }
    char m[3]; int mx;
    if (fscanf(f, "%2s", m) != 1 || strcmp(m, "P5")) { fclose(f); return -1; }
    if (fscanf(f, "%d %d %d", w, h, &mx) != 3) { fclose(f); return -1; }
    fgetc(f);
    *buf = malloc((size_t)(*w) * (*h));
    if (fread(*buf, 1, (size_t)(*w) * (*h), f) != (size_t)(*w) * (*h)) { fclose(f); return -1; }
    fclose(f);
    return 0;
}

/* 简易盒式模糊，半径 r */
static void blur(const float *src, float *dst, int w, int h, int r)
{
    int n = w * h;
    float *tmp = malloc(sizeof(float) * n);
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++) {
            float s = 0; int c = 0;
            for (int k = -r; k <= r; k++) {
                int xx = x + k;
                if (xx < 0 || xx >= w) continue;
                s += src[y * w + xx]; c++;
            }
            tmp[y * w + x] = s / c;
        }
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++) {
            float s = 0; int c = 0;
            for (int k = -r; k <= r; k++) {
                int yy = y + k;
                if (yy < 0 || yy >= h) continue;
                s += tmp[yy * w + x]; c++;
            }
            dst[y * w + x] = s / c;
        }
    free(tmp);
}

int main(int argc, char **argv)
{
    if (argc < 3) { fprintf(stderr, "用法: fpcalign a.pgm b.pgm\n"); return 2; }

    int w, h, w2, h2;
    unsigned char *b1, *b2;
    if (load_pgm(argv[1], &w, &h, &b1) || load_pgm(argv[2], &w2, &h2, &b2)) return 1;
    if (w != w2 || h != h2) { fprintf(stderr, "尺寸不一致\n"); return 1; }
    int n = w * h;

    float *bp1 = malloc(sizeof(float) * n), *bp2 = malloc(sizeof(float) * n);
    fpc_preprocess(b1, bp1, w, h);
    fpc_preprocess(b2, bp2, w, h);

    /* 粗搜：半径 5 的强低通，只留包络/低频结构 */
    float *lo1 = malloc(sizeof(float) * n), *lo2 = malloc(sizeof(float) * n);
    blur(bp1, lo1, w, h, 5);
    blur(bp2, lo2, w, h, 5);

    double best = -1, best_rot = 0;
    int best_dx = 0, best_dy = 0, np = 0;
    for (double rot = -40; rot <= 40.001; rot += 4.0) {
        for (int dy = -45; dy <= 45; dy += 3) {
            for (int dx = -45; dx <= 45; dx += 3) {
                double r = fpc_match_at(lo1, lo2, w, h, rot, dx, dy, &np);
                if (r > best) { best = r; best_rot = rot; best_dx = dx; best_dy = dy; }
            }
        }
    }
    printf("粗搜: rot=%.1f  dx=%d dy=%d  score=%.4f\n", best_rot, best_dx, best_dy, best);

    /* 精修：带通图，角度 ±5 步长 1，平移 ±6 步长 1 */
    double fb = -1, frot = best_rot;
    int fdx = best_dx, fdy = best_dy;
    for (double rot = best_rot - 5; rot <= best_rot + 5.001; rot += 1.0) {
        for (int oy = -6; oy <= 6; oy++) {
            for (int ox = -6; ox <= 6; ox++) {
                double r = fpc_match_at(bp1, bp2, w, h, rot, best_dx + ox, best_dy + oy, &np);
                if (r > fb) { fb = r; frot = rot; fdx = best_dx + ox; fdy = best_dy + oy; }
            }
        }
    }
    printf("精搜: rot=%.1f  dx=%d dy=%d  score=%.4f\n", frot, fdx, fdy, fb);
    return 0;
}
