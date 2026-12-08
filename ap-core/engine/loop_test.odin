package engine

import "../platform"
import "../tool"

import "base:runtime"
import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

LOOP_POISON_BYTE :: 0xAB

Fake_Response :: struct {
	text:        string,
	tool_name:   string,
	tool_id:     string,
	tool_input:  json.Value,
	stop:        Stop_Reason,
	usage:       Usage,
	error:       Provider_Error,
	emit_text:   bool,
	reasoning:   string,
	reasoning_signature: string,
}

Fake_Provider :: struct {
	responses: []Fake_Response,
	index:     int,
}

// 测试替身必须是全局值而不是指向测试栈帧的指针：fake_provider_call 没有 user data 参数，
// 只能读包级状态；存指针会让它在测试返回后悬空。
fake_provider_state: Fake_Provider

fake_provider_call :: proc(
	p: ^Provider,
	req: ^Chat_Message_Request,
	sink: Stream_Sink,
	cancel: ^platform.Cancel_Token,
) -> Provider_Error {
	state := &fake_provider_state
	if state.index >= len(state.responses) {
		return {kind = .Protocol, message = "fake provider exhausted", retryable = false}
	}
	response := state.responses[state.index]
	state.index += 1
	if response.error.kind != .None {
		return response.error
	}
	message_id := fmt.tprintf("fake-%d", state.index)
	emit_provider_event(sink, Provider_Message_Start{model = "fake", message_id = message_id})
	if len(response.text) > 0 {
		emit_provider_event(sink, Provider_Text_Delta{text = response.text})
	}
	calls := make([dynamic]Assembled_Tool_Call, 0, 1)
	if response.stop == .Tool_Use {
		// 真实 provider 用 context.allocator 解析参数树并把它交给 loop 回收。
		// 测试里的 tool_input 是手写 map，键是字符串字面量；必须深拷成由
		// context.allocator 拥有的树，否则 loop 释放键时会 free 字面量。
		append(
			&calls,
			Assembled_Tool_Call {
				id = response.tool_id,
				name = response.tool_name,
				input = json.clone_value(response.tool_input),
			},
		)
	}
	emit_provider_event(
		sink,
		Provider_Message_End {
			message_id = message_id,
			stop_reason = response.stop,
			usage = response.usage,
			tool_calls = calls[:],
			reasoning = response.reasoning,
			reasoning_signature = response.reasoning_signature,
			text = response.text,
		},
	)
	return provider_error_none()
}

LOOP_TEST_IMAGE: string : "\x89PNG\r\n\x1a\n"

loop_test_bash_exec :: proc(user: rawptr, args: json.Value, ctx: ^tool.Tool_Context) -> tool.Tool_Result {
	obj, _ := args.(json.Object)
	command, _ := obj["command"].(json.String)
	text := "hello\n"
	if strings.contains(string(command), "120000") {
		b := strings.builder_make()
		for _ in 0 ..< 120000 {
			strings.write_byte(&b, 'x')
		}
		text = strings.to_string(b)
	}
	if strings.contains(string(command), "return-image") {
		data := make([]byte, len(LOOP_TEST_IMAGE))
		copy(data, transmute([]byte)LOOP_TEST_IMAGE)
		images := make([]tool.Tool_Image, 1)
		images[0] = {
			name      = "pixel.png",
			mime_type = "image/png",
			data      = data,
		}
		return {ok = true, content = "[image pixel.png]", exit_code = 0, images = images}
	}
	return {ok = true, content = text, exit_code = 0}
}

loop_test_write_exec :: proc(user: rawptr, args: json.Value, ctx: ^tool.Tool_Context) -> tool.Tool_Result {
	obj, _ := args.(json.Object)
	path_value, _ := obj["file_path"].(json.String)
	content_value, _ := obj["content"].(json.String)
	_ = os.write_entire_file_from_bytes(string(path_value), transmute([]byte)string(content_value))
	return {ok = true, content = "written"}
}

loop_test_registry :: proc() -> tool.Registry {
	tools := make([]tool.Tool, 2)
	tools[0] = {
		name = "bash",
		description = "bash",
		parameters_json = `{"type":"object"}`,
		execute = loop_test_bash_exec,
	}
	tools[1] = {
		name = "write_file",
		description = "write_file",
		parameters_json = `{"type":"object"}`,
		execute = loop_test_write_exec,
	}
	registry, _ := tool.registry_init(tools)
	return registry
}

loop_test_setup :: proc(t: ^testing.T, name: string) -> (Loop, tool.Tool_Context, string) {
	dir := test_temp_dir(name)
	project, perr := platform.open_project(fmt.tprintf("%s/config", dir), dir)
	testing.expect(t, platform.is_ok(perr))
	settings := new(Settings)
	settings^ = settings_defaults()
	store := new(Transcript_Store)
	store_value, serr := new_transcript_store(project, fmt.tprintf("sess-%s", name), settings)
	store^ = store_value
	testing.expect_value(t, serr.kind, Error_Kind.None)
	h := make_header(store, "session_start")
	start := Session_Start_Event {
		header = h,
		session_id = store.session_id,
		content = "system prompt",
		role = "system",
		cwd = project.root,
		model = "fake",
		provider = PROVIDER_NAME,
		agent_name = "general",
	}
	testing.expect_value(t, transcript_append(store, start).kind, Error_Kind.None)
	events, rerr := transcript_read_all(project, store.session_id)
	testing.expect_value(t, rerr.kind, Error_Kind.None)

	cancel := new(platform.Cancel_Token)
	tool_ctx := tool.Tool_Context {
		cwd = dir,
		project = project,
		cancel = cancel,
		session_id = store.session_id,
		agent_name = "general",
	}
	active := make([]string, 2)
	active[0] = "bash"
	active[1] = "write_file"
	loop := loop_init(
		project,
		settings,
		store,
		loop_test_registry(),
		active,
		"fake",
		"general",
		store.session_id,
		5,
		100,
		cancel,
		events,
		{},
	)
	loop.provider_call = fake_provider_call
	loop.sleep_fn = proc(ms: int) {}
	return loop, tool_ctx, dir
}

loop_test_finish :: proc(l: ^Loop, dir: string) {
	transcript_close(l.store)
	loop_destroy(l)
	test_cleanup(dir)
}

@(test)
test_loop_blobs_large_tool_output :: proc(t: ^testing.T) {
	loop, _, dir := loop_test_setup(t, "loop-blob-output")
	args := make(json.Object)
	// 单行 120KB：不触发 bash 的 2000 行分页，但超过 blob_threshold_bytes。
	args["command"] = json.String("head -c 120000 /dev/zero | tr '\\0' x")
	state := Fake_Provider {
		responses = []Fake_Response {
			{tool_name = "bash", tool_id = "call_out", tool_input = args, stop = .Tool_Use},
			{text = "done", stop = .Stop},
		},
	}
	fake_provider_state = state
	defer fake_provider_state = {}
	result := loop_run_turn(&loop, "run big output")
	testing.expect_value(t, result.error_kind, Error_Kind.None)
	events, _ := transcript_read_all(loop.project, loop.session_id)
	found_ref := false
	found_size := 0
	for ev in events {
		if ev.type != "tool_execution_end" {
			continue
		}
		end: Tool_Execution_End_Event
		json.unmarshal_string(ev.line, &end)
		if ref, ok := end.content_ref.?; ok {
			found_ref = true
			data, berr := blob_read(loop.project, ref)
			testing.expect_value(t, berr.kind, Error_Kind.None)
			found_size = len(data)
		}
	}
	testing.expect(t, found_ref)
	testing.expect(t, found_size > 100000)
	loop_test_finish(&loop, dir)
}

@(test)
test_loop_persists_tool_images :: proc(t: ^testing.T) {
	loop, _, dir := loop_test_setup(t, "loop-image")
	args := make(json.Object)
	args["command"] = json.String("return-image")
	state := Fake_Provider {
		responses = []Fake_Response {
			{tool_name = "bash", tool_id = "call_image", tool_input = args, stop = .Tool_Use},
			{text = "done", stop = .Stop},
		},
	}
	fake_provider_state = state
	defer fake_provider_state = {}
	result := loop_run_turn(&loop, "read an image")
	testing.expect_value(t, result.fatal_error, "")
	testing.expect_value(t, result.error_kind, Error_Kind.None)

	events, _ := transcript_read_all(loop.project, loop.session_id)
	found := false
	for ev in events {
		if ev.type != "tool_execution_end" {
			continue
		}
		end: Tool_Execution_End_Event
		json.unmarshal_string(ev.line, &end)
		if len(end.images) != 1 {
			continue
		}
		found = true
		testing.expect_value(t, end.images[0].mime_type, "image/png")
		testing.expect_value(t, end.images[0].name, "pixel.png")
		data, berr := blob_read(loop.project, end.images[0].ref)
		testing.expect_value(t, berr.kind, Error_Kind.None)
		testing.expect_value(t, len(data), 8)
		delete(data)
	}
	testing.expect(t, found)

	messages, merr := project_messages(loop.project, events)
	testing.expect_value(t, merr.kind, Error_Kind.None)
	found_message := false
	for msg in messages {
		if len(msg.images) == 1 {
			found_message = true
			testing.expect_value(t, len(msg.images[0].data), 8)
		}
	}
	testing.expect(t, found_message)
	loop_test_finish(&loop, dir)
}

@(test)
test_loop_blobs_large_tool_input :: proc(t: ^testing.T) {
	loop, _, dir := loop_test_setup(t, "loop-blob-input")
	target := fmt.tprintf("%s/big.txt", dir)
	big := strings.repeat("z", 120000)
	args := make(json.Object)
	args["file_path"] = json.String(target)
	args["content"] = json.String(big)
	state := Fake_Provider {
		responses = []Fake_Response {
			{tool_name = "write_file", tool_id = "call_big", tool_input = args, stop = .Tool_Use},
			{text = "done", stop = .Stop},
		},
	}
	fake_provider_state = state
	defer fake_provider_state = {}
	result := loop_run_turn(&loop, "write big")
	testing.expect_value(t, result.error_kind, Error_Kind.None)
	testing.expect(t, os.exists(target))
	info, serr := os.stat(target, context.allocator)
	testing.expect_value(t, serr, nil)
	testing.expect_value(t, info.size, i64(len(big)))

	events, _ := transcript_read_all(loop.project, loop.session_id)
	found_input_ref := false
	found_start_ref := false
	for ev in events {
		if ev.type == "message_end" {
			msg: Message_End_Event
			json.unmarshal_string(ev.line, &msg)
			for block in msg.content {
				if block.type == "tool_use" && block.input_ref != nil {
					found_input_ref = true
				}
			}
		}
		if ev.type == "tool_execution_start" {
			start: Tool_Execution_Start_Event
			json.unmarshal_string(ev.line, &start)
			if start.args_ref != nil {
				found_start_ref = true
			}
		}
	}
	testing.expect(t, found_input_ref)
	testing.expect(t, found_start_ref)
	loop_test_finish(&loop, dir)
}

@(test)
test_loop_text_stop :: proc(t: ^testing.T) {
	loop, _, dir := loop_test_setup(t, "loop-text")
	state := Fake_Provider {
		responses = []Fake_Response{{text = "hello", stop = .Stop, usage = Usage{input_tokens = 3, output_tokens = 2}}},
	}
	fake_provider_state = state
	defer fake_provider_state = {}
	result := loop_run_turn(&loop, "hi")
	testing.expect_value(t, result.error_kind, Error_Kind.None)
	testing.expect_value(t, result.stop_reason, "stop")
	testing.expect_value(t, result.result_text, "hello")
	testing.expect_value(t, result.num_steps, 1)
	testing.expect_value(t, result.usage.input_tokens.?, 3)

	events, _ := transcript_read_all(loop.project, loop.session_id)
	types := make([dynamic]string, 0, len(events))
	for ev in events {
		append(&types, ev.type)
	}
	testing.expect_value(t, len(events), 7)
	testing.expect_value(t, types[0], "session_start")
	testing.expect_value(t, types[1], "user_message")
	testing.expect_value(t, types[2], "turn_start")
	testing.expect_value(t, types[3], "step_start")
	testing.expect_value(t, types[4], "message_start")
	testing.expect_value(t, types[5], "message_end")
	testing.expect_value(t, types[6], "turn_end")
	loop_test_finish(&loop, dir)
}

// thinking 签名是 Messages API 的硬要求：写入 transcript，恢复后重新投影，
// 下一轮才能把同一个 thinking 块回传给服务端。
@(test)
test_loop_persists_reasoning_signature :: proc(t: ^testing.T) {
	loop, _, dir := loop_test_setup(t, "loop-signature")
	state := Fake_Provider {
		responses = []Fake_Response {
			{text = "hi", stop = .Stop, reasoning = "think", reasoning_signature = "sig-1"},
		},
	}
	fake_provider_state = state
	defer fake_provider_state = {}
	result := loop_run_turn(&loop, "hi")
	testing.expect_value(t, result.error_kind, Error_Kind.None)

	events, _ := transcript_read_all(loop.project, loop.session_id)
	found := false
	for ev in events {
		if ev.type != "message_end" {
			continue
		}
		end: Message_End_Event
		json.unmarshal_string(ev.line, &end)
		found = true
		testing.expect_value(t, end.reasoning.?, "think")
		testing.expect_value(t, end.reasoning_signature.?, "sig-1")
	}
	testing.expect(t, found)
	loop_test_finish(&loop, dir)
}

@(test)
test_loop_tool_use_then_stop :: proc(t: ^testing.T) {
	loop, _, dir := loop_test_setup(t, "loop-tool")
	target := fmt.tprintf("%s/note.txt", dir)
	args := make(json.Object)
	args["file_path"] = json.String(target)
	args["content"] = json.String("written by tool")
	state := Fake_Provider {
		responses = []Fake_Response {
			{
				tool_name = "write_file",
				tool_id = "call_1",
				tool_input = args,
				stop = .Tool_Use,
			},
			{text = "done", stop = .Stop},
		},
	}
	fake_provider_state = state
	defer fake_provider_state = {}
	result := loop_run_turn(&loop, "write a file")
	testing.expect_value(t, result.error_kind, Error_Kind.None)
	testing.expect_value(t, result.stop_reason, "stop")
	testing.expect_value(t, result.result_text, "done")
	testing.expect_value(t, result.num_steps, 2)
	testing.expect(t, os.exists(target))
	testing.expect_value(t, test_read_file(target), "written by tool")

	events, _ := transcript_read_all(loop.project, loop.session_id)
	has_start := false
	has_end := false
	for ev in events {
		if ev.type == "tool_execution_start" do has_start = true
		if ev.type == "tool_execution_end" do has_end = true
	}
	testing.expect(t, has_start)
	testing.expect(t, has_end)

	messages, merr := project_messages(loop.project, events)
	testing.expect_value(t, merr.kind, Error_Kind.None)
	testing.expect_value(t, len(messages), 4)
	testing.expect_value(t, messages[1].tool_calls[0].id, "call_1")
	testing.expect_value(t, messages[2].role, "tool")
	testing.expect_value(t, messages[3].content.?, "done")
	loop_test_finish(&loop, dir)
}

@(test)
test_loop_max_steps :: proc(t: ^testing.T) {
	loop, _, dir := loop_test_setup(t, "loop-max")
	loop.max_steps = 2
	target := fmt.tprintf("%s/note.txt", dir)
	args := make(json.Object)
	args["file_path"] = json.String(target)
	args["content"] = json.String("x")
	state := Fake_Provider {
		responses = []Fake_Response {
			{tool_name = "write_file", tool_id = "c1", tool_input = args, stop = .Tool_Use},
			{tool_name = "write_file", tool_id = "c2", tool_input = args, stop = .Tool_Use},
		},
	}
	fake_provider_state = state
	defer fake_provider_state = {}
	result := loop_run_turn(&loop, "loop")
	testing.expect_value(t, result.error_kind, Error_Kind.None)
	testing.expect_value(t, result.stop_reason, "max_steps")
	testing.expect_value(t, result.num_steps, 2)
	events, _ := transcript_read_all(loop.project, loop.session_id)
	last := events[len(events) - 1]
	testing.expect_value(t, last.type, "turn_end")
	loop_test_finish(&loop, dir)
}

@(test)
test_loop_retry_then_success :: proc(t: ^testing.T) {
	loop, _, dir := loop_test_setup(t, "loop-retry")
	state := Fake_Provider {
		responses = []Fake_Response {
			{error = Provider_Error{kind = .Network, message = "flaky", retryable = true}},
			{text = "recovered", stop = .Stop},
		},
	}
	fake_provider_state = state
	defer fake_provider_state = {}
	result := loop_run_turn(&loop, "retry")
	testing.expect_value(t, result.error_kind, Error_Kind.None)
	testing.expect_value(t, result.result_text, "recovered")
	events, _ := transcript_read_all(loop.project, loop.session_id)
	error_count := 0
	step_count := 0
	for ev in events {
		if ev.type == "error" do error_count += 1
		if ev.type == "step_start" do step_count += 1
	}
	testing.expect_value(t, error_count, 1)
	testing.expect_value(t, step_count, 1)
	loop_test_finish(&loop, dir)
}

Retry_Cancel_State :: struct {
	token: ^platform.Cancel_Token,
}

retry_cancel_after_delay :: proc(user: rawptr) {
	state := (^Retry_Cancel_State)(user)
	time.sleep(100 * time.Millisecond)
	platform.cancel_token_cancel(state.token)
}

// Retry-After 是不可信输入：服务端要 1 小时，本地只能退避到上限，且睡眠
// 必须可取消。断言 turn 在 1s 内以 cancelled 结束。
@(test)
test_loop_retry_after_capped_and_cancellable :: proc(t: ^testing.T) {
	loop, _, dir := loop_test_setup(t, "loop-retry-after")
	loop.sleep_fn = loop_default_sleep
	state := Fake_Provider {
		responses = []Fake_Response {
			{
				error = Provider_Error {
					kind = .Rate_Limit,
					message = "slow down",
					retryable = true,
					retry_after_ms = 3600 * 1000,
				},
			},
			{text = "should not be reached", stop = .Stop},
		},
	}
	fake_provider_state = state
	defer fake_provider_state = {}
	cancel_state := Retry_Cancel_State{token = loop.cancel}
	handle := thread.create_and_start_with_data(rawptr(&cancel_state), retry_cancel_after_delay)
	defer {
		thread.join(handle)
		thread.destroy(handle)
	}

	started := time.tick_now()
	result := loop_run_turn(&loop, "retry after")
	elapsed := time.tick_since(started)
	testing.expect(t, result.cancelled)
	testing.expect_value(t, result.stop_reason, STOP_REASON_CANCELLED)
	testing.expect(t, elapsed < time.Second, "cancelled retry sleep should finish within 1s")
	loop_test_finish(&loop, dir)
}

retry_clamped_slept_ms: int

retry_clamped_sleep :: proc(ms: int) {
	retry_clamped_slept_ms += ms
}

// 不取消时仍要遵守本地上限：3600s 的 Retry-After 合计只能睡到上限。
@(test)
test_loop_retry_after_clamped :: proc(t: ^testing.T) {
	loop, _, dir := loop_test_setup(t, "loop-retry-clamp")
	retry_clamped_slept_ms = 0
	loop.sleep_fn = retry_clamped_sleep
	state := Fake_Provider {
		responses = []Fake_Response {
			{
				error = Provider_Error {
					kind = .Rate_Limit,
					message = "slow down",
					retryable = true,
					retry_after_ms = 3600 * 1000,
				},
			},
			{text = "recovered", stop = .Stop},
		},
	}
	fake_provider_state = state
	defer fake_provider_state = {}
	result := loop_run_turn(&loop, "retry after")
	testing.expect_value(t, result.result_text, "recovered")
	testing.expect_value(t, retry_clamped_slept_ms, RETRY_DELAY_MS_MAX)
	loop_test_finish(&loop, dir)
}

// turn_end 是 transcript 的尾行：写失败时不能当成功返回，否则调用方会认为
// 用量与上下文快照都已落盘。
turn_end_fail_store: ^Transcript_Store

provider_call_readonly_transcript :: proc(
	p: ^Provider,
	req: ^Chat_Message_Request,
	sink: Stream_Sink,
	cancel: ^platform.Cancel_Token,
) -> Provider_Error {
	err := fake_provider_call(p, req, sink, cancel)
	store := turn_end_fail_store
	if store != nil && store.file != nil {
		if readonly, rerr := os.open(store.path, {.Read}); rerr == nil {
			os.close(store.file)
			store.file = readonly
		}
	}
	return err
}

@(test)
test_loop_turn_end_write_failure_is_fatal :: proc(t: ^testing.T) {
	loop, _, dir := loop_test_setup(t, "loop-turn-end-fail")
	loop.provider_call = provider_call_readonly_transcript
	state := Fake_Provider {
		responses = []Fake_Response {
			{text = "done", stop = .Stop},
		},
	}
	fake_provider_state = state
	defer fake_provider_state = {}
	turn_end_fail_store = loop.store
	defer turn_end_fail_store = nil

	result := loop_run_turn(&loop, "hello")
	testing.expect_value(t, result.error_kind, Error_Kind.Internal)
	testing.expect(t, len(result.fatal_error) > 0)
	testing.expect_value(t, result.stop_reason, "stop")
	loop_test_finish(&loop, dir)
}

// provider 报超限且收紧预算也救不回来：写 error、写 turn_end(context_too_long)。
@(test)
test_loop_context_too_long_ends_turn :: proc(t: ^testing.T) {
	loop, _, dir := loop_test_setup(t, "loop-ctx")
	loop.settings.context_window_tokens = 0
	state := Fake_Provider {
		responses = []Fake_Response {
			{error = Provider_Error{kind = .Context_Too_Long, message = "too long", retryable = false}},
		},
	}
	fake_provider_state = state
	defer fake_provider_state = {}
	result := loop_run_turn(&loop, "big")
	testing.expect_value(t, result.error_kind, Error_Kind.Provider)
	events, _ := transcript_read_all(loop.project, loop.session_id)
	last := events[len(events) - 1]
	testing.expect_value(t, last.type, "turn_end")
	end: Turn_End_Event
	json.unmarshal_string(last.line, &end)
	testing.expect_value(t, end.stop_reason, "context_too_long")
	loop_test_finish(&loop, dir)
}

// 估算失误不该直接放弃：第一次超限时收紧预算重发同一 step，
// 不写 error、不增加 step、不写 turn_end。
@(test)
test_loop_context_too_long_corrects_then_succeeds :: proc(t: ^testing.T) {
	loop, _, dir := loop_test_setup(t, "loop-ctx-fix")
	state := Fake_Provider {
		responses = []Fake_Response {
			{error = Provider_Error{kind = .Context_Too_Long, message = "too long", retryable = false}},
			{text = "recovered", stop = .Stop},
		},
	}
	fake_provider_state = state
	defer fake_provider_state = {}
	result := loop_run_turn(&loop, "big")
	testing.expect_value(t, result.error_kind, Error_Kind.None)
	testing.expect_value(t, result.stop_reason, "stop")
	testing.expect_value(t, result.result_text, "recovered")
	testing.expect_value(t, result.num_steps, 1)
	events, _ := transcript_read_all(loop.project, loop.session_id)
	error_count := 0
	step_count := 0
	for ev in events {
		if ev.type == "error" do error_count += 1
		if ev.type == "step_start" do step_count += 1
	}
	testing.expect_value(t, error_count, 0)
	testing.expect_value(t, step_count, 1)
	loop_test_finish(&loop, dir)
}

// 第二次仍超限就结束 turn。引擎不自动交接，交接由调用方显式发起。
@(test)
test_loop_context_too_long_twice_ends_turn :: proc(t: ^testing.T) {
	loop, _, dir := loop_test_setup(t, "loop-ctx-twice")
	state := Fake_Provider {
		responses = []Fake_Response {
			{error = Provider_Error{kind = .Context_Too_Long, message = "too long", retryable = false}},
			{error = Provider_Error{kind = .Context_Too_Long, message = "still too long", retryable = false}},
		},
	}
	fake_provider_state = state
	defer fake_provider_state = {}
	result := loop_run_turn(&loop, "big")
	testing.expect_value(t, result.error_kind, Error_Kind.Provider)
	testing.expect_value(t, result.stop_reason, "context_too_long")

	events, _ := transcript_read_all(loop.project, loop.session_id)
	for ev in events {
		testing.expect_value(t, ev.type == "handoff", false)
	}
	last := events[len(events) - 1]
	testing.expect_value(t, last.type, "turn_end")
	end: Turn_End_Event
	json.unmarshal_string(last.line, &end)
	testing.expect_value(t, end.stop_reason, "context_too_long")
	loop_test_finish(&loop, dir)
}

// 达到告警水位只写一次 context_warning，然后照常发请求。
@(test)
test_loop_context_warning_is_written_once_per_turn :: proc(t: ^testing.T) {
	loop, _, dir := loop_test_setup(t, "loop-ctx-warning")
	// 把窗口压到很小，system prompt 加工具定义就超过 90%。
	loop.settings.context_window_tokens = 20
	loop.max_tokens = 1
	state := Fake_Provider {
		responses = []Fake_Response {
			{text = "done", stop = .Stop},
		},
	}
	fake_provider_state = state
	defer fake_provider_state = {}
	result := loop_run_turn(&loop, "hello")
	testing.expect_value(t, result.error_kind, Error_Kind.None)
	testing.expect_value(t, result.stop_reason, "stop")

	events, _ := transcript_read_all(loop.project, loop.session_id)
	warnings := 0
	for ev in events {
		if ev.type != "context_warning" {
			continue
		}
		warnings += 1
		warning: Context_Warning_Event
		testing.expect_value(t, json.unmarshal_string(ev.line, &warning), nil)
		testing.expect_value(t, warning.turn, 1)
		testing.expect(t, warning.step > 0)
		testing.expect(t, warning.limit_tokens > 0)
		testing.expect(t, warning.percent >= CONTEXT_WARNING_PERCENT)
	}
	testing.expect_value(t, warnings, 1)
	loop_test_finish(&loop, dir)
}

loop_cancel_tool_exec :: proc(user: rawptr, args: json.Value, ctx: ^tool.Tool_Context) -> tool.Tool_Result {
	platform.cancel_token_cancel(ctx.cancel)
	return {ok = true, content = "cancelled by tool"}
}

// 取消的 turn 也要报出已产生的用量：stream-json 的 turn_end 与 transcript
// 的 turn_end.usage 必须一致（P1-10）。
@(test)
test_loop_cancelled_turn_reports_usage :: proc(t: ^testing.T) {
	loop, _, dir := loop_test_setup(t, "loop-cancel-usage")
	tools := make([]tool.Tool, 1)
	tools[0] = {
		name = "cancel_tool",
		description = "cancel",
		parameters_json = `{"type":"object"}`,
		execute = loop_cancel_tool_exec,
	}
	registry, reg_err := tool.registry_init(tools)
	testing.expect(t, platform.is_ok(reg_err))
	loop.registry = registry
	active := make([]string, 1)
	active[0] = "cancel_tool"
	loop.active_tools = active

	args := make(json.Object)
	state := Fake_Provider {
		responses = []Fake_Response {
			{
				tool_name = "cancel_tool",
				tool_id = "call_cancel",
				tool_input = args,
				stop = .Tool_Use,
				usage = Usage{input_tokens = 9, output_tokens = 4},
			},
		},
	}
	fake_provider_state = state
	defer fake_provider_state = {}
	result := loop_run_turn(&loop, "cancel")
	testing.expect(t, result.cancelled)
	testing.expect_value(t, result.stop_reason, STOP_REASON_CANCELLED)
	testing.expect_value(t, result.usage.input_tokens.?, 9)
	testing.expect_value(t, result.usage.output_tokens.?, 4)
	testing.expect_value(t, result.session_usage.input_tokens.?, 9)
	loop_test_finish(&loop, dir)
}

@(test)
test_loop_cancel_mid_stream :: proc(t: ^testing.T) {
	loop, _, dir := loop_test_setup(t, "loop-cancel")
	platform.cancel_token_cancel(loop.cancel)
	state := Fake_Provider{responses = []Fake_Response{{text = "partial", stop = .Stop}}}
	fake_provider_state = state
	defer fake_provider_state = {}
	result := loop_run_turn(&loop, "cancel")
	testing.expect(t, result.cancelled)
	testing.expect_value(t, result.stop_reason, "cancelled")
	events, _ := transcript_read_all(loop.project, loop.session_id)
	// 取消时 fake provider 的事件不会执行（loop 在调用模型前检查 token）。
	last := events[len(events) - 1]
	testing.expect_value(t, last.type, "turn_end")
	loop_test_finish(&loop, dir)
}

Progress_Capture :: struct {
	styles: [dynamic]Progress_Style,
	lines:  [dynamic]string,
}

capture_progress :: proc(user: rawptr, style: Progress_Style, line: string) {
	capture := (^Progress_Capture)(user)
	append(&capture.styles, style)
	append(&capture.lines, line)
}

@(test)
test_loop_progress_uses_markdown_headings :: proc(t: ^testing.T) {
	loop, _, dir := loop_test_setup(t, "loop-progress")
	args := make(json.Object)
	args["command"] = json.String("echo hi")
	state := Fake_Provider {
		responses = []Fake_Response {
			{tool_name = "bash", tool_id = "call_prog", tool_input = args, stop = .Tool_Use},
			{text = "done", stop = .Stop},
		},
	}
	fake_provider_state = state
	defer fake_provider_state = {}
	capture := Progress_Capture{}
	loop.emitter = Emitter{user = &capture, on_progress = capture_progress}
	result := loop_run_turn(&loop, "run echo")
	testing.expect_value(t, result.error_kind, Error_Kind.None)

	// step 用二级标题，tool 用三级标题，工具耗时单独成块。
	testing.expect_value(t, len(capture.lines), 4)
	testing.expect_value(t, capture.lines[0], "## Step 1")
	testing.expect_value(t, capture.lines[1], "### bash")
	testing.expect(t, strings.has_prefix(capture.lines[2], "_bash ok ("))
	testing.expect_value(t, capture.lines[3], "## Step 2")
	for style in capture.styles {
		testing.expect_value(t, style, Progress_Style.Block)
	}
	delete(capture.styles)
	delete(capture.lines)
	loop_test_finish(&loop, dir)
}

// turn_end.context 只在开启预算时出现；关闭预算时整个字段是 null。
@(test)
test_loop_turn_end_context_observation :: proc(t: ^testing.T) {
	loop, _, dir := loop_test_setup(t, "loop-ctx-observe")
	state := Fake_Provider {
		responses = []Fake_Response{{text = "hi", stop = .Stop, usage = Usage{input_tokens = 12}}},
	}
	fake_provider_state = state
	defer fake_provider_state = {}
	result := loop_run_turn(&loop, "hi")
	testing.expect_value(t, result.error_kind, Error_Kind.None)
	events, _ := transcript_read_all(loop.project, loop.session_id)
	end: Turn_End_Event
	json.unmarshal_string(events[len(events) - 1].line, &end)
	observation, has_observation := end.context_info.?
	testing.expect(t, has_observation)
	testing.expect(t, observation.estimated_tokens > 0)
	testing.expect_value(t, observation.limit_tokens, context_budget_target(loop.settings, loop.max_tokens))
	testing.expect_value(t, observation.elided_results, 0)
	loop_test_finish(&loop, dir)
}

@(test)
test_loop_turn_end_context_null_when_budget_disabled :: proc(t: ^testing.T) {
	loop, _, dir := loop_test_setup(t, "loop-ctx-off")
	loop.settings.context_window_tokens = 0
	state := Fake_Provider{responses = []Fake_Response{{text = "hi", stop = .Stop}}}
	fake_provider_state = state
	defer fake_provider_state = {}
	result := loop_run_turn(&loop, "hi")
	testing.expect_value(t, result.error_kind, Error_Kind.None)
	events, _ := transcript_read_all(loop.project, loop.session_id)
	end: Turn_End_Event
	json.unmarshal_string(events[len(events) - 1].line, &end)
	_, has_observation := end.context_info.?
	testing.expect(t, !has_observation)
	loop_test_finish(&loop, dir)
}

// 每一次成功响应都用真实的 input_tokens 校准下一次估算，比例钳制在
// [50, 200]。estimate 与 observed 的比值由 provider 决定，这里让 provider
// 报一个远大于本地估算的 input_tokens，确认比例被压到上限。
@(test)
test_loop_calibration_from_usage :: proc(t: ^testing.T) {
	loop, _, dir := loop_test_setup(t, "loop-calibration")
	args := make(json.Object)
	args["command"] = json.String("echo hi")
	state := Fake_Provider {
		responses = []Fake_Response {
			{
				tool_name = "bash",
				tool_id = "c1",
				tool_input = args,
				stop = .Tool_Use,
				usage = Usage{input_tokens = 900000},
			},
			{text = "done", stop = .Stop},
		},
	}
	fake_provider_state = state
	defer fake_provider_state = {}
	result := loop_run_turn(&loop, "hi")
	testing.expect_value(t, result.error_kind, Error_Kind.None)
	// 第二步才会用到第一步的观测值。
	testing.expect_value(t, loop.calibration_percent, CALIBRATION_MAX_PERCENT)
	loop_test_finish(&loop, dir)
}

// 交接调用的用量计入 session 汇总：manual handoff 没有 turn，只能靠 handoff 事件。
@(test)
test_historical_usage_counts_handoff :: proc(t: ^testing.T) {
	events := []Event {
		test_event("turn_end", `{"type":"turn_end","turn":1,"stop_reason":"stop","usage":{"input_tokens":3}}`),
		test_event(
			"handoff",
			`{"type":"handoff","reason":"manual","content":"doc","usage":{"input_tokens":11,"output_tokens":7},"source_events":2}`,
		),
	}
	total := historical_usage_from_events(events)
	testing.expect_value(t, total.input_tokens.?, 14)
	testing.expect_value(t, total.output_tokens.?, 7)
}

// message_id 归 loop 所有，必须在写入 message_end 之后才释放。用「释放前填
// 0xAB」的分配器把 use-after-free 变成可观测的脏字符串：默认堆分配器下旧字节
// 往往原样保留，只断言字符串相等会假通过。
Loop_Poison_Allocator :: struct {
	backing: runtime.Allocator,
}

loop_poison_allocator_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	poison := (^Loop_Poison_Allocator)(data)
	if mode == .Free && old_memory != nil && old_size > 0 {
		mem.set(old_memory, LOOP_POISON_BYTE, old_size)
	}
	return poison.backing.procedure(
		poison.backing.data,
		mode,
		size,
		alignment,
		old_memory,
		old_size,
		loc,
	)
}

@(test)
test_loop_message_end_keeps_message_id :: proc(t: ^testing.T) {
	// loop 在 provider 没给 id 时用 uuid.generate_v4 生成，要求 CSPRNG。
	context.random_generator = crypto.random_generator()
	loop, _, dir := loop_test_setup(t, "loop-message-id")
	poison := Loop_Poison_Allocator{backing = context.allocator}
	saved := context.allocator
	// 只覆盖本次事件处理期间的分配与释放，退出前恢复，避免影响后续测试。
	context.allocator = runtime.Allocator{procedure = loop_poison_allocator_proc, data = &poison}

	sink := Stream_Sink{user = &loop, on_event = loop_provider_event}
	provider_id := "msg-0123456789abcdef"
	emit_provider_event(sink, Provider_Message_Start{model = "fake", message_id = provider_id})
	calls := []Assembled_Tool_Call{{id = "call-abc", name = "bash", input = nil}}
	emit_provider_event(
		sink,
		Provider_Message_End{message_id = provider_id, stop_reason = .Tool_Use, tool_calls = calls},
	)
	// provider 没给 id 时 loop 生成 UUID，start 与 end 仍必须是同一个。
	emit_provider_event(sink, Provider_Message_Start{model = "fake"})
	emit_provider_event(sink, Provider_Message_End{stop_reason = .Stop})

	context.allocator = saved

	starts := make([dynamic]string, 0, 2)
	defer delete(starts)
	ends := make([dynamic]Message_End_Event, 0, 2)
	defer delete(ends)
	for ev in loop.events {
		switch ev.type {
		case "message_start":
			start: Message_Start_Event
			json.unmarshal_string(ev.line, &start)
			append(&starts, start.message_id)
		case "message_end":
			end: Message_End_Event
			json.unmarshal_string(ev.line, &end)
			append(&ends, end)
		}
	}
	testing.expect_value(t, len(starts), 2)
	testing.expect_value(t, len(ends), 2)
	testing.expect_value(t, starts[0], provider_id)
	testing.expect_value(t, ends[0].message_id, provider_id)
	testing.expect(t, len(starts[1]) > 0)
	testing.expect_value(t, ends[1].message_id, starts[1])
	// tool call 的 id / name 所有权同样在 message_end 落盘时仍然有效。
	testing.expect_value(t, len(ends[0].content), 1)
	testing.expect_value(t, ends[0].content[0].id, "call-abc")
	testing.expect_value(t, ends[0].content[0].name, "bash")
	loop_test_finish(&loop, dir)
}
