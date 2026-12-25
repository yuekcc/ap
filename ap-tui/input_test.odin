package aptui

import lineedit "../lineedit"

import "core:testing"

clear_completions :: proc(out: ^[dynamic]lineedit.Completion) {
	for c in out^ {
		delete(c.text)
		delete(c.description)
	}
	clear(out)
}

@(test)
test_tui_complete_commands :: proc(t: ^testing.T) {
	out: [dynamic]lineedit.Completion
	defer {
		clear_completions(&out)
		delete(out)
	}

	tui_complete(nil, "/", 1, &out)
	testing.expect_value(t, len(out), len(TUI_COMMANDS))

	clear_completions(&out)
	tui_complete(nil, "/h", 2, &out)
	testing.expect_value(t, len(out), 1)
	if len(out) == 1 {
		testing.expect_value(t, out[0].text, "/help")
		testing.expect(t, len(out[0].description) > 0)
	}

	clear_completions(&out)
	tui_complete(nil, "/s", 2, &out)
	testing.expect_value(t, len(out), 1)
	if len(out) == 1 {
		testing.expect_value(t, out[0].text, "/session")
	}

	clear_completions(&out)
	tui_complete(nil, "/q", 2, &out)
	testing.expect_value(t, len(out), 2)
	if len(out) == 2 {
		// 先列正式命令名，再列 /q 这个缩写。
		testing.expect_value(t, out[0].text, "/quit")
		testing.expect_value(t, out[1].text, "/q")
	}

	clear_completions(&out)
	tui_complete(nil, "hello", 5, &out)
	testing.expect_value(t, len(out), 0)

	clear_completions(&out)
	tui_complete(nil, "/h foo", 6, &out)
	testing.expect_value(t, len(out), 0)
}

@(test)
test_tui_complete_skills :: proc(t: ^testing.T) {
	app := App {
		skills = []Skill_Info {
			{name = "alpha", description = "does alpha"},
			{name = "bravo", description = "does bravo"},
		},
	}
	out: [dynamic]lineedit.Completion
	defer {
		clear_completions(&out)
		delete(out)
	}

	tui_complete(&app, "/", 1, &out)
	testing.expect_value(t, len(out), len(TUI_COMMANDS) + 2)
	if len(out) == len(TUI_COMMANDS) + 2 {
		testing.expect_value(t, out[len(TUI_COMMANDS)].text, "/skill:alpha")
		testing.expect_value(t, out[len(TUI_COMMANDS)].description, "does alpha")
		testing.expect_value(t, out[len(TUI_COMMANDS) + 1].text, "/skill:bravo")
	}

	clear_completions(&out)
	tui_complete(&app, "/skill:", 7, &out)
	testing.expect_value(t, len(out), 2)
	if len(out) == 2 {
		testing.expect_value(t, out[0].text, "/skill:alpha")
		testing.expect_value(t, out[1].text, "/skill:bravo")
	}

	clear_completions(&out)
	tui_complete(&app, "/skill:al", 9, &out)
	testing.expect_value(t, len(out), 1)
	if len(out) == 1 {
		testing.expect_value(t, out[0].text, "/skill:alpha")
	}

	clear_completions(&out)
	tui_complete(&app, "/s", 2, &out)
	testing.expect_value(t, len(out), 3)
	if len(out) == 3 {
		testing.expect_value(t, out[0].text, "/session")
		testing.expect_value(t, out[1].text, "/skill:alpha")
		testing.expect_value(t, out[2].text, "/skill:bravo")
	}

	clear_completions(&out)
	tui_complete(&app, "/skill:al arg", 12, &out)
	testing.expect_value(t, len(out), 0)

	// 模糊匹配：不连续、跳字符也能命中，不区分大小写。
	clear_completions(&out)
	tui_complete(&app, "/slp", 4, &out)
	testing.expect_value(t, len(out), 1)
	if len(out) == 1 {
		testing.expect_value(t, out[0].text, "/skill:alpha")
	}

	clear_completions(&out)
	tui_complete(&app, "/ALP", 4, &out)
	testing.expect_value(t, len(out), 1)
	if len(out) == 1 {
		testing.expect_value(t, out[0].text, "/skill:alpha")
	}

	// 连续/词首命中分数更高，排在前面。
	clear_completions(&out)
	tui_complete(&app, "/e", 2, &out)
	testing.expect(t, len(out) >= 4)
	if len(out) >= 4 {
		testing.expect_value(t, out[0].text, "/exit")
	}
}
