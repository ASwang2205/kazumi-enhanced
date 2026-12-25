# BT 适配器 JSON 格式（schema 1 / Adapter API 1）

增强中心 → 适配器：导入本地 JSON，或加入自己信任的 HTTPS 仓库。安装前显示包作者、版本、变更和新增权限；新安装默认关闭。已启用的包可以参与统一搜索，但只有用户选中结果后才把其中的磁链或种子交给 BT 引擎。应用不内置、也不推荐任何实际索引。

## 包格式

整个文件须是 UTF-8 JSON，最大 1 MiB；外层仅允许 `payload` 与 `sha256`。`sha256` 是对 `payload` 递归按键排序、保留数组顺序、无缩进/额外空白、按 JSON 转义后编码为 UTF-8 的 SHA-256（小写十六进制）。`TorrentAdapterPackage.digestOf` 是本项目实现。包摘要验证完整性，不认证本地包是谁发布的。

- 必填：`id`（小写 ASCII 字母、数字、下划线和连字符，首字符限字母数字，最多 64 字符）、`name`、`description`、`author`、`version`（`major.minor.patch`）、`schemaVersion: 1`、`adapterApi: 1`、`baseUrl`、`permissions.origins`、`search`、`smokeQuery`、`fixtures`。可选 `changes`、`detail`、`settings`。
- `permissions.origins` 是 1–8 个明确的公共 HTTP/HTTPS 来源，包含协议与完整域名；不接受通配符、IP 字面值、非默认端口或凭据。`baseUrl` 和搜索/详情/分页/下载 URL 均须符合来源权限。
- `search`: `method` 为 `GET`（默认）或 `POST`（URL 编码表单）；`path` 不展开变量；`params` 至少有一个 `{keyword}`，还支持 `{seriesId}`、`{episodeIndex}`、`{seasonIndex}`、`{episodeType}`、`{page}`、`{cursor}`。列表中的模板变量决定会发送的查询数据，未声明的不发送；不会向包提供账户、文件路径、同步房间或其他应用内部数据。
- `search.format`: `html`（默认）或 `json`。`item` 分别为 CSS 选择器或指向数组的 JSON 选择器。`fields.title` 必填；还可配置 `detailUrl`、`magnet`、`torrent`、`size`、`seeders`、`leechers`、`releaseGroup`、`language`、`subtitleInfo`、`resolution`、`codec`、`container`、`durationMs`。包须包含列表直接链接或详情规则。HTML 无结果页用 `search.empty` 指向空结果提示；JSON 可以直接返回空数组。
- 字段可为选择器字符串，或 `{ "select": "...", "attr": "href", "cleanup": ["trim", "collapseSpace", "lowercase"] }`。JSON 仅支持 `$`、点号字段与正整数数组下标，例如 `$.data.items[0]`；不运行表达式或自定义正则。HTML 的详情/资源/分页链接字段默认为读取 `href`，普通字段默认为元素文本。
- `search.pagination.mode`: `number`（须使用 `{page}`，可选 `start` 及作为继续标志的 `next`）、`link`（读取 `next`）、`cursor`（读取 `next`，须使用 `{cursor}`）。可选 `limit`，默认 20，最多 100；不配置则不分页。
- `detail` 为 `{ "format": "html", "fields": { ... } }`；至少一个 `magnet` 或 `torrent`，可选 `fileNames`。列表及详情均可匹配多个资源；解析优先采用有效的列表链接，若没有则取详情结果的第一条。
- `settings`: `headers` 仅允许 `Accept`、`Accept-Language`、`User-Agent`；`charset` 默认 `auto`，支持 UTF-8、Latin-1、Windows-1252 和 ASCII；`timeoutMs` 500–15000，`retries` 0–2（只重试 GET 且对网络/超时/临时 HTTP 错误退避），`cacheSeconds` 0–300。搜索内容仅短期留在内存中。
- `fixtures` 最多 12 条，可有 `results`（固定 HTML/JSON 字符串）、`titles`（预期标题，须至少一条样本包含结果及标题）、`next`、`detail`、`fileNames`、`linkKind`（`magnet` 或 `torrent`）和 `linkCount`。样本验证不联网。可分别提供首屏、下一屏及无结果页样本。

样例：[`example-html.json`](../examples/adapters/example-html.json)、[`example-json.json`](../examples/adapters/example-json.json)。两份只用于观察格式和运行离线测试，使用 `.invalid` 保留域名；在线测试预期不成功。

## 仓库与更新

仓库为用户显式订阅的 HTTPS JSON 清单，和待下载包必须处在同一公共来源。清单示例：

```json
{
  "schemaVersion": 1,
  "packages": [
    {
      "id": "fixture-html",
      "name": "示例适配器",
      "version": "1.1.0",
      "url": "./example-html-1.1.0.json",
      "sha256": "此处填写整个 JSON 文件的 SHA-256 小写十六进制值",
      "changes": "新版变更说明",
      "withdrawn": false
    }
  ]
}
```

下载时先按清单校验原始文件摘要，再校验包内规范化摘要、包 ID、版本及离线样本。安装更新前还会执行限时在线冒烟，失败则保留原版本；成功后可以回滚上一版本。`withdrawn: true` 隐藏被维护者撤回的可安装版本，不自动卸载本机旧版。默认不自动更新；用户启用之后，仅在使用增强来源或管理界面时定期检查仍订阅仓库的已启用包；扩展来源/查询数据权限的更新不会自动安装。TLS 提供与用户指定仓库域名的连接认证，不等同于独立作者签名。

## 网络边界与诊断

检查精确来源和每一跳重定向（最多三次），禁止 HTTPS 降级与跨来源重放 POST。默认拒绝含非公共地址的 DNS 应答；校验后仅使用固定 IP 建立连接，HTTPS 的 SNI 及证书仍使用原域名，不接受无效证书。Windows 可由用户在已安装的全 HTTPS 适配器上单独启用本机系统代理；该模式仍验证来源、重定向和原站 TLS 证书，出口域名解析由代理负责。仓库下载仍直连。不会执行脚本、启动 WebView 或发送 Cookie、认证头；不支持验证码、付费墙、强登录或必须执行 JavaScript 的页面。

Android 使用 VPN 时，HTTPS 域名可能解析为 `198.18.0.0/15` 的虚拟地址。只在系统确认本应用的当前网络为 VPN 且有匹配路由时使用该地址；切网或检查失败时不放行。Windows 明确选择本机代理时，此范围只用于识别虚拟解析，实际仅连接本机代理，交由代理解析域名。两者均不放行混入的内网、回环或链路本地地址。

遇到「未确认 VPN 接管虚拟地址」，在 VPN 应用的分应用代理中包含 Kazumi Enhanced，重新连接后重试；也可将站点的 DNS 模式切换到真实 IP（部分客户端称为 `redir-host`）。「没有启用的在线播放规则」是独立提示，不影响已启用的适配器。

详情及分页 URL 不直接交给系统浏览器。只有来自启用适配器、用户刚明确解析的 HTTPS 种子结果才允许下载种子文件；复用相同网络策略与大小限制，不支持手工输入的任意 HTTP 种子 URL。适配器磁链只传递有效的 `xt` 与可选显示名，不转发 tracker、web seed 或其他附带端点；种子内部元数据仍需由 BT 引擎验证。

离线测试与在线冒烟分别记录时间、阶段、结果和最近成功时间，不显示请求地址、查询字符串、原始错误或磁链。常见结果包括：网络不可达、超时、HTTP 状态异常、结构变动/选择器没有匹配、必填字段缺失、链接无效或目标不被允许。在线冒烟只请求结果列表及必要的一个详情页，不创建下载任务。
