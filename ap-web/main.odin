package apweb

import client "../ap-core/client"

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

WEB_VERSION :: "0.1.0"
DEFAULT_PORT :: 8417
DEFAULT_HOST :: "127.0.0.1"

Web_Options :: struct {
	port:             int,
	host:             string,
	host_explicit:    bool,
	web_root:         Maybe(string),
	agent_bin:        Maybe(string),
	session_id:       Maybe(string),
	continue_session: bool,
	model:            Maybe(string),
	agent:            Maybe(string),
	max_steps:        Maybe(int),
	max_tokens:       Maybe(int),
	config_dir:       Maybe(string),
	cwd:              Maybe(string),
	help:             bool,
	version:          bool,
}

option_value :: proc(
	args: []string,
	i: int,
	inline: string,
	has_inline: bool,
	name: string,
) -> (value: string, next: int, err: client.Error) {
	if has_inline {
		return inline, i + 1, client.ok_error()
	}
	if i + 1 >= len(args) {
		return "", i + 1, client.errorf("%s requires a value", name)
	}
	return args[i + 1], i + 2, client.ok_error()
}

parse_positive_int :: proc(value, name: string) -> (int, client.Error) {
	n, ok := strconv.parse_int(value, 10)
	if !ok || n <= 0 {
		return 0, client.errorf("%s requires a positive integer", name)
	}
	return n, client.ok_error()
}

parse_port :: proc(value: string) -> (int, client.Error) {
	n, ok := strconv.parse_int(value, 10)
	if !ok || n <= 0 || n > 65535 {
		return 0, client.errorf("--port requires an integer in 1..65535")
	}
	return n, client.ok_error()
}

// 与 ap-tui/args.odin 保持同一套解析风格：--opt=value 与 --opt value 都支持，
// 布尔开关拒绝内联值。
parse_args :: proc(args: []string) -> (Web_Options, client.Error) {
	opts := Web_Options {
		port = DEFAULT_PORT,
		host = DEFAULT_HOST,
	}
	i := 1
	for i < len(args) {
		arg := args[i]
		name := arg
		inline := ""
		has_inline := false
		if eq := strings.index_byte(arg, '='); eq >= 0 && strings.has_prefix(arg, "--") {
			name = arg[:eq]
			inline = arg[eq + 1:]
			has_inline = true
		}

		switch name {
		case "-h", "--help":
			if has_inline {
				return opts, client.errorf("%s does not take a value", name)
			}
			opts.help = true
			i += 1
		case "--version":
			if has_inline {
				return opts, client.errorf("%s does not take a value", name)
			}
			opts.version = true
			i += 1
		case "-c", "--continue":
			if has_inline {
				return opts, client.errorf("%s does not take a value", name)
			}
			opts.continue_session = true
			i += 1
		case "-s", "--session":
			value, next, err := option_value(args, i, inline, has_inline, name)
			if !client.is_ok(err) {
				return opts, err
			}
			if len(value) == 0 {
				return opts, client.errorf("%s requires a session id", name)
			}
			opts.session_id = value
			i = next
		case "--port":
			value, next, err := option_value(args, i, inline, has_inline, name)
			if !client.is_ok(err) {
				return opts, err
			}
			port, perr := parse_port(value)
			if !client.is_ok(perr) {
				return opts, perr
			}
			opts.port = port
			i = next
		case "--host":
			value, next, err := option_value(args, i, inline, has_inline, name)
			if !client.is_ok(err) {
				return opts, err
			}
			if len(value) == 0 {
				return opts, client.errorf("%s requires a host", name)
			}
			opts.host = value
			opts.host_explicit = true
			i = next
		case "--web-root":
			value, next, err := option_value(args, i, inline, has_inline, name)
			if !client.is_ok(err) {
				return opts, err
			}
			opts.web_root = value
			i = next
		case "--agent-bin":
			value, next, err := option_value(args, i, inline, has_inline, name)
			if !client.is_ok(err) {
				return opts, err
			}
			opts.agent_bin = value
			i = next
		case "--model":
			value, next, err := option_value(args, i, inline, has_inline, name)
			if !client.is_ok(err) {
				return opts, err
			}
			opts.model = value
			i = next
		case "--agent":
			value, next, err := option_value(args, i, inline, has_inline, name)
			if !client.is_ok(err) {
				return opts, err
			}
			opts.agent = value
			i = next
		case "--max-steps":
			value, next, err := option_value(args, i, inline, has_inline, name)
			if !client.is_ok(err) {
				return opts, err
			}
			n, nerr := parse_positive_int(value, name)
			if !client.is_ok(nerr) {
				return opts, nerr
			}
			opts.max_steps = n
			i = next
		case "--max-tokens":
			value, next, err := option_value(args, i, inline, has_inline, name)
			if !client.is_ok(err) {
				return opts, err
			}
			n, nerr := parse_positive_int(value, name)
			if !client.is_ok(nerr) {
				return opts, nerr
			}
			opts.max_tokens = n
			i = next
		case "--config-dir":
			value, next, err := option_value(args, i, inline, has_inline, name)
			if !client.is_ok(err) {
				return opts, err
			}
			opts.config_dir = value
			i = next
		case "--cwd":
			value, next, err := option_value(args, i, inline, has_inline, name)
			if !client.is_ok(err) {
				return opts, err
			}
			opts.cwd = value
			i = next
		case:
			return opts, client.errorf("unknown argument: %s", arg)
		}
	}

	if opts.session_id != nil && opts.continue_session {
		return opts, client.errorf("-s/--session and -c/--continue are mutually exclusive")
	}
	return opts, client.ok_error()
}

App :: struct {
	options:     Web_Options,
	assets:      Assets,
	hub:         Sse_Hub,
	runner:      Runner,
	config_dir:  string,
	agent_bin:   string,
	project:     client.Project,
	cwd:         string,
	cwd_mu:      sync.Mutex, // 保护 cwd/project：pick 成功后会整体替换
	picker_busy: i32, // 原子标志：同一时刻只允许一个目录对话框
	// 可注入的目录选择实现：nil 时用 native_pick_directory，测试注入假 picker。
	pick:        Pick_Fn,
	pick_user:   rawptr,
	// 可注入的「打开文件管理器/终端」实现：nil 时用 open_workdir。
	open:        Open_Fn,
	open_user:   rawptr,
	heartbeat:   Heartbeat_State,
}

// 所有请求的统一入口：先查 api 路由表；未命中的 /api/* 返回 JSON 404/405，
// 其余走静态资源。
app_handle_request :: proc(user: rawptr, request: ^Http_Request, response: ^Http_Response) {
	app := (^App)(user)
	// 默认只监听回环地址，但浏览器允许任何网页向 127.0.0.1 发简单请求，
	// 而这个后端启动的 agent 能执行 shell。跨站请求必须在路由前拒绝。
	if !app_request_allowed(app, request) {
		api_error(response, 403, "forbidden", "request rejected: cross-origin or non-loopback host")
		return
	}
	if router_dispatch(&ROUTES, user, request, response) {
		return
	}
	if request.path == "/api" || strings.has_prefix(request.path, "/api/") {
		// 路径存在但方法不对，语义上应是 405，而不是「不认识这个端点」。
		if router_path_exists(&ROUTES, request.path) {
			api_error(response, 405, "method_not_allowed", "method not allowed for this endpoint")
		} else {
			api_error(response, 404, "not_found", "no such API endpoint")
		}
		return
	}
	serve_static(&app.assets, request, response)
}

print_usage :: proc() {
	fmt.print(
		`ap-web — ap 的浏览器客户端

用法:
  ap-web [options]

服务:
  --port <n>                监听端口（默认 8417）
  --host <addr>             监听地址（默认 127.0.0.1；显式非回环地址会打印安全警告）
  --web-root <dir>          开发模式：静态资源从磁盘读取，默认用编译进 exe 的 dist/

Agent:
  --agent-bin <path>        ap 可执行文件（每轮 turn 使用）
  --config-dir <dir>        传给 ap 的 $AP_CONFIG，默认 ~/.ap
  --model <id>              传给 ap 的 --model
  --agent <name>            传给 ap 的 --agent（子代理/人格名）
  --max-steps <n>           传给 ap 的 --max-steps
  --max-tokens <n>          传给 ap 的 --max-tokens
  --cwd <dir>               初始工作目录，默认进程启动目录

Session:
  -c, --continue            继续当前项目最近一次 session
  -s, --session <id>        恢复指定 session

其他:
  -h, --help                显示本帮助
  --version                 显示版本
`,
	)
}

is_loopback_host :: proc(host: string) -> bool {
	if strings.equal_fold(host, "localhost") || host == "::1" || host == "[::1]" {
		return true
	}
	if addr4, ok := net.parse_ip4_address(host); ok {
		return addr4[0] == 127
	}
	if addr6, ok := net.parse_ip6_address(host); ok {
		return addr6 == net.IP6_Address{0, 0, 0, 0, 0, 0, 0, 1}
	}
	return false
}

// 把 "127.0.0.1:8417" / "[::1]:8417" / "::1" 去成主机名。
host_without_port :: proc(host: string) -> string {
	text := strings.trim_space(host)
	if len(text) > 0 && text[0] == '[' {
		if end := strings.index_byte(text, ']'); end > 0 {
			return text[1:end]
		}
	}
	// 裸 IPv6 没有端口，不能按最后一个冒号切。
	if strings.count(text, ":") > 1 {
		return text
	}
	if colon := strings.last_index_byte(text, ':'); colon >= 0 {
		return text[:colon]
	}
	return text
}

// Origin 形如 "http://127.0.0.1:8417"；沙箱 iframe 与 data: URL 会发 "null"。
origin_host_is_local :: proc(origin: string) -> bool {
	sep := strings.index(origin, "://")
	if sep < 0 {
		return false
	}
	rest := origin[sep + 3:]
	if slash := strings.index_byte(rest, '/'); slash >= 0 {
		rest = rest[:slash]
	}
	return is_loopback_host(host_without_port(rest))
}

// 回环监听模式下只接受回环的 Host，以及回环或缺失的 Origin：
// - 没有 Origin 的非浏览器客户端（curl、脚本、测试）不受影响；
// - 挡住任意网页的跨站 POST（Origin 不匹配）；
// - 用 Host 挡住 DNS rebinding（evil.com 解析到 127.0.0.1 时 Host 仍是 evil.com）。
// 显式监听非回环地址时没有同源边界可言，启动日志已经警告，这里不再拦。
app_request_allowed :: proc(app: ^App, request: ^Http_Request) -> bool {
	if app.options.host_explicit && !is_loopback_host(app.options.host) {
		return true
	}
	if origin, has := header_value(request.headers, "origin"); has && len(origin) > 0 {
		if !origin_host_is_local(origin) {
			return false
		}
	}
	if host, has := header_value(request.headers, "host"); has && len(host) > 0 {
		if !is_loopback_host(host_without_port(host)) {
			return false
		}
	}
	return true
}

print_security_warning :: proc(host: string) {
	fmt.eprintln("================================================================")
	fmt.eprintfln("警告: ap-web 正在监听非回环地址 %s", host)
	fmt.eprintln("任何能连上该端口的人都可以通过 agent 执行 shell 命令。")
	fmt.eprintln("仅在可信网络中这样做，或改用 --host 127.0.0.1。")
	fmt.eprintln("================================================================")
}

// SIGINT/SIGTERM 的统一收尾：先停心跳、再终止运行中的 turn（等至多 5s），
// 最后清掉可能残留的子进程树。重复调用安全。
app_shutdown :: proc(app: ^App) {
	heartbeat_stop(&app.heartbeat)
	runner_shutdown(app)
	// 关停时必须唤醒还阻塞在 SSE recv 上的连接线程，否则进程退出会留下悬挂线程。
	sse_hub_destroy(&app.hub)
	client.cleanup_jobs()
}

on_shutdown_signal :: proc(user: rawptr) {
	app_shutdown((^App)(user))
}

// 信号处理器只置这个原子标志；收尾（停心跳、终止 turn、清理作业表）由
// shutdown watcher 线程执行。Unix 的信号处理器必须 async-signal-safe：
// 不能在处理器里加锁、轮询或分配。
SHUTDOWN_POLL_INTERVAL :: 20 * time.Millisecond

Shutdown_State :: struct {
	handler: proc(user: rawptr),
	user:    rawptr,
	pending: i32,
}

SHUTDOWN: Shutdown_State

shutdown_configure :: proc(handler: proc(user: rawptr), user: rawptr) {
	SHUTDOWN.handler = handler
	SHUTDOWN.user = user
}

// contextless：调用方是 C/系统调用约定的信号处理器，没有 Odin context。
shutdown_request :: proc "contextless" () {
	sync.atomic_store(&SHUTDOWN.pending, 1)
}

shutdown_pending :: proc() -> bool {
	return sync.atomic_load(&SHUTDOWN.pending) != 0
}

// 消费一次挂起请求并执行收尾；只由 watcher 线程调用。
shutdown_dispatch :: proc() -> bool {
	if !shutdown_pending() {
		return false
	}
	sync.atomic_store(&SHUTDOWN.pending, 0)
	if handler := SHUTDOWN.handler; handler != nil {
		handler(SHUTDOWN.user)
	}
	return true
}

shutdown_watch_thread :: proc() {
	context = runtime.default_context()
	for {
		if shutdown_dispatch() {
			os.exit(0)
		}
		time.sleep(SHUTDOWN_POLL_INTERVAL)
	}
}

shutdown_watcher_start :: proc() {
	_ = thread.create_and_start(shutdown_watch_thread, self_cleanup = true, name = "shutdown-watch")
}

run :: proc(args: []string) -> int {
	// 必须在任何窗口/COM 对话框出现前设置：原生目录选择框按显示器 DPI 渲染。
	setup_dpi_awareness()
	client.setup_console()
	argv := client.normalize_args(args)
	opts, oerr := parse_args(argv)
	if !client.is_ok(oerr) {
		fmt.eprintln("ap-web: ", oerr.message)
		fmt.eprintln("hint: run ap-web --help for usage")
		return 2
	}
	if opts.help {
		print_usage()
		return 0
	}
	if opts.version {
		fmt.printfln("ap-web %s", WEB_VERSION)
		return 0
	}

	web_root := ""
	if value, ok := opts.web_root.?; ok {
		web_root = value
	}
	assets, asset_err := make_assets(web_root)
	if len(asset_err) > 0 {
		fmt.eprintln("ap-web: ", asset_err)
		return 2
	}

	// 进程级 cwd：--cwd 决定的目录同时是 ap 子进程的工作目录与项目身份来源。
	cwd_input := "."
	if value, ok := opts.cwd.?; ok {
		cwd_input = value
	}
	cwd, cwd_err := client.canonicalize_path(cwd_input, true)
	if !client.is_ok(cwd_err) {
		fmt.eprintln("ap-web: ", cwd_err.message)
		return 2
	}
	if _, has_cwd := opts.cwd.?; has_cwd {
		if chdir_err := os.chdir(cwd); chdir_err != nil {
			fmt.eprintf("ap-web: cannot change directory to %s: %v\n", cwd, chdir_err)
			return 2
		}
	}

	config_dir, config_err := client.default_config_dir(opts.config_dir)
	if !client.is_ok(config_err) {
		fmt.eprintln("ap-web: ", config_err.message)
		return 2
	}
	project, project_err := client.locate_project(config_dir, cwd)
	if !client.is_ok(project_err) {
		fmt.eprintln("ap-web: ", project_err.message)
		return 2
	}
	agent_bin, agent_err := client.resolve_agent_bin(opts.agent_bin)
	if !client.is_ok(agent_err) {
		fmt.eprintln("ap-web: ", agent_err.message)
		return 2
	}

	app := App {
		options    = opts,
		assets     = assets,
		config_dir = config_dir,
		agent_bin  = agent_bin,
		project    = project,
		cwd        = cwd,
		pick       = native_pick_directory,
	}
	api_register_routes()
	sse_hub_init(&app.hub)
	runner_init(&app)

	if id, has_session := opts.session_id.?; has_session {
		if !os.exists(client.session_file(project, id)) {
			fmt.eprintf("ap-web: session %q not found in project %s\n", id, project.hash)
			return 2
		}
		_ = runner_session_resume(&app, id, cwd)
	} else if opts.continue_session {
		latest, latest_err := client.find_latest_root_session(project)
		if client.is_ok(latest_err) {
			_ = runner_session_resume(&app, latest, cwd)
			delete(latest, context.allocator)
		} else {
			fmt.println("ap-web: no previous session found, starting a new one")
		}
	}

	if !heartbeat_start(&app.heartbeat, &app.hub) {
		fmt.eprintln("ap-web: cannot start heartbeat thread")
		return 1
	}
	shutdown_configure(on_shutdown_signal, rawptr(&app))
	install_shutdown_signal_handler()
	shutdown_watcher_start()
	defer app_shutdown(&app)

	if opts.host_explicit && !is_loopback_host(opts.host) {
		print_security_warning(opts.host)
	}

	endpoint, resolve_err := resolve_endpoint(opts.host, opts.port)
	if len(resolve_err) > 0 {
		fmt.eprintln("ap-web: ", resolve_err)
		return 1
	}
	listener, listen_err := open_listener(endpoint)
	if len(listen_err) > 0 {
		fmt.eprintln("ap-web: ", listen_err)
		return 1
	}
	defer close_listener(&listener)

	display_host := opts.host
	if strings.contains_rune(display_host, ':') {
		display_host = fmt.tprintf("[%s]", display_host)
	}
	fmt.printfln("ap-web %s listening on http://%s:%d", WEB_VERSION, display_host, opts.port)
	if len(assets.web_root) > 0 {
		fmt.printfln("static: %s (disk)", assets.web_root)
	} else {
		fmt.printfln("static: embedded dist/ (%d files)", len(assets.embedded))
	}

	for {
		client, _, accepted := accept_client(&listener)
		if !accepted {
			fmt.eprintln("ap-web: accept failed, stopping")
			break
		}
		if sync.atomic_add(&open_connections, 1) > MAX_CONNECTIONS {
			// 超限直接丢弃：不做慢速客户端也能占住的写响应。
			sync.atomic_sub(&open_connections, 1)
			close_client(client)
			continue
		}
		ctx := new(Client_Context)
		ctx^ = {
			app    = &app,
			socket = client,
		}
		if thread.create_and_start_with_data(ctx, serve_client, self_cleanup = true) == nil {
			sync.atomic_sub(&open_connections, 1)
			close_client(client)
			free(ctx)
		}
	}
	return 0
}
