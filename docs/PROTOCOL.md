# Ferry 协议

## 连接与认证

- Windows 只绑定当前节点的 Tailscale IPv4 地址，默认端口 `47820`，使用 `tailscale cert` 为该节点的 MagicDNS 名称签发的 TLS 证书。
- 未配对请求只有 `GET /api/v1/health` 和 `POST /api/v1/pair`。配对码八位、五分钟有效且只能消费一次，配对成功后旧令牌立即失效。
- 除配对接口外均要求 `Authorization: Bearer <token>`。令牌只保存在 iPhone Keychain；Windows 只保存 SHA-256 摘要。
- API 根路径为 `https://<node>.<tailnet>.ts.net:47820/api/v1`，JSON 字段和时间统一使用 camelCase 与 UTC ISO 8601。
- 配对 JSON 上限为 `4 KiB`，其他 JSON 控制请求上限为 `8 MiB`。单条无正文控制请求上限为 `1 KiB`，分块正文按清单声明长度限制。

## 路径许可

- `direct` 表示当前连接存在 Tailscale 直连地址；`derp` 和 `peerRelay` 分别表示 DERP 与 Peer Relay；无法从 `tailscale status --json` 确认时为 `unknown`。
- 只有 `direct` 无需许可。创建或推进任何剪贴板载荷和文件操作时，Windows 按当前请求来源重新判断路径。
- 非直连且 `allowRelay=false` 时返回 HTTP `409` 与错误码 `relay_required`。iPhone 展示中继许可，用户同意后以 `allowRelay=true` 重试。
- 每个分块请求单独检查。路径在两次检查之间变化时，已开始的分块可能继续走中继；后续分块会重新暂停并询问。

## 剪贴板

1. `POST /clipboard` 创建元数据和表示列表。
2. 逐个 `PUT /clipboard/{id}/assets/{assetId}` 上传原始字节；媒体类型为 `text/plain`、`text/html`、`text/rtf` 或 `image/png`。
3. 全部表示的长度和 SHA-256 匹配后快照变为 `complete=true` 并产生一条 `clipboard` 事件。重复上传同一表示返回相同结果。
4. 两端各自只保留来源为自己一侧的最新快照。iPhone 上传的剪贴板会写入 Windows 剪贴板；Windows 剪贴板只排队，iPhone 用户点击后才写入系统剪贴板。
5. 二进制表示从不进入 JSON 或 Base64。Windows 剪贴板文件项和 iPhone 多文件只进入文件通道。
6. 单个剪贴板表示上限为 `64 MiB`，单快照总上限为 `128 MiB`。超限返回 HTTP `413` 与错误码 `clipboard_too_large`，内容应改走文件通道。
7. Windows 每次收到新的剪贴板内容时，会取消并移除之前的剪贴板图片传输，再为本次复制内容建立快照或文件传输；同一次复制的多张图片属于同一批。普通非图片文件保留独立传输队列。敏感内容不会入队，但同样会清除旧的剪贴板图片项。

## 文件

- 文件清单声明名称、64 位长度、MIME、修改时间、整文件 SHA-256、分块大小和每块 SHA-256。当前客户端每块 `32 MiB`，最多同时处理四块。
- `toWindows` 由 iPhone 创建，分块通过 `PUT` 进入 Windows 临时目录；`toiPhone` 由 Windows 创建，iPhone 通过 `GET` 获取分块。
- 上传与下载均按清单里的 `completedChunks` 恢复，最大并发四块。单块长度必须等于清单计算出的长度，摘要不符不能记录为完成。
- `POST /files/{id}/complete` 是幂等操作。Windows 在隐藏临时文件中拼装并校验整文件 SHA-256，通过后原子改名到收件目录；同名文件追加 ` (1)` 等序号。
- 取消会删除临时分块。iPhone 收件箱中的文件在整文件校验通过并原子改名后才出现。
- 接受文件前检查目标盘可用空间；不设置应用级大小上限，所有位置和长度使用 64 位整数。

## 事件

- `GET /events?cursor=N&waitMs=25000` 在没有新事件时等待，返回 `cursor` 与按 ID 递增的事件。
- 事件只携带实体 ID 和类型，不携带文本、文件名或文件内容。客户端收到事件后再通过受路径许可保护的数据接口取内容。
- 事件流断开后使用最后收到的游标重新连接；重复事件按实体 ID 幂等处理。

## 配对二维码

二维码内容采用自定义 URL：

```text
ferry://pair?url=https%3A%2F%2Fhost.tailnet.ts.net%3A47820&code=ABCD2345
```

`url` 是完整 API 主机根地址，`code` 为八位大写字母数字配对码。配对码过期、已消费或替换旧设备时，旧二维码不可再使用。
