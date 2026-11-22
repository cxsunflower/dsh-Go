# 独立 Agent 终端所有者

独立 CLI 对话通过 `sessionController.create` 创建保留前缀 `dsh-go-agent-owner-` 的引擎会话。桥保存该会话的创建时间、工作目录和终端分配，将其用于精确的 `terminal/attach`。会话按目录创建，用户工作区的会话成员列表只收录显式附加的普通对话。

`agent-conversation-owners.diff` 修改钉版 `dsh-api-session-controller`。会话列表和搜索跳过所有者，控制流的基线和增量同样跳过它，主机广播过滤该身份的添加、移除、状态、错误与活动。按已知 ID 解析引擎 Agent 的路径保持可用。安卓和鸿蒙共享这部分补丁。

在应用过目标补丁集的引擎前缀上设置 `DSH_PREFIX`，运行 `node --test runtime/tests/agent-conversation-owners.test.mjs`。测试以临时配置启动真实 Web 主机，同时创建普通 DSH 对话与保留会话，核对旧版 RPC 列表、添加事件、控制流基线和按 ID 解析的结果。
