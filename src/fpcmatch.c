/*
 * fpcmatch.c — 指纹模板管理与匹配命令行
 *
 *   fpcmatch quality  <img.pgm>
 *   fpcmatch compare  <a.pgm> <b.pgm>
 *   fpcmatch enroll   <模板目录> <img1.pgm> [img2.pgm ...]
 *   fpcmatch verify   <模板目录> <probe.pgm> [阈值]
 *   fpcmatch list     <模板目录>
 */
#include "fpcimg.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <dirent.h>
#include <sys/stat.h>

#define DEFAULT_THRESHOLD 0.42

static unsigned char *load(const char *path)
{
    unsigned char *buf = malloc((size_t)FPC_W * FPC_H);
    if (!buf) return NULL;
    if (fpc_read_pgm(path, buf, FPC_W, FPC_H) != 0) { free(buf); return NULL; }
    return buf;
}

static int cmd_quality(const char *path)
{
    unsigned char *img = load(path);
    if (!img) return 1;
    double sd;
    double q = fpc_quality(img, FPC_W, FPC_H, &sd);
    printf("%s\n  对比度(std)=%.1f  质量分=%.3f  %s\n",
           path, sd, q, q >= 0.55 ? "可用" : (q >= 0.40 ? "勉强" : "不合格"));
    printf("Q %.3f %.1f\n", q, sd);   /* 机器可读 */
    free(img);
    return q >= 0.40 ? 0 : 2;
}

static int cmd_compare(const char *a, const char *b)
{
    unsigned char *ia = load(a), *ib = load(b);
    if (!ia || !ib) { free(ia); free(ib); return 1; }
    float *ta = malloc(sizeof(float) * FPC_W * FPC_H);
    float *tb = malloc(sizeof(float) * FPC_W * FPC_H);
    fpc_preprocess(ia, ta, FPC_W, FPC_H);
    fpc_preprocess(ib, tb, FPC_W, FPC_H);
    fpc_match_t m = fpc_match_wide(ta, tb, FPC_W, FPC_H);
    printf("score=%.4f  rot=%+.1f°  shift=(%d,%d)  overlap=%d\n",
           m.score, m.rot, m.dx, m.dy, m.overlap);
    free(ia); free(ib); free(ta); free(tb);
    return 0;
}

static int ensure_dir(const char *dir)
{
    struct stat st;
    if (stat(dir, &st) == 0) return S_ISDIR(st.st_mode) ? 0 : -1;
    return mkdir(dir, 0700);
}

static int cmd_enroll(const char *dir, int nfiles, char **files)
{
    if (ensure_dir(dir) != 0) { perror(dir); return 1; }
    int saved = 0;
    for (int i = 0; i < nfiles; i++) {
        unsigned char *img = load(files[i]);
        if (!img) continue;
        double sd;
        double q = fpc_quality(img, FPC_W, FPC_H, &sd);
        if (q < 0.40) {
            printf("  跳过 %s：质量 %.3f 不合格（对比度 %.1f）\n", files[i], q, sd);
            free(img);
            continue;
        }
        float *tpl = malloc(sizeof(float) * FPC_W * FPC_H);
        fpc_preprocess(img, tpl, FPC_W, FPC_H);

        char path[512];
        snprintf(path, sizeof path, "%s/tpl_%02d.tpl", dir, saved + 1);
        if (fpc_save_tpl(path, tpl, FPC_W, FPC_H) != 0) { free(img); free(tpl); continue; }
        printf("  + %s  (质量 %.3f, 对比度 %.1f)\n", path, q, sd);
        saved++;
        free(img); free(tpl);
    }
    printf("录用 %d/%d 帧\n", saved, nfiles);
    return saved > 0 ? 0 : 1;
}

static int tpl_files(const char *dir, char paths[][512], int maxn)
{
    DIR *d = opendir(dir);
    if (!d) return 0;
    struct dirent *e;
    int n = 0;
    while ((e = readdir(d)) != NULL && n < maxn) {
        size_t L = strlen(e->d_name);
        if (L > 4 && strcmp(e->d_name + L - 4, ".tpl") == 0) {
            snprintf(paths[n], 512, "%s/%s", dir, e->d_name);
            n++;
        }
    }
    closedir(d);
    /* 简单排序，保证输出稳定 */
    for (int i = 0; i < n; i++)
        for (int j = i + 1; j < n; j++)
            if (strcmp(paths[i], paths[j]) > 0) {
                char tmp[512];
                memcpy(tmp, paths[i], 512);
                memcpy(paths[i], paths[j], 512);
                memcpy(paths[j], tmp, 512);
            }
    return n;
}

static int cmd_verify(const char *dir, const char *probe, double thr)
{
    unsigned char *img = load(probe);
    if (!img) return 1;
    double sd;
    double q = fpc_quality(img, FPC_W, FPC_H, &sd);
    if (q < 0.40) {
        printf("REJECT quality=%.3f std=%.1f\n", q, sd);
        free(img);
        return 3;
    }
    float *prb = malloc(sizeof(float) * FPC_W * FPC_H);
    fpc_preprocess(img, prb, FPC_W, FPC_H);

    static char paths[64][512];
    int n = tpl_files(dir, paths, 64);
    if (n == 0) { printf("NO_TEMPLATE %s\n", dir); free(img); free(prb); return 4; }

    double best = 0, sum = 0;
    char bestname[512] = "";
    for (int i = 0; i < n; i++) {
        float *tpl = malloc(sizeof(float) * FPC_W * FPC_H);
        if (fpc_load_tpl(paths[i], tpl, FPC_W, FPC_H) != 0) { free(tpl); continue; }
        fpc_match_t m = fpc_match_wide(tpl, prb, FPC_W, FPC_H);
        printf("  %-24s score=%.4f rot=%+.1f shift=(%d,%d)\n",
               strrchr(paths[i], '/') + 1, m.score, m.rot, m.dx, m.dy);
        sum += m.score;
        if (m.score > best) { best = m.score; snprintf(bestname, sizeof bestname, "%s", paths[i]); }
        free(tpl);
    }
    double avg = n ? sum / n : 0;
    int ok = (best >= thr) && (avg >= thr * 0.45);
    printf("BEST %.4f  AVG %.4f  quality=%.3f  threshold=%.2f  -> %s\n",
           best, avg, q, thr, ok ? "MATCH" : "NO_MATCH");
    free(img); free(prb);
    return ok ? 0 : 2;
}

static int cmd_list(const char *dir)
{
    static char paths[64][512];
    int n = tpl_files(dir, paths, 64);
    for (int i = 0; i < n; i++) printf("%s\n", paths[i]);
    printf("共 %d 个模板\n", n);
    return 0;
}

int main(int argc, char **argv)
{
    if (argc < 3) {
        fprintf(stderr,
            "用法:\n"
            "  %s quality <img.pgm>\n"
            "  %s compare <a.pgm> <b.pgm>\n"
            "  %s enroll  <dir> <img.pgm...>\n"
            "  %s verify  <dir> <probe.pgm> [阈值=%.2f]\n"
            "  %s list    <dir>\n",
            argv[0], argv[0], argv[0], argv[0], DEFAULT_THRESHOLD, argv[0]);
        return 1;
    }
    if (!strcmp(argv[1], "quality")) return cmd_quality(argv[2]);
    if (!strcmp(argv[1], "compare")) {
        if (argc < 4) { fprintf(stderr, "需要两个文件\n"); return 1; }
        return cmd_compare(argv[2], argv[3]);
    }
    if (!strcmp(argv[1], "enroll")) return cmd_enroll(argv[2], argc - 3, argv + 3);
    if (!strcmp(argv[1], "verify")) {
        double thr = argc > 4 ? atof(argv[4]) : DEFAULT_THRESHOLD;
        return cmd_verify(argv[2], argv[3], thr);
    }
    if (!strcmp(argv[1], "at")) {
        extern int fpc_cmd_at(const char*, const char*, double, int, int);
        return fpc_cmd_at(argv[2], argv[3], atof(argv[4]), atoi(argv[5]), atoi(argv[6]));
    }
    if (!strcmp(argv[1], "list")) return cmd_list(argv[2]);
    fprintf(stderr, "未知命令 %s\n", argv[1]);
    return 1;
}

/* 追加：定点打分，便于调试搜索空间 */
int fpc_cmd_at(const char *a, const char *b, double rot, int dx, int dy)
{
    unsigned char *ia = malloc((size_t)FPC_W * FPC_H);
    unsigned char *ib = malloc((size_t)FPC_W * FPC_H);
    if (fpc_read_pgm(a, ia, FPC_W, FPC_H) || fpc_read_pgm(b, ib, FPC_W, FPC_H)) return 1;
    float *ta = malloc(sizeof(float) * FPC_W * FPC_H);
    float *tb = malloc(sizeof(float) * FPC_W * FPC_H);
    fpc_preprocess(ia, ta, FPC_W, FPC_H);
    fpc_preprocess(ib, tb, FPC_W, FPC_H);
    int n = 0;
    double s = fpc_match_at(ta, tb, FPC_W, FPC_H, rot, dx, dy, &n);
    printf("at rot=%.1f dx=%d dy=%d -> %.4f (overlap=%d)\n", rot, dx, dy, s, n);
    return 0;
}
