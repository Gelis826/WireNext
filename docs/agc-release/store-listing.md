# WireNext 华为 AGC 上架资料

> 版本：`V 1.2.0 (Build 20270102)` · 包名：`dev.gelis.wglink` · App ID：`6917625915075387542`

---

## 基础信息

| 字段 | 中文（简体） | English (US) |
| --- | --- | --- |
| 应用名称 | `WireNext` | `WireNext` |
| 一句话简介 | 原生五核 VPN 客户端，安全接入企业内网与自建 NAS | Native 5-core VPN client for private intranet & NAS access |
| 应用分类 | 实用工具 / 网络工具 | Utilities / Network |
| 年龄分级 | `3+` | `3+` |
| 收费模式 | 免费、无广告、无内购 | Free, no ads, no IAP |
| 开发者 | `Gelis.xu` | `Gelis.xu` |
| 联系邮箱 | `806938079@qq.com` | `806938079@qq.com` |
| 开源仓库 | `https://github.com/Gelis826/WireNext` | `https://github.com/Gelis826/WireNext` |
| 隐私政策 URL | `https://gelis826.github.io/WireNext/privacy-policy.html` | `https://gelis826.github.io/WireNext/privacy-policy.html` |
| 用户协议 URL | `https://gelis826.github.io/WireNext/user-agreement.html` | `https://gelis826.github.io/WireNext/user-agreement.html` |
| 开源许可声明 URL | `https://gelis826.github.io/WireNext/open-source-licenses.html` | `https://gelis826.github.io/WireNext/open-source-licenses.html` |
| 关键词 | `WireGuard,OpenVPN,EasyTier,Tailscale,OpenConnect,异地组网,远程办公,NAS` | `WireGuard,OpenVPN,EasyTier,Tailscale,OpenConnect,intranet,remote access,NAS` |

---

## 应用简介

### 中文简介

WireNext 是一款面向 HarmonyOS NEXT 的纯血原生五核 VPN 客户端，支持 WireGuard、OpenVPN（UDP / TCP）、EasyTier、Tailscale / Headscale 与 OpenConnect，用于连接您自有或获授权访问的企业内网、自建 NAS 及异地组网节点。

核心特性：
- 五核独立隔离：WireGuard（`boringtun`）、OpenVPN 3 Core、EasyTier、Tailscale / Headscale 与 OpenConnect 各引擎独立 `RTLD_LOCAL` 动态库运行，低开销、零冲突。
- 硬件级密钥保护：私钥、证书、AuthKey、凭据与配置文件仅存本机沙箱，经系统 HUKS AES-256-GCM 加密保护。
- 多方式快捷导入：支持文件选择、系统扫码、相册二维码离线识别、剪贴板与手动创建。
- 全场景生态体验：适配手机、平板与 PC/2in1 双栏布局、沉浸标题栏、状态栏托盘、关窗驻留后台、桌面服务卡片与深浅色自适应。
- 零内置服务器：无账号体系、无内置节点、无广告统计，所有流量仅在您的设备与自配节点之间传输。

注：WireNext 为独立开源客户端，不提供任何公共节点或中转服务。WireGuard®、OpenVPN®、Tailscale® 为各自持有人注册商标。

### English Description

WireNext is a native 5-core VPN client for HarmonyOS NEXT supporting WireGuard, OpenVPN (UDP/TCP), EasyTier, Tailscale/Headscale, and OpenConnect for connecting securely to your own office intranet, self-hosted NAS, and private mesh networks.

Key features:
- 5 isolated native cores (`boringtun`, OpenVPN 3 Core, EasyTier, Tailscale/Headscale, OpenConnect) loaded via `RTLD_LOCAL`.
- Hardware-backed HUKS AES-256-GCM encryption for private keys, certs, AuthKeys, credentials, and profiles.
- Import via file picker, camera QR scan, offline QR image decode, clipboard, or manual form.
- Responsive layouts for phone, tablet, and 2-in-1 with immersive titlebar, status-bar tray, widgets, shortcuts, and dark mode.
- Zero built-in servers, zero accounts, zero ads or telemetry.

Note: WireNext is an independent open-source client and provides no public servers or relay services. WireGuard®, OpenVPN®, and Tailscale® are registered trademarks of their respective owners.

---

## 版本新特性（V 1.2.0）

- 升级为原生五核客户端：新增 OpenVPN（UDP/TCP）、EasyTier、Tailscale/Headscale 与 OpenConnect 独立隔离引擎。
- 强化鸿蒙真机稳定性：统一避环机制、Tailscale `ReconfigureVPN` 单次合并下发与 3 阶兼容梯队、动态引擎前置预加载保障五核任意热切。
- 完善 2in1 / 平板沉浸标题栏、状态栏盘龙托盘、关窗收进后台不断连与五核编辑器/法务声明。

---

## 审核备注模板

```text
尊敬的华为应用市场审核老师：

1. WireNext（dev.gelis.wglink，V 1.2.0）是兼容 WireGuard、OpenVPN、EasyTier、Tailscale/Headscale 与 OpenConnect 公开协议的独立开源客户端工具，仅用于用户连接自有企业内网、自建 NAS 与异地安全组网节点，不内置任何服务器、节点或订阅服务。
2. 首次启动展示《用户协议与隐私政策》同意弹窗，用户同意前不发起网络请求、不绑定 VPN 扩展、不启动后台任务；拒绝则优雅退出应用。
3. 本应用无账号登录，零受限 ACL 权限，仅声明 INTERNET、GET_NETWORK_INFO、KEEP_BACKGROUND_RUNNING 三项常规权限。VPN 能力仅在用户主动点击「连接」并通过系统授权弹窗确认后启用。
4. 私钥、证书、AuthKey 与配置文件仅通过 HarmonyOS HUKS AES-256-GCM 加密保存在本机沙箱，应用不收集、不中转任何用户数据。
5. 如需协助，请联系开发者：806938079@qq.com。
```

---

## 上架物料清单

- `docs/agc-release/icon-1024x1024.png`（1024×1024 不透明 RGB PNG，三端通用）
- `AppScope/resources/dark/media/{background,foreground,app_icon}.png`（深色分层主图标）
- `docs/agc-release/privacy-policy.html` / `user-agreement.html` / `open-source-licenses.html`
- `docs/agc-release/screenshots/`（实测商店截图）
