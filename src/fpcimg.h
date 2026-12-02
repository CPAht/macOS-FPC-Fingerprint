/*
 * fpcimg.h — FPC1022 图像处理与匹配核心
 *
 * 传感器输出 112x88 灰度图，脊线周期约 7.5px（对应 508dpi 下 0.4mm 间距）。
 * 匹配策略：高通去背景 → 旋转/平移全搜索 → 重叠区皮尔逊相关。
 * 不依赖任何第三方库（无 OpenCV / 无 numpy / 无 libusb）。
 */
#ifndef FPCIMG_H
#define FPCIMG_H

#define FPC_W 112
#define FPC_H 88

/* 读取 P5 格式 PGM，尺寸必须与 w/h 一致。成功返回 0 */
int fpc_read_pgm(const char *path, unsigned char *dst, int w, int h);

/* 预处理：局部均值高通 + 零均值单位方差。dst 与 src 尺寸相同 */
void fpc_preprocess(const unsigned char *src, float *dst, int w, int h);

/* 质量评分 0..1。同时可返回高通对比度（out_std，可为 NULL） */
double fpc_quality(const unsigned char *src, int w, int h, double *out_std);

typedef struct {
    double score;    /* 皮尔逊相关系数，已取绝对值（兼容极性翻转） */
    double rot;      /* 最优旋转角（度） */
    int    dx, dy;   /* 最优平移 */
    int    overlap;  /* 重叠像素数 */
} fpc_match_t;

/* 全搜索匹配：旋转 ±20°，平移 ±15px。返回最优结果 */
fpc_match_t fpc_match(const float *tpl, const float *prb, int w, int h);

/* 宽范围匹配：平移 ±36px、旋转 ±16°、允许 30% 重叠。
   112x88 小面积传感器按压位置漂移大，正式路径都用这个 */
fpc_match_t fpc_match_wide(const float *tpl, const float *prb, int w, int h);

/* 单点相关（给定旋转与平移，不做搜索），供调试用 */
double fpc_match_at(const float *tpl, const float *prb, int w, int h,
                    double rot_deg, int dx, int dy, int *overlap);

/* 模板文件读写（float32 裸数据 + 16 字节头 "FPCT" 版本 尺寸） */
int fpc_save_tpl(const char *path, const float *tpl, int w, int h);
int fpc_load_tpl(const char *path, float *tpl, int w, int h);

#endif
