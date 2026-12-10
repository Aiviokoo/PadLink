# PadLink 1.8.61（build 266）

[![License: GPL-3.0](https://img.shields.io/badge/License-GPL--3.0-blue.svg)](LICENSE)
[![Platform: macOS 14+](https://img.shields.io/badge/platform-macOS%2014%2B-lightgrey)](README.md#系统要求)
[![Latest release](https://img.shields.io/github/v/release/Aiviokoo/PadLink?label=release)](https://github.com/Aiviokoo/PadLink/releases)
[![CI](https://github.com/Aiviokoo/PadLink/actions/workflows/check.yml/badge.svg)](https://github.com/Aiviokoo/PadLink/actions/workflows/check.yml)

**让iPad成为Macmini的唯一显示器。** PadLink 通过系统「随航」把 iPad 变成 Mac 的显示输出：
没有实体显示器时，它在系统里建一块虚拟屏把画面撑住，再把这块屏落到 iPad 上，开机就能进桌面干活；
接了显示器时，它自动退回第二块屏的角色，扩展或镜像都行。插线自动连、拔线自动断、连接期间不熄屏、
一键锁屏，全程不用点菜单。

**独立实现**：不含任何第三方软件的代码或授权组件，只调用系统公开接口与一个公开记录过的私有接口。

> **最后核对**：1.8.61（build 266）

---

## 能力对照

| 能力 | 状态 | 说明 |
|---|---|---|
| 菜单栏常驻，状态看小点 | ✅ | 绿＝已连接、灰＝没连上、橙＝iPad 插着但 30 秒没连上 |
| USB 插线后自动发起随航 | ✅ | 每 2 秒轮询 IORegistry；启动时线已插着也会补发一次 |
| 手动连接 / 断开 | ✅ | 菜单一键；iPad 是唯一屏时点「断开随航」会先弹确认（可在设置里关掉） |
| 连接期间阻止显示器睡眠 | ✅ | `IOPMAssertion` |
| 登录后自动启动 | ✅ | 系统「登录项 → 打开时」（`SMAppService.mainApp`）；旧版 LaunchAgent 会在启动时自动清掉 |
| 掉线自动重连 | ✅ | 6/11/16 秒逐级放慢；USB 上每 15 秒、Wi-Fi 上每 60 秒；连撞 6 次先停，等 iPad 回 USB/Wi-Fi 或点「立即连接」再继续；手动断开即停 |
| 锁屏 | ✅ | 鼠标停触发角 0.8 秒，或菜单点「锁屏」；点一下/按任意键输密码回来 |
| 无显示器模式（虚拟屏） | ✅ 实验性 | 只在**没有任何真实屏**时才创建 |
| 接入 HDMI 不干扰真实屏 | ✅ | 有真实屏就永不建虚拟屏，插线时自动撤掉 |
| iPad 当扩展屏 / 镜像 | ✅ | 设置里开关控制；镜像走系统菜单，不会弄断随航 |
| 多 iPad（默认关闭） | ✅ | 设置里启用后可设首选、手动切换；同名设备按系统 ID 区分 |
| 崩溃后自动恢复 | ✅ | 异常退出立刻重拉并恢复布局；主动退出不重启 |
| 不会起两份 | ✅ | `flock` 原子锁 + 实例检查 |
| 随航画面传输本身 | — | 由系统完成，PadLink 不碰画面 |

「实验性」的含义很具体：虚拟屏依赖 macOS **私有**接口 `CGVirtualDisplay`，本机（macOS 27.2.1）实测可用，
但系统升级后可能失效；失效时 App 会提示并退回「保留实体显示器」的工作方式。

---

## 系统要求

| 项 | 要求 |
|---|---|
| 芯片 | Apple Silicon（发布包只有 arm64） |
| 系统 | macOS 14 或更新 |
| 设备 | iPad 与该 Mac 同一 Apple 账户，且已用系统「随航」成功配对过一次 |
| 位置 | `PadLink.app` 必须放在 `/Applications`（登录自启依赖这个路径） |

---

## 安装

**推荐用 dmg，不用终端**：

1. 从 [Releases](https://github.com/Aiviokoo/PadLink/releases) 下载最新的 `PadLink-x.y.z-bNNN.dmg`
2. 双击打开 dmg，把里面的 **PadLink.app** 拖到旁边的 **Applications** 文件夹
   - 装好后打开 PadLink。第一次从「应用程序」启动时，它会问要不要退出安装包并移到废纸篓；点「退出并移到废纸篓」即可。实测 macOS 不会在拖入或推出时自己弹这个确认。
3. **放行 Gatekeeper（必做，只做一次）**：本项目自签名、未经 Apple 公证，拖进 `/Applications` 之后
   系统会直接拦住它，**右键 → 打开在很多机器上已经不起作用，要走「隐私与安全」**：

   1. 先双击 `PadLink.app`，弹出「Apple 无法验证…」，点「完成」关掉
   2. 打开 **系统设置 → 隐私与安全 → 安全性**
   3. 往下拉到「**已阻止"PadLink.app"以保护 Mac**」，点右侧「**仍要打开**」
   4. 再输一次密码 / 在弹窗里点「打开」

   也可以在终端直接清掉隔离属性（省掉上面四步）：

   ```bash
   xattr -d com.apple.quarantine /Applications/PadLink.app
   ```

   换新版替换 `PadLink.app` 后可能再拦一次，按同样方式放行即可。

4. 打开 App，首次会弹「三件事确认好就能用」：① 开机自启首启已自动登记（之后可在「设置」里关闭）；② 授权**辅助功能**（要跳系统设置）；③ 插线，或让 iPad 连同一 Wi‑Fi。锁屏功能还需要**输入监控**。
5. 让「显示器」图标常驻菜单栏：系统设置 → 控制中心 → 显示器 → 「始终在菜单栏显示」
   （PadLink 靠点这个菜单项发起随航，图标不在就无从下手）

在「隐私与安全 → 安全性」里点「仍要打开」，页面长这样：

<img src="docs/install-gatekeeper.png" width="760" alt="在隐私与安全里点仍要打开">

只从官方 Releases 下载。别的渠道的包可能被改过——**尤其是收款码被替换的版本，请勿付款**。

> 老版本还在用 zip 也没关系，解压后同样把 `PadLink.app` 拖进 `/Applications`，效果一样。
> dmg 窗口里只放 App 和 Applications 链接，拖拽与清包说明直接画在窗口背景上；源码、文档、`install.sh` 仍在 zip 包里。

### 升级

装好 1.8.44 之后，**不用再下载安装包**：设置页「关于」→「检查更新」，发现有新版就点「下载并安装」，
App 会自己下载、校验、退出、替换并重新打开，设置和系统授权都保留。

第一次从 1.8.43 或更早升上来，还是按上面的方式手动换一次包；之后就能用 App 内更新。

---

## 日常使用

- **插线** → 自动连接；同一 Wi-Fi 下也能连
- **防熄屏**：连接期间默认开启
- **锁屏**：菜单「锁屏」，或鼠标停住所选触发角 0.8 秒。点一下屏幕或按任意键，输 Mac 密码即可回来。
  它是 App 层的全屏遮罩，**不加密文件、不替代系统锁屏**，进程结束就消失
- **断线重连**：iPad 锁屏、网络抖一下导致的掉线会自动重连；连续 6 次没连上就先停（iPad 关着 Wi-Fi/蓝牙时不会一直撞、不会堆一屏「无法连接」），等 iPad 回线上或点「立即连接」再继续；你主动点「断开随航」，本次运行内所有自动通路都停下
- **连不上**：超过 30 秒图标变橙点，点菜单「立即连接」重试

### 只有 iPad 一块屏（没有实体显示器）

整套流程全自动，不需要任何勾选：

```
零真实屏 → 自动建一块虚拟屏给系统落脚 → 自动点系统「屏幕镜像」选 iPad
        → iPad 屏到位后当主屏，虚拟屏退为隐形从属
插上 HDMI → 立刻撤掉虚拟屏，回到不打扰真实屏的状态
```

- iPad 是唯一屏时点「退出」画面会当场消失，要离开请用「锁屏」
- FileVault 解锁界面和登录窗口之前，随航不可能工作，这不是 PadLink 能解决的
- 虚拟屏分辨率在设置「显示」里改（默认 1440×1080 @2x）
- 真被锁死了：`killall PadLink` 立刻恢复

---

## 出问题怎么办

菜单 → 设置 →「导出诊断报告」，会在 `~/Library/Logs/PadLink/` 生成一份文本
（屏幕列表、USB 设备、权限、登录项、系统菜单结构、最近 200 行日志）。提 Issue 时请附上它。

| 现象 | 处理 |
|---|---|
| 系统「显示器」菜单里没有 iPad | 确认 iPad 已解锁、「随航」开着 |
| 勾了辅助功能仍提示未授权 | 在辅助功能列表里删掉 PadLink 再加回来（重编译后旧授权会失效） |
| 插线后没反应 | 多为 iPad 未解锁、未信任此电脑，或线材只供电 |
| 连不上 | 在 iPad 上关掉「随航」再打开，或重启 iPad（实测最有效） |
| 镜像后画面变形/有黑边 | 两块屏比例不一致，到设置「显示」里按 iPad 实际分辨率填一次 |

---

## 卸载

设置窗口里「关于」上方有一项「**完全卸载 PadLink**」，点确认就全清：App 本体、全部设置、日志与诊断报告、缓存、网络缓存、旧自启项与看门狗，外加系统「辅助功能 / 输入监控」里的授权记录。删完这台 Mac 就像从没装过 PadLink。

- 删完不能撤销，想留设置就先点「导出诊断报告」，里面带着当前设置。
- 卸载后系统可能会问一次「PadLink 想控制这台电脑」，那是清理授权记录的副产物，直接拒绝即可。

## 从源码构建

需要 Xcode Command Line Tools（`xcode-select --install`），无第三方依赖。

```bash
./build.sh              # 编译到 ./PadLink.app
./scripts/check.sh      # 版本号单点、文档、脚本语法、产物签名一致性
./install.sh            # 复制到 /Applications 并启动（会打印 PID）
./package.sh            # 打 zip 和 dmg（给用户的那份）
```

签名行为：默认找名为 `PadLink Local Signer` 的证书；找不到就退回 **ad-hoc** 签名，保证任何人
clone 下来都能构建出可用副本。想固定辅助功能授权不丢，可自建一张代码签名证书后：

```bash
PADLINK_SIGN_ID="你的证书名" ./build.sh
```

代码结构：

```
src/
├── main.swift              # 探测 / AX 自动化 / 防熄屏 / 锁屏遮罩 / 权限 / 登录项
├── App.swift               # 菜单栏 / 设置窗口 / 使用说明 / 诊断 / 入口
├── MultiIPad.swift         # 多 iPad 管理
├── NetworkWatch.swift      # Wi-Fi / Continuity 设备探测（Bonjour + AWDL）
├── SelfCheck.swift         # 命令行自检开关（--probe / --diag 等）
├── VirtualDisplay.swift    # 虚拟屏与镜像的 Swift 包装
└── VirtualDisplay.m        # CGVirtualDisplay 私有接口的 ObjC 封装
```

自检都走命令行，不开界面：

```bash
./PadLink.app/Contents/MacOS/PadLink --probe        # 识别当前状态
./PadLink.app/Contents/MacOS/PadLink --menudump     # 打印两种连接状态下的菜单
./PadLink.app/Contents/MacOS/PadLink --diag         # 生成诊断报告
./PadLink.app/Contents/MacOS/PadLink --vdtest       # 建虚拟屏 → 列屏 → 释放
```

### 技术实现

| 环节 | 用到的能力 |
|---|---|
| USB 识别 | IORegistry 匹配 `IOUSBHostDevice`，读 `USB Product Name` |
| 连接状态 | `NSScreen.localizedName`（随航屏常显示为 `iPad` 或 `Sidecar Display`） |
| 发起连接 | Accessibility API 操作系统「显示器」菜单项 |
| 防熄屏 | `IOPMAssertionCreateWithName` |
| 身份验证 | `LocalAuthentication` 的 `deviceOwnerAuthentication` |
| 虚拟屏 | 私有 `CGVirtualDisplay` 系列 |
| 镜像/摆位 | 公开 `CGConfigureDisplayMirrorOfDisplay`、`CGConfigureDisplayOrigin` |

虚拟屏这块的写法参考了几个公开项目对私有接口的使用方式（DeskPad、SimpleDisplay、OpenDisplay、watchmac），
未复制任何源码，只借鉴「私有类怎么调」这一层。

---

## 隐私

- **不联网、不上报、不读画面、不读剪贴板**
- 设置存 `~/Library/Application Support/PadLink/settings.json`，日志存 `~/Library/Logs/PadLink/`
- 身份验证全部走系统弹窗，App 拿不到也存不下密码
- 联网动作只有两个，都由你主动触发：点「检查更新」时向 GitHub 请求一次最新 Release；点「下载并安装」时
  下载那个 zip。不点就不发请求，不会后台静默检查，也不会自动安装
- 打赏二维码是打包在 App 里的静态图片，显示时不产生任何网络请求
- 系统权限只用于既定用途：辅助功能（必需）用于操作菜单栏「显示器」图标完成连接断开，不记录按键内容；
  输入监控（可选）仅用于锁屏后按键唤回，不授权不影响插线连接
- App 内「关于 → 隐私说明」可查看同一份说明，完整文本见 [PRIVACY.md](PRIVACY.md)

---

## 已知限制

- 依赖 macOS 私有接口 `CGVirtualDisplay`，系统更新后可能失效
- 没有 Apple 公证：首次打开会被系统拦住，要到「隐私与安全 → 安全性」点「仍要打开」，或 `xattr -d com.apple.quarantine`
- 只有 arm64 构建，不支持 Intel Mac
- FileVault 开启时，开机到登录窗口之间随航不可用
- 开机自动登录在「系统设置 → 用户与群组 → 自动以此身份登录」里手动开启，FileVault 开着时该项被系统禁用；
  App 只展示状态和步骤，不代做，也不收集密码

---

## 许可证与商业授权

以 **GNU GPL v3.0** 发布，见根目录 [`LICENSE`](LICENSE)，其中含第 7 条附加条款。

- **个人使用、修改、分发**：随意。分发时请带上 LICENSE 和源码获取方式。
- **名称与图标不授权**：GPL 只管版权。可以用代码，但不能以 `PadLink` 之名发布修改版，也不能用本项目的图标。
  修改版请用可区分的名字，并注明「非官方修改版」。
- **闭源商用**：GPL 要求衍生作品同样开源。做不到（例如集成进闭源产品、硬件预装）请走商业授权，
  GitHub 联系 [@Aiviokoo](https://github.com/Aiviokoo)。
- **贡献代码**：PR 合并前需签署 [CLA](docs/CLA.md)。

设置窗口底部的「关于」区有四个入口：更新日志、许可证、检查更新、导出诊断报告。

---

## 支持这个项目

如果 PadLink 帮你省下了一台显示器，可以扫码支持后续维护。

| 微信 | 支付宝 |
|:---:|:---:|
| <img src="docs/donate/wechat.png" width="200" alt="微信收款码"> | <img src="docs/donate/alipay.png" width="200" alt="支付宝收款码"> |

打赏完全自愿，不影响任何功能。**请确认你下载的版本来自本仓库 Releases**——别人改过的包里二维码可能被替换。

---

## 反馈

- Bug 或功能建议请开 [Issue](https://github.com/Aiviokoo/PadLink/issues)，附上诊断报告和 macOS 版本
- 装不上、连不上这类问题更适合到 [Discussions](https://github.com/Aiviokoo/PadLink/discussions) 聊
- 安全漏洞**不要**开公开 Issue，请走 [私密报告](https://github.com/Aiviokoo/PadLink/security/advisories/new)，见 [SECURITY.md](SECURITY.md)
- 提 PR 前先看 [CONTRIBUTING.md](CONTRIBUTING.md)，并遵守 [行为准则](CODE_OF_CONDUCT.md)
- 变更记录见 [CHANGELOG.md](CHANGELOG.md)；引用格式见 [CITATION.cff](CITATION.cff)
