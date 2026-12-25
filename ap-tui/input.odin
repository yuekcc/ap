package aptui

import lineedit "../lineedit"

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

// Input 把行编辑交给 lineedit。raw 只在每条 prompt 期间打开：
// turn 运行期间恢复 cooked mode，Ctrl+C 仍然是内核 SIGINT。
Input :: struct {
	editor:    lineedit.Line_Editor,
	stdin_tty: bool,
	inited:    bool,
}

Tui_Command :: struct {
	text:        string,
	description: string,
}

TUI_COMMANDS := [?]Tui_Command {
	{"/new", "丢弃当前 session，下一条提示词新建 session"},
	{"/session", "显示当前 session id"},
	{"/copy", "复制最后一条 assistant 消息到系统剪贴板（OSC 52）"},
	{"/help", "显示命令列表"},
	{"/quit", "退出"},
	{"/exit", "退出（/quit 同义）"},
	{"/q", "退出（/quit 同义）"},
}

// fuzzy_score 按子序列模糊匹配候选文本，不区分大小写；连续命中与词首命中加分。
// 与 omf-tui 的排序规则一致，让更接近输入的候选排在前面。
fuzzy_score :: proc(text: string, query: string) -> (score: int, matched: bool) {
	if len(query) == 0 {
		return 0, true
	}
	qi := 0
	prev_matched := false
	prev_boundary := true
	for r in text {
		if qi >= len(query) {
			break
		}
		qr, qsize := utf8.decode_rune_in_string(query[qi:])
		if qsize <= 0 {
			break
		}
		if unicode.to_lower(r) == unicode.to_lower(qr) {
			score += 1
			if prev_matched {
				score += 4
			}
			if prev_boundary {
				score += 3
			}
			qi += qsize
			prev_matched = true
		} else {
			prev_matched = false
		}
		prev_boundary = r == '/' || r == ':' || r == '-' || r == '_' || r == ' '
	}
	return score, qi == len(query)
}

Scored_Completion :: struct {
	completion: lineedit.Completion,
	score:      int,
}

clone_completion :: proc(text, description: string) -> (completion: lineedit.Completion, ok: bool) {
	cloned_text, err := strings.clone(text)
	if err != nil {
		return {}, false
	}
	cloned_description, derr := strings.clone(description)
	if derr != nil {
		delete(cloned_text)
		return {}, false
	}
	return lineedit.Completion{text = cloned_text, description = cloned_description}, true
}

collect_completion_matches :: proc(
	matches: ^[dynamic]Scored_Completion,
	text, description, query: string,
) {
	score, matched := fuzzy_score(text, query)
	if !matched {
		return
	}
	completion, ok := clone_completion(text, description)
	if !ok {
		return
	}
	append(matches, Scored_Completion{completion = completion, score = score})
}

// 只补全整行都是斜杠命令的情况；带空格或参数后不再补全。
// 输入去掉开头的 `/` 作为 query，对内置命令和 /skill:<name> 做模糊匹配；
// 单独的 `/`（空 query）列出全部候选，同分保持原有顺序。
tui_complete :: proc(ctx: rawptr, line: string, cursor: int, out: ^[dynamic]lineedit.Completion) {
	_ = cursor
	token := strings.trim_left_space(line)
	if len(token) == 0 || token[0] != '/' {
		return
	}
	for i in 0 ..< len(token) {
		switch token[i] {
		case ' ', '\t', '\n', '\r':
			return
		}
	}

	query := token[1:]
	matches := make([dynamic]Scored_Completion, 0, len(TUI_COMMANDS) + 8)
	defer delete(matches)
	for cmd in TUI_COMMANDS {
		collect_completion_matches(&matches, cmd.text, cmd.description, query)
	}
	app := cast(^App)ctx
	if app != nil {
		for skill in app.skills {
			candidate := fmt.tprintf("%s%s", SKILL_PREFIX, skill.name)
			collect_completion_matches(&matches, candidate, skill.description, query)
		}
	}
	slice.stable_sort_by(matches[:], proc(a, b: Scored_Completion) -> bool {
		return a.score > b.score
	})
	for item in matches {
		append(out, item.completion)
	}
}

input_init :: proc(input: ^Input, completer_ctx: rawptr = nil) -> bool {
	input^ = {}
	input.stdin_tty = os.is_tty(os.stdin)
	input.inited = lineedit.line_editor_init_file(&input.editor, os.stdin, os.stdout)
	if input.inited {
		input.editor.config.completer = lineedit.Completer{
			ctx      = completer_ctx,
			complete = tui_complete,
		}
	}
	return input.inited
}

input_destroy :: proc(input: ^Input) {
	if input.inited {
		lineedit.line_editor_destroy(&input.editor)
		input.inited = false
	}
}

// 一轮 turn 之后先空一行，再画下一条提示符；只在本轮真的跑过 ap 时生效。
// raw 下 OPOST 被关闭，不能经 renderer 写裸 \n。
write_turn_gap :: proc(app: ^App, input: ^Input) {
	if !app.prompt_gap {
		return
	}
	app.prompt_gap = false

	if input.inited && input.editor.raw {
		if !app.renderer.at_line_start {
			lineedit.line_editor_write_string(&input.editor, "\r\n")
		}
		lineedit.line_editor_write_string(&input.editor, "\r\n")
		app.renderer.at_line_start = true
		return
	}

	ensure_line_start(&app.renderer)
	write_text(&app.renderer, "\n")
}

read_prompt :: proc(app: ^App, input: ^Input) -> (text: string, eof: bool) {
	if input.inited {
		// 每轮 prompt 前进入 raw；begin/read_line 也会自动进入，这里是幂等的。
		_ = lineedit.line_editor_enter_raw(&input.editor)
	}
	write_turn_gap(app, input)

	if input.inited && input.editor.raw {
		// 上一段输出不一定停在行首；raw 下补 \r\n 后再画 prompt。
		if !app.renderer.at_line_start {
			lineedit.line_editor_write_string(&input.editor, "\r\n")
		}
		app.renderer.at_line_start = false

		prompt := "› "
		if app.renderer.color {
			prompt = BOLD + CYAN + "› " + RESET
		}

		line, status := lineedit.line_editor_read_line(&input.editor, prompt)
		switch status {
		case .Ok:
			text = strings.clone(line, context.temp_allocator)
			delete(line)
			app.renderer.at_line_start = true
			lineedit.line_editor_leave_raw(&input.editor)
			return text, false
		case .Cancel, .Eof, .Error:
			app.renderer.at_line_start = true
			lineedit.line_editor_leave_raw(&input.editor)
			return "", true
		}
	}

	// 非 tty：lineedit 的 pipe 模式不画提示符，由 renderer 补。
	write_prompt(app)
	line, status := lineedit.line_editor_read_line(&input.editor, "")
	switch status {
	case .Ok:
		text = strings.clone(line, context.temp_allocator)
		delete(line)
		if input.stdin_tty {
			app.renderer.at_line_start = true
		} else {
			ensure_line_start(&app.renderer)
		}
		return text, false
	case .Cancel, .Eof, .Error:
		return "", true
	}
	return "", true
}
