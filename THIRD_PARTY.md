# 第三方实现参考与归属

本项目的监控、ACPI 读取、OpenCore 配置读写等底层能力，参考了以下开源项目。
**没有把它们的源码文件直接编译进来**（它们是 Swift / SwiftUI，本项目是 C / Objective-C），
而是读懂算法后用 C / Objective-C 重新实现，下面是逐项对应关系。

| 项目 | 许可 | 从它借鉴的实现 | 本项目对应文件 |
|---|---|---|---|
| **Stats** <https://github.com/exelban/Stats> | MIT | `Modules/GPU/reader.swift`：`IOAccelerator.PerformanceStatistics` 的 Renderer/Tiler 利用率、`AGCInfo.poweredOffByAGC` 供电状态；`SMC/smc.swift` 的 SMC 数据类型思路 | `src/fpcmon.c` 的 `sample_gpu()` |
| **Hackintool** <https://github.com/benbaker76/Hackintool> | MIT | `Sources/Hardware/PCIDevice.swift`：从 `IOPCIDevice` 读 vendor-id/device-id、`IORegistryEntryGetPath` 取 IOService 路径；`Sources/Core/IORegistry.swift` | `src/fpcacpi.c` 的 `collect_pci()` |
| **OpenCore Configurator** <https://github.com/Mackie100projects/OpenCore-Configurator> | 开源（本项目只读/重写其配置编辑能力） | `config.plist` 关键项读写、boot-args / csr-active-config / SecureBootModel / Kernel.Add.Enabled 的编辑路径与写入前备份 | `src/fpcacpi.c` 的 `oc_report()`、`src/fpcsys.c` 的 `sys_ocset()` |

原始许可全文可在各自仓库的 `LICENSE` 文件查看。本项目自身的许可见根目录 `LICENSE`。

## 为什么直接搬代码不可行

- 语言不同：上述项目是 Swift + SwiftUI，本项目全部是 C / Objective-C，无法直接编译。
- 依赖不同：Stats 依赖私有 SMC helper；Hackintool 是完整 AppKit 工程。
- 许可兼容：MIT 可以借鉴，但要保留署名，见上表。

因此采用「读懂原理 → 用 C/Objective-C 重写」的方式整合，而不是复制源码。

## 已移除的控制台实现归属

v2.x 曾带一个 Objective-C 写的「本机控制台」，其状态栏绘制参考了
Status Trio（Apache-2.0）与 Sheer（MIT）的 template-image 方案。
该控制台已从仓库移除（见 README「关于控制台」），相关归属记录在此保留，
以遵守原项目的署名要求。
