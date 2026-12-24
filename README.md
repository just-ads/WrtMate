# WrtMate

WrtMate 是一款面向 HarmonyOS NEXT 的 OpenWrt 路由器管理应用。你可以在一个地方管理多台路由器，打开 LuCI 管理后台和常用 Web 服务，不必分别记住每个面板的地址和端口。

## 主要功能

- **多路由器管理**：为每台路由器分别配置管理地址和服务，切换路由器时同步切换服务列表。
- **内外网访问**：根据当前网络和访问偏好选择内网直连或公网反代，也可在服务面板中手动切换。
- **Web 服务面板**：自动发现 Mihomo 和 Lucky，支持添加自定义 Web 服务、查看在线状态和全屏访问。
- **登录与凭据保护**：可为服务配置自动登录，凭据和登录脚本通过系统 AssetStore 加密保存。

## 构建和运行

应用使用 ArkTS、ArkUI 和 ArkWeb 原生开发。

1. 在 DevEco Studio 打开仓库根目录，不要只打开 `entry/`。本机使用内置 HarmonyOS SDK 26.0.0，兼容版本为 API 12。
2. 在 `File > Project Structure > Signing Configs` 配置调试签名，连接已开启调试的鸿蒙设备，选择 `entry` 并运行。不要提交签名证书、密钥或配置中的口令。
3. 首次启动时，系统会显示隐私弹窗。同意后可使用管理功能，拒绝则退出应用。在「设置 > 隐私政策」可查看隐私声明或撤回同意。撤回成功后，应用停止联网并返回离线介绍，保留本机数据。API 14 及以上可直接重新授权，API 12/13 需重启应用。重新同意后仍需通过已启用的启动锁。
4. 同意后点击「添加路由器」，填入自己管理的路由器地址，例如 `http://192.168.1.1`。可选填公网 HTTPS 地址。根地址访问 LuCI 时使用 `/cgi-bin/luci/`，有自定义入口则填写完整路径。

macOS 命令行构建（未配置签名时不能直接安装）：

```sh
export DEVECO_HOME=/Applications/DevEco-Studio.app/Contents
export DEVECO_SDK_HOME="$DEVECO_HOME/sdk"
export JAVA_HOME="$DEVECO_HOME/jbr/Contents/Home"
export PATH="$DEVECO_HOME/tools/node/bin:$DEVECO_HOME/tools/ohpm/bin:$DEVECO_HOME/tools/hvigor/bin:$PATH"
ohpm install
hvigorw --mode module -p module=entry@default -p product=debug assembleHap --no-daemon
```

开发参考：[HarmonyOS UI 图标规范与生成流程](docs/icons.md)

## 地址与凭据

- 自动发现只检查当前节点的 Mihomo `:9090` 和 Lucky `:16601`。非默认端口、独立反代或未识别的服务可手动添加。编辑发现的卡片后会固定，重置后重新按默认端口识别。
- 优先使用 HTTPS。HTTP 不提供传输加密；仅在可信局域网使用。自签名信任仅针对当前服务对应来源，不会关闭系统证书验证。原生探测不绕过 TLS 校验，可能无法自动识别自签名服务。
- LuCI 预登录不转发携带密码的重定向请求。ArkWeb 限制跨来源访问；依赖跨域资源、外部登录或不同 API 主机的面板可能需要同源反代。Token 模式要求面板支持 `#/setup` 参数。自定义脚本需明确授权，只使用可信脚本。
- 凭据及脚本保存在 AssetStore，不写入 Preferences 或拓扑 JSON。地址不得含用户信息、查询参数或片段。导出仍包含主机名和入口路径，请妥善保管。导入追加新节点，不继承凭据或自签名信任。
