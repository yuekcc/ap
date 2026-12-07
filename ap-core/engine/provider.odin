package engine

import "../platform"

import "base:runtime"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"

Stop_Reason :: enum {
	Stop,
	Tool_Use,
	Max_Tokens,
}

stop_reason_string :: proc(reason: Stop_Reason) -> string {
	switch reason {
	case .Stop:
		return STOP_REASON_STOP
	case .Tool_Use:
		return STOP_REASON_TOOL_USE
	case .Max_Tokens:
		return STOP_REASON_MAX_TOKENS
	}
	return STOP_REASON_STOP
}

Provider_Error_Kind :: enum {
	None,
	Auth,
	Model_Not_Found,
	Invalid_Request,
	Context_Too_Long,
	Rate_Limit,
	Server_Error,
	Network,
	Timeout,
	Protocol,
	Cancelled,
	Internal,
}

Provider_Error :: struct {
	kind:           Provider_Error_Kind,
	message:        string,
	retryable:      bool,
	retry_after_ms: Maybe(int),
}

provider_error_none :: proc() -> Provider_Error {
	return {kind = .None}
}

provider_error_kind_string :: proc(kind: Provider_Error_Kind) -> string {
	switch kind {
	case .None:
		return ""
	case .Auth:
		return "auth"
	case .Model_Not_Found:
		return "model_not_found"
	case .Invalid_Request:
		return "invalid_request"
	case .Context_Too_Long:
		return "context_too_long"
	case .Rate_Limit:
		return "rate_limit"
	case .Server_Error:
		return "server_error"
	case .Network:
		return "network"
	case .Timeout:
		return "timeout"
	case .Protocol:
		return "protocol"
	case .Cancelled:
		return "cancelled"
	case .Internal:
		return "internal"
	}
	return ""
}

Assembled_Tool_Call :: struct {
	id:    string,
	name:  string,
	input: json.Value,
}

Provider_Message_Start :: struct {
	model:      string,
	message_id: string,
}

Provider_Text_Delta :: struct {
	text: string,
}

Provider_Reasoning_Delta :: struct {
	text: string,
}

Provider_Tool_Start :: struct {
	index: int,
	id:    string,
	name:  string,
}

Provider_Tool_Delta :: struct {
	index:      int,
	args_delta: string,
}

Provider_Tool_End :: struct {
	index: int,
}

Provider_Message_End :: struct {
	message_id:  string,
	stop_reason: Stop_Reason,
	usage:       Usage,
	tool_calls:  []Assembled_Tool_Call,
	reasoning:   string,
	text:        string,
}

Provider_Error_Event :: struct {
	err: Provider_Error,
}

Provider_Event :: union {
	Provider_Message_Start,
	Provider_Text_Delta,
	Provider_Reasoning_Delta,
	Provider_Tool_Start,
	Provider_Tool_Delta,
	Provider_Tool_End,
	Provider_Message_End,
	Provider_Error_Event,
}

Stream_Sink :: struct {
	user:     rawptr,
	on_event: proc(user: rawptr, event: Provider_Event),
}

emit_provider_event :: proc(sink: Stream_Sink, event: Provider_Event) {
	if sink.on_event != nil {
		sink.on_event(sink.user, event)
	}
}

Chat_Message_Request :: struct {
	model:                string,
	messages:             []Chat_Message,
	tools:                []Tool_Def,
	max_tokens:           int,
	include_usage:        bool,
	reasoning_effort:     string,
	thinking_enabled:     Maybe(bool),
}

Chat_Stream_Options :: struct {
	include_usage: bool,
}

// Chat_Thinking 是 thinking 字段的线格式；type 取 "enabled" 或 "disabled"。
Chat_Thinking :: struct {
	type: string `json:"type"`,
}

// Chat_Wire_Message 是实际发给 provider 的消息。content 用 json.Value 承载，
// 因为带图片的工具结果会展开成 text + image_url 的 content 数组。
Chat_Wire_Message :: struct {
	role:              string `json:"role"`,
	content:           json.Value `json:"content"`,
	reasoning_content: Maybe(string) `json:"reasoning_content,omitempty"`,
	tool_calls:        []Chat_Tool_Call `json:"tool_calls,omitempty"`,
	tool_call_id:      Maybe(string) `json:"tool_call_id,omitempty"`,
}

Chat_Request_Body :: struct {
	model:               string `json:"model"`,
	messages:            []Chat_Wire_Message `json:"messages"`,
	tools:               []Tool_Def `json:"tools,omitempty"`,
	tool_choice:         Maybe(string) `json:"tool_choice,omitempty"`,
	parallel_tool_calls: bool `json:"parallel_tool_calls"`,
	max_tokens:          int `json:"max_tokens"`,
	stream:              bool `json:"stream"`,
	stream_options:      Maybe(Chat_Stream_Options) `json:"stream_options,omitempty"`,
	reasoning_effort:    Maybe(string) `json:"reasoning_effort,omitempty"`,
	thinking:            Maybe(Chat_Thinking) `json:"thinking,omitempty"`,
}

chat_message_content :: proc(content: Maybe(string)) -> json.Value {
	if text, ok := content.?; ok {
		return json.Value(json.String(text))
	}
	return json.Null(nil)
}

// 以下三个构造器把动态字符串的所有权交给 JSON 树；destroy_value 会释放
// 全部 key 与 value，因此这里必须 clone 字面量、直接接管动态文本。
chat_text_part :: proc(text: string, allocator: runtime.Allocator) -> json.Value {
	obj := make(json.Object, 2, allocator)
	obj[strings.clone("type", allocator)] = json.Value(json.String(strings.clone("text", allocator)))
	obj[strings.clone("text", allocator)] = json.Value(json.String(text))
	return json.Value(obj)
}

chat_image_part :: proc(image: Chat_Image, allocator: runtime.Allocator) -> json.Value {
	url := chat_image_data_url(image, allocator)
	image_url := make(json.Object, 1, allocator)
	image_url[strings.clone("url", allocator)] = json.Value(json.String(url))
	obj := make(json.Object, 2, allocator)
	obj[strings.clone("type", allocator)] = json.Value(json.String(strings.clone("image_url", allocator)))
	obj[strings.clone("image_url", allocator)] = json.Value(image_url)
	return json.Value(obj)
}

chat_image_data_url :: proc(image: Chat_Image, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "data:")
	strings.write_string(&b, image.mime_type)
	strings.write_string(&b, ";base64,")
	encoded, _ := base64.encode(image.data, allocator = allocator)
	strings.write_string(&b, encoded)
	delete(encoded, allocator)
	return strings.to_string(b)
}

chat_images_content :: proc(images: []Chat_Image, allocator: runtime.Allocator) -> json.Value {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "Images returned by the tool:")
	for image in images {
		strings.write_byte(&b, '\n')
		fmt.sbprintf(&b, "- %s (%s)", image.name, image.mime_type)
	}
	parts := make(json.Array, 0, len(images) + 1, allocator)
	append(&parts, chat_text_part(strings.to_string(b), allocator))
	for image in images {
		append(&parts, chat_image_part(image, allocator))
	}
	return json.Value(parts)
}

build_chat_request_body :: proc(req: Chat_Message_Request) -> ([]byte, Error) {
	wire_messages := make([dynamic]Chat_Wire_Message, 0, len(req.messages))
	owned_contents := make([dynamic]json.Value, 0, len(req.messages))
	defer {
		for value in owned_contents {
			json.destroy_value(value)
		}
		delete(owned_contents)
		delete(wire_messages)
	}
	for msg in req.messages {
		if len(msg.images) == 0 {
			append(
				&wire_messages,
				Chat_Wire_Message {
					role = msg.role,
					content = chat_message_content(msg.content),
					reasoning_content = msg.reasoning_content,
					tool_calls = msg.tool_calls,
					tool_call_id = msg.tool_call_id,
				},
			)
			continue
		}
		// role=tool 的 content 在 OpenAI 兼容接口里通常是纯文本。图片拆成紧随
		// 其后的 user 消息，所有支持视觉输入的兼容模型都能吃到。
		content := chat_message_content(msg.content)
		if content == nil {
			content = json.Value(json.String(""))
		}
		append(
			&wire_messages,
			Chat_Wire_Message {
				role = msg.role,
				content = content,
				reasoning_content = msg.reasoning_content,
				tool_calls = msg.tool_calls,
				tool_call_id = msg.tool_call_id,
			},
		)
		image_content := chat_images_content(msg.images, context.allocator)
		append(&owned_contents, image_content)
		append(&wire_messages, Chat_Wire_Message{role = ROLE_USER, content = image_content})
	}
	body := Chat_Request_Body {
		model = req.model,
		messages = wire_messages[:],
		tools = req.tools,
		parallel_tool_calls = false,
		max_tokens = req.max_tokens,
		stream = true,
	}
	if len(req.tools) > 0 {
		body.tool_choice = "auto"
	}
	if req.include_usage {
		body.stream_options = Chat_Stream_Options{include_usage = true}
	}
	if len(req.reasoning_effort) > 0 {
		body.reasoning_effort = req.reasoning_effort
	}
	if enabled, ok := req.thinking_enabled.?; ok {
		body.thinking = Chat_Thinking{type = enabled ? "enabled" : "disabled"}
	}
	data, jerr := platform.json_marshal_utf8(body)
	if jerr != nil {
		return nil, make_error(.Internal, "cannot serialize chat request: %v", jerr)
	}
	return data, ok_error()
}

build_chat_endpoint :: proc(base_url: string) -> string {
	base := strings.trim_right(base_url, "/")
	if strings.has_suffix(base, "/chat/completions") {
		return base
	}
	return fmt.tprintf("%s/chat/completions", base)
}

Chat_Chunk :: struct {
	id:      string,
	model:   string,
	choices: []Chat_Choice,
	usage:   Maybe(Chat_Usage),
	error:   Maybe(Api_Error_Info),
}

Chat_Choice :: struct {
	index:         int,
	delta:         Chat_Delta,
	finish_reason: Maybe(string),
}

Chat_Delta :: struct {
	role:              Maybe(string),
	content:           Maybe(string),
	reasoning_content: Maybe(string),
	tool_calls:        []Chat_Tool_Call_Delta,
}

Chat_Tool_Call_Delta :: struct {
	index:    int,
	id:       Maybe(string),
	type:     Maybe(string),
	function: Maybe(Chat_Function_Delta),
}

Chat_Function_Delta :: struct {
	name:      Maybe(string),
	arguments: Maybe(string),
}

Chat_Usage :: struct {
	prompt_tokens:             Maybe(int),
	completion_tokens:         Maybe(int),
	total_tokens:              Maybe(int),
	prompt_tokens_details:     Maybe(Chat_Prompt_Details),
	completion_tokens_details: Maybe(Chat_Completion_Details),
}

Chat_Prompt_Details :: struct {
	cached_tokens: Maybe(int),
}

Chat_Completion_Details :: struct {
	reasoning_tokens: Maybe(int),
}

usage_from_chat :: proc(raw: Chat_Usage) -> Usage {
	cached: Maybe(int)
	if details, ok := raw.prompt_tokens_details.?; ok {
		cached = details.cached_tokens
	}
	reasoning: Maybe(int)
	if details, ok := raw.completion_tokens_details.?; ok {
		reasoning = details.reasoning_tokens
	}
	return Usage {
		input_tokens = raw.prompt_tokens,
		output_tokens = raw.completion_tokens,
		cached_tokens = cached,
		reasoning_tokens = reasoning,
		total_tokens = raw.total_tokens,
	}
}

Tool_Slot :: struct {
	index:   int,
	id:      string,
	name:    string,
	args:    [dynamic]byte,
	started: bool,
}

Stream_Assembler :: struct {
	sink:           Stream_Sink,
	fallback_model: string,
	started:        bool,
	finished:       bool,
	failed:         bool,
	message_id:     string,
	model:          string,
	finish_reason:  Maybe(string),
	usage:          Usage,
	text:           [dynamic]byte,
	reasoning:      [dynamic]byte,
	slots:          [dynamic]Tool_Slot,
	last_error:     Provider_Error,
	// 从 chunk 拷出来的 message_id / model / finish_reason / slot.id / slot.name
	// 都放在这里。它们随组装器一起释放，避免逐字段追踪所有权。
	owned:          virtual.Arena,
	owned_alloc:    runtime.Allocator,
	owns_strings:   bool,
}

assembler_init :: proc(a: ^Stream_Assembler, sink: Stream_Sink, model: string) {
	a.sink = sink
	a.fallback_model = model
	a.text = make([dynamic]byte, 0, 256)
	a.reasoning = make([dynamic]byte, 0, 256)
	a.slots = make([dynamic]Tool_Slot, 0, 2)
	a.owns_strings = virtual.arena_init_growing(&a.owned) == nil
	if a.owns_strings {
		a.owned_alloc = virtual.arena_allocator(&a.owned)
	}
}

assembler_destroy :: proc(a: ^Stream_Assembler) {
	delete(a.text)
	delete(a.reasoning)
	for &slot in a.slots {
		delete(slot.args)
	}
	delete(a.slots)
	if a.owns_strings {
		virtual.arena_destroy(&a.owned)
	}
}

// chunk 解析出的字符串在本轮结束后会被释放，需要留存的字段必须拷一份。
// 统一放进 owned arena，省掉逐字段的所有权标记。
assembler_own :: proc(a: ^Stream_Assembler, value: string) -> string {
	if !a.owns_strings || len(value) == 0 {
		return value
	}
	cloned, cerr := strings.clone(value, a.owned_alloc)
	if cerr != nil {
		return value
	}
	return cloned
}

assembler_fail :: proc(a: ^Stream_Assembler, err: Provider_Error) -> Provider_Error {
	if a.failed {
		return err
	}
	a.failed = true
	a.last_error = err
	emit_provider_event(a.sink, Provider_Error_Event{err = err})
	return err
}

assembler_slot :: proc(a: ^Stream_Assembler, index: int) -> ^Tool_Slot {
	for &slot in a.slots {
		if slot.index == index {
			return &slot
		}
	}
	slot := Tool_Slot{index = index}
	slot.args = make([dynamic]byte, 0, 64)
	append(&a.slots, slot)
	return &a.slots[len(a.slots) - 1]
}

assembler_feed :: proc(a: ^Stream_Assembler, data: string) -> Provider_Error {
	if a.finished || a.failed {
		return provider_error_none()
	}
	chunk: Chat_Chunk
	if uerr := json.unmarshal_string(data, &chunk); uerr != nil {
		return assembler_fail(
			a,
			{kind = .Protocol, message = fmt.tprintf("invalid SSE JSON: %v", uerr), retryable = false},
		)
	}
	// 每个 SSE chunk 都会解析成一棵临时对象树；需要留存的部分已由
	// assembler_own 拷进 owned arena，其余必须在本次调用结束前释放，
	// 否则一次回答（上千个 chunk）会按 chunk 数线性泄漏。
	defer chat_chunk_destroy(&chunk)
	if err_info, has_error := chunk.error.?; has_error {
		message := "server returned an error in stream"
		if msg, ok := err_info.message.?; ok {
			message = msg
		}
		kind := Provider_Error_Kind.Invalid_Request
		if code, ok := err_info.code.?; ok {
			if is_context_too_long_string(code) || is_context_too_long_string(message) {
				kind = .Context_Too_Long
			} else if code == "rate_limit_exceeded" || code == "rate_limit" {
				kind = .Rate_Limit
			}
		}
		if is_context_too_long_string(message) {
			kind = .Context_Too_Long
		}
		return assembler_fail(a, {kind = kind, message = message, retryable = false})
	}

	if len(chunk.id) > 0 {
		a.message_id = assembler_own(a, chunk.id)
	}
	if len(chunk.model) > 0 {
		a.model = assembler_own(a, chunk.model)
	}

	if !a.started {
		model := a.model
		if len(model) == 0 {
			model = a.fallback_model
		}
		emit_provider_event(
			a.sink,
			Provider_Message_Start{model = model, message_id = a.message_id},
		)
		a.started = true
	}

	for choice in chunk.choices {
		delta := choice.delta
		if text, ok := delta.content.?; ok && len(text) > 0 {
			append(&a.text, ..transmute([]byte)text)
			emit_provider_event(a.sink, Provider_Text_Delta{text = text})
		}
		if text, ok := delta.reasoning_content.?; ok && len(text) > 0 {
			append(&a.reasoning, ..transmute([]byte)text)
			emit_provider_event(a.sink, Provider_Reasoning_Delta{text = text})
		}
		for call in delta.tool_calls {
			slot := assembler_slot(a, call.index)
			id, has_id := call.id.?
			args_delta := ""
			if has_id && len(id) > 0 {
				slot.id = assembler_own(a, id)
			}
			if fn, has_fn := call.function.?; has_fn {
				if value, ok := fn.name.?; ok && len(value) > 0 {
					slot.name = assembler_own(a, value)
				}
				if value, ok := fn.arguments.?; ok {
					args_delta = value
				}
			}
			if !slot.started {
				slot.started = true
				emit_provider_event(a.sink, Provider_Tool_Start{index = slot.index, id = slot.id, name = slot.name})
			}
			if len(args_delta) > 0 {
				append(&slot.args, ..transmute([]byte)args_delta)
				emit_provider_event(a.sink, Provider_Tool_Delta{index = slot.index, args_delta = args_delta})
			}
		}
		if reason, ok := choice.finish_reason.?; ok && len(reason) > 0 {
			a.finish_reason = assembler_own(a, reason)
		}
	}

	if raw_usage, has_usage := chunk.usage.?; has_usage {
		a.usage = usage_from_chat(raw_usage)
	}
	return provider_error_none()
}

free_maybe_string :: proc(value: Maybe(string)) {
	if text, ok := value.?; ok {
		delete(text)
	}
}

// 释放 json.unmarshal 得到的 chunk。已由 assembler_own 拷贝的字段不再引用
// 这里的内存，所以可以整棵释放。
chat_chunk_destroy :: proc(chunk: ^Chat_Chunk) {
	delete(chunk.id)
	delete(chunk.model)
	for &choice in chunk.choices {
		free_maybe_string(choice.finish_reason)
		free_maybe_string(choice.delta.role)
		free_maybe_string(choice.delta.content)
		free_maybe_string(choice.delta.reasoning_content)
		for &call in choice.delta.tool_calls {
			free_maybe_string(call.id)
			free_maybe_string(call.type)
			if fn, ok := call.function.?; ok {
				free_maybe_string(fn.name)
				free_maybe_string(fn.arguments)
			}
		}
		delete(choice.delta.tool_calls)
	}
	delete(chunk.choices)
	if err_info, ok := chunk.error.?; ok {
		free_maybe_string(err_info.message)
		free_maybe_string(err_info.type)
		free_maybe_string(err_info.code)
	}
}

normalize_finish_reason :: proc(reason: string) -> (Stop_Reason, bool) {
	switch reason {
	case "stop":
		return .Stop, true
	case "content_filter":
		platform.log_warn("provider stopped due to content_filter")
		return .Stop, true
	case "tool_calls":
		return .Tool_Use, true
	case "length":
		return .Max_Tokens, true
	}
	return .Stop, false
}

assembler_finish :: proc(a: ^Stream_Assembler) -> Provider_Error {
	if a.failed {
		return provider_error_none()
	}
	if a.finished {
		return assembler_fail(
			a,
			{kind = .Protocol, message = "received more than one stream completion", retryable = false},
		)
	}
	if !a.started {
		return assembler_fail(a, {kind = .Protocol, message = "empty response from provider", retryable = false})
	}
	finish, has_finish := a.finish_reason.?
	if !has_finish {
		return assembler_fail(a, {kind = .Protocol, message = "stream ended without finish_reason", retryable = false})
	}
	stop, ok := normalize_finish_reason(finish)
	if !ok {
		return assembler_fail(
			a,
			{kind = .Protocol, message = fmt.tprintf("unknown finish_reason %q", finish), retryable = false},
		)
	}

	// 按 index 稳定排序，保证 tool call 顺序与 provider 声明一致。
	for i in 1 ..< len(a.slots) {
		j := i
		for j > 0 && a.slots[j].index < a.slots[j - 1].index {
			a.slots[j], a.slots[j - 1] = a.slots[j - 1], a.slots[j]
			j -= 1
		}
	}

	tool_calls := make([dynamic]Assembled_Tool_Call, 0, len(a.slots))
	defer delete(tool_calls)
	for &slot in a.slots {
		if len(slot.id) == 0 || len(slot.name) == 0 {
			return assembler_fail(
				a,
				{kind = .Protocol, message = "tool call is missing id or name", retryable = false},
			)
		}
		args_text := string(slot.args[:])
		if len(args_text) == 0 {
			args_text = "{}"
		}
		input, perr := json.parse_string(args_text, .JSON, true)
		if perr != nil {
			// 前面已解析的 input 树不会被 loop 接收，这里负责回收。
			for call in tool_calls {
				json.destroy_value(call.input)
			}
			return assembler_fail(
				a,
				{
					kind = .Protocol,
					message = fmt.tprintf("tool call %q has invalid JSON arguments: %v", slot.name, perr),
					retryable = false,
				},
			)
		}
		emit_provider_event(a.sink, Provider_Tool_End{index = slot.index})
		append(&tool_calls, Assembled_Tool_Call{id = slot.id, name = slot.name, input = input})
	}

	if stop != .Tool_Use && len(tool_calls) > 0 {
		// 这次响应不会被 loop 接收，input 树没人接手，必须在这里回收。
		for call in tool_calls {
			json.destroy_value(call.input)
		}
		return assembler_fail(
			a,
			{kind = .Protocol, message = "provider returned tool calls with a non-tool finish_reason", retryable = false},
		)
	}
	if stop == .Tool_Use && len(tool_calls) == 0 {
		return assembler_fail(
			a,
			{kind = .Protocol, message = "provider returned tool_use without tool calls", retryable = false},
		)
	}

	a.finished = true
	emit_provider_event(
		a.sink,
		Provider_Message_End {
			message_id = a.message_id,
			stop_reason = stop,
			usage = a.usage,
			tool_calls = tool_calls[:],
			reasoning = string(a.reasoning[:]),
			text = string(a.text[:]),
		},
	)
	return provider_error_none()
}

is_context_too_long_string :: proc(s: string) -> bool {
	lower, _ := strings.to_lower(s, context.temp_allocator)
	return strings.contains(lower, "context_length_exceeded") ||
	       strings.contains(lower, "context_too_long") ||
	       strings.contains(lower, "maximum context length") ||
	       strings.contains(lower, "context length exceeded") ||
	       strings.contains(lower, "too many tokens")
}

Api_Error_Info :: struct {
	message: Maybe(string),
	type:    Maybe(string),
	code:    Maybe(string),
}

Api_Error_Body :: struct {
	error: Maybe(Api_Error_Info),
}

provider_http_error :: proc(status: int, body: string, retry_after_ms: Maybe(int)) -> Provider_Error {
	message := strings.trim_space(body)
	code := ""
	parsed: Api_Error_Body
	if json.unmarshal_string(body, &parsed) == nil {
		if info, ok := parsed.error.?; ok {
			if msg, has_msg := info.message.?; has_msg && len(msg) > 0 {
				message = msg
			}
			if c, has_code := info.code.?; has_code {
				code = c
			}
		}
	}
	if len(message) > 2000 {
		message = message[:2000]
	}
	if len(message) == 0 {
		message = fmt.tprintf("HTTP %d", status)
	}

	kind := Provider_Error_Kind.Invalid_Request
	retryable := false
	switch {
	case status == 401 || status == 403:
		kind = .Auth
	case status == 404:
		kind = .Model_Not_Found
	case status == 429:
		kind = .Rate_Limit
		retryable = true
	case status >= 500:
		kind = .Server_Error
		retryable = true
	case status == 400:
		if is_context_too_long_string(code) || is_context_too_long_string(message) {
			kind = .Context_Too_Long
		} else {
			kind = .Invalid_Request
		}
	case status >= 400:
		kind = .Invalid_Request
	case:
		kind = .Server_Error
		retryable = true
	}
	return {kind = kind, message = message, retryable = retryable, retry_after_ms = retry_after_ms}
}

Provider :: struct {
	base_url:          string,
	api_key:           string,
	llm_timeout_ms:    int,
	stream_include_usage: bool,
}

provider_init :: proc(settings: ^Settings) -> Provider {
	return {
		base_url = build_chat_endpoint(settings.base_url),
		api_key = settings.api_key,
		llm_timeout_ms = settings.llm_timeout_ms,
		stream_include_usage = settings.stream_include_usage,
	}
}

Stream_Context :: struct {
	assembler:      ^Stream_Assembler,
	raw:            [dynamic]byte,
	// 只在 debug 级别按需累积：日志要的是完整请求/响应，传输层其它时候不保留副本。
	trace:          [dynamic]byte,
	trace_wanted:   bool,
	trace_truncated: bool,
	sse:            Sse_Parser,
	protocol_error: string,
}

// 单次请求/响应的日志上限。debug 用于排查接口问题，不为了写日志把大响应全留在内存。
PROVIDER_TRACE_MAX_BYTES :: 1024 * 1024

provider_trace_append :: proc(ctx: ^Stream_Context, data: []byte) {
	remaining := PROVIDER_TRACE_MAX_BYTES - len(ctx.trace)
	if remaining <= 0 {
		ctx.trace_truncated = true
		return
	}
	chunk := data
	if len(chunk) > remaining {
		chunk = chunk[:remaining]
		ctx.trace_truncated = true
	}
	append(&ctx.trace, ..chunk)
}

// 传输层只给原始字节和状态码；这里决定字节进 SSE 还是当作错误正文缓存。
provider_body_cb :: proc(user: rawptr, status: int, data: []byte) -> bool {
	ctx := (^Stream_Context)(user)
	if ctx.trace_wanted {
		provider_trace_append(ctx, data)
	}
	if status == 200 {
		err := sse_feed(&ctx.sse, data, provider_sse_handler, rawptr(ctx.assembler))
		if err != .None {
			if !ctx.assembler.failed {
				ctx.protocol_error = "SSE parse error"
				if err == .Line_Too_Long {
					ctx.protocol_error = "SSE line too long"
				} else if err == .Event_Too_Long {
					ctx.protocol_error = "SSE event too large"
				}
			}
			return false
		}
		return true
	}
	if len(ctx.raw) < 1024 * 1024 {
		append(&ctx.raw, ..data)
	}
	return true
}

provider_sse_handler :: proc(user: rawptr, data: string) -> bool {
	assembler := (^Stream_Assembler)(user)
	err := assembler_feed(assembler, data)
	return err.kind == .None
}

provider_transport_error :: proc(res: platform.Http_Stream_Result) -> Provider_Error {
	switch res.failure {
	case .None:
		return provider_error_none()
	case .Cancelled:
		return {kind = .Cancelled, message = "cancelled"}
	case .Timeout:
		return {kind = .Timeout, message = "LLM request timed out", retryable = true}
	case .First_Byte_Timeout:
		return {kind = .Timeout, message = "LLM first byte timeout", retryable = true}
	case .Internal:
		return {kind = .Internal, message = res.message}
	case .Network:
		return {kind = .Network, message = res.message, retryable = true}
	}
	return {kind = .Network, message = res.message, retryable = true}
}

// 日志里不能出现 api_key：Authorization 只保留 scheme。
provider_header_for_log :: proc(line: string) -> string {
	lower, _ := strings.to_lower(line, context.temp_allocator)
	if strings.has_prefix(lower, "authorization:") {
		return "Authorization: Bearer ***"
	}
	return line
}

// 接口详情只在 debug 下记录：地址、请求规模、完整 header 与请求体，便于复现模型侧问题。
provider_log_request :: proc(
	p: ^Provider,
	req: ^Chat_Message_Request,
	headers: []string,
	body: []byte,
) {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	fmt.sbprintf(
		&b,
		"provider: request POST %s (%d messages, %d bytes, max_tokens %d)\n",
		p.base_url,
		len(req.messages),
		len(body),
		req.max_tokens,
	)
	for header in headers {
		fmt.sbprintf(&b, "  %s\n", provider_header_for_log(header))
	}
	fmt.sbprintf(&b, "  body:\n%s", string(body))
	platform.log_debug("%s", strings.to_string(b))
}

provider_log_response_header :: proc(user: rawptr, status: int, line: string) {
	if len(line) == 0 {
		return
	}
	platform.log_debug("provider: response header [%d] %s", status, line)
}

provider_stream :: proc(
	p: ^Provider,
	req: ^Chat_Message_Request,
	sink: Stream_Sink,
	cancel: ^platform.Cancel_Token,
) -> Provider_Error {
	body, berr := build_chat_request_body(req^)
	if !is_ok(berr) {
		return {kind = .Protocol, message = berr.message, retryable = false}
	}
	// 请求体随对话一起增长，只在本次 HTTP 调用内有效；不释放的话，
	// 每次重试都会把整份上下文再留一份。
	defer delete(body)

	a: Stream_Assembler
	assembler_init(&a, sink, req.model)
	defer assembler_destroy(&a)

	ctx := Stream_Context{assembler = &a}
	ctx.trace_wanted = platform.log_enabled(.Debug)
	defer delete(ctx.trace)
	sse_parser_init(&ctx.sse)
	defer sse_parser_destroy(&ctx.sse)

	auth := fmt.tprintf("Authorization: Bearer %s", p.api_key)
	user_agent := fmt.tprintf("User-Agent: ap/%s", VERSION)
	headers := [?]string {
		"Content-Type: application/json",
		"Accept: text/event-stream",
		user_agent,
		auth,
	}
	if ctx.trace_wanted {
		provider_log_request(p, req, headers[:], body)
	}

	http_req := platform.Http_Stream_Request {
		url = p.base_url,
		headers = headers[:],
		body = body,
		total_timeout_ms = p.llm_timeout_ms,
		first_byte_timeout_ms = int(platform.HTTP_FIRST_BYTE_TIMEOUT_MS),
		cancel = cancel,
		user = &ctx,
		on_body = provider_body_cb,
		on_header = provider_log_response_header,
	}
	res := platform.http_stream(&http_req)
	platform.log_debug(
		"provider: done status=%d failure=%v buffered=%d bytes",
		res.status,
		res.failure,
		len(ctx.raw),
	)
	if len(ctx.trace) > 0 {
		platform.log_debug(
			"provider: response body (%d bytes, truncated=%v):\n%s",
			len(ctx.trace),
			ctx.trace_truncated,
			string(ctx.trace[:]),
		)
	}

	if len(ctx.protocol_error) > 0 {
		return assembler_fail(&a, {kind = .Protocol, message = ctx.protocol_error, retryable = false})
	}
	if a.failed {
		return a.last_error
	}
	if res.failure != .None {
		return assembler_fail(&a, provider_transport_error(res))
	}
	if res.status != 200 {
		err := provider_http_error(res.status, string(ctx.raw[:]), res.retry_after_ms)
		return assembler_fail(&a, err)
	}

	sse_err, saw_done := sse_finish(&ctx.sse, provider_sse_handler, rawptr(&a))
	if a.failed {
		return a.last_error
	}
	if sse_err == .Line_Too_Long {
		return assembler_fail(&a, {kind = .Protocol, message = "SSE line too long", retryable = false})
	}
	if sse_err == .Event_Too_Long {
		return assembler_fail(&a, {kind = .Protocol, message = "SSE event too large", retryable = false})
	}
	if sse_err != .None {
		return assembler_fail(&a, {kind = .Protocol, message = "SSE parse error", retryable = false})
	}
	if !saw_done {
		return assembler_fail(
			&a,
			{kind = .Network, message = "stream ended before [DONE]", retryable = true},
		)
	}
	return assembler_finish(&a)
}
