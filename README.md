# 02 云官方客户端（从零重写 v2）

我们自己的壳 + 开源代理核心。取代基于 FlClash 的 v1.0.0 定制版
（`~/workspace/02cloud-client/`，在新版经真机验证前继续托管在门户）。

- **壳**：Flutter（`lib/`），安卓先行、Windows 二期共用 UI/逻辑。
  包名 `com.portal02.cloud`、与 v1.0.0 同一签名 keystore，可原地
  升级。版本 2.0.1 (201)。
- **核心**：[sing-box](https://github.com/SagerNet/sing-box) 1.14.12
  （GPL-3.0）。安卓 libbox AAR 自行 gomobile 构建（`docs/core-spike.md`）；
  Windows 官方二进制子进程 + wintun（`docs/windows-plan.md`）。
  **分发二进制须同时提供源码**，本仓库即源码。
- **节点不写死**：登录后从门户 `GET /api/client/config` 拉结构化节点
  （Hysteria2 ×2、VLESS+Reality ×1），本地生成 sing-box 配置
  （`lib/src/config_gen.dart`，有单测，已用 sing-box `check` 验证
  规则/全局/直连三种模式）。
- **门户接口**：`POST /api/client/login`（90 天令牌）、
  `GET /api/client/me`、`GET /api/client/config`、
  `POST /api/client/logout`。令牌安卓 Keystore AES-GCM 加密存储，
  密码不落盘。
- **控制面**：核心 Clash API（127.0.0.1 + 随机 secret）做节点切换、
  urltest 延迟、会话流量，安卓/Windows 共用。
- **规则集**：geoip-cn/geosite-cn `.srs` 打包进 assets，首次运行
  解压，规则模式离线可用。

## 功能（安卓 MVP）

登录/自动登录、大圆按钮连接、当前节点+延迟、剩余流量环+到期+
今日/近7天用量、公告、节点列表点选、自动选择最快节点（urltest）、
规则/全局/直连、会话流量、打开自动连接、外观、检查更新、关于
（核心署名）、退出登录、VpnService 前台通知、开机恢复连接。

## 构建（本机 VM）

工具链复用 `~/workspace/02cloud-client/toolchain/`。内存限并发见
`android/gradle.properties`。

```bash
source ~/workspace/02cloud-client/env.sh
cd ~/workspace/02cloud-app
flutter pub get --offline
flutter test
flutter build apk --release --target-platform android-arm64
```

前置：`android/app/libs/libbox.aar`（不入 git，构建见
`docs/core-spike.md`）；`android/keystore.properties`（gitignored，
指向 `~/workspace/02cloud-client/release.keystore`，**丢了无法原地
升级，务必备份**）。

## 更新记录

- **2.0.1 (2026-12-29)**：用户真机试装 2.0.0（登录/节点/我的页正常，
  但首页截图显示「连接失败」，原因待日志确认）。全 UI 打磨：自定义
  底栏（滑动指示器、edge-to-edge）、登录/首页/节点/我的/弹窗/底部
  抽屉/深色主题统一设计令牌，公告可关闭，检查更新不再显示降级，
  节点未测速/选中态更清晰。新增连接日志（我的 → 查看日志，自动
  脱敏可复制，首页失败态可直达）；连接流程修复：VPN 授权与通知
  权限弹窗不再叠加、核心启动失败重置 command server 以便重试、
  前台服务类型显式声明、规则集缺失时不再启动时远程下载。
  APK 未托管门户，等用户复测。
- **2.0.0 (2026-12-29)**：首版 MVP，用户真机试装。

## 已知限制

- VPN 实际连通仍待用户复测确认（2.0.0 截图为连接失败）；2.0.1
  内置日志页用于定位。
- 延迟测速需连接后（urltest 经核心）。
- 分应用代理配置层已支持，UI 未做。
- Windows 未构建：计划+CI 骨架已备，需建 GitHub 仓库后跑；
  DPAPI 未做前不公开发布 Windows 版。
- iOS 不做（审核），门户推荐第三方客户端。
