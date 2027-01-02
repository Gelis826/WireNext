# Changelog

All notable changes to WireNext are documented in this file.

## v1.2.0 (2027-01-02)

- **五核独立隔离架构**：在原有 WireGuard（`boringtun 0.7`）基础上，新增独立 `RTLD_LOCAL` 动态库引擎：
  - **OpenVPN（UDP / TCP）**：`libovpn_engine.so`（OpenVPN 3 Core `3.11.7` + `rustls` + 静态 `lz4`），支持账密、`tls-crypt` / `tls-auth` 与服务端推送路由/DNS。
  - **EasyTier 异地组网**：`libet_engine.so`（`v2.7.2`，LGPL-3.0），惰性单线程 Tokio 运行时、DHCP/静态虚拟 IP、Peer 列表与子网路由同步。
  - **Tailscale / Headscale**：`libts_engine.so`（`v1.106.8` + `wireguard-go`，BSD-3-Clause），`GOOS=android` 零 `PT_TLS`，支持 AuthKey / OAuth、MagicDNS、子网路由与 Exit Node。
  - **OpenConnect（AnyConnect / `ocserv`）**：`liboc_engine.so`（`v9.21`，LGPL-2.1 + 静态 `OpenSSL 3.5.10` / `libxml2` / `zlib`），支持 CSTP + DTLS 1.2 自动回退 TCP、多步认证表单、SHA-256 证书指纹确认与客户端证书。
- **鸿蒙真机稳定性与安全加固**：
  - 统一 `protectProcessNet()` + `blockedApplications` 避环策略与 `O_NONBLOCK` 非阻塞 TUN；
  - Tailscale 对齐 `wgengine.Config.ReconfigureVPN` 单次合并下发路由与 MagicDNS、`provideTunFd(-1)` 重建前释放旧句柄、精简 3 阶兼容梯队（`full` → `no-dns` → `ipv4-only-nodns`）防止状态栏 VPN 图标闪烁；
  - 动态引擎加载前于干净 2 MiB 线程预加载 `libts_engine.so`（纯 WireGuard 不触发），保障五核任意顺序热切稳定；
  - 修复 TSFN 并发锁保护、`ohos-netconn` 原子引用计数、后台缓存异步统计与切网防抖恢复；
  - HUKS 硬件级加密扩至全协议配置/凭据/证书/AuthKey/节点状态，维持 3 项常规权限与 0 受限 ACL。
- **UI 与合规**：五核 HDS 原生编辑器与导入面板，更新隐私政策、用户协议与开源许可声明至五核口径。

## v1.0.1 (2027-01-01)

- **多端与键鼠/拖放适配**：完善平板与 PC（2in1）响应式双栏布局、悬停态、右键菜单、快捷键（`Ctrl+N`/`O`/`R`、`Esc`）与文件/图片/文本拖入导入；窄窗切双栏时自动关闭残留详情半模态。
- **单层融合沉浸标题栏**：2in1 / 平板自由窗口隐藏系统标题栏灰条，保留原生浮窗三键，支持标题栏拖拽移动与双击最大化/还原；修复手机端顶栏拉伸问题。
- **状态栏盘龙托盘与关窗驻留**：新增零权限单色盘龙剪影状态栏托盘图标（含悬停速率/时长提示与隧道切换/重连/退出菜单），2in1 / 平板电脑模式拦截关闭窗口收进后台，点击托盘唤回主窗。
- **长时任务恢复与静默通知防震动**：移除 15s 轮询自愈与 `getActiveNotifications()` 误判补发，按取消原因拦截 `USER_CANCEL`/`LOW_SPEED` 循环重申请，`LIVE_VIEW` 更新锁定 `updateOnly: true`，兜底通知锁定静默 `CONTENT_INFORMATION` 槽位与 `isAlertOnce: true`。
- **代码清理**：移除托盘菜单丢更新节流与 `PixelMap`/监听生命周期隐患，清理无用 `@Builder` 与只写 `@Trace` 字段，缩放窗口时不再每帧重跑窗口装饰 IPC。

## v1.0.0 (2026-12-31)

- 首个开源版本：Rust BoringTun 0.7 双架构原生内核、HUKS AES-256-GCM 加密存储、5 种零权限导入、桌面服务卡片/快捷方式与静默常驻通知。
