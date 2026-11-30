# 桥 HTTP 契约：错误与能力协商

桥继续使用 `/dsh-go/v1`。认证通过后，`GET /dsh-go/v1/capabilities` 返回协议主版本、桥实现版本和已实现的路由家族；`HEAD` 返回相同响应元数据而不带正文。客户端按 `v` 比较可解析的协议；`bridge` 只供诊断，不能按它推断权限或资源是否存在。

## 响应

```json
{
  "v": 1,
  "bridge": "0.4.0",
  "capabilities": [
    "inventory", "occupancy", "native-ui", "native-stream",
    "native-media", "native-files", "plugin-config", "session-deletion",
    "companion", "companion-prompt-context", "companion-recall", "companion-signals"
  ]
}
```

`bridge` 由桥的 package.json 提供，示例值不是兼容门槛。能力列表为当前实现的固定声明；新增名字可以被旧客户端忽略，已有名字不改变含义。缺少协议响应与 `capabilities: []` 不同：前者是旧桥或无法协商，后者明确没有宣告能力。

| 能力 | 已实现的路由家族 |
|---|---|
| `inventory` | GET/HEAD `/inventory` |
| `occupancy` | POST `/occupancy` |
| `native-ui` | `/contributions`、`/views/...`、`/invoke`、`/assets/...` |
| `native-stream` | WS `/stream`；仍需当前连接 hello/welcome 协商 |
| `native-media` | `/media/...`；仍需有效媒体 lease |
| `native-files` | `/files/{request}/upload`、`/complete`；仍需当前文件选择请求 |
| `plugin-config` | `/plugin-config`、`/plugin-config/{entryId}` |
| `session-deletion` | `/sessions/deletion`、`/sessions/delete` |
| `companion` | companion 状态、events、memories、context、export |
| `companion-prompt-context` | `/companion/prompt-context` |
| `companion-recall` | `/companion/recall` 及 bind/revoke/bindings |
| `companion-signals` | `/companion/signals`、`/companion/signals/stream` |
| `agent-conversations` | `GET /agent-conversations/catalog`、`GET/POST /agent-conversations`、`GET /agent-conversations/transcript`、`GET/POST /agent-conversations/settings`、`POST /agent-conversations/cli` |
| `agent-conversation-management` | `GET /agent-conversations?archived=true`、`POST /agent-conversations` 的 `op=update` |

### Agent 对话

这组路由沿用 Connection 的认证和 Host/Origin 检查。成功响应均含 `version: 1`。主机具备会话控制器、配置目录和 SQLite 时公布该能力。

主机可将 `DSH_GO_AGENT_PROFILES` 指向本机 JSON 文件的绝对路径。顶层 `agents` 可包含 `claude`、`codex`、`antigravity`。每项用 `models` 列出该 CLI 能使用的模型标识，用 `model` 指定新对话的默认值。可选的 `env` 只传给对应的 CLI，并决定从哪个原生配置目录读取历史。DSH 自身沿用引擎的模型目录。如果接入 Magpie，在对应 CLI 的主机配置里填写本地网关地址和所用协议，再将网关实际提供的模型标识填入 `models`。手机客户端只接收可显示的模型和主题字段。

| 请求 | 参数与结果 |
|---|---|
| `GET /agent-conversations/catalog` | `agents` 每项含 `id, models, chat, cli`，可选 `model, theme, installed, enabled, binary, permissionModes, commandPreviews, cliManagement`。`cliManagement` 含 `managed, actions` 和可选 `version`。DSH 使用普通聊天会话。 |
| `GET/POST /agent-conversations/settings` | 读取或保存当前主机配置下的厂商偏好。POST 发送 `{defaultAgentId, defaultSurface, vendors}`，厂商条目含 `enabled, surface, permissionMode`。两种请求都返回 `{version: 1, settings}`。 |
| `POST /agent-conversations/cli` | JSON `{agent, action}`，操作为 `install`、`update` 或 `uninstall`。安装来源由主机固定。仅管理当前 DSH 主机配置目录里的应用安装副本。成功返回 `{version: 1, agent, installed, cliManagement}`。CLI 有运行中的受管终端或正在变更时返回 `agent-cli-busy`，主机或当前安装来源不支持该操作时返回 `agent-cli-action-unavailable`。 |
| `GET /agent-conversations` | 默认 `scope=workspace`，按 `cwd` 精确匹配。省略目录时使用主机进程目录。`scope=all` 读取全部工作区。可传 `agent, query, cursor`，返回 `conversations, nextCursor`。默认只返回未归档对话，置顶项排在前面，同组按 `updatedAt` 倒序、`id` 升序。`archived=true` 只返回已归档的外部对话，响应带 `archived: true`。查询匹配主机返回的标题、消息预览、Agent 或工作目录。保持筛选条件，原样传回游标；末页游标为 null。 |
| `POST /agent-conversations` | JSON 创建请求含 `op=create, requestId, agent`，可传 `cwd, workspaceId, model, surface, prompt, permissionMode`，省略权限模式时使用厂商偏好。恢复请求含 `op=resume, requestId, id`，可传 `surface`，沿用已绑定对话的权限模式。默认 surface 为 `chat`，返回 `conversation`。同一请求重放沿用首次分配，更改内容须使用新的 requestId。请求体上限为 256 KiB。 |
| `POST /agent-conversations`，`op=update` | JSON 含 `requestId, id` 和 `title, pinned, archived` 中至少一项，省略的字段保留原值。标题去掉两端空白后须为 1–80 个 Unicode 字素簇的单行文字。两个标记为布尔值，`archived: false` 恢复对话。返回 `{version: 1, conversation}`，其中 `id` 为主机当前的规范 ID。同一 `requestId` 重放返回当前对话；更改字段或 ID 返回 409 `request-conflict`。该操作用于外部对话，DSH 会话继续使用原生 API。 |
| `GET /agent-conversations/transcript?id=…` | 返回 `items`，沿用协作成员消息的 `id, kind, title, text` 格式。独立会话从其绑定定位原生记录，协作子任务使用所属 Lead 的任务记录。 |

每条对话含不透明 `id`、`agent, title, cwd, status, updatedAt, canResume, pinned, archived`。`updatedAt` 是 UTC ISO 时间。可选字段有 `customTitle, model, theme, nativeId, ownerSessionId, terminalId, leadId, taskId, lastMessage`。`customTitle` 只在用户明确重命名后返回，此时也是搜索使用的 `title`。桥在配置目录中保存用户标题、标记、分配信息及请求摘要。提示原文只交给对应引擎或 CLI。

主机按厂商、原生记录 ID、工作目录和厂商配置身份关联发现的历史、独立终端绑定与协作任务。确认两个旧 ID 属于同一对话后，最早分配的 ID 用于列表和更新结果，其余 ID 仍可用于访问相同对话。若两个 ID 各自已有编辑，按字段保留最后一次提交。

客户端用返回的 `ownerSessionId` 和 `terminalId` 附着现存 PTY。关联任务尚未结算、关联终端仍活动或无法确认已停止时，归档返回 409 `conversation-active`。停止相关工作后可重试同一请求。若历史条目归档后才确认它关联的终端仍在运行，主机会继续显示该活动对话并允许附着现存 PTY，工作停止后归档生效。已归档对话仍可读消息，启动终端前须先取消归档，否则返回 409 `conversation-archived`。原生身份尚未确认且终端已退出时，恢复终端返回 409 `resume-unavailable`。

客户端通过 `readDshGoBridgeCapabilities()` 检查 `agent-conversation-management`。只公布 `agent-conversations` 的旧主机仍提供普通历史和原有对话操作，缺省的 `pinned`、`archived` 均按 `false` 读，`customTitle` 缺省为空。SDK 检查归档列表响应的 `archived: true`，避免把忽略新筛选条件的旧主机响应当作归档结果。

### 协作结果与工作树清理

主机会把外部任务结果写入 Lead 的对话。用户角色事件的来源为 `source.kind = 'dsh-go-collaboration'`，来源还包含 `form, leadId, taskId, agent, status, summary`。客户端可据此显示任务卡片和原始输出。

`GET /collaboration/workers` 返回 `{version: 1, agents}`，列出当前主机可分派任务的工作者 ID。设置页可以直接刷新此清单，无需打开 Lead 的协作板。旧主机缺少此路由时，客户端将覆盖范围显示为未知。

`GET /collaboration/cleanup?leadId=…` 返回该 Lead 的工作树清理预览。`POST /collaboration/cleanup` 接收 `{leadId, requestId, taskIds}`。执行时主机复查选中的任务及工作树，逐项返回 `removed` 或 `skipped` 与原因。任务和原生对话历史可继续读取。

能力只说明协议代码存在。删除前必须重新读取 `/sessions/deletion` 并取得 `supported: true`；回忆、signals、媒体与文件继续检查其既有运行状态、用户同意、归属和当前代次。固定列表既不授权删除，也不表示已经启用任何插件。GET 与 HEAD 都走已有 Connection 认证和 Host/Origin 守卫，响应 `Cache-Control: no-store`；其他方法是 405 `method-not-allowed`。

## 错误形状

桥业务错误使用 `{error:{code,message}}`。已有 `v` 保留；plugin-config 的安全字段路径是 `error.path`。原稳定错误码、HTTP 状态以及 session、companion 的命名空间不改。桥总兜底的未知路由是 404 `route-not-found`；路由内资源缺失继续用原来的 `not-found`、`entry-unavailable` 等码。

客户端先读嵌套 `error`，再兼容旧平铺 `{code,message}`。文本或 HTML 仍映射到 `dsh-go/http-<status>`，不直接把 HTML 当作显示消息。

通用认证拒绝保留原传输形状。上游 webserver 可在桥之前拒绝，`zzzz-plugin-config-readability.diff` 仍可回答旧平铺的 `host-unavailable` 503；桥自身的 unavailable 响应为嵌套形式。不能把“业务错误统一”解读为反向代理或上游守卫的每个响应都必定具有 `error`。

## 客户端入口与 404

`DshGoApi.readDshGoBridgeCapabilities()` 返回 `DshGoBridgeCapabilities?`。只有无机器码或 `route-not-found` 的 404 返回 null（旧桥/未协商）。非 404、其他机器码、错误 JSON/字段、未知协议主版本都抛出，不缓存成“不支持”。未知整数主版本产生 `dsh-go/unsupported-version`；缺少或不合法的 `v` 是协议错误。未知能力名允许保留，调用方只识别自己使用的名字。

`readDshGoContributions` 的成功 200 校验显式 `v:1`；`previous` 应来自同一桥、同一组 caps 的先前成功读取，304 直接返回该对象，不重复检查已经解析过的主版本。成功不先发能力查询，桥实现版本较高或较低也不改变 v1 的解析。

| contributions 结果 | 行为 |
|---|---|
| 200，`v:1` | 正常返回，无额外协商 |
| 304，已有先前成功读取的 previous | 返回同一 previous 对象，无额外协商 |
| 404，嵌套或平铺的资源码 | 原码抛出，无额外协商 |
| 404，`route-not-found` | 返回 null，无额外协商 |
| 404，无码；能力响应 v1 包含 native-ui | 抛原 HTTP 404，不隐藏实现不一致 |
| 404，无码；能力响应 v1 不含 native-ui | 返回 null，明确未宣告 |
| 404，无码；协商端点也无路由 | 返回 null，保持旧桥降级，含义仍是未协商 |
| 协商中 401/403/5xx、其他结构化404、网络异常、未知主版本 | 实际错误向上传播 |

`ClientInventoryApi.readBridgeInventory()` 对 404 使用同样的顺序，检查的能力名为 `inventory`：先读嵌套错误，再兼容平铺错误；资源码抛为 `client-inventory/<code>`，保留消息、path 和 status；`route-not-found` 直接返回 null；只有无码404才调用上述协商入口。协商明确有 inventory 时抛 `client-inventory/http-404`，无此能力或旧桥未协商时才返回 null。协商自身的错误保持 `dsh-go/...` 或协议/传输异常，不改写成 inventory 不支持。

inventory 成功仍只发一个请求，成功模型保持原有读取方式；其非404 HTTP错误仍是 `client-inventory/http-<status>`。`readClientInventory()` 是尽力聚合接口，boot 与 bridge 这两个可选部分失败时仍降低 tier；它没有把失败保存成“桥不支持”。需要区分资源错误的调用方使用 `readBridgeInventory()`。

占位表的 `bootRev` 是上报页面的 graph，`currentRev` 是桥读取 inventory 时的 graph。合法的插件变更或仍打开的旧页面可以使两者不同；桥保留旧表，同时返回 `occupancy.stale: true`。Dart 的 `BridgeInventory.occupancyStale` 保留该信号；聚合时即使独立的 `GET /` 失败、尚未完成或取得的仍是旧 graph，也不能把它改判为新鲜表。`stale: false` 不覆盖客户端已有的缺表、缺 `bootRev` 或与页面版本不同的判断；旧桥缺省该字段时沿用这些旧判据。该标记只描述这次桥响应的快照，不保证两次 HTTP 读取原子一致，也不增加协商或重试请求。

每次需要探测时重新读取，没有进程级缓存或第二套连接状态机。`timeout` 是每个 HTTP 请求的超时，不是整个方法的共享预算；无码404时最多再做一次能力请求，网络等待最坏接近两倍 `timeout`（默认约16秒）。成功、资源错误与明确路由缺失不增加请求。显式 `route-not-found` 是当前请求的直接路由缺失证据，当前 API 不接收调用方缓存的协商对象。持有其他代次声明的调用方不应据旧声明覆盖当前结果。

## 新旧双向兼容

| 组合 | 行为 |
|---|---|
| 支持嵌套和平铺错误的旧客户端 + 新桥 | 成功体与既有路由保持兼容；新增协商端点不影响旧调用 |
| 新客户端 + 未实现协商端点的 v1 桥 | contributions 的 v1 成功照常；协商端点旧404返回 null；旧平铺错误仍可读取 |
| 新 App + 新桥 | v决定可解析性，列表决定实现是否宣告；资源404不再泛化成旧桥 |
| 新 App + 无桥 Host | 业务端点与协商端点均旧式404时仍可降级；认证/服务器错误不会误报无桥 |
| 新 App + 未支持的主版本 | 抛 `dsh-go/unsupported-version`，不套用v1默认值 |
| 非 HTTP carrier | 原生 API 沿用 `dsh-go/unsupported`，inventory 沿用 `client-inventory/unsupported`；不创建旁路连接 |

contributions 的 HTTP 成功体必须显式携带 `v`；缺少或不合法的值是协议错误。`DshGoContributions.fromJson` 是宽松模型读取器，缺省值不改变 HTTP 合同。plugin-config 客户端先读嵌套 `error`，再兼容平铺字段；服务端无需重复输出平铺别名。

## 缓存与契约验证

协商入口不缓存结果。调用方若缓存协商对象，必须按当前 Host/mux generation 管理失效；不得永久缓存 null，也不得把旧代次的声明用于新连接。

`bridge-http-errors.test.mjs` 使用 loopback HTTP 与模拟 Cordis/Connection，验证能力列表、GET/HEAD 元数据一致、HEAD 无正文、动态权限接口独立以及401/403/503入口。`route-guard.mjs`、`native-bridge.mjs` 覆盖实际 Host 路由契约。Dart fake Host 覆盖旧桥、空能力列表、未知能力、资源404、协商失败、主版本检查和成功读取的请求次数。
