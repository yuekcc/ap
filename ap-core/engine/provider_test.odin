package engine

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

Sse_Test_Sink :: struct {
	data: [dynamic]string,
}

sse_test_handler :: proc(user: rawptr, data: string) -> bool {
	sink := (^Sse_Test_Sink)(user)
	append(&sink.data, strings.clone(data))
	return true
}

@(test)
test_sse_parser_split_lines_and_utf8 :: proc(t: ^testing.T) {
	p: Sse_Parser
	sse_parser_init(&p)
	defer sse_parser_destroy(&p)
	sink: Sse_Test_Sink

	// 一个 JSON 行被拆成多个 chunk，中文多字节也被切开。
	chunk1: []byte = transmute([]byte)string(": comment\ndata: {\"text\":\"你")
	chunk2: []byte = transmute([]byte)string("好\"}\n\ndata: [DONE]\n\n")
	testing.expect_value(t, sse_feed(&p, chunk1, sse_test_handler, &sink), Sse_Error.None)
	testing.expect_value(t, sse_feed(&p, chunk2, sse_test_handler, &sink), Sse_Error.None)
	testing.expect(t, p.done)
	testing.expect_value(t, len(sink.data), 1)
	testing.expect_value(t, sink.data[0], `{"text":"你好"}`)
}

@(test)
test_sse_parser_multiline_data_and_crlf :: proc(t: ^testing.T) {
	p: Sse_Parser
	sse_parser_init(&p)
	defer sse_parser_destroy(&p)
	sink: Sse_Test_Sink
	chunk: []byte = transmute([]byte)string("data: {\r\ndata: \"a\":1}\r\n\r\n")
	testing.expect_value(t, sse_feed(&p, chunk, sse_test_handler, &sink), Sse_Error.None)
	testing.expect_value(t, len(sink.data), 1)
	testing.expect_value(t, sink.data[0], "{\n\"a\":1}")
}

@(test)
test_sse_parser_finish_without_newline :: proc(t: ^testing.T) {
	p: Sse_Parser
	sse_parser_init(&p)
	defer sse_parser_destroy(&p)
	sink: Sse_Test_Sink
	chunk: []byte = transmute([]byte)string("data: {\"x\":1}")
	testing.expect_value(t, sse_feed(&p, chunk, sse_test_handler, &sink), Sse_Error.None)
	err, done := sse_finish(&p, sse_test_handler, &sink)
	testing.expect_value(t, err, Sse_Error.None)
	testing.expect(t, !done)
	testing.expect_value(t, len(sink.data), 1)
	testing.expect_value(t, sink.data[0], `{"x":1}`)
}

Provider_Test_Sink :: struct {
	events: [dynamic]Provider_Event,
}

provider_test_on_event :: proc(user: rawptr, event: Provider_Event) {
	sink := (^Provider_Test_Sink)(user)
	append(&sink.events, event)
}

provider_test_sink :: proc(sink: ^Provider_Test_Sink) -> Stream_Sink {
	return {user = sink, on_event = provider_test_on_event}
}

provider_test_find_end :: proc(sink: ^Provider_Test_Sink) -> (Provider_Message_End, bool) {
	for event in sink.events {
		if end, ok := event.(Provider_Message_End); ok {
			return end, true
		}
	}
	return {}, false
}

provider_test_feed :: proc(t: ^testing.T, a: ^Stream_Assembler, events: []string) {
	for event in events {
		testing.expect_value(t, assembler_feed(a, event).kind, Provider_Error_Kind.None)
	}
}

@(test)
test_assembler_text_streaming :: proc(t: ^testing.T) {
	a: Stream_Assembler
	assembler_init(&a, {}, "fallback-model")
	defer assembler_destroy(&a)
	sink: Provider_Test_Sink
	a.sink = provider_test_sink(&sink)

	provider_test_feed(
		t,
		&a,
		[]string {
			`{"type":"message_start","message":{"id":"msg_1","model":"hy3","content":[],"usage":{"input_tokens":12,"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"output_tokens":0}}}`,
			`{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}`,
			`{"type":"ping"}`,
			`{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"先读文件"}}`,
			`{"type":"content_block_stop","index":0}`,
			`{"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"input_tokens":12,"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"output_tokens":3}}`,
			`{"type":"message_stop"}`,
		},
	)
	testing.expect(t, a.finished)
	end, found := provider_test_find_end(&sink)
	testing.expect(t, found)
	testing.expect_value(t, end.message_id, "msg_1")
	testing.expect_value(t, end.stop_reason, Stop_Reason.Stop)
	testing.expect_value(t, end.text, "先读文件")
	testing.expect_value(t, len(end.tool_calls), 0)

	text_count := 0
	for event in sink.events {
		if _, ok := event.(Provider_Text_Delta); ok {
			text_count += 1
		}
	}
	testing.expect_value(t, text_count, 1)
}

@(test)
test_assembler_tool_call_streaming_and_usage :: proc(t: ^testing.T) {
	a: Stream_Assembler
	assembler_init(&a, {}, "fallback-model")
	defer assembler_destroy(&a)
	sink: Provider_Test_Sink
	a.sink = provider_test_sink(&sink)

	provider_test_feed(
		t,
		&a,
		[]string {
			`{"type":"message_start","message":{"id":"msg_2","model":"hy3","content":[],"usage":{"input_tokens":10,"cache_read_input_tokens":3,"cache_creation_input_tokens":0,"output_tokens":0}}}`,
			`{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}`,
			`{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"先读文件"}}`,
			`{"type":"content_block_stop","index":0}`,
			`{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"call_1","name":"read_file","input":{}}}`,
			`{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"file_"}}`,
			`{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"path\":\"a.txt\"}"}}`,
			`{"type":"content_block_stop","index":1}`,
			`{"type":"message_delta","delta":{"stop_reason":"tool_use","stop_sequence":null},"usage":{"input_tokens":10,"cache_read_input_tokens":3,"cache_creation_input_tokens":0,"output_tokens":5,"output_tokens_details":{"thinking_tokens":2}}}`,
			`{"type":"message_stop"}`,
		},
	)
	end, found := provider_test_find_end(&sink)
	testing.expect(t, found)
	testing.expect_value(t, end.message_id, "msg_2")
	testing.expect_value(t, end.stop_reason, Stop_Reason.Tool_Use)
	testing.expect_value(t, len(end.tool_calls), 1)
	testing.expect_value(t, end.tool_calls[0].id, "call_1")
	testing.expect_value(t, end.tool_calls[0].name, "read_file")
	json_expect(t, end.tool_calls[0].input.(json.Object)["file_path"], json.String("a.txt"))
	testing.expect_value(t, end.text, "先读文件")

	// 统一 Usage 的 input_tokens 含 cached：10 未命中 + 3 命中 = 13。
	testing.expect_value(t, end.usage.input_tokens.?, 13)
	testing.expect_value(t, end.usage.output_tokens.?, 5)
	testing.expect_value(t, end.usage.cached_tokens.?, 3)
	testing.expect_value(t, end.usage.reasoning_tokens.?, 2)
	testing.expect_value(t, end.usage.total_tokens.?, 18)

	tool_end_count := 0
	for event in sink.events {
		if _, ok := event.(Provider_Tool_End); ok {
			tool_end_count += 1
		}
	}
	testing.expect_value(t, tool_end_count, 1)
}

@(test)
test_assembler_thinking_signature_round_trip :: proc(t: ^testing.T) {
	a: Stream_Assembler
	assembler_init(&a, {}, "m")
	defer assembler_destroy(&a)
	sink: Provider_Test_Sink
	a.sink = provider_test_sink(&sink)

	provider_test_feed(
		t,
		&a,
		[]string {
			`{"type":"message_start","message":{"id":"msg_3","model":"m","content":[],"usage":{"input_tokens":1,"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"output_tokens":0}}}`,
			`{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}`,
			`{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"想一下"}}`,
			`{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig-abc"}}`,
			`{"type":"content_block_stop","index":0}`,
			`{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}`,
			`{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"好"}}`,
			`{"type":"content_block_stop","index":1}`,
			`{"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"input_tokens":1,"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"output_tokens":2}}`,
			`{"type":"message_stop"}`,
		},
	)
	end, found := provider_test_find_end(&sink)
	testing.expect(t, found)
	testing.expect_value(t, end.reasoning, "想一下")
	testing.expect_value(t, end.reasoning_signature, "sig-abc")
	testing.expect_value(t, end.text, "好")
}

@(test)
test_assembler_without_usage :: proc(t: ^testing.T) {
	a: Stream_Assembler
	assembler_init(&a, {}, "m")
	defer assembler_destroy(&a)
	sink: Provider_Test_Sink
	a.sink = provider_test_sink(&sink)
	provider_test_feed(
		t,
		&a,
		[]string {
			`{"type":"message_start","message":{"id":"x","model":"m","content":[]}}`,
			`{"type":"content_block_start","index":0,"content_block":{"type":"text","text":"hi"}}`,
			`{"type":"message_delta","delta":{"stop_reason":"max_tokens","stop_sequence":null}}`,
			`{"type":"message_stop"}`,
		},
	)
	end, found := provider_test_find_end(&sink)
	testing.expect(t, found)
	testing.expect_value(t, end.stop_reason, Stop_Reason.Max_Tokens)
	testing.expect_value(t, end.usage.input_tokens, Maybe(int)(nil))
	testing.expect_value(t, end.usage.total_tokens, Maybe(int)(nil))
}

@(test)
test_assembler_refusal_and_stop_sequence :: proc(t: ^testing.T) {
	cases := [?]struct {
		reason:   string,
		expected: Stop_Reason,
	} {
		{"refusal", .Stop},
		{"stop_sequence", .Stop},
		{"end_turn", .Stop},
	}
	for c in cases {
		a: Stream_Assembler
		assembler_init(&a, {}, "m")
		sink: Provider_Test_Sink
		a.sink = provider_test_sink(&sink)
		provider_test_feed(
			t,
			&a,
			[]string {
				`{"type":"message_start","message":{"id":"x","model":"m","content":[]}}`,
				`{"type":"content_block_start","index":0,"content_block":{"type":"text","text":"a"}}`,
				fmt.tprintf(`{{"type":"message_delta","delta":{{"stop_reason":%q}}}}`, c.reason),
				`{"type":"message_stop"}`,
			},
		)
		end, found := provider_test_find_end(&sink)
		testing.expect(t, found)
		testing.expect_value(t, end.stop_reason, c.expected)
		assembler_destroy(&a)
	}
}

@(test)
test_assembler_protocol_errors :: proc(t: ^testing.T) {
	cases := []struct {
		events: []string,
		kind:   Provider_Error_Kind,
	} {
		{
			events = []string{
				`{"type":"message_start","message":{"id":"x","model":"m","content":[]}}`,
				`{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"c","name":"bash","input":{}}}`,
				`{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{bad"}}`,
				`{"type":"message_delta","delta":{"stop_reason":"tool_use"}}`,
				`{"type":"message_stop"}`,
			},
			kind = .Protocol,
		},
		{
			// 流在 message_delta 后直接结束：组装收尾是调用方的事，这里只有
			// message_stop 会触发收尾，因此残留的 message_delta 不产生结束事件。
			events = []string{
				`{"type":"message_start","message":{"id":"x","model":"m","content":[]}}`,
				`{"type":"message_delta","delta":{"stop_reason":"end_turn"}}`,
			},
			kind = .None,
		},
		{
			events = []string{
				`{"type":"message_start","message":{"id":"x","model":"m","content":[]}}`,
				`{"type":"message_delta","delta":{"stop_reason":"wat"}}`,
				`{"type":"message_stop"}`,
			},
			kind = .Protocol,
		},
		{
			events = []string{
				`{"type":"message_start","message":{"id":"x","model":"m","content":[]}}`,
				`{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"c","name":"bash","input":{}}}`,
				`{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{}"}}`,
				`{"type":"message_delta","delta":{"stop_reason":"end_turn"}}`,
				`{"type":"message_stop"}`,
			},
			kind = .Protocol,
		},
		{
			events = []string{
				`{"type":"message_start","message":{"id":"x","model":"m","content":[]}}`,
				`{"type":"content_block_start","index":0,"content_block":{"type":"text","text":"a"}}`,
				`{"type":"message_stop"}`,
			},
			kind = .Protocol,
		},
		{
			events = []string{`{"type":"message_stop"}`},
			kind = .Protocol,
		},
	}
	for c in cases {
		a: Stream_Assembler
		assembler_init(&a, {}, "m")
		sink: Provider_Test_Sink
		a.sink = provider_test_sink(&sink)
		for event in c.events {
			_ = assembler_feed(&a, event)
		}
		testing.expect_value(t, a.last_error.kind, c.kind)
		assembler_destroy(&a)
	}
}

@(test)
test_assembler_stream_error_event :: proc(t: ^testing.T) {
	a: Stream_Assembler
	assembler_init(&a, {}, "m")
	defer assembler_destroy(&a)

	err := assembler_feed(
		&a,
		`{"type":"error","error":{"type":"rate_limit_error","message":"slow down"}}`,
	)
	testing.expect_value(t, err.kind, Provider_Error_Kind.Rate_Limit)
	testing.expect_value(t, err.retryable, false)
	testing.expect_value(t, err.message, "slow down")

	a2: Stream_Assembler
	assembler_init(&a2, {}, "m")
	defer assembler_destroy(&a2)
	err2 := assembler_feed(
		&a2,
		`{"type":"error","error":{"type":"invalid_request_error","message":"maximum context length exceeded"}}`,
	)
	testing.expect_value(t, err2.kind, Provider_Error_Kind.Context_Too_Long)
}

@(test)
test_provider_http_error_mapping :: proc(t: ^testing.T) {
	e1 := provider_http_error(401, `{"type":"error","error":{"type":"authentication_error","message":"bad key"}}`, nil)
	testing.expect_value(t, e1.kind, Provider_Error_Kind.Auth)
	testing.expect_value(t, e1.retryable, false)
	testing.expect_value(t, e1.message, "bad key")

	e2 := provider_http_error(404, `{"type":"error","error":{"type":"not_found_error","message":"model missing"}}`, nil)
	testing.expect_value(t, e2.kind, Provider_Error_Kind.Model_Not_Found)

	e3 := provider_http_error(429, `{"type":"error","error":{"type":"rate_limit_error","message":"slow down"}}`, 2000)
	testing.expect_value(t, e3.kind, Provider_Error_Kind.Rate_Limit)
	testing.expect_value(t, e3.retryable, true)
	testing.expect_value(t, e3.retry_after_ms.?, 2000)

	e4 := provider_http_error(503, `{"type":"error","error":{"type":"overloaded_error","message":"boom"}}`, nil)
	testing.expect_value(t, e4.kind, Provider_Error_Kind.Server_Error)
	testing.expect_value(t, e4.retryable, true)

	e5 := provider_http_error(400, `{"type":"error","error":{"type":"invalid_request_error","message":"maximum context length exceeded"}}`, nil)
	testing.expect_value(t, e5.kind, Provider_Error_Kind.Context_Too_Long)
	testing.expect_value(t, e5.retryable, false)

	e6 := provider_http_error(400, `{"type":"error","error":{"type":"invalid_request_error","message":"bad parameter"}}`, nil)
	testing.expect_value(t, e6.kind, Provider_Error_Kind.Invalid_Request)

	e7 := provider_http_error(413, `{"type":"error","error":{"type":"request_too_large","message":"too big"}}`, nil)
	testing.expect_value(t, e7.kind, Provider_Error_Kind.Context_Too_Long)

	e8 := provider_http_error(504, `{"type":"error","error":{"type":"timeout_error","message":"timeout"}}`, nil)
	testing.expect_value(t, e8.kind, Provider_Error_Kind.Timeout)
	testing.expect_value(t, e8.retryable, true)

	// 非 JSON 正文退回原文，空正文退回状态码。
	e9 := provider_http_error(502, "bad gateway", nil)
	testing.expect_value(t, e9.message, "bad gateway")
	e10 := provider_http_error(500, "  ", nil)
	testing.expect_value(t, e10.message, "HTTP 500")
}

@(test)
test_messages_request_body_shape :: proc(t: ^testing.T) {
	messages := []Chat_Message {
		{role = "system", content = "sys"},
		{role = "user", content = "hi"},
		{
			role = "assistant",
			content = "need the file",
			reasoning_content = "think",
			reasoning_signature = "sig-1",
			tool_calls = []Chat_Tool_Call {
				{
					id = "call_1",
					function = Chat_Tool_Function{name = "read_file", arguments = `{"file_path":"a.txt"}`},
				},
				{
					id = "call_2",
					function = Chat_Tool_Function{name = "bash", arguments = `{"command":"ls"}`},
				},
			},
		},
		{role = "tool", content = "ok", tool_call_id = "call_1"},
		{role = "tool", content = "listed", tool_call_id = "call_2"},
	}
	params := make(json.Object)
	params["type"] = json.String("object")
	tools := []Tool_Def {
		{
			type = "function",
			function = Function_Def {
				name = "read_file",
				description = "read",
				parameters = params,
			},
		},
	}
	body, err := build_messages_request_body(
		{
			model = "m",
			messages = messages,
			tools = tools,
			max_tokens = 123,
			reasoning_effort = "max",
		},
	)
	testing.expect_value(t, err.kind, Error_Kind.None)
	value, perr := json.parse_string(string(body), .JSON, true)
	testing.expect_value(t, perr, nil)
	defer json.destroy_value(value)
	obj := value.(json.Object)
	json_expect(t, obj["model"], json.String("m"))
	json_expect(t, obj["max_tokens"], json.Integer(123))
	json_expect(t, obj["stream"], json.Boolean(true))
	json_expect(t, obj["system"], json.String("sys"))
	json_expect(t, obj["tool_choice"].(json.Object)["type"], json.String("auto"))
	json_expect(t, obj["output_config"].(json.Object)["effort"], json.String("max"))
	// 思考只由 effort 控制，请求里没有 thinking 字段。
	_, has_thinking := obj["thinking"]
	testing.expect(t, !has_thinking)
	// 工具省略 type，参数 schema 直接叫 input_schema。
	tool := obj["tools"].(json.Array)[0].(json.Object)
	json_expect(t, tool["name"], json.String("read_file"))
	json_expect(t, tool["description"], json.String("read"))
	json_expect(t, tool["input_schema"].(json.Object)["type"], json.String("object"))
	_, has_tool_type := tool["type"]
	testing.expect(t, !has_tool_type)

	msgs := obj["messages"].(json.Array)
	testing.expect_value(t, len(msgs), 3)
	json_expect(t, msgs[0].(json.Object)["role"], json.String("user"))

	assistant := msgs[1].(json.Object)
	json_expect(t, assistant["role"], json.String("assistant"))
	blocks := assistant["content"].(json.Array)
	testing.expect_value(t, len(blocks), 4)
	// 思考块必须在最前面，并带上签名。
	thinking := blocks[0].(json.Object)
	json_expect(t, thinking["type"], json.String("thinking"))
	json_expect(t, thinking["thinking"], json.String("think"))
	json_expect(t, thinking["signature"], json.String("sig-1"))
	json_expect(t, blocks[1].(json.Object)["type"], json.String("text"))
	tool_use := blocks[2].(json.Object)
	json_expect(t, tool_use["type"], json.String("tool_use"))
	json_expect(t, tool_use["id"], json.String("call_1"))
	json_expect(t, tool_use["input"].(json.Object)["file_path"], json.String("a.txt"))

	// 两个连续的 tool 结果合并进同一条 user 消息。
	results := msgs[2].(json.Object)
	json_expect(t, results["role"], json.String("user"))
	parts := results["content"].(json.Array)
	testing.expect_value(t, len(parts), 2)
	json_expect(t, parts[0].(json.Object)["type"], json.String("tool_result"))
	json_expect(t, parts[0].(json.Object)["tool_use_id"], json.String("call_1"))
	json_expect(t, parts[1].(json.Object)["tool_use_id"], json.String("call_2"))

	plain, _ := build_messages_request_body({model = "m", messages = messages[:2], max_tokens = 1})
	plain_value, plain_perr := json.parse_string(string(plain), .JSON, true)
	testing.expect_value(t, plain_perr, nil)
	if plain_perr != nil {
		return
	}
	defer json.destroy_value(plain_value)
	plain_obj := plain_value.(json.Object)
	_, has_tools := plain_obj["tools"]
	testing.expect(t, !has_tools)
	_, has_choice := plain_obj["tool_choice"]
	testing.expect(t, !has_choice)
	_, plain_has_thinking := plain_obj["thinking"]
	testing.expect(t, !plain_has_thinking)
	_, has_effort := plain_obj["output_config"]
	testing.expect(t, !has_effort)
}

// 思考只由 effort 控制：none 原样发给 output_config，不再发送 thinking 字段。
@(test)
test_messages_request_body_reasoning_effort_none :: proc(t: ^testing.T) {
	messages := []Chat_Message{{role = "user", content = "hi"}}
	body, err := build_messages_request_body(
		{model = "m", messages = messages, max_tokens = 16, reasoning_effort = "none"},
	)
	testing.expect_value(t, err.kind, Error_Kind.None)
	value, perr := json.parse_string(string(body), .JSON, true)
	testing.expect_value(t, perr, nil)
	if perr != nil {
		return
	}
	defer json.destroy_value(value)
	obj := value.(json.Object)
	json_expect(t, obj["output_config"].(json.Object)["effort"], json.String("none"))
	_, has_thinking := obj["thinking"]
	testing.expect(t, !has_thinking)
}

@(test)
test_messages_request_body_images_inside_tool_result :: proc(t: ^testing.T) {
	messages := []Chat_Message {
		{role = "system", content = "sys"},
		{
			role = "assistant",
			tool_calls = []Chat_Tool_Call {
				{id = "call_img", function = Chat_Tool_Function{name = "read_file", arguments = `{}`}},
			},
		},
		{
			role = "tool",
			content = "[image pixel.png]",
			tool_call_id = "call_img",
			images = []Chat_Image {
				{name = "pixel.png", mime_type = "image/png", data = []byte{1, 2, 3, 4}},
			},
		},
	}
	body, err := build_messages_request_body({model = "m", messages = messages, max_tokens = 16})
	testing.expect_value(t, err.kind, Error_Kind.None)
	value, perr := json.parse_string(string(body), .JSON, true)
	testing.expect_value(t, perr, nil)
	if perr != nil {
		return
	}
	defer json.destroy_value(value)
	msgs := value.(json.Object)["messages"].(json.Array)
	testing.expect_value(t, len(msgs), 2)

	user := msgs[1].(json.Object)
	json_expect(t, user["role"], json.String("user"))
	result := user["content"].(json.Array)[0].(json.Object)
	json_expect(t, result["type"], json.String("tool_result"))
	json_expect(t, result["tool_use_id"], json.String("call_img"))
	parts := result["content"].(json.Array)
	testing.expect_value(t, len(parts), 2)
	json_expect(t, parts[0].(json.Object)["text"], json.String("[image pixel.png]"))
	image := parts[1].(json.Object)
	json_expect(t, image["type"], json.String("image"))
	source := image["source"].(json.Object)
	json_expect(t, source["type"], json.String("base64"))
	json_expect(t, source["media_type"], json.String("image/png"))
}

@(test)
test_messages_request_body_preserves_unicode :: proc(t: ^testing.T) {
	messages := []Chat_Message {
		{role = "system", content = "系统"},
		{role = "user", content = "中文请求"},
	}
	body, err := build_messages_request_body({model = "m", messages = messages, max_tokens = 16})
	testing.expect_value(t, err.kind, Error_Kind.None)
	text := string(body)
	testing.expect(t, test_contains(text, "中文请求"))
	testing.expect(t, test_contains(text, "系统"))
	testing.expect(t, !test_contains(text, `\u4e2d`))
}

@(test)
test_messages_endpoint_building :: proc(t: ^testing.T) {
	testing.expect_value(
		t,
		build_messages_endpoint("https://api.deepseek.com/anthropic"),
		"https://api.deepseek.com/anthropic/v1/messages",
	)
	testing.expect_value(
		t,
		build_messages_endpoint("https://api.deepseek.com/anthropic/"),
		"https://api.deepseek.com/anthropic/v1/messages",
	)
	testing.expect_value(
		t,
		build_messages_endpoint("https://api.anthropic.com/v1"),
		"https://api.anthropic.com/v1/messages",
	)
	testing.expect_value(
		t,
		build_messages_endpoint("https://x/anthropic/v1/messages"),
		"https://x/anthropic/v1/messages",
	)
}

@(test)
test_context_too_long_detection :: proc(t: ^testing.T) {
	testing.expect(t, is_context_too_long_string("This model's maximum context length is 8192 tokens"))
	testing.expect(t, is_context_too_long_string("context_length_exceeded"))
	testing.expect(t, !is_context_too_long_string("bad request"))
}

// 一个回答会拆成上千个 SSE 事件，每个事件都要 JSON 解析一次。
// 如果解析结果不释放，内存会随事件数线性泄漏；这里断言净增长
// 只应接近必须保留的文本缓冲。
@(test)
test_assembler_feed_does_not_leak_per_chunk :: proc(t: ^testing.T) {
	ta: mem.Tracking_Allocator
	mem.tracking_allocator_init(&ta, context.allocator)
	old := context.allocator
	context.allocator = mem.tracking_allocator(&ta)

	a: Stream_Assembler
	assembler_init(&a, {}, "m")
	_ = assembler_feed(
		&a,
		`{"type":"message_start","message":{"id":"c1","model":"m","content":[],"usage":{"input_tokens":1,"output_tokens":0}}}`,
	)
	_ = assembler_feed(&a, `{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}`)

	CHUNKS :: 500
	before := ta.current_memory_allocated
	for i in 0 ..< CHUNKS {
		chunk := fmt.tprintf(
			`{{"type":"content_block_delta","index":0,"delta":{{"type":"text_delta","text":"token %d 文本"}}}}`,
			i,
		)
		testing.expect_value(t, assembler_feed(&a, chunk).kind, Provider_Error_Kind.None)
	}
	after := ta.current_memory_allocated
	retained := after - before

	assembler_destroy(&a)
	context.allocator = old
	mem.tracking_allocator_destroy(&ta)

	// 必须留下的只有 a.text 里的字节（约 20 字节/事件）加上扩容余量。
	testing.expectf(
		t,
		retained < CHUNKS * 64,
		"per-chunk retained memory is %d bytes; SSE chunk 的解析结果没有被释放",
		retained / CHUNKS,
	)
}

@(test)
test_provider_header_for_log_masks_api_key :: proc(t: ^testing.T) {
	testing.expect_value(
		t,
		provider_header_for_log("Authorization: Bearer sk-secret"),
		"Authorization: Bearer ***",
	)
	testing.expect_value(
		t,
		provider_header_for_log("authorization: Basic dXNlcg=="),
		"Authorization: Bearer ***",
	)
	testing.expect_value(t, provider_header_for_log("x-api-key: sk-secret"), "x-api-key: ***")
	testing.expect_value(t, provider_header_for_log("X-Api-Key: sk-secret"), "x-api-key: ***")
	testing.expect_value(
		t,
		provider_header_for_log("Content-Type: application/json"),
		"Content-Type: application/json",
	)
}

@(test)
test_provider_trace_stops_at_limit :: proc(t: ^testing.T) {
	ctx := Stream_Context{}
	defer delete(ctx.trace)

	chunk := make([]byte, PROVIDER_TRACE_MAX_BYTES + 10)
	defer delete(chunk)
	provider_trace_append(&ctx, chunk)
	testing.expect_value(t, len(ctx.trace), PROVIDER_TRACE_MAX_BYTES)
	testing.expect(t, ctx.trace_truncated)

	provider_trace_append(&ctx, chunk)
	testing.expect_value(t, len(ctx.trace), PROVIDER_TRACE_MAX_BYTES)
}
