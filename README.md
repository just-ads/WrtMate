# WrtMate

WrtMate 是一款面向 HarmonyOS NEXT 的 OpenWrt 路由器管理应用。你可以在一个地方管理多台路由器，打开 LuCI 管理后台和常用 Web 服务，不必分别记住每个面板的地址和端口。

**固件要求：仅支持 OpenWrt 21.02 及以上版本。** 原生管理功能需要 LuCI、`/ubus/` 和相应的 rpcd 权限。不同固件提供的接口可能不同，能登录 LuCI 不代表所有指标都可读取。原生 RPC 采集因固件缺少接口或账号权限不足而无法完成时，统一显示「版本不支持」；网络异常、登录过期和返回格式错误仍显示实际原因。

## 主要功能

- **多路由器管理**：为每台路由器分别配置管理地址和服务，切换路由器时同步切换服务列表。
- **内外网访问**：根据当前网络和访问偏好选择内网直连或公网反代，也可在服务面板中手动切换。
- **Web 服务面板**：自动发现 Mihomo 和 Lucky，支持添加自定义 Web 服务、查看在线状态和全屏访问。
- **登录与凭据保护**：可为服务配置自动登录，凭据和登录脚本通过系统 AssetStore 加密保存。
- **实时状态与监控**：首页默认收起实时状态。展开摘要或进入监控后，在前台每 3 秒采样。首页摘要显示 1 分钟系统负载，不采集 CPU 使用率。监控的「系统负载」卡片以 1 分钟负载为主值，同时显示 5 和 15 分钟负载。负载取自 `system.info.load`，首次有效采样即可显示，不加百分号。速率需要两次有效读数。点首页摘要或监控中的在线设备数可直达「设备」分段。
- **设备与日志**：点「设备」或监控中的在线设备数，查看由当前 LAN IPv4 邻居、DHCPv4 租约和 DHCP 静态主机绑定合并的已知设备列表。在线设备排在前面，离线状态为估算；首页和监控只统计可达邻居，可能漏计静默设备。列表优先显示路由器备注，其次是 DHCP 主机名、设备上报名。备注支持中文，限单行、最多 64 个 Unicode 码点，可独立设置或清空，按 MAC 写入 DHCP `host` 自定义字段 `wrtmate_note`，官方 LuCI 不一定显示。修改备注、主机名或固定 IPv4 时先核对差异，再确认写入 DHCP；地址可能需要续租后才生效。系统与内核日志各保留最近 200 条，不写入本地文件。
- **SSH 终端**：无需 ttyd，按节点单独配置主机、端口和密码，通过独立可信渠道核对主机公钥指纹后再认证。切换分段、返回首页或进入后台保留已建立的 shell，退出应用、锁定、切换节点、修改 SSH 目标或凭据、主动断开时关闭。系统挂起、网络或服务端超时仍可能导致断线，需手动重连，不重放命令。支持基础交互和常用控制键，不提供完整的全屏终端模拟。

## 构建和运行

应用使用 ArkTS、ArkUI 和 ArkWeb 原生开发。构建 SSH 功能还需要 HarmonyOS Native SDK、CMake、Perl 和 Make。首次构建需访问 GitHub，CMake 会下载并校验固定版本的 libssh2（`42e3e67e`）与 OpenSSL（`3.5.10`）。[libssh2 许可](entry/src/main/resources/rawfile/libssh2-COPYING.txt) 和 [OpenSSL 许可](entry/src/main/resources/rawfile/openssl-LICENSE.txt) 随应用分发。

1. 在 DevEco Studio 打开仓库根目录，不要只打开 `entry/`。本机使用内置 HarmonyOS SDK 26.0.0，兼容版本为 API 12。
2. 在 `File > Project Structure > Signing Configs` 配置调试签名，连接已开启调试的鸿蒙设备，选择 `entry` 并运行。不要提交签名证书、密钥或配置中的口令。
3. 首次启动时，系统会显示隐私弹窗。同意后可使用管理功能，拒绝则退出应用。在「设置 > 隐私政策」可查看隐私声明或撤回同意。撤回成功后，应用停止联网并返回离线介绍，保留本机数据。API 14 及以上可直接重新授权，API 12/13 需重启应用。重新同意后仍需通过已启用的启动锁。
4. 同意后点击「添加路由器」，填入自己管理的路由器地址，例如 `http://192.168.1.1`。公网地址选填，默认 HTTPS。若必须使用公网 HTTP，请明确填写 `http://`，核对目标并确认明文传输风险后保存。根地址访问 LuCI 时使用 `/cgi-bin/luci/`，有自定义入口则填写完整路径。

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

- LuCI 和原生管理共用当前目标的登录会话，内外网反代 Basic Auth 分开配置。公网 HTTPS 必须系统可信；内网自签名证书须单独核验。退出管理账号后需显式登录，不影响独立 SSH 连接。
- 使用已保存账号登录或勾选保存后，当前目标的 `ubus_rpc_session` 和必要的 Cookie 信息由本机 AssetStore 加密保存。退出应用再打开，通过应用锁后首次访问原目标才校验会话；仍有效时不重新提交 LuCI 密码。未勾选保存的手动登录仅在本次运行有效。主动退出管理账号、清理浏览数据或清除凭据会清除已保存的会话。
- 应用转入后台时停止轮询，不在后台保活、重新登录或重连。回到前台时仅恢复当前页面需要的采集，保留手动暂停状态。
- 公网 HTTP 可能泄露账号、密码和会话 Cookie，管理数据也可能被篡改。风险确认仅对当前节点保存的完整公网地址有效。旧配置或导入的 HTTP 地址需编辑路由器并确认后才能用于管理，测试时的确认仅限当次测试。
- 监控的「系统负载」卡片显示三档负载、CPU 温度和 CPU 使用率。CPU 使用率优先根据 `/proc/stat` 的相邻读数计算。读取接口缺失或权限不足时，改用部分固件提供的 `luci.getCPUUsage`，首个有效百分比即可显示。两种方式均不可用时在卡片内按上述规则提示，不影响负载显示，不以系统负载代替，也不抓取网页或通过 SSH 读取。
- 缺少权限或接口时仅停用受影响的操作。编辑设备需能核对 DHCP 配置、邻居、租约及当前会话可见的全部变更（`uci.changes`），并能调用 `uci.apply` 和 `uci.confirm`，无需 `uci.commit` 权限。应用会影响整个会话；如有未处理变更，请先在 LuCI 核对并处理。

- 自动发现只检查当前节点的 Mihomo `:9090` 和 Lucky `:16601`。非默认端口、独立反代或未识别的服务可手动添加。编辑发现的卡片后会固定，重置后重新按默认端口识别。
- 内网默认 Mihomo 入口可经授权复用同节点 LuCI 会话，打开 OpenClash 默认面板。重启后只验证已保存的会话，不因打开 Mihomo 重新提交 LuCI 密码。Zashboard、MetaCubeXD 支持启动时配置连接；已填写 Secret 时仅查询面板名称，不读取 OpenClash 密钥。Yacd、Dashboard 请在面板内手动连接。
- 优先使用 HTTPS。HTTP 不提供传输加密；仅在可信局域网使用。自签名信任仅针对当前服务对应来源，不会关闭系统证书验证。原生探测不绕过 TLS 校验，可能无法自动识别自签名服务。
- LuCI 预登录不转发携带密码的重定向请求。ArkWeb 限制跨来源访问；依赖跨域资源、外部登录或不同 API 主机的面板可能需要同源反代。Token 模式要求面板支持 `#/setup` 参数。自定义脚本需明确授权，只使用可信脚本。
- 凭据及脚本保存在 AssetStore，不写入 Preferences 或拓扑 JSON。地址不得含用户信息、查询参数或片段。导出仍包含主机名和入口路径，请妥善保管。导入追加新节点，不继承凭据或自签名信任。
