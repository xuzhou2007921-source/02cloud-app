<p align="center">
  <img src="assets/logo/logo-02cloud-1024.png" width="160" alt="02 云 logo">
</p>

# 02 云官方客户端（从零重写 v2）

我们自己的壳 + 开源代理核心。取代基于 FlClash 的 v1.0.0 定制版
（`~/workspace/02cloud-client/`，在新版经真机验证前继续托管在门户）。

- **壳**：Flutter（`lib/`），安卓 + Windows 共用 UI/逻辑（桌面宽屏
  侧栏布局、托盘、开机自启、单实例，见 `docs/windows-plan.md`）。
  包名 `com.portal02.cloud`、与 v1.0.0 同一签名 keystore，可原地
  升级。版本 2.0.2 (202)。
- **核心**：[sing-box](https://github.com/SagerNet/sing-box) 1.14.12
  （GPL-3.0）。安卓 libbox AAR 自行 gomobile 构建（`docs/core-spike.md`）；
  Windows 官方二进制子进程 + wintun TUN（连接时 UAC 提权，取消则
  自动降级系统代理），令牌 DPAPI 加密存储。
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

- **2.0.2 (2026-12-29)**：新官方 logo（深蓝云+2）全端替换（应用内、
  安卓启动图标含自适应图标、Windows 图标/托盘/安装包）；Windows 版
  实现：sing-box.exe 子进程核心、TUN（wintun，UAC 提权 helper 监督）
  优先 + 系统代理自动降级、DPAPI 令牌加密、桌面侧栏布局、托盘菜单
  （连接/断开/退出）、关闭最小化到托盘、开机自启、单实例、连接模式
  设置；CI 产出 Inno Setup 安装包 + 便携 zip（sing-box 校验和锁定）。
  Windows 首次真机验证待 CI 构建后进行。

- **2.0.2 (2026-12-29)**：Windows 版上线 + 新 logo（深蓝底蓝紫渐变云
  汇成「2」，全端图标/登录/顶栏/门户 favicon 同步替换粉色兔耳图）。
  Windows：sing-box.exe 子进程，TUN 模式连接时 UAC 提权 helper，
  取消提权自动降级系统代理（WinINET，原值多重恢复），DPAPI 令牌
  存储，托盘/最小化到托盘/开机自启/单实例，桌面侧栏布局。
  GitHub 仓库公开（github.com/xuzhou2007921-source/02cloud-app，
  GPL-3.0 源码随 Release 提供），Actions 构建安装包+便携 zip。
  安卓/Windows 2.0.2 均已托管门户（主页卡/一键订阅/下载页，
  latest_client 双平台 2.0.2）；Windows 未真机验证、未签名
  （SmartScreen 提示预期内）。
- **2.0.1 (2026-12-29)**：用户真机试装 2.0.0（登录/节点/我的页正常，
  但首页截图显示「连接失败」，原因待日志确认）。全 UI 打磨：自定义
  底栏（滑动指示器、edge-to-edge）、登录/首页/节点/我的/弹窗/底部
  抽屉/深色主题统一设计令牌，公告可关闭，检查更新不再显示降级，
  节点未测速/选中态更清晰。新增连接日志（我的 → 查看日志，自动
  脱敏可复制，首页失败态可直达）；连接流程修复：VPN 授权与通知
  权限弹窗不再叠加、核心启动失败重置 command server 以便重试、
  前台服务类型显式声明、规则集缺失时不再启动时远程下载。
  用户复测通过。
- **2.0.0 (2026-12-29)**：首版 MVP，用户真机试装。

## 已知限制

- 安卓用户复测通过（2026-12-29 晚）；Windows 待真机验证
  （UAC/TUN/降级代理恢复/托盘/自启/卸载，清单见
  docs/windows-plan.md），未签名有 SmartScreen 警告。
- 延迟测速需连接后（urltest 经核心）。
- 分应用代理配置层已支持，UI 未做。
- Windows 已实现但未经真机验证：需 GitHub 仓库跑 CI 出包后在
  Windows 10/11 实测 TUN 提权、系统代理恢复、托盘与安装包。
  未签名，SmartScreen 会警告。
- iOS 不做（审核），门户推荐第三方客户端。

## 许可

本应用以 **GPL-3.0** 发布（见 `LICENSE`）。代理核心
[sing-box](https://github.com/SagerNet/sing-box) 同为 GPL-3.0
（附加条款见 `LICENSE-sing-box.txt`），安卓 libbox 与 Windows
官方二进制均锁定 1.14.12；分发二进制时同时提供本仓库源码。
