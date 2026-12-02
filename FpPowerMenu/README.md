# 指纹电源助手 (FpPowerMenu)

macOS 轻量菜单栏工具，把两件事聚拢到一个图标里：

- **FPC1022 指纹**：录入 / 管理 / 单次验证，状态直观显示模板数
- **RyzenAdj 电源**：四档功率切换（自适应 / 静音 60℃ / 续航 55℃ / 性能 85℃）+ SMU 实时状态

本 App **不提权、不弹密码框**。所有特权操作由本机已有的 root 守护进程 `fpcd` 和 RyzenAdj 脚本完成，App 只通过 Unix socket / 脚本调用。

## 构建

需要 macOS 13+ 与 Xcode Command Line Tools。

```bash
swift build --disable-sandbox
./build_app.sh
```

产物：`dist/指纹电源助手.app`，图标为透明轮廓（指纹弧线 + 中央镂空闪电）。

## 依赖（目标机器需预先具备）

| 模块 | 依赖 |
|---|---|
| 指纹 | root 守护进程 `fpcd`，socket `/var/run/fpcd.sock`；FPC1022 (VID 10a5 / PID 9200) |
| 电源 | `~/Documents/codex/scripts/run_ryzenadj_*.sh` 四档脚本 + `show_ryzenadj_status.sh` |
| 状态 | `~/Library/Application Support/ryzenadj-macos/active-profile` / `active-args` |

App 启动时通过 `SMAppService.mainApp` 自动注册登录项。

## 目录

- `Sources/FpPowerMenu/` — Swift 源码（AppDelegate、录入面板、fpcd 客户端、RyzenAdj 服务）
- `icon/` — 图标源文件与生成脚本、各尺寸 PNG
- `dist/AppIcon.icns` — App 图标
- `build_app.sh` — 组装 .app
- `register_login_item.swift` — 登录项注册工具（备用）

## 许可

仅供个人使用。详见仓库 LICENSE（如未随附，默认保留所有权利）。
