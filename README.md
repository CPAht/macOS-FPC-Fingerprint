# macOS FPC 指纹 —— 让黑苹果用上机身自带的指纹

给 **Fingerprint Cards（`10a5:xxxx`）** 指纹模组写的 macOS 用户态驱动与认证栈：
**sudo 免密、锁屏指纹解锁、系统认证框代填密码**。

不装 kext，不改内核，不需要关闭 SIP。纯用户态 + PAM + Accessibility。

![no kext](https://img.shields.io/badge/kernel%20extension-none-brightgreen)
![userland](https://img.shields.io/badge/IOKit%20%2B%20TLS--PSK-userland-blue)
![macOS](https://img.shields.io/badge/macOS-12%20%E2%80%93%2015%20tested-lightgrey)
![license](https://img.shields.io/badge/license-MIT-green)
[![version](https://img.shields.io/github/v/tag/CPAht/macOS-FPC-Fingerprint?label=version&color=success)](https://github.com/CPAht/macOS-FPC-Fingerprint/tags)

> 实测机型：小米笔记本 Pro 15 OLED 2021（Ryzen 5 5600H / macOS 15.8.3 / FPC `10a5:9200`）。
> 传感器只有 **112×88 @508dpi（5.6×4.4mm）**，市面上没有任何现成方案能驱动它 —— 这套代码是从 USB 抓包开始一行行写出来的。

---

## 一、一键安装

```bash
git clone https://github.com/CPAht/macOS-FPC-Fingerprint.git
cd macOS-FPC-Fingerprint
sudo ./install.sh
```

> 不用 git 也行：到 [Tags](https://github.com/CPAht/macOS-FPC-Fingerprint/tags) 下 `v1.0.0` 的 zip，解压后同样跑 `sudo ./install.sh`。

脚本会依次完成：**环境检查 → 编译 → 安装守护进程/PAM → 建加密模板库 → 存登录密码 → 引导录入 5 次指纹 → 安装锁屏代理 → 全链路体检**。
中途只需要你配合两件事：**输一次登录密码**（写进加密卷）和**按 5 次指纹**（同一根手指、同一位置、同一角度）。

```
前置：Xcode Command Line Tools（xcode-select --install）
要求：macOS 12+，Fingerprint Cards 模组
建议：装之前开一个 sudo -s 的终端别关（PAM 配错时的救命通道）
```

装完立刻验证：

```bash
sudo -k; sudo -v          # 应先提示按指纹，而不是 Password:
```

常用参数：

| 参数 | 作用 |
|---|---|
| `--rebuild` | 强制重新编译 |
| `--no-enroll` | 跳过录入（已有模板时本来就会跳过） |
| `--no-unlock` | 只做 sudo 指纹，不装锁屏代理 |
| `--yes` | 全自动，不做交互确认 |

---

## 二、实现了什么

图例：**✅ 实机验证** ｜ **🟡 已实现、有条件** ｜ **❌ 未做/做不到**

| # | 能力 | 状态 | 怎么实现的 | 实测情况 |
|---|---|---|---|---|
| 1 | **sudo 指纹免密** | ✅ | `pam_fpc.so` 挂进 `/etc/pam.d/sudo_local`，`sufficient` 放行 | 通过时得分 0.60–0.85，冒充 0.25–0.38 |
| 2 | **sudo 前先按手指，15 秒内免提示** | ✅ | `AUTH 0 15` 零等待查令牌，命中就不打印任何提示 | 实机通过 |
| 3 | **终端提示 + 一敲键让位给密码** | ✅ | 直接写 `/dev/tty`；`ioctl(FIONREAD)` 盯输入队列，有键立刻 `PAM_IGNORE` | 按键后 2 秒内退出，无回显、不吞字符 |
| 4 | **锁屏指纹解锁** | ✅ | 轮询会话状态 → Shift 唤出密码框 → AX 校验空 `AXSecureTextField` → 取密码 → `CGEventPost` 注入 | 两次真实锁屏解锁成功 |
| 5 | **系统认证框代填**（系统设置上锁 / Finder 解锁 / 安装器 / 磁盘工具 / 密码 App / 钥匙串访问） | 🟡 | 白名单 bundle + 焦点二次校验，只在密码框为空时注入 | 已实现；极少数自绘密码框识别不到 |
| 6 | **加密模板库** | ✅ | 64MB AES-256 sparsebundle，挂载点 `root:wheel 700`，口令 32 字节随机数入 System keychain | 12 个模板 SHA-256 校验一致 |
| 7 | **密码托管** | ✅ | 密码存卷内 `password.txt`（root 600），指纹通过后由守护进程在**同一条连接**下发 | 未认证连接请求返回 `FAIL bad-request` |
| 8 | **自适应学习** | ✅ | 认证成功且分数够高时入库新姿态，上限 12 个 | 越用越顺，按偏一点也能过 |
| 9 | **常驻布防** | ✅ | 开机即握手并 `--loop` 待命，锁屏后才握手这颗传感器不上报 | 已验证：锁屏后能收到手指事件 |
| 10 | **统一体检** | ✅ | `sudo fpctid status` 一次看硬件/守护/卷/PAM/代理/TCC | 全绿 |
| 11 | **一键安装 / 卸载** | ✅ | `install.sh` / `uninstall.sh`，自动识别用户、路径、产物位置 | 换机实测通过 |
| 12 | **图形管理员授权框用指纹** | ❌ | 结构性做不到，见下文第 4 节 | 已改走 sudo，脚本不再弹框 |
| 13 | **FileVault 预启动解锁** | ❌ | 预启动阶段没有用户态、没有 PAM 会话 | 不可能 |
| 14 | **多指 / 多用户** | ❌ | 模板库按机器单用户设计 | 未做 |

### 几个值得说的点

- **112×88 的图，怎么认出人**：不做细节点（一张图只能提 4 个，NBIS 的 `bozorth3` 最少要 10 个，得分恒为 0），改用**归一化互相关**：±36px / ±16° 半尺度粗搜 + 0.5° 精修，单模板约 110ms，12 模板全遍历约 1.3s。
- **锁屏后 USB 不认设备**：这颗传感器上电后不主动上报，必须先握手再等事件。所以守护进程开机就 `--loop` 常驻布防，锁屏时只是"等令牌"，不是"重新打开设备"。
- **PAM 怎么做到"不挡着输密码"**：`sufficient` 模块一旦等待就会把 `Password:` 顶掉。这里在等待期间盯终端输入队列，用户一敲键盘立刻返回 `PAM_IGNORE`，字符留在缓冲区交给 `pam_opendirectory`，一个都不丢。
- **不装 kext**：全程 IOKit 用户态 + TLS 1.2-PSK，系统升级不会因为 kext 签名/版本对不上而崩。

---

## 三、踩过的坑（全部已修）

这张表是这套东西真正的价值：每一条都是"照着教程做一定失败"的地方。

| # | 问题 | 现象 | 根因 | 状态 |
|---|---|---|---|---|
| 1 | 锁屏按指纹没反应 | 传感器亮，但密码框不填 | TCC 辅助功能授权绑定 **cdhash**，adhoc 签名每次重编译都变，旧记录失效 | ✅ `build-unlock.sh` 检测并引导重授权；SIP 关闭时可 `--sync-tcc` 直接同步 |
| 2 | 钥匙串读不出密码 | 认证通过但卡住，弹一个看不见的框 | 钥匙串条目 ACL 也绑 cdhash | ✅ 密码移入加密卷，由守护进程下发，彻底不用钥匙串 |
| 3 | 加密卷莫名被卸载 | 隔一会儿模板全没了 | 用 `launchctl submit` 建的临时任务退出时连带卸载 | ✅ 改由常驻 `fpcd` 自己持卷 |
| 4 | 卷内文件属主是 `_unknown` | `chown` 报错、写入被拒 | `hdiutil attach` 默认不带 `-owners` | ✅ `-owners on` + 挂载后统一 `chown root:wheel` |
| 5 | 历史采集帧全是同一张图 | 12 个模板 SHA-256 完全一样 | 归档用了 `link()`，所有帧指向同一个 inode | ✅ 改成真拷贝 |
| 6 | sudo 明明调了模块却总是要密码 | 日志 `FAIL no-finger`，屏幕上什么都没有 | `pam_info` 在 Apple 的 sudo 里不显示，用户只看到 `Password:` | ✅ 直接写 `/dev/tty` 打提示 |
| 7 | sudo 要干等 10 秒 | 按了手指也没用 | 常驻布防占着设备，`AUTH` 被拒 | ✅ 令牌机制：认证只查令牌，不抢设备 |
| 8 | 图形授权框反复要密码 | 装驱动时输了好几次 | 那个框是**先收密码再交给 PAM**（`use_first_pass`），指纹插不进去 | ✅ 脚本改走 `sudo`，弹框从工作流里消失（框本身无法接指纹，见下节） |
| 9 | hack-touchid 的算法跑不动 | `BOZORTH3 SCORE=0` | 112×88 只提 4 个细节点，低于算法下限 10 | ✅ 换成小面积可用的相关匹配 |
| 10 | 脚本报 `unbound variable`（换台机器必现） | `line 100: TPL_DIR<乱码>: unbound variable` | macOS 自带 bash 3.2 把 `$VAR` 后紧跟的中文首字节并进变量名 | ✅ 13 处全部改成 `${VAR}` |
| 11 | 重装后跑的还是旧程序 | 明明装了新包，行为没变 | 旧进程没被杀，`bootstrap` 变成空操作 | ✅ TERM → 等 3s → KILL → `kickstart -k` |
| 12 | 换台机器装不上 | `No such file or directory` / `chown: ht` | 脚本写死作者路径 `/Users/ht`、UID `501`、产物在脚本同级 | ✅ 自动识别用户/组/家目录/产物位置 |
| 13 | 跑一次 `build-unlock.sh` 就残废 | `fpcd`、`pam_fpc.so` 消失 | 脚本 `rm -rf build` 把其它产物一起删了 | ✅ 只清 `build/FpcUnlock.app` |
| 14 | 手指压着时布防失败 | 常驻会话被打死，锁屏失效 | ARM 失败直接 `return 3` 退出 | ✅ 6 轮软重试（500ms） |
| 15 | 客户端退出了守护线程还在空转 | 每次按键白等 10 秒 | 没探测连接是否已断 | ✅ `poll()` 挂断探测，立刻释放 |
| 16 | 安装任务反复重跑 | 客户端被杀循环 | `launchctl submit` 带保活语义 | ✅ 明确 `bootout`，改同步提权 |
| 17 | 方向提示永远为空 | "请往  挪一点" | `hint="$hint左"` 触发同一个 bash 3.2 bug | ✅ `${hint}左` |

---

## 四、没解决的（说清楚，省得你试）

| 项 | 为什么 | 有没有绕法 |
|---|---|---|
| **图形管理员授权框**（带挂锁的弹窗） | SecurityAgent 先把用户名密码收齐，通过 `AuthorizationEnvironment` 交给 authd，`/etc/pam.d/authorization` 里是 `use_first_pass` —— **PAM 被调用时密码早就输完了**。真正能在弹框阶段驱动生物识别的是另一条 `authorization_la` 栈，由 authd 按 Touch ID 硬件挑选，本机没有，永远走密码栈 | 只能绕：从终端发起的操作都走 sudo（已接指纹）。第三方 App 自己弹的框仍要密码。**不要**把 `pam_fpc` 硬塞进 `authorization`：那会让指纹通过直接跳过密码校验，等于把密码框变摆设 |
| **FileVault 预启动解锁** | 预启动阶段没有用户态进程、没有 PAM、没有 Accessibility | 无 |
| **非 FPC 模组**（ELAN / Goodix / Synaptics） | 协议、命令集、加密方式完全不同 | 无，得另写驱动 |
| **自绘密码框** | 不是标准 `AXSecureTextField`，AX 拿不到焦点 | 无 |
| **多用户 / 快速切换用户** | 模板库与代理按单用户设计 | 未验证 |
| **系统大版本升级后失效** | 升级会重置 TCC，部分版本改 PAM 行为 | 重跑 `./build-unlock.sh` 重新授权 |
| **传感器面积限制** | 5.6×4.4mm，按压位置漂移 >2mm 就拒 | 多按几次触发自适应学习；录入时严格同位置同角度 |
| **本机 root 被攻破** | 密码在卷内，root 可读；加密防的是关机/换系统后被读 | 威胁模型里不包含"本机 root 已被拿下" |

---

## 五、日常使用

```bash
# 体检（硬件 / 守护进程 / 加密卷 / PAM / 代理 / TCC）
sudo fpctid status

# 单测一次认证（会有提示，轻触指纹）
sudo fpctid test

# 改登录密码（写进加密卷，会先用 OpenDirectory 校验）
sudo fpctid passwd

# 重新录入（默认 5 次）
sudo fpctid enroll 5

# 采一帧和库内模板比对，看分数
sudo fpctid verify

# 加密卷
sudo fpctid vault status|mount|unmount
```

| 场景 | 操作 |
|---|---|
| 终端提权 | `sudo 任意命令` → 看到 `[指纹] 按手指直接通过，或直接输入密码` → 按手指 |
| 先按手指再敲命令 | 15 秒内 `sudo` 不再提示，直接过 |
| 锁屏解锁 | `Control+Command+Q` → 轻触指纹 |
| 系统设置上锁 / Finder 解锁 / 安装器 | 密码框出来时直接按指纹 |

改过 `src/FpcUnlock.m` 之后**必须**跑 `./build-unlock.sh`（会重新签名并处理辅助功能授权），不要只跑 `build.sh`。

---

## 六、它怎么工作

```
                     ┌──────────────────────────────┐
   指纹传感器         │  fpccap --loop（常驻布防）    │
   10a5:9200  ──────► │  IOKit + TLS1.2-PSK 握手      │
   112×88            │  等 FINGER_DWN → 取图         │
                     └──────────────┬───────────────┘
                                    │ 令牌（score ≥ 0.52）
                                    ▼
   sudo ──► pam_fpc.so ──► AUTH ──► fpcd（root LaunchDaemon）
                                     │   ├─ 遍历加密卷内 12 个模板
   锁屏/认证框 ──► FpcUnlock.app ────┤   ├─ 相关匹配（±36px / ±16° → 0.5°）
   （用户态，AX 权限）  AUTH/PASSWORD│   ├─ 自适应学习（上限 12）
                                     │   └─ 令牌签发 / 密码下发
                                     ▼
                           /private/var/db/fpctid/store
                           AES-256 sparsebundle（tpl/ + password.txt）
```

**守护进程协议**（Unix socket `/var/run/fpcd.sock`，逐行文本）：

| 请求 | 应答 | 说明 |
|---|---|---|
| `PING` | `OK` | 存活探测 |
| `AUTH <timeout> [lookback]` | `OK <score>` / `FAIL no-finger` | `timeout=0` 只查令牌；`lookback` 允许回看 N 秒内已签发的令牌 |
| `PASSWORD` | `<明文>` / `FAIL bad-request` | **只在同一条连接刚通过 AUTH 后有效**，PAM 模块从不发这条 |

---

## 七、安全边界

1. **只对白名单代填**：`SecurityAgent`、`loginwindow`、系统设置、Finder、安装器、磁盘工具、密码 App、钥匙串访问。**浏览器和网页密码框永远拿不到本机登录密码。**
2. 注入前复核焦点仍在同一进程的密码框，且框为空；焦点变了就放弃。
3. 锁屏一轮最多失败 4 次，之后回落手输，不会把人锁在外面。
4. 模板与密码都在加密卷里，关机或从 Windows/Linux 启动时读不到。
5. 卷口令 32 字节随机数，存 System keychain，用户态进程读不到。
6. PAM 模块只做"通过/不通过"，拿不到密码；密码只发给刚通过指纹的那条连接。

---

## 八、兼容性

| 项 | 要求 |
|---|---|
| 传感器 | Fingerprint Cards `10a5:9200`（同系列 `10a5:xxxx` 大概率可用，需自测） |
| 系统 | macOS 12 – 26（15.8.3 实机验证；26 未实测） |
| 架构 | x86_64 / arm64 均可编译（本项目在 Renoir 黑苹果上开发） |
| 依赖 | Xcode Command Line Tools；无第三方库、无 kext |
| 机型 | 任意黑苹果 / 非 T2 机器；白苹果自带 Touch ID 的不需要它 |

查你的传感器：

```bash
system_profiler SPUSBDataType | grep -i -A5 "10a5"
ioreg -p IOUSB -l | grep -i "10a5"
```

---

## 九、目录

```
install.sh          一键安装（编译→部署→建卷→存密码→录入→代理）
install-core.sh     只装组件（守护进程 + PAM）
uninstall.sh        卸载（--purge 连数据一起删）
build.sh            编译全部组件到 ./build
build-unlock.sh     编译并安装 FpcUnlock.app（改锁屏逻辑后必用）
enroll.sh           引导式录入（会提示往哪边挪）
selftest.sh         门限标定：本人 3 次 + 未录入手指 1 次
verify.sh           采一帧比对
capture.sh          采一枚指纹存 PNG（调参用）
src/fpccap.c        USB 采集（IOKit + TLS1.2-PSK），支持 --loop
src/fpcimg.c/.h     图像解码、降采样、相关匹配
src/fpcd.c          守护进程：常驻会话、令牌、自适应学习、密码下发
src/pam_fpc.c       PAM 模块（sudo）
src/FpcUnlock.m     锁屏 / 认证框代理（AX + CGEvent）
src/fpcproto.h      协议与阈值
bin/fpctid          统一命令行
bin/fpcvault.sh     加密卷管理
docs/移植指南.md     从零移植的完整教程（含排错表、救命三招）
docs/架构与协议.md   数据流、协议、匹配算法细节
docs/方案对比.md     和 hack-touchid / libfprint 路线的对比与实测
docs/排障.md         症状 → 命令 对照表
```

文件落点：

| 路径 | 作用 |
|---|---|
| `/usr/local/sbin/fpcd` | 认证守护进程（root LaunchDaemon） |
| `/usr/local/lib/pam/pam_fpc.so` | PAM 模块 |
| `/usr/local/bin/fpctid` | 统一命令行 |
| `/Applications/FpcUnlock.app` | 锁屏 / 认证框代理（LaunchAgent） |
| `/private/var/db/fpctid/FpcStore.sparsebundle` | 加密卷（模板 + 密码） |
| `/private/var/db/fpctid/store` | 挂载点（root 700） |
| `/var/log/fpcd.log`、`/var/log/pam_fpc.log` | 日志 |

---

## 十、排障速查

| 症状 | 先看 | 处理 |
|---|---|---|
| sudo 一直要密码 | `sudo fpctid status`、`tail -20 /var/log/pam_fpc.log` | 看是不是 `FAIL no-finger`（没抓到手指）还是根本没调用 |
| 锁屏没反应 | `tail -30 ~/Library/Logs/FpcUnlock.log` | 多半是辅助功能授权失效 → 重跑 `./build-unlock.sh` |
| 指纹全失灵 | `ls /tmp/.fpc.pause` | 残留的"让出传感器"标记 → `sudo rm -f /tmp/.fpc.pause` |
| 取图总失败 | `pgrep -fl "fpccap --loop"` | 常驻会话占着设备；录入/标定脚本会自动 pause |
| 分数偏低（<0.52） | `sudo fpctid verify` | 手指太干/太湿、按压位置漂移；重录一次 |
| 卷没挂上 | `sudo fpctid vault status` | `sudo fpctid vault mount`；口令项丢了只能重建卷 |

更多见 [`docs/排障.md`](docs/排障.md)。

---

## 十一、卸载

```bash
sudo ./uninstall.sh            # 移除程序，保留模板与密码（重装即用）
sudo ./uninstall.sh --purge    # 连加密卷、模板、密码、日志一起删
```

`sudo` 会回到系统默认（只认密码），因为 `sudo_local` 被还原/删除。

---

## 十二、致谢与参考

- [hack-touchid](https://hackintosh-user.github.io/hack-touchid/) —— 借了「加密卷 + 密码托管 + 通用认证框」的产品思路；其 NBIS 后端不适用于 112×88 小面积传感器（实测 `BOZORTH3 SCORE=0`），本项目只保留思路、算法全部自写。
- Apple `pam_opendirectory` / `SecurityAgent` 的行为通过系统自带 PAM 配置与日志反推，未修改任何系统文件。
- FPC 命令集（`CMD_INIT/ARM/ABORT/GET_IMG/REFRESH_SENSOR/TLS_*`）来自对 Windows 驱动（UMDF + WinUSB + WBDI）的静态逆向，仅用于互操作。

## 许可

MIT。指纹数据、密码、模板**不在本仓库内**，也不会被上传。
