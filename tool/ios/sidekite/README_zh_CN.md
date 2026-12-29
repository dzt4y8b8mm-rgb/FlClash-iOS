# 用 SideKite 签名 FlClash iOS

这个说明适用于本仓库 r2 Release 的无签名 IPA。它的签名标识固定为：

| 项目 | 值 |
| --- | --- |
| 主应用 Bundle ID | `com.dzt4y8b8mmrgb.flclash` |
| 网络扩展 Bundle ID | `com.dzt4y8b8mmrgb.flclash.PacketTunnel` |
| App Group | `group.com.dzt4y8b8mmrgb.flclash` |

## 先满足的前提

主应用和 `PacketTunnel.appex` 都必须有下面两项权限，而且最终签出的 Provisioning Profile 必须授权它们：

- `com.apple.developer.networking.networkextension` = `packet-tunnel-provider`
- `com.apple.security.application-groups` = `group.com.dzt4y8b8mmrgb.flclash`

App Group 由主应用和网络扩展共用；只给其中一个签名对象配置，启动 VPN 时仍会报
`APP_GROUP_UNAVAILABLE` 或 `VPN_SESSION_UNAVAILABLE`。

请先把 SideKite 更新到 **2.3.0 或更高版本**（撰写时为 2.3.2），自定义 Entitlements 配置从 2.3.0 起才提供；
「共享目录兼容」在更早版本已有，但仍建议使用最新版。

**账号权限很重要：** Apple 的
[Supported capabilities (iOS)](https://developer.apple.com/help/account/reference/supported-capabilities-ios/)
表里，Network extensions 只对 Apple Developer Program（ADP）和 Apple Developer Enterprise Program（ADEP）开放，
免费 Apple Account 一列没有勾选。所以，使用免费 Apple ID 即使修好了 App Groups，也无法获得 Packet Tunnel
所需的 Network Extensions 权限，VPN 隧道仍不会工作。需要付费 Apple Developer Program 的证书和描述文件
（两个 App ID 都启用 App Groups 与 Network Extensions），或者具备这两项权限的企业/其他签名方案。
另外，购买或导入的第三方 UDID 证书也必须确认它的描述文件实际授权了 Network Extensions；只支持 App Groups
并不够。

SideKite 只会写入当前描述文件授权的权限。如果导入后在预览里看到「未授权」或「描述文件未授权」，说明签名身份
缺少对应能力，需要更换证书/描述文件，或到 Apple Developer 后台为两个 App ID 开启能力后重新生成描述文件。

## 操作步骤

1. 把 r2 Release 的 `FlClash-ios-arm64-unsigned.ipa` 和
   `FlClash-SideKite.entitlements` 下载到 iPhone/iPad 的「文件」。
2. 打开 SideKite，选择这个 IPA，进入 **签名** 页面，选择具备上述能力的证书；使用 Apple ID 签名时，最终仍以
   Apple 返回的描述文件为准。
3. 找到 **签名选项 → 应用权限**（不同版本可能显示为「权限配置」）。
4. 在 **签名对象** 中先选 **主应用**，点 **导入 .plist 或 .entitlements**，选择
   `FlClash-SideKite.entitlements`。导入后应能看到 `应用群组` 和
   `com.apple.developer.networking.networkextension` 两项。
5. 在 **签名对象** 中切到 **PacketTunnel** 扩展，再导入同一个
   `FlClash-SideKite.entitlements`，确保扩展也有同样两项权限。
6. 在签名选项中找到并开启 **共享目录兼容**。它用于处理自签环境中的 App Group 共享目录不匹配问题，但不能
   代替缺失的 Network Extensions 授权。
7. 确认 SideKite 的权限预览里没有「未授权」。保留原始 Bundle ID，不要打开「多开／自动改 Bundle ID」、
   「移除扩展」或「签名后移除描述文件」，也不要用「不签名直接安装」。
8. **签名并安装**。如果 SideKite 覆盖安装失败，先卸载旧 FlClash，再用同样的 Bundle ID 重新安装。
9. 打开 FlClash，进入 **工具 → 日志** 确认没有 `APP_GROUP_UNAVAILABLE`；回到仪表盘点开始，首次连接时允许
   添加 VPN 配置。如果弹出的是权限/描述文件错误，或者换了别的错误，把 **工具 → 日志** 里的对应内容发出来。

如果文件导入入口不好找，也可以在 **应用权限 → 添加权限** 里手动添加同样的键值：

- `com.apple.developer.networking.networkextension`：数组，值为 `packet-tunnel-provider`
- `com.apple.security.application-groups`：数组，值为 `group.com.dzt4y8b8mmrgb.flclash`

`application-identifier`、Team ID、钥匙串组和 `get-task-allow` 由 SideKite 的签名流程管理，不需要写进这个文件。
如果你重新构建了不同 Bundle ID 或 App Group 的 IPA，请同步修改权限文件里的 App Group 值。
