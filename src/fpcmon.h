#ifndef FPCMON_H
#define FPCMON_H

#include <stddef.h>
#include <sys/types.h>

/* 实时监控：守护进程内每 2 秒采样一次，GUI 只读缓存，避免反复起子进程。
 * 传感器（温度/功耗）走 ZenMaster，单独线程每 6 秒一次。 */
void mon_start(uid_t owner);

/* 输出一行 key|value;;key|value ...，返回写入长度 */
int mon_format(char *out, size_t outsz);

/* 控制面板状态：音量 / 亮度 / Wi-Fi / 蓝牙 / VPN / 电池。
 * 同样由守护进程采样缓存，GUI 一条 SYS PANEL 全拿到。 */
int mon_panel(char *out, size_t outsz);

#endif
