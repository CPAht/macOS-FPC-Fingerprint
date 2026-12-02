#ifndef FPCSYS_H
#define FPCSYS_H

#include <sys/types.h>

/* 系统管理命令（清垃圾 / EFI / 驱动 / 开关 / 服务）。
 * 只有 root 与 -o 指定的机主可用；返回 1 表示这条命令已被处理。 */
int sys_handle(int fd, const char *line, uid_t uid, uid_t owner_uid);

#endif
