# Ferry

Ferry 是面向个人自用场景的 Windows 10 与 iPhone 文件及剪贴板双向工具。Windows 作为常驻服务端，iPhone 通过同一 Tailscale 网络主动连接；文件按原始字节传输并校验 SHA-256，不经过云盘或业务中转服务器。

## 工作方式

```text
iPhone（SwiftUI 客户端）
        │
        │ HTTPS / HTTP/2
        │ Tailscale 直连优先，允许时回退 DERP / Peer Relay
        ▼
Windows（托盘程序、Kestrel、剪贴板监听）
        ├── 剪贴板快照
        ├── 收件目录 Downloads\Ferry
        └── 分块暂存与 SQLite 状态
```

- Windows 到 iPhone：Windows 自动捕获剪贴板内容并保留最近 10 条文本历史，iPhone 打开 Ferry 后在“剪贴板”卡片显示最新一条，可在“最近复制”弹窗预览、单条复制、删除或一键清空，写入系统剪贴板始终由用户手动触发。复制文件不再自动发送，只有点击“选择文件”多选或把文件拖入 Ferry 主窗口才会进入发送队列；文件行支持取消或移除。手机端剪贴板只有在用户点击后才写入，文件进入 Ferry 的“文件”收件箱。
- iPhone 到 Windows：用户点击系统粘贴控件发送剪贴板，或通过 Ferry 内的“照片或视频”和“文件”按钮发送；照片、视频和文件也可以从系统分享菜单选择 Ferry 直接发送。扩展关闭或系统挂起后，主 App 下次打开会继续尚未完成的分享。Windows 收到后写入剪贴板或收件目录。
- 文件固定按 `32 MiB` 分块，最多同时处理四块；每块和整文件均校验 SHA-256，完成后才原子落盘。不缩放、不转码，也不通过 JSON 或 Base64 传输文件正文。
- 单个剪贴板表示上限为 `64 MiB`，单快照总上限为 `128 MiB`；超限内容改走文件通道。
- 创建或推进载荷前会检查 Tailscale 路径。检测到 `derp`、`peerRelay` 或 `unknown` 时，服务端返回 `relay_required`，iPhone 必须获得用户对本次传输的中继许可。

完整字段见 [协议说明](docs/PROTOCOL.md) 与 [OpenAPI 契约](contracts/openapi.yaml)。

## 前置条件

1. Windows 10 x64、iPhone（iOS 17 及以上），两端安装并登录官方 Tailscale。
2. 两台设备处于同一 tailnet，Windows 节点可被 MagicDNS 解析。
3. 在 Tailscale 管理控制台的 DNS 页面启用 MagicDNS 与 HTTPS Certificates。Windows 节点名和 tailnet DNS 名会进入公开证书透明度记录，文件内容不会进入。
4. Windows 上已安装 Tailscale CLI。Ferry 会为节点的 MagicDNS 名称取得证书并在到期前续期。

Ferry 不内嵌第二套 VPN，不申请远程推送能力，也不依赖任何云盘。

## Windows 安装

Windows CI 产出两个文件：

- `Ferry-Setup-x64.exe`：当前用户目录安装，添加开始菜单快捷方式和默认登录启动项，并通过一次独立的 UAC 提权只添加 `Ferry.exe` 的 TCP `47820` 入站规则。
- `Ferry-Portable-win-x64.zip`：自包含便携版，解压即可运行；未由安装器添加防火墙规则。

安装后打开 Ferry。若 Tailscale 未运行、MagicDNS 未开启或证书签发失败，界面会显示具体状态。解除配对或卸载不会删除 `Downloads\Ferry` 中的已接收文件。

## iPhone 安装

CI 只产出一个 `Ferry-unsigned.ipa`，交给 SideStore 签名安装。它始终包含主 App 和 `FerryShare` 分享扩展，宿主与扩展共享 `group.com.ferry.ios` 并按 App Group entitlement 做 ad-hoc 签名。

免费 Apple ID 的个人签名通常七天到期，并受最多三个应用等限制。SideStore、Ferry 主 App 和分享扩展共占三个签名名额，无法再添加第四个免费侧载 App。SideStore 刷新可能中断传输；扩展和 App Group 在目标设备上的重签兼容性需真机验证。未在本仓库的当前环境完成真机安装验证。

在照片 App 或文件 App 的分享页滑到“更多”，将 Ferry 加入收藏或移到前面；系统会分别保存不同来源 App 的分享顺序。主 App 配对后会把服务器地址和令牌存入受完整文件保护并排除备份的 App Group 凭据文件。扩展没有凭据时会保存本次附件并提示打开 Ferry 完成配对。

## 首次配对

1. 确认两端的 Tailscale 都在线，Windows 在 Ferry 中启动服务并显示二维码。
2. iPhone 打开 Ferry 扫描二维码，或在配对页粘贴 `ferry://pair?url=...&code=...`。
3. 八位配对码五分钟内有效且只能使用一次。新配对会立即替换旧设备和旧令牌。
4. 成功后可查看直连状态、点击系统粘贴控件发送剪贴板、选择照片和视频，或从“文件”选择任意文件。
5. 从系统分享菜单选择 Ferry 后，扩展会立即上传原始附件；发送完成可直接关闭分享页，提前关闭则下次打开 Ferry 时继续发送。

二维码和接口地址只指向 Windows 的 MagicDNS 名称。服务只绑定 Tailscale 地址；即使防火墙规则允许该程序端口，局域网或公网地址也不会监听。

## 后台与无损边界

- iPhone 普通 App 不能常驻后台监听系统剪贴板、文件变化或 Windows 推送。新内容在下次打开 Ferry 时可见；后台 `URLSession` 负责恢复用户已经发起的传输。
- 手机复制内容后仍须点击 Ferry 中的系统“粘贴”控件触发发送；iOS 不允许普通 App 在后台自动读取剪贴板。系统分享只有用户主动选择 Ferry 后才会发送对应内容。
- 分享扩展在页面存活期间直接上传；页面被关闭后不保证继续获得运行时间，未完成的分块由主 App 启动或回前台后续传，并避免重复生成副本。中继需要许可时，扩展会保留待发送项并由主 App 询问是否允许。
- Windows 关闭或休眠时手机无法取得新内容。Tailscale 直连也受 Wi-Fi、蜂窝网络与 NAT 影响；无法直连时可显式许可 DERP 或 Peer Relay，中继吞吐量不由 Ferry 保证。
- iPhone 收件目录位于“我的 iPhone → Ferry → Received”，不使用系统保留的 `Documents/Inbox`。文件先校验并移入收件目录，再确认传输完成；离线或重启后只补确认，不重复生成副本。
- “无损”指 Ferry 不改变取得的原始文件字节。若源应用已经压缩、重编码，或只向剪贴板提供解码后的位图，原始文件无法由 Ferry 还原。
- Windows 位图剪贴板格式可能不含原图编码与全部元数据；文件、HEIC 原图和视频优先走文件通道。

## 开发与构建

本机默认只需做静态检查。完整构建由 GitHub Actions 完成；也可安装 .NET 10 SDK、Inno Setup、XcodeGen 与 Xcode 后本地执行。

```powershell
python -m pip install pillow
python scripts/verify-contracts.py
python scripts/prepare-icons.py
python scripts/prepare-inno-language.py
dotnet test windows/Ferry.Windows.sln -c Release
dotnet publish windows/src/Ferry.App/Ferry.App.csproj -c Release -r win-x64 --self-contained true -o windows/dist/publish/win-x64
```

```bash
swift test --package-path apple/FerryKit
xcodegen generate --spec apple/project.yml
bash scripts/build-ios-unsigned.sh dist/Ferry-unsigned.ipa
```

GitHub Actions 的 `Ferry CI` 会运行协议样例校验、Windows 与 Swift 核心测试，并上传 Windows 安装包、便携包和唯一的 `Ferry-unsigned.ipa`。iPhone 包在打包前为扩展与宿主写入 App Group entitlement 并做 ad-hoc 签名，再由 SideStore 重签；构建不会注入 Apple 签名证书，也不需要 Apple 或 Tailscale 密钥。

## 目录

- `contracts/`：OpenAPI 契约与跨端 JSON 样例
- `docs/PROTOCOL.md`：路径许可、幂等分块与事件协议
- `windows/`：.NET 10 WPF 应用、核心库和 xUnit 测试
- `apple/FerryKit/`：Swift 协议模型、哈希与分块核心
- `apple/Ferry/`：SwiftUI 主应用
- `apple/FerryShare/`：系统分享扩展
- `installer/Ferry.iss`：Inno Setup 安装脚本
- `scripts/`：图标、契约校验与未签名 IPA 打包工具
- `.github/workflows/ci.yml`：Windows 与 iPhone 构建流水线

真机传输、锁屏恢复、SideStore 安装刷新及界面表现尚未在开发环境中验证；首次使用应先用小文件确认配对、路径状态与校验结果，再传输重要文件。
