#ifndef FPCACPI_H
#define FPCACPI_H

/* ACPI / 设备树体检：读 OC 配置、ACPI 表清单、IOKit 设备节点与驱动绑定情况。
 * 输出一行给 GUI，全部由 root 守护进程完成。 */
int acpi_report(int fd);

#endif
