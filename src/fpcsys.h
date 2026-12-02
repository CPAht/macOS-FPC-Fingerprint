#ifndef FPCSYS_H
#define FPCSYS_H

#include <sys/types.h>
#include <stddef.h>

/* 系统管理命令（清垃圾 / EFI / 驱动 / 开关 / 服务 / 监控 / ACPI）。
 * 只有 root 与 -o 指定的机主可用；返回 1 表示这条命令已被处理。 */
int sys_handle(int fd, const char *line, uid_t uid, uid_t owner_uid);

/* 直接 exec 子进程，不经过 shell（fpcsys.c 内实现，监控/ACPI 复用）。
 * 0 = 正常结束，-1 = 起不来，-2 = 超时。 */
int fpc_runv(char *const argv[], char *out, size_t outsz, int *statusOut, int timeout_ms);

/* 把路径里的换行/竖线/分号压成空格，保证一行协议不被破坏 */
void fpc_flatten(char *s);

/* 取当前登录用户的 home（root 进程里 getpwuid 拿的是 /var/root，不能用） */
const char *fpc_home_of(uid_t uid);

#endif
