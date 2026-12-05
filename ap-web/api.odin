package apweb

import client "../ap-core/client"
import protocol "../ap-core/protocol"

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

// HTTP API：路由表与全部 handler。约定见 docs/web.md「HTTP API」：
// JSON 请求/响应、语义化状态码、错误统一 {"error":{"code","message"}}。

MAX_PROMPT_BYTES :: 1024 * 1024

// handoff 的聚焦提示词走命令行（ap 的 --handoff=<文本>），不能像正常 turn
// 那样从 stdin 传 1MB：Windows 的整条命令行上限是 32767 字符，这里留足余量。
MAX_HANDOFF_PROMPT_BYTES :: 8192

// 路由表：server 的 register_route 需要动态数组分配，不能放在 contextless
// 的 @(init) 里，所以 main 在开始 accept 之前显式调用一次；测试也用它重置。
API_ROUTES :: []Http_Route {
	{.Get, "/api/health", false, api_health},
	{.Get, "/api/config", false, api_config},
	{.Get, "/api/session/current", false, api_session_current},
	{.Post, "/api/session/new", false, api_session_new},
	{.Get, "/api/sessions", false, api_sessions},
	{.Get, "/api/projects", false, api_projects},
	{.Post, "/api/session/resume", false, api_session_resume},
	{.Get, "/api/history", false, api_history},
	{.Get, "/api/cwd", false, api_cwd},
	{.Post, "/api/cwd/pick", false, api_cwd_pick},
	{.Post, "/api/cwd/reveal", false, api_cwd_reveal},
	{.Post, "/api/cwd/terminal", false, api_cwd_terminal},
	{.Post, "/api/session/title", false, api_session_title},
	{.Post, "/api/turn", false, api_turn_start},
	{.Delete, "/api/turn", false, api_turn_cancel},
	{.Get, "/api/events", false, api_events},
}

// 路由表是进程级全局状态：必须用堆分配。测试里 context.allocator 是每个
// 测试任务结束后回滚的 arena，用它建表会让下一个测试踩到已释放内存。
API_ROUTES_REGISTERED: bool

api_register_routes :: proc() {
	if API_ROUTES_REGISTERED {
		return
	}
	ROUTES.routes = make([dynamic]Http_Route, 0, len(API_ROUTES), runtime.heap_allocator())
	for route in API_ROUTES {
		append(&ROUTES.routes, route)
	}
	API_ROUTES_REGISTERED = true
}

// ---------------------------------------------------------------------------
// JSON 响应
// ---------------------------------------------------------------------------

Api_Error :: struct {
	code:    string `json:"code"`,
	message: string `json:"message"`,
}

Api_Error_Envelope :: struct {
	error: Api_Error `json:"error"`,
}

Api_Health :: struct {
	ok:      bool   `json:"ok"`,
	version: string `json:"version"`,
}

Api_Config :: struct {
	model:      Maybe(string) `json:"model"`,
	agent:      Maybe(string) `json:"agent"`,
	max_steps:  Maybe(int)    `json:"max_steps"`,
	max_tokens: Maybe(int)    `json:"max_tokens"`,
	cwd:        string       `json:"cwd"`,
	platform:   string       `json:"platform"`,
}

Api_Session_Current :: struct {
	session_key: Maybe(string) `json:"session_key"`,
	session_id:  Maybe(string) `json:"session_id"`,
	cwd:         Maybe(string) `json:"cwd"`,
	running:     bool          `json:"running"`,
	turn:        Maybe(int)    `json:"turn"`,
}

Api_Session_Id :: struct {
	session_id:  Maybe(string) `json:"session_id"`,
	session_key: string        `json:"session_key"`,
	cwd:         string        `json:"cwd"`,
}

Api_Session_Entry :: struct {
	session_id: string `json:"session_id"`,
	ts:         i64    `json:"ts"`,
	turns:      int    `json:"turns"`,
	running:    bool   `json:"running"`,
	// 最近一条 session_title 事件里的标题；还没有生成过时为空串。
	title:      string `json:"title"`,
}

// 侧栏的 project 分组：一个 working directory 下的全部 session。
// latest_ts 用于把最近有活动的目录排在前面。
Api_Project_Entry :: struct {
	cwd:       string               `json:"cwd"`,
	hash:      string               `json:"hash"`,
	latest_ts: i64                  `json:"latest_ts"`,
	sessions:  []Api_Session_Entry  `json:"sessions"`,
}

Api_Cwd :: struct {
	cwd: string `json:"cwd"`,
}

Api_Accepted :: struct {
	accepted:    bool   `json:"accepted"`,
	session_key: string `json:"session_key"`,
}

Api_Cancelled :: struct {
	cancelled: bool `json:"cancelled"`,
}

Api_History :: struct {
	events: []json.Value `json:"events"`,
	// 返回的是尾部窗口：更早的事件因 limit / 字节上限被丢弃。
	truncated: bool `json:"truncated"`,
}

// /api/history 的单次响应预算。transcript 可以很长，一次全量重放会把
// 连接线程、内存和浏览器都拖垮。
DEFAULT_HISTORY_LIMIT :: 1000
MAX_HISTORY_LIMIT :: 5000
MAX_HISTORY_BYTES :: 8 * 1024 * 1024

// 用标准库 marshal 保证转义正确；body 落在请求级临时分配器里，
// serve_connection 写完响应后统一回收。
api_json :: proc(response: ^Http_Response, status: int, value: any) {
	data, err := json.marshal(value, {}, context.temp_allocator)
	if err != nil {
		// 编码失败说明服务端有 bug；不能保留调用方给的成功状态码。
		response.status = 500
		response_set_header(response, "Content-Type", "application/json; charset=utf-8")
		response.body = transmute([]byte)string(
			`{"error":{"code":"internal_error","message":"cannot encode response"}}`,
		)
		return
	}
	response_set_header(response, "Content-Type", "application/json; charset=utf-8")
	response.status = status
	response.body = data
}

api_error :: proc(response: ^Http_Response, status: int, code, message: string) {
	api_json(response, status, Api_Error_Envelope{error = {code = code, message = message}})
}

// core:encoding/json 的 Object 是 distinct map，不能直接下标赋值；
// 转成底层 map 类型后写入。当前 Odin 的 map 头是按值拷贝的，插入触发扩容时
// 只更新副本会丢失新键，所以必须把 header 写回调用方。
Json_Object_Map :: map[string]json.Value

json_object_set :: proc(obj: ^json.Object, key: string, value: json.Value) {
	base := Json_Object_Map(obj^)
	base[key] = value
	obj^ = json.Object(base)
}

json_object_remove :: proc(obj: ^json.Object, key: string) {
	base := Json_Object_Map(obj^)
	delete_key(&base, key)
	obj^ = json.Object(base)
}

api_parse_json :: proc(body: []byte, value: ^$T) -> bool {
	if len(body) == 0 {
		return false
	}
	err := json.unmarshal(body, value, json.DEFAULT_SPECIFICATION, context.temp_allocator)
	return err == nil
}

// query 参数：只做 percent-decode，不做 '+' → 空格（session id 里没有空格）。
query_param :: proc(query, name: string) -> (string, bool) {
	for pair in strings.split(query, "&", context.temp_allocator) {
		if len(pair) == 0 {
			continue
		}
		eq := strings.index_byte(pair, '=')
		key := pair
		value := ""
		if eq >= 0 {
			key = pair[:eq]
			value = pair[eq + 1:]
		}
		if key != name {
			continue
		}
		decoded, ok := percent_decode(value, context.temp_allocator)
		if !ok {
			return "", false
		}
		return decoded, true
	}
	return "", false
}

query_int_param :: proc(query, name: string) -> (int, bool) {
	value, has := query_param(query, name)
	if !has {
		return 0, false
	}
	parsed, ok := strconv.parse_int(value)
	if !ok {
		return 0, false
	}
	return parsed, true
}

platform_name :: proc() -> string {
	when ODIN_OS == .Windows {
		return "windows"
	} else when ODIN_OS == .Linux {
		return "linux"
	} else when ODIN_OS == .Darwin {
		return "darwin"
	} else {
		return "unix"
	}
}

// ---------------------------------------------------------------------------
// 只读端点
// ---------------------------------------------------------------------------

api_health :: proc(user: rawptr, request: ^Http_Request, response: ^Http_Response) {
	api_json(response, 200, Api_Health{ok = true, version = WEB_VERSION})
}

api_config :: proc(user: rawptr, request: ^Http_Request, response: ^Http_Response) {
	app := (^App)(user)
	api_json(
		response,
		200,
		Api_Config {
			model = app.options.model,
			agent = app.options.agent,
			max_steps = app.options.max_steps,
			max_tokens = app.options.max_tokens,
			cwd = app_cwd(app),
			platform = platform_name(),
		},
	)
}

// session_key 缺省时返回「最近活跃」的 session；带 key 时返回该 session 的
// 运行态，供前端重连后校正 running/turn（多标签页各自轮询自己的 session）。
api_session_current :: proc(user: rawptr, request: ^Http_Request, response: ^Http_Response) {
	app := (^App)(user)
	key, _ := query_param(request.query, "session_key")
	state := runner_state(app, key, context.temp_allocator)
	current := Api_Session_Current {
		running = state.running,
		turn    = state.turn,
	}
	if len(state.key) > 0 {
		current.session_key = state.key
	}
	if len(state.session_id) > 0 {
		current.session_id = state.session_id
	}
	if len(state.cwd) > 0 {
		current.cwd = state.cwd
	}
	api_json(response, 200, current)
}

api_cwd :: proc(user: rawptr, request: ^Http_Request, response: ^Http_Response) {
	app := (^App)(user)
	api_json(response, 200, Api_Cwd{cwd = app_cwd(app)})
}

// ---------------------------------------------------------------------------
// session 指针
// ---------------------------------------------------------------------------

Api_New_Body :: struct {
	cwd: string `json:"cwd"`,
}

// 新建会话只分配一个 slot：下一条提示词让 ap 创建真实 session，不落盘任何东西。
// cwd 属于这个 slot；不传时使用 ap-web 的默认 project。其他 session 的运行态
// 完全不受影响（多标签页各开各的新会话）。
api_session_new :: proc(user: rawptr, request: ^Http_Request, response: ^Http_Response) {
	app := (^App)(user)
	body: Api_New_Body
	if len(request.body) > 0 && !api_parse_json(request.body, &body) {
		api_error(response, 400, "invalid_json", "request body must be a JSON object")
		return
	}
	project, ok := require_cwd_project(app, response, body.cwd)
	if !ok {
		return
	}
	key := runner_session_new(app, project.root, context.temp_allocator)
	api_json(response, 200, Api_Session_Id{session_key = key, cwd = project.root})
}

Api_Resume_Body :: struct {
	session_id: string `json:"session_id"`,
	cwd:        string `json:"cwd"`,
}

api_session_resume :: proc(user: rawptr, request: ^Http_Request, response: ^Http_Response) {
	app := (^App)(user)
	body: Api_Resume_Body
	if !api_parse_json(request.body, &body) {
		api_error(response, 400, "invalid_json", "request body must be a JSON object")
		return
	}
	if len(strings.trim_space(body.session_id)) == 0 {
		api_error(response, 400, "invalid_request", "session_id is required")
		return
	}
	project, ok := require_cwd_project(app, response, body.cwd)
	if !ok {
		return
	}
	// 切换视图不影响其他 session 的运行中 turn；同一 session 的分飞由
	// POST /api/turn 自己保证。
	key := runner_session_resume(
		app,
		body.session_id,
		project.root,
		context.temp_allocator,
	)
	api_json(response, 200, Api_Session_Id{
		session_id = body.session_id,
		session_key = key,
		cwd = project.root,
	})
}

// cwd 为空时回落到 ap-web 的默认 project（启动目录/--cwd）。
resolve_cwd_project :: proc(app: ^App, cwd: string) -> (client.Project, string) {
	text := strings.trim_space(cwd)
	if len(text) == 0 {
		return app_project(app), ""
	}
	project, err := client.locate_project(app.config_dir, text)
	if !client.is_ok(err) {
		return {}, err.message
	}
	if !os.is_dir(project.root) {
		return {}, fmt.tprintf("working directory does not exist: %s", project.root)
	}
	return project, ""
}

// handler 的公共前置：解析 cwd；出错时这里写 400，调用方直接返回。
require_cwd_project :: proc(app: ^App, response: ^Http_Response, cwd: string) -> (client.Project, bool) {
	project, message := resolve_cwd_project(app, cwd)
	if len(message) > 0 {
		api_error(response, 400, "invalid_cwd", message)
		return {}, false
	}
	return project, true
}

// 会话列表：id 来自 internal/sessions，ts 取文件 mtime（毫秒），
// turns 数 turn_start 行（读不到文件时尽力而为，返回 0）。
// cwd 可选；不带时返回默认 project。
api_sessions :: proc(user: rawptr, request: ^Http_Request, response: ^Http_Response) {
	app := (^App)(user)
	cwd, _ := query_param(request.query, "cwd")
	project, ok := require_cwd_project(app, response, cwd)
	if !ok {
		return
	}
	entries := session_entries(app, project, context.temp_allocator)
	api_json(response, 200, entries[:])
}

// 侧栏按工作目录分组：返回所有有 session 的 project + 各自会话列表。
// 默认 project 即使不在 config_dir/projects 下（测试 fixture、手工构造）也要
// 出现在结果里，所以单独补一次。
api_projects :: proc(user: rawptr, request: ^Http_Request, response: ^Http_Response) {
	app := (^App)(user)
	discovered, err := client.list_projects(app.config_dir)
	if !client.is_ok(err) {
		api_error(response, 500, "internal_error", err.message)
		return
	}

	default_project := app_project(app)
	default_seen := false
	groups := make([dynamic]Api_Project_Entry, 0, len(discovered) + 1, context.temp_allocator)
	for project in discovered {
		if project.hash == default_project.hash {
			default_seen = true
		}
		sessions := session_entries(app, project, context.temp_allocator)
		if len(sessions) == 0 {
			continue
		}
		append(&groups, Api_Project_Entry{
			cwd = project.root,
			hash = project.hash,
			latest_ts = latest_session_ts(sessions),
			sessions = sessions,
		})
	}
	if !default_seen {
		sessions := session_entries(app, default_project, context.temp_allocator)
		if len(sessions) > 0 {
			append(&groups, Api_Project_Entry{
				cwd = default_project.root,
				hash = default_project.hash,
				latest_ts = latest_session_ts(sessions),
				sessions = sessions,
			})
		}
	}

	// 最近有活动的 project 在前；空列表（理论上不会出现）沉底。
	for i in 1 ..< len(groups) {
		j := i
		for j > 0 && groups[j].latest_ts > groups[j - 1].latest_ts {
			groups[j], groups[j - 1] = groups[j - 1], groups[j]
			j -= 1
		}
	}
	api_json(response, 200, groups[:])
}

// 返回 project 下的 session 条目，按最近修改倒序。id 字符串由 project
// 目录读取得到，使用调用方 allocator，函数内负责释放临时列表。
session_entries :: proc(
	app: ^App,
	project: client.Project,
	allocator := context.allocator,
) -> []Api_Session_Entry {
	ids, ids_err := client.session_ids(project)
	if !client.is_ok(ids_err) {
		return nil
	}
	defer {
		for id in ids {
			delete(id, context.allocator)
		}
		delete(ids, context.allocator)
	}

	entries := make([dynamic]Api_Session_Entry, 0, len(ids), allocator)
	for id in ids {
		ts: i64 = 0
		if info, stat_err := os.stat(client.session_file(project, id), context.temp_allocator); stat_err == nil {
			ts = time.time_to_unix_nano(info.modification_time) / 1_000_000
		}
		summary := cached_session_summary(project, id, allocator)
		append(&entries, Api_Session_Entry{
			// id 来自 client.session_ids 的临时列表，helper 返回前会释放；必须克隆到
			// 调用方 allocator，否则响应序列化时读到的是悬空字符串。
			session_id = strings.clone(id, allocator),
			ts         = ts,
			turns      = summary.turns,
			running    = runner_session_running(app, id),
			title      = summary.title,
		})
	}
	for i in 1 ..< len(entries) {
		j := i
		for j > 0 && entries[j].ts > entries[j - 1].ts {
			entries[j], entries[j - 1] = entries[j - 1], entries[j]
			j -= 1
		}
	}
	return entries[:]
}

latest_session_ts :: proc(entries: []Api_Session_Entry) -> i64 {
	latest: i64 = 0
	for entry in entries {
		if entry.ts > latest {
			latest = entry.ts
		}
	}
	return latest
}

Type_Probe :: struct {
	type: string `json:"type"`,
}

Session_Probe :: struct {
	type:  string `json:"type"`,
	title: string `json:"title"`,
}

Session_Summary :: struct {
	turns: int,
	// 最近一条 session_title 的标题；没有时为空串。title 归调用方 allocator。
	title: string,
	// transcript 是否读得到。测试替身不落盘时用它避免误判「还没有标题」。
	readable: bool,
}

session_transcript_summary :: proc(
	project: client.Project,
	session_id: string,
	allocator := context.temp_allocator,
) -> Session_Summary {
	data, err := client.read_transcript(project, session_id)
	if !client.is_ok(err) {
		return {}
	}
	defer delete(data, context.allocator)

	out := Session_Summary{readable = true}
	it := client.Line_Iterator{data = string(data)}
	for {
		line, more := client.next_line(&it)
		if !more {
			break
		}
		probe: Session_Probe
		if json.unmarshal(transmute([]byte)line, &probe, json.DEFAULT_SPECIFICATION, context.temp_allocator) != nil {
			continue
		}
		switch probe.type {
		case protocol.EVENT_TURN_START:
			out.turns += 1
		case protocol.EVENT_SESSION_TITLE:
			// 只追加：后写的覆盖先写的；空标题不覆盖已有标题。
			title := strings.trim_space(probe.title)
			if len(title) > 0 {
				out.title = strings.clone(title, allocator)
			}
		}
	}
	return out
}

// transcript 摘要缓存。/api/projects 每轮轮询都会给每个 session 拉一次；
// 全量解析 transcript 只为数 turn_start 和找标题，长 session 下是主要的
// CPU/IO 开销。文件 mtime + size 没变就复用上次结果。
SUMMARY_CACHE_MAX_ENTRIES :: 512

Session_Summary_Cache_Entry :: struct {
	path:     string, // heap
	mtime_ns: i64,
	size:     i64,
	turns:    int,
	title:    string, // heap；空串表示还没有标题
	readable: bool,
}

Session_Summary_Cache :: struct {
	mu:      sync.Mutex,
	entries: [dynamic]Session_Summary_Cache_Entry,
}

session_summary_cache: Session_Summary_Cache

cached_session_summary :: proc(
	project: client.Project,
	session_id: string,
	allocator := context.temp_allocator,
) -> Session_Summary {
	path := client.session_file(project, session_id)
	info, stat_err := os.stat(path, context.temp_allocator)
	if stat_err != nil {
		return session_transcript_summary(project, session_id, allocator)
	}
	mtime_ns := time.time_to_unix_nano(info.modification_time)

	sync.mutex_lock(&session_summary_cache.mu)
	defer sync.mutex_unlock(&session_summary_cache.mu)

	for &entry in session_summary_cache.entries {
		if entry.path != path {
			continue
		}
		if entry.mtime_ns == mtime_ns && entry.size == info.size {
			return {
				turns = entry.turns,
				title = strings.clone(entry.title, allocator),
				readable = entry.readable,
			}
		}
		summary := session_transcript_summary(project, session_id, allocator)
		delete(entry.title, runtime.heap_allocator())
		entry.mtime_ns = mtime_ns
		entry.size = info.size
		entry.turns = summary.turns
		entry.title = strings.clone(summary.title, runtime.heap_allocator())
		entry.readable = summary.readable
		return summary
	}

	summary := session_transcript_summary(project, session_id, allocator)
	if len(session_summary_cache.entries) >= SUMMARY_CACHE_MAX_ENTRIES {
		// 简单封顶：缓存是加速手段，不是事实来源，整体丢弃是安全的。
		for &entry in session_summary_cache.entries {
			delete(entry.path, runtime.heap_allocator())
			delete(entry.title, runtime.heap_allocator())
		}
		clear(&session_summary_cache.entries)
	}
	append(
		&session_summary_cache.entries,
		Session_Summary_Cache_Entry {
			path = strings.clone(path, runtime.heap_allocator()),
			mtime_ns = mtime_ns,
			size = info.size,
			turns = summary.turns,
			title = strings.clone(summary.title, runtime.heap_allocator()),
			readable = summary.readable,
		},
	)
	return summary
}

// ---------------------------------------------------------------------------
// history：transcript 重放
// ---------------------------------------------------------------------------

// 逐行读 JSONL；保留原始事件字段，只补前端渲染需要的解析结果：
// - session_start 的 content_ref 解析成 content（缺失 blob 退化为 content_preview）
// - message_end 的 text_ref 解析成 text、tool_use 的 input_ref 解析成 input
//   （缺失 blob 分别退化为 text_preview / input_preview）
// - tool_execution_start 增加 args_preview（与 ap-tui client.tool_args_text 相同规则）
// - tool_execution_end 超过 200 行/20KB 时换成 content_preview 并标记 content_truncated
api_history :: proc(user: rawptr, request: ^Http_Request, response: ^Http_Response) {
	app := (^App)(user)
	session_id, has_session := query_param(request.query, "session_id")
	if !has_session || len(session_id) == 0 {
		api_error(response, 400, "invalid_request", "session_id query parameter is required")
		return
	}
	cwd, _ := query_param(request.query, "cwd")
	project, ok := require_cwd_project(app, response, cwd)
	if !ok {
		return
	}
	limit := DEFAULT_HISTORY_LIMIT
	if value, has := query_int_param(request.query, "limit"); has {
		if value <= 0 {
			api_error(response, 400, "invalid_request", "limit must be positive")
			return
		}
		limit = min(value, MAX_HISTORY_LIMIT)
	}
	since_seq := -1 // 未指定时不过滤：seq 从 0 开始，用 0 会漏掉首条事件。
	if value, has := query_int_param(request.query, "since_seq"); has {
		if value < 0 {
			api_error(response, 400, "invalid_request", "since_seq must be non-negative")
			return
		}
		since_seq = value
	}

	data, read_err := client.read_transcript(project, session_id)
	if !client.is_ok(read_err) {
		api_error(response, 404, "session_not_found", read_err.message)
		return
	}
	defer delete(data, context.allocator)

	// 第一遍只挑行，不做 JSON 解析：超出 limit 的旧事件根本不应消耗
	// blob 读取和解析预算。行本身是 data 的切片，不复制内容。
	// 先记下最后一个非空行在 data 里的起点：只有它允许是崩溃留下的半行。
	it := client.Line_Iterator{data = string(data)}
	last_nonempty := -1
	previous := 0
	for {
		line, more := client.next_line(&it)
		if !more {
			break
		}
		if len(strings.trim_space(line)) > 0 {
			last_nonempty = previous
		}
		previous = it.pos
	}

	lines := make([dynamic]string, 0, 64, context.temp_allocator)
	truncated := false
	it = client.Line_Iterator{data = string(data)}
	previous = 0
	line_number := 0
	for {
		line, more := client.next_line(&it)
		if !more {
			break
		}
		start := previous
		previous = it.pos
		if len(strings.trim_space(line)) == 0 {
			continue
		}
		line_number += 1
		ev, parsed := protocol.parse_stream_event(line)
		if !parsed {
			// 中间的损坏与引擎的恢复规则一致，必须报错，
			// 不能静默显示一份残缺的对话。
			if start == last_nonempty {
				continue
			}
			api_error(
				response,
				500,
				"transcript_corrupt",
				fmt.tprintf("session %s is corrupt at line %d", session_id, line_number),
			)
			return
		}
		if ev.seq <= since_seq {
			continue
		}
		append(&lines, line)
	}
	if len(lines) > limit {
		truncated = true
		drop := len(lines) - limit
		copy(lines[:], lines[drop:])
		resize(&lines, limit)
	}

	events := make([dynamic]json.Value, 0, len(lines), context.temp_allocator)
	budget_bytes := 0
	for line in lines {
		ev, parsed := protocol.parse_stream_event(line)
		if !parsed {
			continue
		}
		value, json_err := json.parse_string(line, .JSON, true, context.temp_allocator)
		if json_err != nil {
			continue
		}
		history_enrich_event(&value, ev, project)
		// 精确计字节：解析结果可能因为 blob 展开比原始行大很多。
		encoded, enc_err := json.marshal(value, {}, context.temp_allocator)
		if enc_err != nil {
			continue
		}
		budget_bytes += len(encoded)
		append(&events, value)
	}
	// 字节超限时同样丢最旧的事件，保留最新窗口。
	for budget_bytes > MAX_HISTORY_BYTES && len(events) > 1 {
		oldest := events[0]
		encoded, enc_err := json.marshal(oldest, {}, context.temp_allocator)
		if enc_err != nil {
			break
		}
		budget_bytes -= len(encoded)
		// 保留原有时间顺序：transcript 重放不能打乱事件次序。
		ordered_remove(&events, 0)
		truncated = true
	}
	api_json(response, 200, Api_History{events = events[:], truncated = truncated})
}

history_enrich_event :: proc(value: ^json.Value, ev: protocol.Stream_Event, project: client.Project) {
	obj, is_object := value.(json.Object)
	if !is_object {
		return
	}
	// map 头按值拷贝：所有写入先落到 obj，再写回 union。
	defer value^ = obj
	switch ev.type {
	case protocol.EVENT_SESSION_START:
		if _, has_content := obj["content"]; has_content {
			return
		}
		if ref, has_ref := protocol.json_string_field(obj, "content_ref"); has_ref {
			if blob, blob_err := client.blob_read(project, ref, context.temp_allocator); client.is_ok(blob_err) {
				json_object_set(&obj, "content", json.String(string(blob)))
				return
			}
		}
		if preview, has_preview := protocol.json_string_field(obj, "content_preview"); has_preview {
			json_object_set(&obj, "content", json.String(preview))
		}
	case protocol.EVENT_MESSAGE_END:
		blocks, ok := obj["content"].(json.Array)
		if !ok {
			return
		}
		for block_value, i in blocks {
			block, block_is_object := block_value.(json.Object)
			if !block_is_object {
				continue
			}
			block_type, _ := protocol.json_string_field(block, "type")
			switch block_type {
			case protocol.BLOCK_TEXT:
				history_resolve_text_block(&block, project)
			case protocol.BLOCK_TOOL_USE:
				history_resolve_tool_input(&block, project)
			}
			blocks[i] = block
		}
	case protocol.EVENT_TOOL_EXECUTION_START:
		local := project
		args_text := client.tool_args_text(ev, &local)
		json_object_set(&obj, "args_preview", json.String(args_text))
	case protocol.EVENT_TOOL_EXECUTION_END:
		local_content := project
		content, _ := client.tool_result_text(ev, &local_content)
		preview, truncated := client.preview_content(content)
		// 与 ap-tui 重放一致：超限结果只给预览窗口。为了让前端据此显示
		// 「已截断」提示，截断时把完整 content 拿掉、改放 content_preview。
		if truncated {
			json_object_remove(&obj, "content")
			json_object_set(&obj, "content_preview", json.String(preview))
		} else {
			json_object_set(&obj, "content", json.String(content))
		}
		json_object_set(&obj, "content_truncated", json.Boolean(truncated))
	}
}

history_resolve_text_block :: proc(block: ^json.Object, project: client.Project) {
	if _, has_text := protocol.json_string_field(block^, "text"); has_text {
		return
	}
	if ref, has_ref := protocol.json_string_field(block^, "text_ref"); has_ref {
		if blob, blob_err := client.blob_read(project, ref, context.temp_allocator); client.is_ok(blob_err) {
			json_object_set(block, "text", json.String(string(blob)))
			return
		}
	}
	if preview, has_preview := protocol.json_string_field(block^, "text_preview"); has_preview {
		json_object_set(block, "text", json.String(preview))
	}
}

// tool_use 的 input 是结构化 JSON：blob 内容必须能整体解析；解析失败与
// blob 缺失都退化为 input_preview（字符串），至少让前端能显示参数摘要。
history_resolve_tool_input :: proc(block: ^json.Object, project: client.Project) {
	if _, has_input := block["input"]; has_input {
		return
	}
	if ref, has_ref := protocol.json_string_field(block^, "input_ref"); has_ref {
		if blob, blob_err := client.blob_read(project, ref, context.temp_allocator); client.is_ok(blob_err) {
			if parsed, parse_err := json.parse_string(
				string(blob),
				.JSON,
				true,
				context.temp_allocator,
			); parse_err == nil {
				json_object_set(block, "input", parsed)
				return
			}
		}
	}
	if preview, has_preview := protocol.json_string_field(block^, "input_preview"); has_preview {
		json_object_set(block, "input", json.String(preview))
	}
}

// ---------------------------------------------------------------------------
// turn
// ---------------------------------------------------------------------------

Api_Turn_Body :: struct {
	prompt:      string        `json:"prompt"`,
	session_key: string        `json:"session_key"`,
	cwd:         string        `json:"cwd"`,
	model:       Maybe(string) `json:"model"`,
	agent:       Maybe(string) `json:"agent"`,
	max_steps:   Maybe(int)    `json:"max_steps"`,
	max_tokens:  Maybe(int)    `json:"max_tokens"`,
	// true 表示这一轮是手动交接：prompt 变成新 session 的聚焦提示词（可为空）。
	handoff:     bool          `json:"handoff"`,
}

api_turn_start :: proc(user: rawptr, request: ^Http_Request, response: ^Http_Response) {
	app := (^App)(user)
	body: Api_Turn_Body
	if !api_parse_json(request.body, &body) {
		api_error(response, 400, "invalid_json", "request body must be a JSON object")
		return
	}
	prompt := body.prompt
	if body.handoff {
		// 交接时提示词只是聚焦点，空字符串表示只生成交接文档、不跑 turn。
		prompt = strings.trim_space(body.prompt)
		if len(prompt) > MAX_HANDOFF_PROMPT_BYTES {
			api_error(response, 413, "prompt_too_large", "handoff prompt must be at most 8KB")
			return
		}
	} else {
		if len(strings.trim_space(prompt)) == 0 {
			api_error(response, 400, "prompt_empty", "prompt is required")
			return
		}
		if len(prompt) > MAX_PROMPT_BYTES {
			api_error(response, 413, "prompt_too_large", "prompt must be at most 1MB")
			return
		}
	}
	if steps, ok := body.max_steps.?; ok && steps <= 0 {
		api_error(response, 400, "invalid_request", "max_steps must be a positive integer")
		return
	}
	if tokens, ok := body.max_tokens.?; ok && tokens <= 0 {
		api_error(response, 400, "invalid_request", "max_tokens must be a positive integer")
		return
	}

	// 新客户端会带 cwd；老客户端/直接调用不带时，按 session_key 找回
	// 该 session 已登记的目录，最后才回落到默认 project。
	cwd := strings.trim_space(body.cwd)
	if len(cwd) == 0 {
		state := runner_state(app, strings.trim_space(body.session_key), context.temp_allocator)
		cwd = state.cwd
	}
	project, ok := require_cwd_project(app, response, cwd)
	if !ok {
		return
	}

	request_options := Turn_Request {
		prompt      = prompt,
		session_key = strings.trim_space(body.session_key),
		cwd         = project.root,
		model       = non_empty_maybe(body.model),
		agent       = non_empty_maybe(body.agent),
		max_steps   = body.max_steps,
		max_tokens  = body.max_tokens,
		handoff     = body.handoff,
	}
	status, key, message := runner_start_turn(app, request_options, context.temp_allocator)
	switch status {
	case .Started:
		api_json(response, 202, Api_Accepted{accepted = true, session_key = key})
	case .Busy:
		api_error(response, 409, "turn_running", message)
	case .No_Session:
		api_error(response, 409, "handoff_unavailable", message)
	case .Shutting_Down:
		api_error(response, 503, "shutting_down", message)
	case .Failed:
		api_error(response, 500, "internal_error", message)
	}
}

non_empty_maybe :: proc(value: Maybe(string)) -> Maybe(string) {
	if text, ok := value.?; ok && len(strings.trim_space(text)) > 0 {
		return text
	}
	return nil
}

api_turn_cancel :: proc(user: rawptr, request: ^Http_Request, response: ^Http_Response) {
	app := (^App)(user)
	key, _ := query_param(request.query, "session_key")
	cancelled := runner_cancel(app, key)
	api_json(response, 202, Api_Cancelled{cancelled = cancelled})
}

// ---------------------------------------------------------------------------
// session title
// ---------------------------------------------------------------------------

Api_Title_Body :: struct {
	session_key: string `json:"session_key"`,
	cwd:         string `json:"cwd"`,
}

Api_Session_Title :: struct {
	session_key: string `json:"session_key"`,
	title:       string `json:"title"`,
}

// 人工刷新标题：同步跑一次 ap --session-title，期间该 session 不接受新 turn。
api_session_title :: proc(user: rawptr, request: ^Http_Request, response: ^Http_Response) {
	app := (^App)(user)
	body: Api_Title_Body
	if !api_parse_json(request.body, &body) {
		api_error(response, 400, "invalid_json", "request body must be a JSON object")
		return
	}
	// key 要在 runner 锁与整轮子进程里使用；用 heap 持有，不依赖请求 arena。
	key := strings.clone(strings.trim_space(body.session_key), context.allocator)
	defer delete(key, context.allocator)
	if len(key) == 0 {
		key = runner_current_key(app, context.allocator)
	}
	if len(key) == 0 {
		api_error(response, 404, "session_not_found", "no session is selected")
		return
	}
	title, status, message := runner_generate_title(app, key)
	defer if len(title) > 0 {
		delete(title, context.allocator)
	}
	defer if len(message) > 0 {
		delete(message, context.allocator)
	}
	switch status {
	case .Ok:
		api_json(response, 200, Api_Session_Title{session_key = key, title = title})
	case .No_Session:
		api_error(response, 409, "title_unavailable", message)
	case .Busy:
		api_error(response, 409, "turn_running", message)
	case .Failed:
		api_error(response, 500, "title_failed", message)
	}
}

// ---------------------------------------------------------------------------
// SSE
// ---------------------------------------------------------------------------

// 每个标签页订阅自己的 session（session_key 可以是 slot key 或真实 id），
// 只收到这个 session 的事件；不带参数时保持旧的「订阅全部」行为。
api_events :: proc(user: rawptr, request: ^Http_Request, response: ^Http_Response) {
	app := (^App)(user)
	key, _ := query_param(request.query, "session_key")
	sub: Sse_Subscriber
	if !sse_hub_subscribe_topic(&app.hub, &sub, key) {
		api_error(response, 500, "internal_error", "cannot register SSE subscriber")
		return
	}
	defer sse_hub_unsubscribe(&app.hub, &sub)

	response_set_header(response, "Content-Type", "text/event-stream")
	response_set_header(response, "Cache-Control", "no-cache")
	response_set_header(response, "Connection", "close")
	if !response_stream_start(response) {
		return
	}
	for {
		frame, ok := sse_subscriber_recv(&sub)
		if !ok {
			break
		}
		wrote := response_stream_write(response, transmute([]byte)frame)
		delete(frame, context.allocator)
		if !wrote {
			break
		}
	}
	response_stream_end(response)
}
