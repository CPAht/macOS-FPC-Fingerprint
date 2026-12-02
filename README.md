# macOS FPC 指纹 —— 让黑苹果用上机身自带的指纹

给 **Fingerprint Cards（`10a5:xxxx`）** 指纹模组写的 macOS 用户态驱动与认证栈：
**sudo 免密、锁屏指纹解锁、开机登录窗指纹解锁、十指独立录入（带图形界面）、系统认证框代填密码**。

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

脚本会依次完成：**环境检查 → 编译 → 安装守护进程/PAM → 建加密模板库 → 存登录密码 → 引导录入 5 次指纹 → 安装锁屏代理 → 安装开机解锁代理 → 全链路体检**。
中途只需要你配合两件事：**输一次登录密码**（写进加密卷）和**按 5 次指纹**（同一根手指、同一位置、同一角度）。

想给别的手指单独录，装完双击 `~/Applications/FpcEnroll.app`，有图形界面。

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
| `--no-unlock` | 只做 sudo 指纹，不装锁屏/开机代理 |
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
| 8 | **自适应学习** | ✅ | 认证成功且分数够高时入库新姿态；单指上限 8、全库上限 56 | 越用越顺，按偏一点也能过 |
| 9 | **常驻布防** | ✅ | 开机即握手并 `--loop` 待命，锁屏后才握手这颗传感器不上报 | 已验证：锁屏后能收到手指事件 |
| 10 | **统一体检** | ✅ | `sudo fpctid status` 一次看硬件/守护/卷/PAM/代理/TCC | 全绿 |
| 11 | **一键安装 / 卸载** | ✅ | `install.sh` / `uninstall.sh`，自动识别用户、路径、产物位置 | 换机实测通过 |
| 12 | **图形管理员授权框用指纹** | ❌ | 结构性做不到，见下文第 4 节 | 已改走 sudo，脚本不再弹框 |
| 13 | **FileVault 预启动解锁** | ❌ | 预启动阶段没有用户态、没有 PAM 会话 | 不可能（**未开 FileVault 的开机解锁见第 15 条**） |
| 14 | **十指独立录入（图形 App）** | ✅ | `FpcEnroll.app`：左手/右手各五指，实时显示指纹图、质量、与基准帧一致度，弱帧直接丢弃并提示往哪边挪 | 左手食指 5 次一次录成，模板落库 `f02_01..05.tpl` |
| 15 | **开机登录窗指纹解锁** | 🟡 | root `LaunchDaemon` 常驻，检测 `/dev/console` 属主为 `root` 即判定在登录窗，指纹通过后把密码注入 `loginwindow` | 已装好并在跑，**待重启实测** |
| 16 | **多用户 / 快速切换用户** | ❌ | 模板库与代理按单用户设计 | 未做 |

### 几个值得说的点

- **112×88 的图，怎么认出人**：不做细节点（一张图只能提 4 个，NBIS 的 `bozorth3` 最少要 10 个，得分恒为 0），改用**归一化互相关**：±36px / ±16° 半尺度粗搜 + 0.5° 精修。单模板实测约 **50ms**，所以模板多了以后改成 **8 线程并行遍历**，全库 56 个最坏约 0.4s。
- **十根手指怎么区分**：模板按 `f<手指>_<序号>.tpl` 命名（1–5 左手拇指到小指，6–10 右手），匹配时并行遍历全库、记下命中的是哪根手指。旧版没分指的 `tpl_XX.tpl` 记作手指 `0`，可以在录入 App 里一键迁移。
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
| 18 | 录入时第一次按压老是白按 | 日志 `丢弃：一致度 0.00`，然后才 `第 1 帧 ok` | 首帧被立为**基准帧**后，又拿它和自己算一致度（恒为 0），< 0.42 被当"换位置"丢掉 | ✅ 加 `fresh` 标记，基准帧本身跳过一致性检查 |
| 19 | 改完代码 `build.sh` 静默半途退出 | 前面的产物是新的，`FpcEnroll` 还是旧的 | 安装时以 root 重编过 `build/FpcUnlock.app`，属主变 root，`rm -rf` 失败触发 `set -e` | ✅ 删除失败先 `chown` 再删，失败也不中断 |
| 20 | `/Applications/FpcEnroll.app` 删不掉（root 也删不掉） | `Operation not permitted` | macOS 13+ 的 **App 管理保护**：非授权进程不能替换/删除已存在的 system App 目录下的 `.app` | ✅ 录入 App 装到 `~/Applications`；root 用的副本压成单文件放 `/usr/local/libexec/fpc/` |
| 21 | 登录窗代理日志一直是空的 | `AX=0`，看不出到底跑没跑 | `flog()` 只写 `$HOME/Library/Logs`，root 的 `$HOME` 是 `/var/root`，没人会去翻；`StandardOutPath` 收不到 | ✅ `flog()` 同时写 stderr，launchd 收进 `/var/log/fpc-loginwindow.log` |

---

## 四、没解决的（说清楚，省得你试）

| 项 | 为什么 | 有没有绕法 |
|---|---|---|
| **图形管理员授权框**（带挂锁的弹窗） | SecurityAgent 先把用户名密码收齐，通过 `AuthorizationEnvironment` 交给 authd，`/etc/pam.d/authorization` 里是 `use_first_pass` —— **PAM 被调用时密码早就输完了**。真正能在弹框阶段驱动生物识别的是另一条 `authorization_la` 栈，由 authd 按 Touch ID 硬件挑选，本机没有，永远走密码栈 | 只能绕：从终端发起的操作都走 sudo（已接指纹）。第三方 App 自己弹的框仍要密码。**不要**把 `pam_fpc` 硬塞进 `authorization`：那会让指纹通过直接跳过密码校验，等于把密码框变摆设 |
| **FileVault 预启动解锁** | 预启动阶段没有用户态进程、没有 PAM、没有 Accessibility，efilogin 里跑不了这套东西 | 无。**但如果没开 FileVault**，开机后直接进用户态 `loginwindow`，这条路是通的（见第 15 条能力） |
| **非 FPC 模组**（ELAN / Goodix / Synaptics） | 协议、命令集、加密方式完全不同 | 无，得另写驱动 |
| **自绘密码框** | 不是标准 `AXSecureTextField`，AX 拿不到焦点 | 无 |
| **多用户 / 快速切换用户** | 模板库与代理按单用户设计，模板按"手指"编号而不是"用户+手指" | 未验证 |
| **系统大版本升级后失效** | 升级会重置 TCC，部分版本改 PAM 行为 | 重跑 `./build-unlock.sh` 重新授权 |
| **传感器面积限制** | 5.6×4.4mm，按压位置漂移 >2mm 就拒 | 多按几次触发自适应学习；录入时严格同位置同角度 |
| **本机 root 被攻破** | 密码在卷内，root 可读；加密防的是关机/换系统后被读 | 威胁模型里不包含"本机 root 已被拿下" |

---

## 五、日常使用

```bash
# 体检（硬件 / 守护进程 / 加密卷 / PAM / 代理 / TCC）
sudo fpctid status

# 图形录入界面（十指随便挑，能看清录了几遍、位置偏不偏）
fpctid ui

# 每根手指各录了几个
fpctid fingers

# 单测一次认证（会有提示，轻触指纹）
sudo fpctid test

# 改登录密码（写进加密卷，会先用 OpenDirectory 校验）
sudo fpctid passwd

# 命令行重新录入（默认 5 次，可带手指编号 1–10）
sudo fpctid enroll 5

# 采一帧和库内模板比对，看分数
sudo fpctid verify

# 加密卷
sudo fpctid vault status|mount|unmount
```

### 图形录入界面

双击 `~/Applications/FpcEnroll.app`（或 `fpctid ui`）。左边一列十根手指，右边是录入面板：

- 顶部显示 **已录入几个模板 / 还能再录几次**（单指上限 8）
- 中间是 **传感器实时图像**，按上去就能看到自己的指纹
- 四个数字跟着按压变化：**图像质量**、**与基准帧一致度**
- 下面一排圆点是本次录入进度，**弱点/错位的帧会被丢掉**，日志里直接写"往左挪""往下挪""手指转正"
- 底部：`开始录入` / `验证一次` / `删除本指` / `迁移旧模板` / `关闭`

| 手指编号 | 1–5 | 6–10 | 0 |
|---|---|---|---|
| 含义 | 左手 拇指→小指 | 右手 拇指→小指 | 旧版未分指的 `tpl_XX.tpl` |

> 旧模板可以在 App 里点「迁移旧模板」，归到实际在用的那根手指上。

| 场景 | 操作 |
|---|---|
| 终端提权 | `sudo 任意命令` → 看到 `[指纹] 按手指直接通过，或直接输入密码` → 按手指 |
| 先按手指再敲命令 | 15 秒内 `sudo` 不再提示，直接过 |
| 开机登录（**未开 FileVault**） | 开机到登录窗直接轻触指纹，密码自动代填并回车 |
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
                                     │   ├─ 遍历加密卷内模板（8 线程并行）
   锁屏/认证框 ──► FpcUnlock.app ────┤   ├─ 相关匹配（±36px / ±16° → 0.5°）
   （用户态，AX 权限）  AUTH/PASSWORD│   ├─ 自适应学习（单指 8 / 全库 56）
                                     │   └─ 令牌签发 / 密码下发
   开机登录窗 ──► FpcUnlock           │
   --loginwindow（root，无 AX）      │
        │  /dev/console 属主==root   │
        └──── AUTH ─────────────────►│
                                     ▼
                    FpcEnroll.app ──►│  ENROLL_BEGIN / RECORD
                    （用户态 GUI）    │  ENROLL_COMMIT（root 代写模板）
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
| `RECORD <timeout>` | `OK <路径> <质量> <对比度> <一致度> <角度> <dx> <dy>` / `FAIL no-finger\|low-quality\|weak` | 抓一帧进暂存区，弱帧直接删掉并把偏移回给界面 |
| `ENROLL_BEGIN <手指>` | `OK` | 开始一次录入，清空暂存区、解除布防 |
| `ENROLL_COMMIT <手指>` | `OK <新增> <该指总数>` | 暂存帧全部转成模板 `f%02d_%02d.tpl` 并写进加密卷 |
| `ENROLL_ABORT` | `OK` | 放弃本次录入，恢复布防 |
| `SAMPLE <timeout>` | `OK <路径>` | 抓一张只用于验证的图，不入库 |
| `VERIFY <路径> <手指>` | `OK <score>` / `FAIL` | 拿单帧和指定手指的模板比一次 |
| `TPL_LIST` | `OK 0:12 2:5` | 每根手指的模板数（`0` = 旧版未分指） |
| `TPL_DEL <手指>` | `OK <删除数>` | 删掉某根手指的全部模板 |
| `TPL_MIGRATE <手指>` | `OK <迁移数>` | 把旧版 `tpl_*.tpl` 归到指定手指 |

> 录入类命令只接受 `uid==0` 或安装时 `-o <uid>` 指定的那个用户 —— 普通进程不能凭空往模板库里塞指纹。

---

## 七、安全边界

1. **只对白名单代填**：`SecurityAgent`、`loginwindow`、系统设置、Finder、安装器、磁盘工具、密码 App、钥匙串访问。**浏览器和网页密码框永远拿不到本机登录密码。**
2. 注入前复核焦点仍在同一进程的密码框，且框为空；焦点变了就放弃。
3. 锁屏一轮最多失败 4 次，之后回落手输，不会把人锁在外面。
4. 模板与密码都在加密卷里，关机或从 Windows/Linux 启动时读不到。
5. 卷口令 32 字节随机数，存 System keychain，用户态进程读不到。
6. PAM 模块只做"通过/不通过"，拿不到密码；密码只发给刚通过指纹的那条连接。
7. **开机登录窗代理**只在本机 `/dev/console` 属主为 `root`（即"还没人登录"）时动作，一旦有人登录立刻停手，不会在你桌面里乱打字。
8. 录入类命令只认 root 和 `-o` 指定的那个用户，防止普通进程往模板库里塞指纹。

---

## 八、兼容性

| 项 | 要求 |
|---|---|
| 传感器 | Fingerprint Cards `10a5:9200`（同系列 `10a5:xxxx` 大概率可用，需自测） |
| 系统 | macOS 12 – 26（15.8.3 实机验证；26 未实测） |
| 架构 | x86_64 / arm64 均可编译（本项目在 Renoir 黑苹果上开发） |
| 依赖 | Xcode Command Line Tools；无第三方库、无 kext |
| 机型 | 任意黑苹果 / 非 T2 机器；白苹果自带 Touch ID 的不需要它 |
| 开机指纹解锁 | **必须没开 FileVault**（`fdesetup status` 为 `Off`）。开了 FileVault 就卡在预启动固件阶段，用户态代码根本没机会跑 |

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
enroll.sh           命令行引导式录入（会提示往哪边挪）
selftest.sh         门限标定：本人 3 次 + 未录入手指 1 次
verify.sh           采一帧比对
capture.sh          采一枚指纹存 PNG（调参用）
src/fpccap.c        USB 采集（IOKit + TLS1.2-PSK），支持 --loop
src/fpcimg.c/.h     图像解码、降采样、相关匹配
src/fpcd.c          守护进程：常驻会话、令牌、多指模板、录入协议、密码下发
src/FpcEnroll.m     图形录入 App（十指选择、实时预览、质量门、方向提示）
src/pam_fpc.c       PAM 模块（sudo）
src/FpcUnlock.m     锁屏 / 认证框 / 开机登录窗代理（AX + CGEvent）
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
| `~/Applications/FpcEnroll.app` | 图形录入 App（放用户目录，见坑 #20） |
| `/usr/local/libexec/fpc/FpcUnlock` | 开机登录窗代理用的单文件副本（root LaunchDaemon） |
| `/Library/LaunchDaemons/com.fpc.loginwindow.plist` | 开机解锁代理 |
| `/private/var/db/fpctid/FpcStore.sparsebundle` | 加密卷（模板 + 密码） |
| `/private/var/db/fpctid/store` | 挂载点（root 700） |
| `/var/log/fpcd.log`、`/var/log/pam_fpc.log` | 日志 |
| `/var/log/fpc-loginwindow.log` | 开机解锁日志（重启后先看这个） |

---

## 十、排障速查

| 症状 | 先看 | 处理 |
|---|---|---|
| sudo 一直要密码 | `sudo fpctid status`、`tail -20 /var/log/pam_fpc.log` | 看是不是 `FAIL no-finger`（没抓到手指）还是根本没调用 |
| 锁屏没反应 | `tail -30 ~/Library/Logs/FpcUnlock.log` | 多半是辅助功能授权失效 → 重跑 `./build-unlock.sh` |
| 指纹全失灵 | `ls /tmp/.fpc.pause` | 残留的"让出传感器"标记。**别用 rm**（会被拦），让守护进程自己解：`printf 'ENROLL_ABORT\n' \| nc -U /var/run/fpcd.sock -w 3` |
| 取图总失败 | `pgrep -fl "fpccap --loop"` | 常驻会话占着设备；录入/标定脚本会自动 pause |
| 分数偏低（<0.52） | `sudo fpctid verify` | 手指太干/太湿、按压位置漂移；重录一次 |
| 卷没挂上 | `sudo fpctid vault status` | `sudo fpctid vault mount`；口令项丢了只能重建卷 |
| 开机在登录窗按指纹没反应 | `sudo tail -30 /var/log/fpc-loginwindow.log` | 没有日志 = 代理没起来 → `sudo launchctl print system/com.fpc.loginwindow`；有 `AX=0` 但一直"仍停在登录窗" = 两条注入通道都被挡，见 `--type` 自检 |
| 录入 App 点"开始录入"没动静 | `printf 'PING\n' \| nc -U /var/run/fpcd.sock -w 3` | 无应答说明守护进程卡在 pause 状态 → `printf 'ENROLL_ABORT\n' \| nc -U /var/run/fpcd.sock` |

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

---

## 十三、本机控制台（v2.0）

前面那些都是命令行。日常用总不能一直开终端，所以有了 `MiConsole.app`：
左边导航、右边卡片墙，状态栏常驻一个图标。图标是自绘的指纹 + 深色底，
不是白图标。

```
~/Applications/MiConsole.app
```

### 13.1 为什么它一次密码都不问

最开始控制台的每个按钮都走 `do shell script ... with administrator privileges`，
点一下弹一次密码框。改成 `sudo -n` + `/etc/sudoers.d/fpc` 白名单之后好一些，
但那个目录在部分系统上写不进去，于是又退回弹框。

最后改成：**`fpcd` 本来就是 root LaunchDaemon，所有特权动作都让它代劳**。
图形界面只往 `/var/run/fpcd.sock` 发一行文本，守护进程用 `getpeereid` 确认
调用者 uid 是 0 或安装时 `-o` 指定的机主，然后 `posix_spawn` 直接 exec，
**不经过 shell、不接受用户拼接的路径**。

```
GUI  ──"SYS CLEAN ucache"──►  fpcd（root）
                                ├─ 校验 uid
                                ├─ du -sk 先算体积
                                └─ rm -rf ~/Library/Caches
     ◄──"OK 423764"───────────┘
```

装完一整套，除了安装那一次 `sudo`，**日常操作一次密码都不用输**。

### 13.2 系统管理协议

| 请求 | 应答 | 作用 |
|---|---|---|
| `SYS STATUS` | `OK fpcd\|1;;loop\|1;;loginwin\|1;;tpl\|20;;vault\|1` | 一屏看全 |
| `SYS KEXT` | `OK Lilu\|1.7.3\|57;;…` | `kmutil showloaded` 的筛选结果 |
| `SYS ESP` | `OK /dev/disk0s1\|/Volumes/EFI` | 列出 EFI 分区与挂载点 |
| `SYS MOUNT <disk>` | `OK <挂载点>` | 挂载 EFI |
| `SYS UNMOUNT <disk>` | `OK` | 卸载 EFI |
| `SYS BACKUP` | `OK <目录>\|<文件数>` | 备份模板库 |
| `SYS CLEAN <目标>` | `OK <KB>` | 见下表 |
| `SYS ACT <动作> <0/1>` | `OK` | 开关与一次性修复 |
| `SYS ACT QUERY <动作>` | `OK 0/1` | 查开关状态 |
| `SYS LOG <路径> <行数>` | `OK <内容>` | 只允许三个白名单日志 |

清理目标：`ucache`（用户缓存）、`lcache`（系统缓存）、`ulogs`、`trash`、
`diag`（崩溃报告）、`xcode`（DerivedData / 旧 DeviceSupport）、`snap`
（时间机器本地快照）、`sleepimage`、`syslog`。

动作：`sleep`（关休眠镜像与 standby）、`fastboot`（去掉 boot-args 的 `-v`）、
`noupdate`（关自动检查）、`gva`（AppleGVA 文件解码）、`purge`、`audio`、
`camera`、`wifi`、`loginwin`（开机解锁代理开关）、`loop`（常驻布防）、
`restart_fpcd`。

### 13.3 页面

| 页 | 内容 |
|---|---|
| 实时监控 | CPU / 内存 / 网络 / 磁盘，2 秒刷新，只在当前页时采样 |
| 指纹解锁 | 传感器状态、模板数、验证一次、开机解锁开关、常驻布防 |
| 硬件与驱动 | 硬件概览 + **驱动自检**（见 13.4） |
| 清理与空间 | 七个清理项，各自显示能释放多少 |
| 高级功能 | 睡眠唤醒、精简启动参数、暂停更新、核显解码、内存回收、音频/摄像头/Wi-Fi 修复 |
| 性能温控 | RyzenAdj 四档（自适应 / 静音 60℃ / 续航 55℃ / 性能 85℃） |
| EFI 与备份 | 挂载 EFI、备份模板、重置录入 |

### 13.4 驱动自检是怎么判的

它不猜。`fpcd` 以 root 调 `kmutil showloaded --list-only`，按 bundle id 取短名，
再和一张「这台机器该有什么」的表比对，每项标 `必需 / 推荐 / 可选 / 二选一`：

```
✅ Lilu                 1.7.3     必需 · 所有补丁的加载器
✅ NootedRed            1.3.5     必需 · AMD 核显（Cezanne）驱动
○ WhateverGreen                   二选一 · Intel/AMD 通用显卡补丁
      修：NootedRed 已接管核显时不要再装，会冲突
```

统计时**只把「必需」项算作缺失**，所以本机显示「11 项 · 齐全」而不是虚报一堆红叉。
`WhateverGreen` 和 NootedRed 会抢核显，标成二选一；`itlwm` 和 `AirportItlwm` 同理。

命令行也能出同样的报告，方便贴 issue：

```bash
~/Applications/MiConsole.app/Contents/MacOS/FpcConsole --kext
```

### 13.5 和 Stats / Status Trio / MacSense 的关系

参考了它们的信息组织方式（状态栏 + 卡片 + 分页），但**没有把它们的代码复制进来**：
Stats 是 GPL-2.0，MacSense 是 MIT 但依赖 SwiftUI + 私有传感器接口，
直接搬进来会和本项目的 MIT 许可、以及「不装 kext」的约束打架。
所以这一版是自写的：CPU 用 `host_processor_info` 取差值，内存用
`host_statistics64`，网络用 `getifaddrs` 累加 `if_data`，都不需要额外权限。

真要更细的传感器（风扇转速、电压、功耗曲线）还是建议同时留着 Stats，
本控制台管的是「能修 / 能清 / 能挂载 / 能切」这些动作。

### 13.6 说清楚做不到的

| 项 | 原因 |
|---|---|
| 图形授权框（带挂锁）用指纹 | 走 `SecurityAgent` 私有栈，第三方进程进不去 |
| FileVault 预启动解锁 | 预启动没有用户态、没有 PAM，只有固件级方案 |
| 「关闭幻影屏」「原生键盘背光」「键盘触控板接管」 | 分别需要 WindowServer 私有接口、ACPI 补丁、PS2/I2C 驱动，不是运行时开关能解决的 |
| 大版本更新一键屏蔽 | 现行系统只提供 `softwareupdate --ignore <标签>`，标签随版本变，故降级为「暂停自动检查」 |

### 13.7 构建

```bash
./build.sh          # 一次产出 fpcd / 各命令行 / FpcEnroll / FpcUnlock / MiConsole
```

图标由 `src/mkicon.m` 用 CoreGraphics 现画（深色底 + Touch ID 符号 + 橙色主题色），
构建时生成 `AppIcon.icns` 并写进 bundle，所以不会再出现白图标。

---

## 十四、v2.1：Mac 管家式控制台 + 设备树体检（2026-12-02）

### 14.1 界面重做

左侧分组导航（概览 / 系统 / 工具）+ 右侧卡片墙，浅紫底 + 白卡片 + 状态胶囊，
和参考截图的 Mac 管家样式一致。八个页面：

| 页 | 内容 |
|---|---|
| 总览 | 欢迎卡 + CPU/GPU/内存/磁盘四个指标卡 + 四个快捷入口 + 状态胶囊墙 |
| 实时监控 | 四个指标卡 + CPU 走势图 + 网络流量图 + 硬件/传感器明细 |
| 驱动自检 | kext 加载统计 + 16 项子系统体检 + 全部已加载 kext 两列表 |
| ACPI 体检 | OpenCore 配置摘要 + SSDT 表清单 + 设备树节点 + 子系统对应关系 |
| EFI 分区 | 分区识别状态 + 挂载/卸载/备份 + 说明 |
| 指纹管理 | 模板数 + 录入入口 + 解锁日志 + 登录窗解锁开关 |
| 垃圾清理 | 九类清理项 + 一键清理 |
| 系统开关 | 睡眠优化 / 快速启动 / 屏蔽更新 / 显卡虚拟化 |

状态栏是**双行**：第一行 CPU / GPU / RAM / SSD，第二行温度 / 功耗 / 上下行 / 电池，
左边带指纹图标，点一下弹出详细指标面板。所有数据 2 秒刷新一次。

### 14.2 修掉的 bug

| 问题 | 根因 | 修法 |
|---|---|---|
| **EFI 识别成整块磁盘** | `SYS ESP` 返回的是 `disk0` 而不是 `disk0s1` | 按 EFI 特性扫所有 `disk*s*` 分区，优先复用已挂载点 |
| 已挂载时挂载报「failed to mount」 | 无脑调 `diskutil mount` | 先查挂载点，有就直接返回；再加 `mount -t msdos` 与只读兜底 |
| 清理后目录属主变 root | 清空目录时重建忘了 chown | `empty_dir_keep()` 保留原 uid/gid |
| 日志被压成一行 | 协议转义把换行清掉了 | `\n` → 字面量 `\\n`，GUI 侧 `Unescape()` 还原 |
| STATUS 缺四个开关状态 | 一次只问一个，GUI 为每个卡片单开连接 | `sys_status` 一次问完 sleep/fast/upd/gva |
| `@property loginAgent` 状态写不进 | setter 被自定义 `setLoginAgent:` 覆盖 | 改名 `loginRunning` |
| 控制台窗口不显示 | 新建 NSWindow 没调 `makeKeyAndOrderFront` | 补上并居中 |
| 降级采样时数值显示「—」 | `online=0` 时所有文本方法返回占位符 | 本地采样也算有数据，另加 `daemonOK` 区分来源 |
| kext 列表画到卡片外 | 卡片高度写死 60 | 按条目数算高，改两列排版 |
| `unescape` 用 `\u0001` 占位 | 编译器报控制字符错误 | 改用 `@@FPCBS@@` 哨兵串 |

### 14.3 新增的守护进程命令

全部由 root `fpcd` 执行，GUI 一次密码都不问：

```
SYS MON        缓存的实时监控（CPU/GPU/内存/磁盘/网络/温度/功耗/电池）
SYS ACPI       OpenCore 配置 + SSDT 表 + 设备树 + 子系统体检
SYS ESP        识别 EFI 分区（分区/挂载点/卷标/大小/是否已挂载）
SYS MOUNT/UNMOUNT <disk>   挂载/卸载（多重兜底）
SYS ACT QUERY/SET <id>     四个开关
```

`MON` 由 `fpcmon.c` 每 2 秒采样一次缓存，GUI 只读缓存，不再反复起子进程；
温度/功耗走 ZenMaster，单独线程每 6 秒一次，拿不到就退回 SMC。
`ACPI` 由 `fpcacpi.c` 读 config.plist + 扫 `/Library/Extensions` 与 EFI 的 Kexts 目录 +
`IORegistryEntry` 查设备树节点，输出 `CFG / T / N / C` 四段。

### 14.4 升级（守护进程需要 root）

GUI 已经装到 `~/Applications/MiConsole.app`，但 `fpcd` 在系统目录，需要 root 替换。
**在终端里执行**（按指纹即可，图形授权框不行）：

```bash
sudo /Users/ht/WorkBuddy/2026-11-29-22-38-18/macos-fpc-fingerprint/upgrade-daemon.sh
```

脚本会备份旧 fpcd → 安装新版 → bootout + bootstrap 重启服务 → 验证 MON/ACPI/ESP/STATUS。
**不用重启电脑**，执行完回到控制台就能看到完整数据。
回滚：`sudo cp /usr/local/sbin/fpcd.bak /usr/local/sbin/fpcd && sudo launchctl kickstart -k system/com.fpc.fpcd`

---

## 十五、v2.2：整合开源项目实现 + Status Trio 式控制中心

### 15.1 怎么整合的

用户机器上装了 Status Trio / Stats / Sheer / Hackintool / OpenCore Configurator，
从 Info.plist 找到 GitHub 仓库，拉下源码分析后**用 Objective-C 重写**（这些项目是 Swift，
且许可要求保留署名，见 `THIRD_PARTY.md`）：

| 来源 | 借鉴的实现 | 落到哪 |
|---|---|---|
| Status Trio（Apache-2.0） | `MenuBarInstanceRenderer.swift` 的 template-mask 方案：状态栏文字画进 NSImage、`isTemplate=YES`，系统按菜单栏背景自动着色 | `BarTemplateImage()` |
| Stats（MIT） | `Modules/GPU/reader.swift` 的 Renderer/Tiler 利用率、`AGCInfo.poweredOffByAGC` 供电状态 | `fpcmon.c:sample_gpu()` |
| Hackintool（MIT） | `PCIDevice.swift` 的 vendor-id/device-id + `IORegistryEntryGetPath` | `fpcacpi.c:collect_pci()` |

### 15.2 状态栏（解决"不要颜色、要紧凑"）

根因：上一版用**显式白色** attributedTitle，彩色图标 + 大间距。
Status Trio 的做法是画成 **template image**，让系统自动按菜单栏背景着色
（深色菜单栏白字、浅色菜单栏黑字），两行 9pt 标签 / 13pt 数值，列间距 3pt。
照做后状态栏是 CPU / dGPU / RAM / SSD / TEMP / NET 六列紧挨着，全白无图标。

### 15.3 弹出面板（Status Trio 式控制中心）

点状态栏弹出 320×510 面板：
- 顶部四个环形仪表：CPU % / GPU % / RAM GB / SSD GB，环色绿/绿/紫/蓝
- 网络条：↓ / ↑ / ⚡
- 控制行：电池、Wi-Fi（开关 + SSID）、VPN、蓝牙（开关）、音量（滑块）、亮度（滑块）

新增守护进程命令（全部 root 执行，GUI 零密码）：

```
SYS PANEL           音量/亮度/Wi-Fi/蓝牙/VPN/电池一次拿全
SYS SETVOL <0-100>  设音量
SYS SETBRI <0-100>  设亮度（IOKit IODisplayParameters，不需要私有 API）
SYS WIFI <0|1>      Wi-Fi 开关
SYS BT <0|1>        蓝牙开关
```

亮度用 IOKit 的 `IODisplayParameters.brightness`（实测读到 87%，与参考图一致），
避开了 Status Trio 需要的私有 CoreDisplay API 和特权 helper。

### 15.4 ACPI 页新增 PCI 设备表

照 Hackintool 的信息组织方式，ACPI 页多一段 `P` 记录：
名称 / IOName / vendor:device / IOService 路径。
实测读到 MCHC 1022:1630、P010 1022:1632、GPP4 1022:1634 等，
对着 kext 的 `IOPCIMatch` 就能查该装什么驱动。

## 16. v2.3：白屏 / 状态栏 / FPC 登录窗修复

### 16.1 卡片白茫茫的根因
所有页面文字原先是用 `NSString drawInRect:` 直接画进窗口上下文的，
不是 `NSView` 子视图。首次画出来后，每次 2 秒监控刷新都会把窗口重绘，
卡片背景盖住文字，于是只剩卡片边框和图标。
修复：新增 `LabelView`，把 61 处 `DrawTextV()` 改成 `AddLabel()`，
文字作为真正的子视图参与重绘。

### 16.2 状态栏聚拢
- 图片高度 24pt，严格贴合菜单栏，不再有文字飘到屏幕外；
- 列间距 2pt、左右内边距 1pt，六列总宽约 220pt，与参考图一致；
- 标签 9pt、数值 12pt 等宽数字，template image 自动黑白适配；
- 默认接管菜单栏：启动时退出 Stats / Status Trio 的重复状态项。
  恢复：`defaults write com.fpc.console ExclusiveMenuBar -bool NO`

### 16.3 FPC 开机解锁失效的根因
日志显示指纹比对成功（`OK 0.6138`），但密码注入后仍停在登录窗。
原因是 **TCC 辅助功能授权记的是旧版 cdhash**：
- `/Applications/FpcUnlock.app` 的 cdhash = `caef7895…`
- `/usr/local/libexec/fpc/FpcUnlock` = `e4402d92…`
- 系统 TCC 里 `com.fpc.unlock` 记的是 `335b1062…`
三者不一致，`AXIsProcessTrusted()` 在登录窗阶段返回 0，
`CGEventPostToPid` 被系统丢弃。

修复脚本 `upgrade-daemon.sh` 会：
1. 把同一份新 FpcUnlock 装到 `/Applications` 和 `/usr/local/libexec/fpc`；
2. 用 `csreq` 按当前 cdhash 重写 TCC 里 `com.fpc.unlock` 的授权；
3. 重启 `fpcd` 与 `com.fpc.loginwindow`；
4. 顺带安装支持 `SYS OCGET / OCSET` 的新 fpcd。

执行一次：
```
sudo /Users/ht/WorkBuddy/2026-11-29-22-38-18/macos-fpc-fingerprint/upgrade-daemon.sh
```
之后重启一次让 TCC 缓存刷新。注意：FileVault 开启时开机第一次解密在 EFI 阶段，
任何 macOS 用户态方案都无法介入，这一条仍然无解。

## 17. v2.3：Sheer / OpenCore Configurator 能力整合

- **Sheer**：透明菜单栏的 template-mask 画法已并入状态栏；
  「OC / 菜单栏」页提供一键打开 Sheer 的入口。
- **OpenCore Configurator**：`SYS OCGET` 读 config.plist 的
  boot-args / csr-active-config / SecureBootModel / OCVersion / Kernel.Add 开关；
  `SYS OCSET` 白名单写入（bootargs / sip / secureboot / kext&lt;N&gt;），
  写前自动备份为 `config.plist.fpc-<时间戳>.bak`。全部由 root 守护进程完成。
