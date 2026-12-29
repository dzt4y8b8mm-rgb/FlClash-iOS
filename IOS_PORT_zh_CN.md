# FlClash iOS 移植：构建、签名与已知限制

这个仓库在 [concord-net/FlClash](https://github.com/concord-net/FlClash) 的基础上加入了 iOS 平台层。iOS 工程来自社区移植
[reimu2233/FlClash-iOS](https://github.com/reimu2233/FlClash-iOS)，本仓库保留了它的提交历史和 GPL-3.0 许可。
它不是 FlClash 官方发布的 iOS 客户端。

## 当前状态

- iOS 版本直接复用上游 Flutter 界面、`prism_ui` 组件、Riverpod 状态层、本地数据库和 Concord Rust 内核。
- `Flutter` 主 App 通过 `IosVpnPlugin` 调用 `NETunnelProviderManager` 管理 VPN 配置。
- `PacketTunnel` 是真正的 `NEPacketTunnelProvider` 网络扩展，内部运行 Concord，并通过 App Group 与主 App 共享配置和 IPC 套接字。
- `Concord.framework` 以 iOS arm64 动态框架的形式嵌入，主 App 和网络扩展共用它。
- GitHub Actions 的 `Build iOS IPA` 工作流在 `macos-latest` 上完成 Rust、Flutter、CocoaPods 和 Xcode 构建，产出无签名
  `FlClash-ios-arm64-unsigned.ipa`。

### 尚未验证的部分

当前环境是 Windows，没有 iPhone 或可用的 iOS 真机，也没有在真机或模拟器中跑过网络扩展。可以确认的是源代码完整、
云构建通过、产物结构和签名入口齐全；**不能仅凭构建成功就保证某个 iOS 版本上的 VPN 隧道、DNS、订阅导入和分流一定工作**。
首次在设备上使用时，请按下面的步骤确认安装和 VPN 权限。

## 功能范围

| 范围 | iOS 版 |
| --- | --- |
| 主界面、仪表盘、配置、代理组、连接、日志、工具页 | 保留上游 Flutter UI |
| Concord 内核、代理协议、规则和配置解析 | 与上游共用 Concord；由 iOS 网络扩展承载 TUN |
| 订阅导入、YAML 编辑、覆盖脚本、备份恢复 | 代码路径已接入，需真机验证 |
| 二维码扫描、从文件导入、应用内链接导入 | 已配置相机/文件/照片权限和 URL Scheme，需真机验证 |
| Android 分应用代理、快捷设置磁贴 | iOS 不支持，相关入口按平台隐藏 |
| 桌面端系统代理、托盘菜单、全局快捷键 | iOS 不支持，相关入口按平台隐藏 |
| iOS 应用内自更新 | 未实现；通过重新生成并签名 IPA 升级 |

## 云构建

1. 打开本仓库的 **Actions** 页面，选择 **Build iOS IPA**。
2. 点击 **Run workflow**，填写可选的 Bundle ID 和 App Group。
3. 等待 macOS runner 完成。在运行记录的 **Artifacts** 中下载 `FlClash-ios-arm64-unsigned-ipa`，压缩包内包含 IPA 和
   `.sha256` 校验文件。

也可以使用 GitHub CLI：

```bash
gh workflow run build-ios.yml \
  -f bundle_id=com.example.flclash \
  -f app_group=group.com.example.flclash
```

`bundle_id` 不填时使用 `com.follow.clash`，`app_group` 不填时使用 `group.com.follow.clash`。网络扩展的 Bundle ID 固定为
`<bundle_id>.PacketTunnel`。如果你填了自定义 `bundle_id`，请务必同时在 `app_group` 填写匹配的 App Group（例如
`com.example.flclash` 搭配 `group.com.example.flclash`），默认值不会自动跟着 Bundle ID 改变。改了 Bundle ID 后，两个 App ID
和 App Group 都必须在你自己的 Apple 开发者团队中登记，且签名时 App 和网络扩展使用的配置文件里都要包含一致的 App Group。

云构建需要公开仓库，或账户有足够的私有仓库 Actions 额度；构建只使用 GitHub 的临时 runner，不需要把 Apple 证书上传到仓库。

## 用 Apple ID 签名安装

无签名 IPA 不能直接安装，需要用你的证书重新签名。签名前请注意以下硬性条件：

1. 主 App 需要 `com.apple.developer.networking.networkextension`（`packet-tunnel-provider`）和
   `com.apple.security.application-groups` 两项能力。
2. `PacketTunnel.appex` 也必须签名，并且也要包含同样两项能力；只签主 App、忘记扩展签名，安装后通常无法启动 VPN。
3. 主 App 的 Bundle ID、扩展的 Bundle ID、App Group 三者必须与两个 Provisioning Profile 完全一致。
4. **免费 Apple ID 的个人开发团队通常不包含 Network Extensions 能力**。这类账号即使成功把 IPA 签进设备，也大概率只能打开
   界面，开启 VPN 时会因 entitlement 不被允许而失败。要完整使用 VPN，需要具备该能力的付费 Apple Developer 账号、企业证书，
   或能提供对应 entitlement 的越狱/侧载方案。具体能否使用取决于你的签名工具和设备环境，本仓库无法绕过 Apple 的这一限制。

推荐流程：

1. 在 Apple Developer 后台创建一个 App Group，例如 `group.com.example.flclash`。
2. 创建主 App ID（例如 `com.example.flclash`），启用 App Groups 和 Network Extensions，并关联上面的 App Group。
3. 创建扩展 App ID（`com.example.flclash.PacketTunnel`），同样启用 App Groups 和 Network Extensions。
4. 为两个 App ID 分别生成 Development 或 Ad Hoc Provisioning Profile，把两个 Profile 都嵌入 IPA 并用同一 Apple ID 签名。
   AltStore、Sideloadly、ESign 等工具的具体菜单不同，关键是不能只替换主 App 的签名。
5. 安装并信任开发者证书，打开 FlClash，阅读并接受免责声明，首次连接时允许添加 VPN 配置。
6. 导入订阅或配置文件后开启开关，确认系统 VPN 状态变为已连接，再访问网络验证分流和 DNS。

如果安装工具会自动改写 Bundle ID 或移除扩展 entitlement，请改用能保留完整扩展签名的方式；也可以直接用工作流重新构建成你的
Bundle ID，再重新签名。

### 使用 SideKite 签名

仓库提供了可导入 SideKite 的 [FlClash-SideKite.entitlements](tool/ios/sidekite/FlClash-SideKite.entitlements) 和
[SideKite 签名步骤](tool/ios/sidekite/README_zh_CN.md)。在 SideKite 的 **签名选项 → 应用权限** 中，主应用和
`PacketTunnel` 扩展两个签名对象都要配置 App Groups 与 Network Extensions，并开启「共享目录兼容」后重新签名安装。
出现 `APP_GROUP_UNAVAILABLE` 说明签名没有把经过描述文件授权的 App Group 写入 App 或扩展；不要只签主应用或跳过扩展。

## 从源码构建

仓库使用 Git 子模块获取 Concord 和 `prism_ui`。本地检查时先执行：

```bash
git clone --recursive <本仓库地址>
cd FlClash-iOS
git submodule update --init --recursive
```

iOS 构建脚本会生成缺失的 Xcode 工程外壳、编译 `Concord.framework`、运行精简的 Dart 测试、配置并编译
`Runner` 和 `PacketTunnel`，最后打包 IPA。云构建工作流固定在 Flutter 3.50.3，需要 macOS 和 Xcode 26 系列。

## 来源与许可

- FlClash 上游：<https://github.com/concord-net/FlClash>（GPL-3.0）
- iOS 移植来源：<https://github.com/reimu2233/FlClash-iOS>（GPL-3.0）
- Concord 内核：<https://github.com/concord-net/concord>
- prism_ui：<https://github.com/chen08209/prism_ui>

本仓库是 GPL-3.0 的衍生作品，保留上游和相关移植的许可与版权说明。
