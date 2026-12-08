# Provider：Anthropic Messages API

Provider 只支持 Anthropic Messages API（含 DeepSeek 的兼容端点）。它把统一请求翻译成一次 HTTP 流式调用，把 SSE 事件组装成统一事件，并把 HTTP 与协议失败翻译成 `Provider_Error`。它不重试，不决定取消，不做上下文管理。重试策略见 [errors-and-cancellation.md](errors-and-cancellation.md)，消息构造见 [context-management.md](context-management.md)。

参考规格：[refs/anthropic-messages-api.md](refs/anthropic-messages-api.md)。

## 接口

```odin
provider_stream :: proc(
	p:      ^Provider,
	req:    ^Chat_Message_Request,
	sink:   Stream_Sink,
	cancel: ^platform.Cancel_Token,
) -> Provider_Error
```

Odin 没有异步运行时。流式读取用阻塞 IO 加回调。

`sink` 是 `{user, on_event}`。`on_event` 接收 `Provider_Event` union：

- `Provider_Message_Start{model, message_id}`
- `Provider_Text_Delta{text}`
- `Provider_Reasoning_Delta{text}`
- `Provider_Tool_Start{index, id, name}`
- `Provider_Tool_Delta{index, args_delta}`
- `Provider_Tool_End{index}`
- `Provider_Message_End{message_id, stop_reason, usage, tool_calls, reasoning, reasoning_signature, text}`
- `Provider_Error_Event{err}`

`Provider_Error_Event` 只是即时通知。`provider_stream` 的返回值才是本次请求的最终结果。Loop 以返回值为准。

`Provider_Error` 包含 `kind`、`message`、`retryable`、`retry_after_ms`。`kind` 取 `auth`、`model_not_found`、`invalid_request`、`context_too_long`、`rate_limit`、`server_error`、`network`、`timeout`、`protocol`、`cancelled`、`internal` 或空。

## 请求

请求地址由 `base_url` 得到。先去掉尾部 `/`：

1. 已经以 `/messages` 结尾时直接使用。
2. 以 `/v1` 结尾时追加 `/messages`。
3. 其它情况追加 `/v1/messages`。

默认 `base_url` 是 `https://api.deepseek.com/anthropic`，因此默认地址是 `https://api.deepseek.com/anthropic/v1/messages`。

请求体字段：

| 字段 | 值 |
| --- | --- |
| `model` | 本次请求的模型 id |
| `system` | 投影里所有 `role=system` 消息按出现顺序用 `\n\n` 连接；没有时省略 |
| `messages` | system 之外的投影。至少一条 |
| `tools` | 生效工具定义，`{name, description, input_schema}`；没有工具时省略 |
| `tool_choice` | 有工具时为 `{"type":"auto"}`，否则省略 |
| `max_tokens` | 单次响应上限，含思考 token。默认 `65536` |
| `stream` | 固定 `true` |
| `output_config` | `{"effort":"<reasoning_effort>"}`；settings 缺省为 `max`，`none` 关闭思考，显式置空时不发送 |

`parallel_tool_calls`、`stream_options`、`reasoning_effort`、`thinking` 都不是 Messages API 的字段名。思考只由 `output_config.effort` 控制（`none` 关闭）；`thinking` 字段从不发送，思考块本身作为 assistant 内容的一部分回传。usage 总在 `message_delta` 里返回。

```json
{
  "model": "<model_id>",
  "system": "<system prompt>",
  "messages": [
    {"role": "user", "content": "..."},
    {"role": "assistant", "content": [
      {"type": "thinking", "thinking": "...", "signature": "<opaque>"},
      {"type": "text", "text": "..."},
      {"type": "tool_use", "id": "call_1", "name": "read_file",
       "input": {"file_path": "a.txt"}}
    ]},
    {"role": "user", "content": [
      {"type": "tool_result", "tool_use_id": "call_1", "content": "..."}
    ]}
  ],
  "tools": [
    {"name": "read_file", "description": "...",
     "input_schema": {"type": "object", "properties": {}, "required": []}}
  ],
  "tool_choice": {"type": "auto"},
  "max_tokens": 65536,
  "stream": true,
  "output_config": {"effort": "high"}
}
```

消息约定：

1. system prompt 放在顶层 `system`，消息列表里不能有 `role=system`。循环层仍按旧路径把 system 消息放在 `messages[0]`，由 provider 拆出去。
2. assistant 消息的 `content` 是内容块数组，顺序固定为 thinking、text、tool_use。没有文本时省略 text 块；没有推理时省略 thinking 块；没有内容块的消息整条不发送。
3. thinking 块带 `signature`。签名由 provider 从流里取出，随 `message_end.reasoning_signature` 落盘，恢复后原样回传。缺签名时服务端可能找不到思考内容并返回 400。
4. 每个 tool result 是 `tool_result` 块。同一个 assistant 消息的多个 tool result 合并进**同一条** user 消息，顺序与工具执行顺序一致，且排在该消息其它内容块之前。
5. `tool_use.input` 是 JSON 对象。统一消息里参数以 JSON 字符串保存，provider 在这里解析；解析失败按 `internal` 错误返回。
6. 工具定义来自注册表，省略 `type` 字段，参数用 `input_schema`。顺序与注册表声明顺序一致。
7. 没有工具时不发送 `tools` 与 `tool_choice`。
8. 工具结果带图片时，图片作为 `image` 块放进同一个 `tool_result` 的 `content` 数组，排在文本块之后。图片编码为 `{"type":"base64","media_type":"<mime>","data":"<base64>"}`，不带 data URL 前缀。不再拆一条合成 user 消息。

请求头固定为 `Content-Type: application/json`、`Accept: text/event-stream`、`User-Agent: ap/<VERSION>`、`x-api-key: <api_key>` 与 `anthropic-version: 2023-06-01`。API key 不写日志，不写 transcript。日志里的 `x-api-key` 与 `Authorization` 都替换为 `***`。

## SSE 读取

响应必须是 SSE。非 200 响应的正文只用于生成错误信息，不进入 SSE 解析。

HTTP 状态行与 `Retry-After` 由传输层解析，见下文「传输层」。`provider_stream` 只看两样东西：最终状态码，以及每段正文送达时的当前状态码。

正文回调：

- 状态为 200 时把字节送入 SSE 解析器。
- 状态不是 200 时缓存正文，上限约 1MB。
- 回调返回 false 表示放弃本次传输，用于 SSE 解析失败时立即中止。

SSE 解析规则：

1. 按 `\n` 切行，去掉行尾 `\r`。
2. 忽略空行与 `:` 开头的注释行。`event:` 行不参与分发：事件类型取自 JSON 的 `type`。
3. 只收集 `data:` 开头的行。冒号后的一个前导空格会去掉。多行 `data:` 用 `\n` 连接。
4. 有累积 `data` 的空行触发一次回调，把累积内容作为 JSON 文本交给组装器。
5. 数据恰好为 `[DONE]` 时结束流。Messages API 不发送它，这条规则只是为了容忍代理补发。
6. 单行上限 16MB，单事件上限 8MB。超过时返回协议错误。
7. 连接关闭时处理最后一行，并冲刷仍未派发的 `data`。
8. 跨 chunk 的字节保留在行缓冲里。被切断的多字节 UTF-8 字符不会丢失。
9. 没有出现 `message_stop` 的流按不完整处理，返回 `network`，`retryable=true`。

## 事件与 tool call 组装

组装器按 JSON 的 `type` 分发。`message_start` 必须最先出现。

- `message_start`：取 `message.id` 与 `message.model`，合并首个 `message.usage`，发出一次 `Provider_Message_Start`。`model` 缺失时用请求的模型 id。
- `content_block_start`：
  - `text`：`text` 非空时追加并发出 `Provider_Text_Delta`。
  - `thinking`：`thinking` 非空时追加并发出 `Provider_Reasoning_Delta`；`signature` 非空时追加到签名缓冲。
  - `tool_use`：按 `index` 建槽，记下 `id` 与 `name`，发出 `Provider_Tool_Start`。
  - 其它块（`server_tool_use` 等服务端工具块）忽略：ap 不请求服务端工具，也没有执行它们的能力。
- `content_block_delta`：按 `delta.type` 分发。
  - `text_delta`：追加到全文并发 `Provider_Text_Delta`。
  - `thinking_delta`：追加到推理并发 `Provider_Reasoning_Delta`。
  - `signature_delta`：追加到签名缓冲，不产生统一事件。
  - `input_json_delta`：按 `index` 找到槽，追加 `partial_json`；非空片段发 `Provider_Tool_Delta`。
  - `citations_delta`：忽略。
- `content_block_stop`：忽略。参数在 `message_stop` 时统一解析。
- `message_delta`：`delta.stop_reason` 取最后一个非空值；`usage` 是累计值，按字段覆盖前一次观测。
- `message_stop`：触发组装收尾。
- `ping` 与未知事件：忽略。
- `error`：直接终止本次流，映射见下文。

参数片段只追加，不即时解析。收到 `message_stop` 后调用一次组装收尾：

1. 没有发出过 `Provider_Message_Start` 时报协议错误 `empty response from provider`。
2. 没有 `stop_reason` 时报协议错误 `stream ended without stop_reason`。
3. `stop_reason` 无法归一化时报协议错误。
4. 槽按 `index` 升序排序。
5. 每个槽必须有非空 `id` 与 `name`。缺失时报协议错误。
6. 参数为空时按 `{}` 解析。JSON 解析失败时报协议错误。
7. 每个槽发一次 `Provider_Tool_End`。
8. `stop_reason` 不是 `tool_use` 却带 tool call，或 `tool_use` 却没有 tool call，都是协议错误。
9. 发出 `Provider_Message_End`，带上全文、推理、签名、usage 与组装好的 tool call。

tool call 的顺序按 `index` 升序，不按事件顺序或 map 遍历顺序。

## stop_reason 归一化

| 统一值 | Messages API `stop_reason` | 循环层处理 |
| --- | --- | --- |
| `stop` | `end_turn`、`stop_sequence` | 结束 turn |
| `stop` | `refusal` | 结束 turn，额外写 warning |
| `tool_use` | `tool_use` | 执行工具，进入下一个 step |
| `max_tokens` | `max_tokens` | 结束 turn，`stop_reason=max_tokens` |

缺失或未知的 `stop_reason` 是协议错误，`retryable=false`。

## usage

| 统一字段 | Messages API 字段 |
| --- | --- |
| `input_tokens` | `input_tokens + cache_read_input_tokens + cache_creation_input_tokens` |
| `output_tokens` | `output_tokens` |
| `cached_tokens` | `cache_read_input_tokens` |
| `reasoning_tokens` | `output_tokens_details.thinking_tokens` |
| `total_tokens` | 上面算出的输入总量加 `output_tokens` |

Messages API 的 `input_tokens` 只算未命中缓存的输入；统一 `Usage` 的契约是「`input_tokens` 已包含 `cached_tokens`」，校准依赖这一点，所以这里求和。`message_start` 与 `message_delta` 都可能带 usage，后者是累计值；字段逐个覆盖，缺失字段保留上一次观测。没有 usage 的响应写全 `null`，不写 0。

## 错误映射

HTTP 错误正文按 `{"type":"error","error":{"type","message"}}` 解析。`message` 缺失时用去掉首尾空白的正文。正文为空时写 `HTTP <status>`。消息截断到 2000 字节。

| 情况 | kind | retryable |
| --- | --- | --- |
| 401、403 | `auth` | false |
| 404 | `model_not_found` | false |
| 413 | `context_too_long` | false |
| 408、504 | `timeout` | true |
| 429 | `rate_limit` | true |
| 400、422，message 匹配上下文超限 | `context_too_long` | false |
| 400、422，其它 | `invalid_request` | false |
| 500 及以上（含 503 `overloaded_error`） | `server_error` | true |
| 其它 4xx | `invalid_request` | false |
| 其它非 200 | `server_error` | true |
| 传输层连接失败、写失败等 | `network` | true |
| 传输层总超时、低速超时 | `timeout` | true |
| 首字节超过 120s | `timeout` | true |
| 传输层无法发起请求（初始化、句柄、header 分配） | `internal` | false |
| SSE 解析失败、行超长、参数 JSON 非法、结构非法 | `protocol` | false |
| 用户取消 | `cancelled` | false |
| 流在 `message_stop` 前结束 | `network` | true |

上下文超限的匹配不区分大小写，检查 `context_length_exceeded`、`context_too_long`、`maximum context length`、`context length exceeded`、`too many tokens`。

`context_too_long` 不重试。Loop 第一次收到它时收紧预算重算并重发同一个 step；第二次仍收到就交由上下文管理流程处理（交接或现行退出路径）。引擎不在 provider 层做这些决策，这里只负责如实分类。纠正顺序见 [errors-and-cancellation.md](errors-and-cancellation.md)。

### 流内 error 事件

流内 `error` 没有 HTTP 状态码，按 `error.type` 分类：`invalid_request_error` 落到 `invalid_request`（message 匹配上下文超限时为 `context_too_long`），`authentication_error` 与 `permission_error` 落到 `auth`，`not_found_error` 落到 `model_not_found`，`request_too_large` 落到 `context_too_long`，`rate_limit_error` 落到 `rate_limit`，`timeout_error` 落到 `timeout`，`overloaded_error` 与 `api_error` 落到 `server_error`。

流内错误一律 `retryable=false`：此时可能已经发出部分内容，重试会重复输出。流内错误没有 `Retry-After`。

HTTP 头的 `Retry-After` 写入 `retry_after_ms`。循环层决定是否使用，见 [errors-and-cancellation.md](errors-and-cancellation.md)。

### usage 的用途

`usage.input_tokens` 除了展示与累加，还用于校准本地估算：transcript 只追加，所以上一次请求的 messages 是下一次请求 messages 的严格前缀，`input_tokens` 因此是一段真实测量的前缀长度。校准规则见 [context-management.md](context-management.md)。`cached_tokens` 按「已含在 `input_tokens` 内」处理，校准只取 `input_tokens`。

## 传输层

`provider_stream` 不直接操作 curl。传输层是 `ap-core/platform/http.odin` 的 `platform.http_stream`：它接收地址、header 行、请求体和超时，返回状态码、`Retry-After` 与失败分类，正文按块回调给调用方。SSE、错误正文缓存与 `Provider_Error` 归一都留在 engine。

调用契约：

- 正文与 header 回调拿到的状态码是已经解析出的值；还没读到状态行时为 0。
- header 回调可选，状态行与每个 header 行各触发一次，行内容已去掉换行；传输层自己只用它解析状态码与 `Retry-After`。
- 回调返回 false 立即中止传输，已收到的字节由调用方处理。
- 取消标志在 curl 进度回调里轮询，命中后中止请求。

`provider_stream` 在 debug 级别把接口详情写进诊断日志：请求地址、完整请求 header（鉴权 header 替换为 `***`）、请求体、响应 header，以及响应正文（SSE 原始字节或错误正文）。正文只在 debug 开启时累积，单次请求上限 1MiB，超出部分丢弃并标注 `truncated=true`。

HTTP 与 TLS 统一走 `vendor:curl`。Windows 链接 Odin 随附的静态 libcurl。Linux 与 macOS 链接系统 libcurl，需要开发包。

| 选项 | 值或用途 |
| --- | --- |
| `CURLOPT_URL` | 拼好的 `/v1/messages` 地址 |
| `CURLOPT_POST`、`POSTFIELDS`、`POSTFIELDSIZE` | JSON 请求体 |
| `CURLOPT_HTTPHEADER` | 鉴权、内容类型、SSE 接受头、`anthropic-version` |
| `CURLOPT_WRITEFUNCTION` | 接收 SSE 或错误正文 |
| `CURLOPT_HEADERFUNCTION` | 解析状态码与 `Retry-After` |
| `CURLOPT_XFERINFOFUNCTION` | 轮询取消与首字节超时 |
| `CURLOPT_NOSIGNAL` | 禁止 libcurl 安装信号处理器 |
| `CURLOPT_NOPROGRESS` | `0`，否则 libcurl 不调用 `XFERINFOFUNCTION` |
| `CURLOPT_ACCEPT_ENCODING` | `identity`，避免 SSE 被压缩缓冲 |
| `CURLOPT_HTTP_VERSION` | 固定 HTTP/1.1 |
| `CURLOPT_CONNECTTIMEOUT_MS` | 30000 |
| `CURLOPT_TIMEOUT_MS` | `llm_timeout_ms` |
| `CURLOPT_LOW_SPEED_LIMIT` | 1 字节 |
| `CURLOPT_LOW_SPEED_TIME` | 120 秒 |

进度回调在取消标志置位时返回非 0，中止请求。没有收到任何正文且超过 120 秒时也中止，归类为 `timeout`（首字节超时）。`NOPROGRESS` 保持默认值时进度回调不会被调用，取消与首字节超时都会失效。

libcurl 的全局初始化不是线程安全的。首次调用用互斥锁串行完成初始化。

## 非目标

- 不重试，不退避。循环层负责。
- 不支持 OpenAI Chat Completions。
- 不支持非流式 JSON 响应。
- 不计算 token 或运行 tokenizer。
- 不发送用户输入的多模态内容；只发送 `read_file` 产生的工具图片附件。
- 不请求服务端工具（网页搜索、读链接），也不处理它们的块。
- 不支持 prompt cache 的显式标记。
- 不发送 `title`、`metadata`、`safety_check` 等扩展字段。

## 相关文档

- [errors-and-cancellation.md](errors-and-cancellation.md)：重试、取消与超时
- [context-management.md](context-management.md)：messages 与工具段的来源
- [react-loop-and-session.md](react-loop-and-session.md)：事件与 usage 的落盘
- [cli-and-config.md](cli-and-config.md)：`settings.json(c)` 中的 provider 字段
