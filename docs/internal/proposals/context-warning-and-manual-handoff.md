# 提案：context_warning 与手动交接

状态：已实现。取代 [context-budget-and-handoff.md](context-budget-and-handoff.md) 中的自动交接部分；token 预算与工具结果省略不变。

## 决策

引擎不再决定是否交接。它只在上下文达到告警水位时写一条 `context_warning`，然后照常发请求。交接是用户显式执行的 `--handoff`。

理由：

- 「什么时候交接」是产品策略，不是 agent loop 的机制。CLI、TUI、Web 或第二个宿主可以有自己的策略。
- 自动交接会在用户不知情时创建新 session，改变 transcript 的归属。手动交接让用户自己决定。
- 交接文本的生成仍需 engine 的投影、冻结 prompt 与 blob 写入，所以 `session_handoff` 留在 `ap-core`；移除的只是自动触发。

## 告警

- 阈值：`estimated * 100 >= target * CONTEXT_WARNING_PERCENT`，`CONTEXT_WARNING_PERCENT = 90`，与工具结果省略共用。
- 每个 turn 最多写一条。进入 turn 时清零，首次越过阈值时追加，之后不重复。
- 告警是持久事件 `context_warning`，不是 `error`，不改变 `stop_reason`，投影时忽略。
- 写失败只记日志，不挡住主请求。

字段：

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `turn` | int | 当前 turn |
| `step` | int | 首次越过水位的 step |
| `estimated_tokens` | int | 校准后的估算值 |
| `limit_tokens` | int | 本 step 的 `target` |
| `percent` | int | `estimated_tokens * 100 / limit_tokens` |

## 引擎行为

- 预算耗尽不再停止 turn，也不再生成交接；写告警后继续发请求。
- provider 返回 `context_too_long`：第一次收紧预算重发同一个 step，第二次写 `error` 与 `turn_end(context_too_long)`，退出 3。
- `--no-handoff`、`auto_handoff`、`HANDOFF_TRIGGER_PERCENT` 以及自动交接的两个 `handoff.reason` 删除。
- `session_handoff`、`handoff_max_tokens`、`handoff` 事件保留，服务显式 `--handoff`。

## 下游

- CLI：在 `text` 模式下把 `context_warning` 渲染成一行提示；`stream-json` 原样转发事件。
- TUI：渲染一行 dim 提示。
- Web：落成 warning notice，并保留现有「交接」按钮。
- 是否调用 `session_handoff` 完全由用户操作决定。

## 兼容性

- 新增事件类型是加性的，不升 `SCHEMA_VERSION`。旧读取方按 `event_type_known` 跳过。
- 旧 transcript 中 `turn_end.stop_reason = "handoff"` 与 `handoff.reason` 的 `budget_exhausted` / `context_too_long` 仍然可读；读取方按普通结束或字符串处理。
- `--no-handoff` 删除后成为未知参数，退出 2。

## 被否决的方案

- **宿主回调 `should_handoff`**：能保留事件顺序，但引擎仍在流程中间替宿主做决定，且要新增注入点。
- **引擎停在决策点，由宿主决定后继续**：需要拆开 `turn_run` 的原子性，还要新增 finalize 与事件追加 API；收益不抵复杂度。
- **只暴露 usage**：provider 的 `usage` 不是下一次请求的估算依据；触发依赖 `context_build_budgeted` 的投影结果。
