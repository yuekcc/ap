package aptui

import client "../ap-core/client"
import lineedit "../lineedit"

import "core:fmt"
import "core:os"
import "core:strings"
import "core:terminal"

App :: struct {
	options:    Tui_Options,
	project:    client.Project,
	renderer:   Renderer,
	agent_bin:  string,
	session_id: string,
	skills:     []Skill_Info,
	// 刚跑完一轮 ap，下一条提示符前需要先留一个空行。
	prompt_gap: bool,
}

renderer_note :: proc(app: ^App, text: string) {
	note(&app.renderer, text)
}

print_commands :: proc() {
	fmt.print(
		`交互命令:
  /new       丢弃当前 session，下一条提示词开始新 session
  /session   显示当前 session id
  /copy      复制最后一条 assistant 消息到系统剪贴板（OSC 52）
  /skill:<name> [参数]
             先读该技能的 SKILL.md 再照做
  /help      显示本帮助
  /quit      退出（/exit、/q 同义）
`,
	)
}

print_banner :: proc(app: ^App) {
	fmt.printfln("ap-tui %s · %s", TUI_VERSION, app.project.root)
	renderer_note(app, fmt.tprintf("agent: %s", app.agent_bin))
	if len(app.session_id) > 0 {
		renderer_note(app, fmt.tprintf("session: %s", app.session_id))
	} else {
		renderer_note(app, "session: new")
	}
	renderer_note(app, "commands: /help · /new · /session · /copy · /skill:<name> · /quit")
	banner := skills_banner(app.skills)
	for line in strings.split_lines(banner, context.temp_allocator) {
		if len(line) > 0 {
			renderer_note(app, line)
		}
	}
}

// 仅用于非 TTY / raw mode 不可用的回退路径；TTY 下由 lineedit 画 `› `。
write_prompt :: proc(app: ^App) {
	ensure_line_start(&app.renderer)
	paint(&app.renderer, BOLD + CYAN, "> ")
}

Command_Result :: enum {
	Not_Command,
	Handled,
	Quit,
}

handle_command :: proc(app: ^App, line: string) -> Command_Result {
	switch line {
	case "/quit", "/exit", "/q":
		return .Quit
	case "/help":
		print_commands()
		return .Handled
	case "/new":
		if len(app.session_id) > 0 {
			delete(app.session_id, context.allocator)
			app.session_id = ""
		}
		renderer_note(app, "new session: 下一条提示词会新建 session")
		return .Handled
	case "/session":
		if len(app.session_id) > 0 {
			renderer_note(app, fmt.tprintf("session: %s", app.session_id))
		} else {
			renderer_note(app, "session: new（尚未发送提示词）")
		}
		return .Handled
	case "/copy":
		copy_last_message(app)
		return .Handled
	}
	// `/` 开头的裸单词当作命令。未知命令只给提示，不当成提示词发给模型：
	// `/q` 这类手滑会白跑一轮。绝对路径含第二个 `/`，仍按提示词发送。
	if looks_like_command(line) {
		renderer_note(app, fmt.tprintf("unknown command: %s", line))
		renderer_note(app, "commands: /help · /new · /session · /copy · /skill:<name> · /quit")
		return .Handled
	}
	return .Not_Command
}

// 命令名是不含空格与 `/` 的单词，因此能和绝对路径区分开。
looks_like_command :: proc(line: string) -> bool {
	if len(line) < 2 || line[0] != '/' {
		return false
	}
	for i in 1 ..< len(line) {
		switch line[i] {
		case ' ', '\t', '/':
			return false
		}
	}
	return true
}

run_input_loop :: proc(app: ^App, input: ^Input, cancel: ^client.Cancel_Token) {
	for {
		text, eof := read_prompt(app, input)
		if eof {
			return
		}
		trimmed := strings.trim_space(text)
		if len(trimmed) == 0 {
			continue
		}
		if expanded, consumed := resolve_skill_input(app, trimmed); consumed {
			if len(expanded) > 0 {
				run_agent_turn(app, expanded, cancel)
				app.prompt_gap = true
			}
			free_all(context.temp_allocator)
			continue
		}
		switch handle_command(app, trimmed) {
		case .Quit:
			return
		case .Handled:
			free_all(context.temp_allocator)
			continue
		case .Not_Command:
		}
		run_agent_turn(app, text, cancel)
		app.prompt_gap = true
		free_all(context.temp_allocator)
	}
}

run :: proc(args: []string) -> int {
	client.setup_console()
	argv := client.normalize_args(args)
	opts, oerr := parse_args(argv)
	if !client.is_ok(oerr) {
		fmt.eprintln("ap-tui: ", oerr.message)
		fmt.eprintln("hint: run ap-tui --help for usage")
		return 2
	}
	if opts.help {
		print_usage()
		return 0
	}
	if opts.version {
		fmt.printfln("ap-tui %s", TUI_VERSION)
		return 0
	}

	config_dir, cerr := client.default_config_dir(opts.config_dir)
	if !client.is_ok(cerr) {
		fmt.eprintln("ap-tui: ", cerr.message)
		return 2
	}
	cwd, cwderr := client.canonicalize_path(".", true)
	if !client.is_ok(cwderr) {
		fmt.eprintln("ap-tui: ", cwderr.message)
		return 2
	}
	project, perr := client.locate_project(config_dir, cwd)
	if !client.is_ok(perr) {
		fmt.eprintln("ap-tui: ", perr.message)
		return 2
	}
	agent_bin, aerr := client.resolve_agent_bin(opts.agent_bin)
	if !client.is_ok(aerr) {
		fmt.eprintln("ap-tui: ", aerr.message)
		return 2
	}
	tui_settings, settings_warning := load_tui_settings(project.config_dir)

	color := !opts.no_color &&
		terminal.is_terminal(os.stdout) &&
		terminal.color_enabled

	skills := discover_skills(project.root)
	defer destroy_skills(skills)

	app := App {
		options = opts,
		project = project,
		agent_bin = agent_bin,
		skills = skills,
		renderer = {
			out = os.stdout,
			color = color,
			project = &project,
			at_line_start = true,
			markdown_enabled = tui_settings.enable_markdown,
		},
	}

	if id, ok := opts.session_id.?; ok {
		if !os.exists(client.session_file(project, id)) {
			fmt.eprintfln(
				"ap-tui: session %q not found in project %s (expected %s)",
				id,
				project.hash,
				client.session_file(project, id),
			)
			return 2
		}
		remember_session(&app, id)
	} else if opts.continue_session {
		found, ferr := client.find_latest_root_session(project)
		if client.is_ok(ferr) {
			remember_session(&app, found)
			delete(found, context.allocator)
		} else {
			renderer_note(&app, ferr.message)
			renderer_note(&app, "starting a new session")
		}
	}

	// Ctrl+C 只取消正在跑的 turn；正常退出与崩溃两条路径都要收掉子进程树。
	cancel: client.Cancel_Token
	// 处理器只在本次 run 的栈帧存活期间触发；显式转换表示有意把地址交给全局。
	install_signal_handlers(cast(^client.Cancel_Token) rawptr(&cancel))
	defer client.cleanup_jobs()

	print_banner(&app)
	if len(settings_warning) > 0 {
		renderer_note(&app, settings_warning)
	}
	if len(app.session_id) > 0 {
		if err := replay_session(&app, app.session_id); !client.is_ok(err) {
			renderer_note(&app, err.message)
		}
	}

	input: Input
	if !input_init(&input, &app) {
		renderer_note(&app, "failed to initialize line editor")
		return 1
	}
	defer input_destroy(&input)

	// 实时渲染才拿得到真实终端宽度；历史重放发生在 input 初始化之前，不折行。
	if cols, _ := lineedit.line_editor_terminal_size(&input.editor); cols > 20 {
		app.renderer.markdown.width = cols - 2
	}

	run_input_loop(&app, &input, &cancel)
	return 0
}
