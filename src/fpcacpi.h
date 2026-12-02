#ifndef FPCACPI_H
#define FPCACPI_H
#include <stddef.h>

/* ACPI / 设备树体检：读 OC 配置、ACPI 表清单、IOKit 设备节点与驱动绑定情况。
 * 输出一行给 GUI，全部由 root 守护进程完成。 */
int acpi_report(int fd);
/* OpenCore Configurator 能力：读取 config.plist 关键项 / 定位配置文件 */
int oc_report(int fd);
int fpc_find_config(char *out, size_t n);

#endif
