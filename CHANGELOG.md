# Changelog

All notable changes to WireNext are documented in this file.

## v1.0.1 (2027-01-01)

- **多端与键鼠/拖放适配**：完善平板与 PC（2in1）响应式双栏布局、悬停态、右键菜单、快捷键（`Ctrl+N`/`O`/`R`、`Esc`）与文件/图片/文本拖入导入；窄窗切双栏时自动关闭残留详情半模态。
- **单层融合沉浸标题栏**：2in1 / 平板自由窗口隐藏系统标题栏灰条，保留原生浮窗三键，支持标题栏拖拽移动与双击最大化/还原；修复手机端顶栏拉伸问题。
- **状态栏盘龙托盘与关窗驻留**：新增零权限单色盘龙剪影状态栏托盘图标（含悬停速率/时长提示与隧道切换/重连/退出菜单），2in1 / 平板电脑模式拦截关闭窗口收进后台，点击托盘唤回主窗。
- **长时任务恢复与静默通知防震动**：移除 15s 轮询自愈与 `getActiveNotifications()` 误判补发，按取消原因拦截 `USER_CANCEL`/`LOW_SPEED` 循环重申请，`LIVE_VIEW` 更新锁定 `updateOnly: true`，兜底通知锁定静默 `CONTENT_INFORMATION` 槽位与 `isAlertOnce: true`。
- **代码清理**：移除托盘菜单丢更新节流与 `PixelMap`/监听生命周期隐患，清理无用 `@Builder` 与只写 `@Trace` 字段，缩放窗口时不再每帧重跑窗口装饰 IPC。

## v1.0.0 (2026-12-31)

- 首个开源版本：Rust BoringTun 0.7 双架构原生内核、HUKS AES-256-GCM 加密存储、5 种零权限导入、桌面服务卡片/快捷方式与静默常驻通知。
