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
	// thinking 块的不透明签名，必须随 assistant 消息回传给服务端。
	reasoning_signature: string,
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

// ---- 请求 ----
//
// 统一请求由 loop 构造，provider 翻译成 Anthropic Messages API 的线格式。
// 只有 messages 与 tools 需要动态拼装；这部分全部放在本次请求的 arena 里，
// 序列化后整体回收，不必逐字段跟踪所有权。

Chat_Message_Request :: struct {
	model:            string,
	messages:         []Chat_Message,
	tools:            []Tool_Def,
	max_tokens:       int,
	// 思考强度兼开关：none 关闭思考，low/high/max 开启。空字符串表示不发送。
	reasoning_effort: string,
}

Anthropic_Output_Config :: struct {
	effort: string `json:"effort"`,
}

Anthropic_Tool_Choice :: struct {
	type: string `json:"type"`,
}

// Anthropic 的客户端工具省略 type，参数 schema 叫 input_schema。
Anthropic_Tool :: struct {
	name:         string        `json:"name"`,
	description:  Maybe(string) `json:"description,omitempty"`,
	input_schema: json.Value    `json:"input_schema"`,
}

Anthropic_Request_Body :: struct {
	model:         string                        `json:"model"`,
	system:        Maybe(string)                 `json:"system,omitempty"`,
	messages:      []json.Value                  `json:"messages"`,
	tools:         []Anthropic_Tool              `json:"tools,omitempty"`,
	tool_choice:   Maybe(Anthropic_Tool_Choice)  `json:"tool_choice,omitempty"`,
	max_tokens:    int                           `json:"max_tokens"`,
	stream:        bool                          `json:"stream"`,
	output_config: Maybe(Anthropic_Output_Config) `json:"output_config,omitempty"`,
}

wire_string :: proc(value: string, allocator: runtime.Allocator) -> json.Value {
	return json.Value(json.String(strings.clone(value, allocator)))
}

wire_object :: proc(size: int, allocator: runtime.Allocator) -> json.Object {
	return make(json.Object, size, allocator)
}

wire_put :: proc(obj: ^json.Object, key: string, value: json.Value, allocator: runtime.Allocator) {
	obj^[strings.clone(key, allocator)] = value
}

anthropic_text_block :: proc(text: string, allocator: runtime.Allocator) -> json.Value {
	obj := wire_object(2, allocator)
	wire_put(&obj, "type", wire_string("text", allocator), allocator)
	wire_put(&obj, "text", wire_string(text, allocator), allocator)
	return json.Value(obj)
}

anthropic_image_block :: proc(image: Chat_Image, allocator: runtime.Allocator) -> json.Value {
	encoded, _ := base64.encode(image.data, allocator = allocator)
	source := wire_object(3, allocator)
	wire_put(&source, "type", wire_string("base64", allocator), allocator)
	wire_put(&source, "media_type", wire_string(image.mime_type, allocator), allocator)
	wire_put(&source, "data", wire_string(encoded, allocator), allocator)
	obj := wire_object(2, allocator)
	wire_put(&obj, "type", wire_string("image", allocator), allocator)
	wire_put(&obj, "source", json.Value(source), allocator)
	return json.Value(obj)
}

// thinking 块必须原样回传，signature 是服务端给的不透明签名；缺失时服务端
// 可能找不到思考内容而返回 400。
anthropic_thinking_block :: proc(msg: Chat_Message, allocator: runtime.Allocator) -> json.Value {
	reasoning, _ := msg.reasoning_content.?
	obj := wire_object(3, allocator)
	wire_put(&obj, "type", wire_string("thinking", allocator), allocator)
	wire_put(&obj, "thinking", wire_string(reasoning, allocator), allocator)
	if len(msg.reasoning_signature) > 0 {
		wire_put(&obj, "signature", wire_string(msg.reasoning_signature, allocator), allocator)
	}
	return json.Value(obj)
}

anthropic_tool_use_block :: proc(
	call: Chat_Tool_Call,
	allocator: runtime.Allocator,
) -> (json.Value, Error) {
	args := call.function.arguments
	if len(args) == 0 {
		args = "{}"
	}
	input, perr := json.parse_string(args, .JSON, true, allocator)
	if perr != nil {
		return nil, make_error(
			.Internal,
			"tool call %q has invalid JSON arguments: %v",
			call.function.name,
			perr,
		)
	}
	obj := wire_object(4, allocator)
	wire_put(&obj, "type", wire_string("tool_use", allocator), allocator)
	wire_put(&obj, "id", wire_string(call.id, allocator), allocator)
	wire_put(&obj, "name", wire_string(call.function.name, allocator), allocator)
	wire_put(&obj, "input", input, allocator)
	return json.Value(obj), ok_error()
}

// 工具结果块只能出现在 user 消息里，且必须排在同条消息的文本块与图片块之前。
// 图片放进 tool_result 的 content 数组，不再拆一条合成 user 消息。
anthropic_tool_result :: proc(msg: Chat_Message, allocator: runtime.Allocator) -> json.Value {
	id, _ := msg.tool_call_id.?
	text, _ := msg.content.?
	obj := wire_object(3, allocator)
	wire_put(&obj, "type", wire_string("tool_result", allocator), allocator)
	wire_put(&obj, "tool_use_id", wire_string(id, allocator), allocator)
	if len(msg.images) == 0 {
		wire_put(&obj, "content", wire_string(text, allocator), allocator)
		return json.Value(obj)
	}
	parts := make(json.Array, 0, len(msg.images) + 1, allocator)
	append(&parts, anthropic_text_block(text, allocator))
	for image in msg.images {
		append(&parts, anthropic_image_block(image, allocator))
	}
	wire_put(&obj, "content", json.Value(parts), allocator)
	return json.Value(obj)
}

anthropic_message :: proc(
	role: string,
	content: json.Value,
	allocator: runtime.Allocator,
) -> json.Value {
	obj := wire_object(2, allocator)
	wire_put(&obj, "role", wire_string(role, allocator), allocator)
	wire_put(&obj, "content", content, allocator)
	return json.Value(obj)
}

flush_tool_results :: proc(
	messages: ^[dynamic]json.Value,
	results: ^[dynamic]json.Value,
	allocator: runtime.Allocator,
) {
	if len(results^) == 0 {
		return
	}
	parts := make(json.Array, 0, len(results^), allocator)
	for result in results^ {
		append(&parts, result)
	}
	append(messages, anthropic_message(ROLE_USER, json.Value(parts), allocator))
	clear(results)
}

build_messages_request_body :: proc(req: Chat_Message_Request) -> ([]byte, Error) {
	arena: virtual.Arena
	aerr := virtual.arena_init_growing(&arena)
	if aerr != nil {
		return nil, make_error(.Internal, "cannot allocate provider request arena: %v", aerr)
	}
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)

	system_parts := make([dynamic]string, 0, 2, allocator)
	messages := make([dynamic]json.Value, 0, len(req.messages) + 2, allocator)
	// 连续的 role=tool 必须合并进同一条 user 消息，否则服务端会认为 tool_result
	// 没有紧跟对应的 tool_use。
	results := make([dynamic]json.Value, 0, 4, allocator)

	for msg in req.messages {
		switch msg.role {
		case ROLE_SYSTEM:
			// Messages API 的 system 是顶层字段，消息列表里不能有 system 角色。
			if text, ok := msg.content.?; ok && len(text) > 0 {
				append(&system_parts, text)
			}
		case ROLE_TOOL:
			append(&results, anthropic_tool_result(msg, allocator))
		case ROLE_USER:
			flush_tool_results(&messages, &results, allocator)
			text, _ := msg.content.?
			append(&messages, anthropic_message(ROLE_USER, wire_string(text, allocator), allocator))
		case ROLE_ASSISTANT:
			flush_tool_results(&messages, &results, allocator)
			blocks := make(json.Array, 0, 4, allocator)
			// 思考块必须排在文本块与 tool_use 块之前。
			if reasoning, ok := msg.reasoning_content.?; ok && len(reasoning) > 0 {
				append(&blocks, anthropic_thinking_block(msg, allocator))
			}
			if text, ok := msg.content.?; ok && len(text) > 0 {
				append(&blocks, anthropic_text_block(text, allocator))
			}
			for call in msg.tool_calls {
				block, berr := anthropic_tool_use_block(call, allocator)
				if !is_ok(berr) {
					return nil, berr
				}
				append(&blocks, block)
			}
			// 没有文本、推理与 tool call 的 assistant 消息没有可发送的块。
			if len(blocks) == 0 {
				continue
			}
			append(&messages, anthropic_message(ROLE_ASSISTANT, json.Value(blocks), allocator))
		}
	}
	flush_tool_results(&messages, &results, allocator)

	body := Anthropic_Request_Body {
		model      = req.model,
		messages   = messages[:],
		max_tokens = req.max_tokens,
		stream     = true,
	}
	if len(system_parts) > 0 {
		body.system = strings.join(system_parts[:], "\n\n", allocator)
	}
	if len(req.tools) > 0 {
		tools := make([]Anthropic_Tool, len(req.tools), allocator)
		for def, i in req.tools {
			tools[i] = Anthropic_Tool{name = def.function.name, input_schema = def.function.parameters}
			if len(def.function.description) > 0 {
				tools[i].description = def.function.description
			}
		}
		body.tools = tools
		body.tool_choice = Anthropic_Tool_Choice{type = "auto"}
	}
	// 思考只由 effort 控制：none 就是关闭，不需要另发 thinking 字段。
	if len(req.reasoning_effort) > 0 {
		body.output_config = Anthropic_Output_Config{effort = req.reasoning_effort}
	}

	data, jerr := platform.json_marshal_utf8(body)
	if jerr != nil {
		return nil, make_error(.Internal, "cannot serialize messages request: %v", jerr)
	}
	return data, ok_error()
}

build_messages_endpoint :: proc(base_url: string) -> string {
	base := strings.trim_right(base_url, "/")
	// 常见写法都接受：.../anthropic、.../anthropic/v1、.../v1/messages。避免拼成
	// /v1/v1/messages 或 /messages/messages。
	if strings.has_suffix(base, "/messages") {
		return base
	}
	if strings.has_suffix(base, "/v1") {
		return fmt.tprintf("%s/messages", base)
	}
	return fmt.tprintf("%s/v1/messages", base)
}

// ---- 响应 ----

Anthropic_Usage :: struct {
	input_tokens:            Maybe(int) `json:"input_tokens"`,
	cache_creation_input_tokens: Maybe(int) `json:"cache_creation_input_tokens"`,
	cache_read_input_tokens: Maybe(int) `json:"cache_read_input_tokens"`,
	output_tokens:           Maybe(int) `json:"output_tokens"`,
	output_tokens_details:   Maybe(Anthropic_Output_Tokens_Details) `json:"output_tokens_details"`,
}

Anthropic_Output_Tokens_Details :: struct {
	thinking_tokens: Maybe(int) `json:"thinking_tokens"`,
}

// message_start 里只关心 id、model 与首个 usage；content 在流式响应里是空数组。
Anthropic_Message :: struct {
	id:    string          `json:"id"`,
	model: string          `json:"model"`,
	usage: Maybe(Anthropic_Usage) `json:"usage"`,
}

Anthropic_Content_Block :: struct {
	type:      Maybe(string) `json:"type"`,
	text:      Maybe(string) `json:"text"`,
	thinking:  Maybe(string) `json:"thinking"`,
	signature: Maybe(string) `json:"signature"`,
	id:        Maybe(string) `json:"id"`,
	name:      Maybe(string) `json:"name"`,
}

Anthropic_Delta :: struct {
	type:         Maybe(string) `json:"type"`,
	text:         Maybe(string) `json:"text"`,
	thinking:     Maybe(string) `json:"thinking"`,
	signature:    Maybe(string) `json:"signature"`,
	partial_json: Maybe(string) `json:"partial_json"`,
	stop_reason:  Maybe(string) `json:"stop_reason"`,
}

Anthropic_Stream_Event :: struct {
	type:          Maybe(string) `json:"type"`,
	index:         Maybe(int)    `json:"index"`,
	message:       Maybe(Anthropic_Message) `json:"message"`,
	content_block: Maybe(Anthropic_Content_Block) `json:"content_block"`,
	delta:         Maybe(Anthropic_Delta) `json:"delta"`,
	usage:         Maybe(Anthropic_Usage) `json:"usage"`,
	error:         Maybe(Api_Error_Info) `json:"error"`,
}

Anthropic_Usage_Snapshot :: struct {
	input:          Maybe(int),
	cache_creation: Maybe(int),
	cache_read:     Maybe(int),
	output:         Maybe(int),
	thinking:       Maybe(int),
}

// message_start 与 message_delta 都会带 usage，后者是累计值；字段逐个覆盖，
// 缺失的字段保留上一次的观测。
anthropic_usage_merge :: proc(dst: ^Anthropic_Usage_Snapshot, raw: Anthropic_Usage) {
	if value, ok := raw.input_tokens.?; ok {
		dst.input = value
	}
	if value, ok := raw.cache_creation_input_tokens.?; ok {
		dst.cache_creation = value
	}
	if value, ok := raw.cache_read_input_tokens.?; ok {
		dst.cache_read = value
	}
	if value, ok := raw.output_tokens.?; ok {
		dst.output = value
	}
	if details, ok := raw.output_tokens_details.?; ok {
		if value, has := details.thinking_tokens.?; has {
			dst.thinking = value
		}
	}
}

// Messages API 的 input_tokens 只算未命中缓存的输入。统一 Usage 的契约是
// 「input_tokens 已包含 cached_tokens」，预算是按这个契约校准的，所以这里求和。
usage_from_anthropic :: proc(raw: Anthropic_Usage_Snapshot) -> Usage {
	usage: Usage
	input_total := 0
	have_input := false
	if value, ok := raw.input.?; ok {
		input_total += value
		have_input = true
	}
	if value, ok := raw.cache_creation.?; ok {
		input_total += value
		have_input = true
	}
	if value, ok := raw.cache_read.?; ok {
		input_total += value
		have_input = true
	}
	if have_input {
		usage.input_tokens = input_total
	}
	if value, ok := raw.cache_read.?; ok {
		usage.cached_tokens = value
	}
	if value, ok := raw.output.?; ok {
		usage.output_tokens = value
	}
	if value, ok := raw.thinking.?; ok {
		usage.reasoning_tokens = value
	}
	if output, ok := usage.output_tokens.?; ok && have_input {
		usage.total_tokens = input_total + output
	}
	return usage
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
	stop_reason:    Maybe(string),
	usage:          Anthropic_Usage_Snapshot,
	text:           [dynamic]byte,
	reasoning:      [dynamic]byte,
	// thinking 块的签名，随 assistant 消息回传给服务端。
	signature:      [dynamic]byte,
	slots:          [dynamic]Tool_Slot,
	last_error:     Provider_Error,
	// 从事件里拷出来的 message_id / model / stop_reason / slot.id / slot.name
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
	a.signature = make([dynamic]byte, 0, 64)
	a.slots = make([dynamic]Tool_Slot, 0, 2)
	a.owns_strings = virtual.arena_init_growing(&a.owned) == nil
	if a.owns_strings {
		a.owned_alloc = virtual.arena_allocator(&a.owned)
	}
}

assembler_destroy :: proc(a: ^Stream_Assembler) {
	delete(a.text)
	delete(a.reasoning)
	delete(a.signature)
	for &slot in a.slots {
		delete(slot.args)
	}
	delete(a.slots)
	if a.owns_strings {
		virtual.arena_destroy(&a.owned)
	}
}

// 事件解析出的字符串在本轮结束后会被释放，需要留存的字段必须拷一份。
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

free_maybe_string :: proc(value: Maybe(string)) {
	if text, ok := value.?; ok {
		delete(text)
	}
}

anthropic_event_destroy :: proc(ev: ^Anthropic_Stream_Event) {
	free_maybe_string(ev.type)
	if message, ok := ev.message.?; ok {
		delete(message.id)
		delete(message.model)
	}
	if block, ok := ev.content_block.?; ok {
		free_maybe_string(block.type)
		free_maybe_string(block.text)
		free_maybe_string(block.thinking)
		free_maybe_string(block.signature)
		free_maybe_string(block.id)
		free_maybe_string(block.name)
	}
	if delta, ok := ev.delta.?; ok {
		free_maybe_string(delta.type)
		free_maybe_string(delta.text)
		free_maybe_string(delta.thinking)
		free_maybe_string(delta.signature)
		free_maybe_string(delta.partial_json)
		free_maybe_string(delta.stop_reason)
	}
	if err_info, ok := ev.error.?; ok {
		free_maybe_string(err_info.message)
		free_maybe_string(err_info.type)
		free_maybe_string(err_info.code)
	}
}

assembler_append_text :: proc(a: ^Stream_Assembler, text: string) {
	if len(text) == 0 {
		return
	}
	append(&a.text, ..transmute([]byte)text)
	emit_provider_event(a.sink, Provider_Text_Delta{text = text})
}

assembler_append_reasoning :: proc(a: ^Stream_Assembler, text: string) {
	if len(text) == 0 {
		return
	}
	append(&a.reasoning, ..transmute([]byte)text)
	emit_provider_event(a.sink, Provider_Reasoning_Delta{text = text})
}

assembler_message_start :: proc(a: ^Stream_Assembler, ev: ^Anthropic_Stream_Event) -> Provider_Error {
	message, has_message := ev.message.?
	if !has_message {
		return assembler_fail(
			a,
			{kind = .Protocol, message = "message_start without message", retryable = false},
		)
	}
	if a.started {
		return assembler_fail(
			a,
			{kind = .Protocol, message = "received more than one message_start", retryable = false},
		)
	}
	if len(message.id) > 0 {
		a.message_id = assembler_own(a, message.id)
	}
	if len(message.model) > 0 {
		a.model = assembler_own(a, message.model)
	}
	if raw, ok := message.usage.?; ok {
		anthropic_usage_merge(&a.usage, raw)
	}
	a.started = true
	model := a.model
	if len(model) == 0 {
		model = a.fallback_model
	}
	emit_provider_event(a.sink, Provider_Message_Start{model = model, message_id = a.message_id})
	return provider_error_none()
}

assembler_block_start :: proc(a: ^Stream_Assembler, ev: ^Anthropic_Stream_Event) -> Provider_Error {
	index, has_index := ev.index.?
	block, has_block := ev.content_block.?
	if !has_index || !has_block {
		return assembler_fail(
			a,
			{kind = .Protocol, message = "content_block_start without index or block", retryable = false},
		)
	}
	block_type, _ := block.type.?
	switch block_type {
	case "tool_use":
		slot := assembler_slot(a, index)
		if id, ok := block.id.?; ok && len(id) > 0 {
			slot.id = assembler_own(a, id)
		}
		if name, ok := block.name.?; ok && len(name) > 0 {
			slot.name = assembler_own(a, name)
		}
		if !slot.started {
			slot.started = true
			emit_provider_event(
				a.sink,
				Provider_Tool_Start{index = slot.index, id = slot.id, name = slot.name},
			)
		}
	case "text":
		if text, ok := block.text.?; ok {
			assembler_append_text(a, text)
		}
	case "thinking":
		if thinking, ok := block.thinking.?; ok {
			assembler_append_reasoning(a, thinking)
		}
		if signature, ok := block.signature.?; ok && len(signature) > 0 {
			append(&a.signature, ..transmute([]byte)signature)
		}
	case:
		// 服务端工具块（server_tool_use 等）ap 从不需要执行，忽略。
	}
	return provider_error_none()
}

assembler_block_delta :: proc(a: ^Stream_Assembler, ev: ^Anthropic_Stream_Event) -> Provider_Error {
	delta, has_delta := ev.delta.?
	if !has_delta {
		return assembler_fail(
			a,
			{kind = .Protocol, message = "content_block_delta without delta", retryable = false},
		)
	}
	delta_type, _ := delta.type.?
	switch delta_type {
	case "text_delta":
		if text, ok := delta.text.?; ok {
			assembler_append_text(a, text)
		}
	case "thinking_delta":
		if thinking, ok := delta.thinking.?; ok {
			assembler_append_reasoning(a, thinking)
		}
	case "signature_delta":
		if signature, ok := delta.signature.?; ok {
			append(&a.signature, ..transmute([]byte)signature)
		}
	case "input_json_delta":
		index, has_index := ev.index.?
		if !has_index {
			return assembler_fail(
				a,
				{kind = .Protocol, message = "input_json_delta without index", retryable = false},
			)
		}
		if args, ok := delta.partial_json.?; ok && len(args) > 0 {
			slot := assembler_slot(a, index)
			append(&slot.args, ..transmute([]byte)args)
			emit_provider_event(a.sink, Provider_Tool_Delta{index = slot.index, args_delta = args})
		}
	case "citations_delta":
		// 引用信息不进入统一事件。
	case:
	}
	return provider_error_none()
}

assembler_message_delta :: proc(a: ^Stream_Assembler, ev: ^Anthropic_Stream_Event) -> Provider_Error {
	delta, has_delta := ev.delta.?
	if !has_delta {
		return assembler_fail(
			a,
			{kind = .Protocol, message = "message_delta without delta", retryable = false},
		)
	}
	if reason, ok := delta.stop_reason.?; ok && len(reason) > 0 {
		a.stop_reason = assembler_own(a, reason)
	}
	if raw, ok := ev.usage.?; ok {
		anthropic_usage_merge(&a.usage, raw)
	}
	return provider_error_none()
}

assembler_feed :: proc(a: ^Stream_Assembler, data: string) -> Provider_Error {
	if a.finished || a.failed {
		return provider_error_none()
	}
	ev: Anthropic_Stream_Event
	if uerr := json.unmarshal_string(data, &ev); uerr != nil {
		return assembler_fail(
			a,
			{kind = .Protocol, message = fmt.tprintf("invalid SSE JSON: %v", uerr), retryable = false},
		)
	}
	// 每个事件都会解析出一组临时字符串；需要留存的部分已由 assembler_own
	// 拷进 owned arena，其余必须在本次调用结束前释放，否则一次回答（上千个
	// 事件）会按事件数线性泄漏。
	defer anthropic_event_destroy(&ev)

	if err_info, has_error := ev.error.?; has_error {
		message := "server returned an error in stream"
		if msg, ok := err_info.message.?; ok && len(msg) > 0 {
			// ev 随后会被释放，错误信息必须自己留一份。
			message = fmt.tprintf("%s", msg)
		}
		kind := Provider_Error_Kind.Invalid_Request
		if typ, ok := err_info.type.?; ok {
			kind = anthropic_error_type_kind(typ, message)
		} else if is_context_too_long_string(message) {
			kind = .Context_Too_Long
		}
		// 流内错误不重试：此时可能已经发出部分内容，重试会重复输出。
		return assembler_fail(a, {kind = kind, message = message, retryable = false})
	}

	typ, has_type := ev.type.?
	if !has_type || len(typ) == 0 {
		return assembler_fail(
			a,
			{kind = .Protocol, message = "SSE event without type", retryable = false},
		)
	}
	switch typ {
	case "message_start":
		return assembler_message_start(a, &ev)
	case "content_block_start":
		if !a.started {
			return assembler_fail(
				a,
				{kind = .Protocol, message = "content before message_start", retryable = false},
			)
		}
		return assembler_block_start(a, &ev)
	case "content_block_delta":
		if !a.started {
			return assembler_fail(
				a,
				{kind = .Protocol, message = "content before message_start", retryable = false},
			)
		}
		return assembler_block_delta(a, &ev)
	case "content_block_stop":
		return provider_error_none()
	case "message_delta":
		return assembler_message_delta(a, &ev)
	case "message_stop":
		return assembler_finish(a)
	case "ping":
		return provider_error_none()
	case:
		// 未知事件类型按前向兼容忽略；结构校验在 message_stop 时统一做。
		return provider_error_none()
	}
}

normalize_stop_reason :: proc(reason: string) -> (Stop_Reason, bool) {
	switch reason {
	case "end_turn", "stop_sequence":
		return .Stop, true
	case "refusal":
		platform.log_warn("provider stopped due to refusal")
		return .Stop, true
	case "tool_use":
		return .Tool_Use, true
	case "max_tokens":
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
			{kind = .Protocol, message = "received more than one message_stop", retryable = false},
		)
	}
	if !a.started {
		return assembler_fail(a, {kind = .Protocol, message = "empty response from provider", retryable = false})
	}
	finish, has_finish := a.stop_reason.?
	if !has_finish {
		return assembler_fail(a, {kind = .Protocol, message = "stream ended without stop_reason", retryable = false})
	}
	stop, ok := normalize_stop_reason(finish)
	if !ok {
		return assembler_fail(
			a,
			{kind = .Protocol, message = fmt.tprintf("unknown stop_reason %q", finish), retryable = false},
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
			{kind = .Protocol, message = "provider returned tool calls with a non-tool stop_reason", retryable = false},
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
			usage = usage_from_anthropic(a.usage),
			tool_calls = tool_calls[:],
			reasoning = string(a.reasoning[:]),
			reasoning_signature = string(a.signature[:]),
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

// Messages API 的错误正文是 {"type":"error","error":{"type","message"}}。
// 状态码是主要依据；error.type 与正文一样只用于把 400 细分出上下文超限，
// 以及在没有状态码时（流内 error 事件）分类。
provider_http_error :: proc(status: int, body: string, retry_after_ms: Maybe(int)) -> Provider_Error {
	message := strings.trim_space(body)
	parsed: Api_Error_Body
	if json.unmarshal_string(body, &parsed) == nil {
		if info, ok := parsed.error.?; ok {
			if msg, has_msg := info.message.?; has_msg && len(msg) > 0 {
				message = msg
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
	case status == 413:
		kind = .Context_Too_Long
	case status == 408 || status == 504:
		kind = .Timeout
		retryable = true
	case status == 429:
		kind = .Rate_Limit
		retryable = true
	case status == 400 || status == 422:
		if is_context_too_long_string(message) {
			kind = .Context_Too_Long
		} else {
			kind = .Invalid_Request
		}
	case status >= 500:
		kind = .Server_Error
		retryable = true
	case status >= 400:
		kind = .Invalid_Request
	case:
		kind = .Server_Error
		retryable = true
	}
	return {kind = kind, message = message, retryable = retryable, retry_after_ms = retry_after_ms}
}

// 流内 error 事件没有 HTTP 状态码，只能按 error.type 分类。
anthropic_error_type_kind :: proc(error_type, message: string) -> Provider_Error_Kind {
	switch error_type {
	case "invalid_request_error":
		if is_context_too_long_string(message) {
			return .Context_Too_Long
		}
		return .Invalid_Request
	case "authentication_error", "permission_error":
		return .Auth
	case "not_found_error":
		return .Model_Not_Found
	case "request_too_large":
		return .Context_Too_Long
	case "rate_limit_error":
		return .Rate_Limit
	case "timeout_error":
		return .Timeout
	case "overloaded_error", "api_error":
		return .Server_Error
	}
	if is_context_too_long_string(message) {
		return .Context_Too_Long
	}
	return .Invalid_Request
}

Provider :: struct {
	base_url:       string,
	api_key:        string,
	llm_timeout_ms: int,
}

provider_init :: proc(settings: ^Settings) -> Provider {
	return {
		base_url = build_messages_endpoint(settings.base_url),
		api_key = settings.api_key,
		llm_timeout_ms = settings.llm_timeout_ms,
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

// 日志里不能出现 api_key：两个鉴权 header 都只保留名字。
provider_header_for_log :: proc(line: string) -> string {
	lower, _ := strings.to_lower(line, context.temp_allocator)
	if strings.has_prefix(lower, "authorization:") {
		return "Authorization: Bearer ***"
	}
	if strings.has_prefix(lower, "x-api-key:") {
		return "x-api-key: ***"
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
	body, berr := build_messages_request_body(req^)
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

	api_key := fmt.tprintf("x-api-key: %s", p.api_key)
	user_agent := fmt.tprintf("User-Agent: ap/%s", VERSION)
	headers := [?]string {
		"Content-Type: application/json",
		"Accept: text/event-stream",
		"anthropic-version: 2023-06-01",
		user_agent,
		api_key,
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

	sse_err, _ := sse_finish(&ctx.sse, provider_sse_handler, rawptr(&a))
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
	// Messages API 没有 [DONE]，流只在 message_stop 时算完整；组装器在收到
	// message_stop 时已经写出 Provider_Message_End。
	if !a.finished {
		return assembler_fail(
			&a,
			{kind = .Network, message = "stream ended before message_stop", retryable = true},
		)
	}
	return provider_error_none()
}
