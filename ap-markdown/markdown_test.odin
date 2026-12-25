package apmarkdown

import "core:strings"
import "core:testing"
import "core:unicode/utf8"

@(test)
test_render_markdown_plain_blocks :: proc(t: ^testing.T) {
	src := "# Title\n\nA *para* with **bold** and `code`.\n\n- first\n- second\n\n> quote\n\n```odin\nx := 1\n```\n"
	out := Render(src, Options{}, context.temp_allocator)
	testing.expect(t, strings.contains(out, "# Title\n\n"))
	testing.expect(t, strings.contains(out, "A para with bold and `code`."))
	testing.expect(t, strings.contains(out, "- first\n- second\n"))
	testing.expect(t, strings.contains(out, "quote\n"))
	testing.expect(t, strings.contains(out, "```odin\nx := 1\n```\n"))
	testing.expect(t, strings.has_suffix(out, "\n"))
	testing.expect(t, !strings.has_suffix(out, "\n\n"))
}

@(test)
test_render_markdown_color :: proc(t: ^testing.T) {
	out := Render("# Hi\n\n*em* **strong** `code`\n", Options{color = true}, context.temp_allocator)
	testing.expect(t, strings.contains(out, BOLD + CYAN + "# " + RESET))
	testing.expect(t, strings.contains(out, DIM + "e" + RESET + DIM + "m" + RESET))
	testing.expect(t, strings.contains(out, BOLD + "s" + RESET + BOLD + "t" + RESET))
	testing.expect(t, strings.contains(out, YELLOW + "c" + RESET))
	testing.expect(t, strings.contains(out, YELLOW + "`" + RESET))
	// 无色模式下不输出任何 ANSI 序列。
	plain := Render("# Hi\n\n*em*\n", Options{}, context.temp_allocator)
	testing.expect(t, !strings.contains(plain, "\x1b["))
}

@(test)
test_render_markdown_wraps_to_width :: proc(t: ^testing.T) {
	src := "- 中文段落内容比较长，需要按列宽折行，缩进必须对齐\n"
	out := Render(src, Options{width = 20}, context.temp_allocator)
	lines := strings.split(out, "\n")
	testing.expect(t, len(lines) >= 3)
	testing.expect(t, strings.has_prefix(lines[0], "- "))
	testing.expect(t, strings.has_prefix(lines[1], "  "))
}

@(test)
test_render_markdown_links_and_html :: proc(t: ^testing.T) {
	src := "[site](https://example.com) [bad](javascript:alert(1)) ![alt](a.png)\n\n<div>raw</div>\n"
	plain := Render(src, Options{}, context.temp_allocator)
	testing.expect(t, strings.contains(plain, "site"))
	testing.expect(t, strings.contains(plain, "bad"))
	testing.expect(t, strings.contains(plain, "[图片: alt (a.png)]"))
	testing.expect(t, strings.contains(plain, "<div>raw</div>"))

	colored := Render(src, Options{color = true}, context.temp_allocator)
	// 普通链接带 OSC 8，危险协议不带。
	testing.expect(t, strings.contains(colored, "\x1b]8;;"))
	testing.expect(t, strings.count(colored, "\x1b]8;;") == 2)
}

@(test)
test_render_markdown_empty :: proc(t: ^testing.T) {
	testing.expect_value(t, Render("", Options{}, context.temp_allocator), "")
	testing.expect_value(t, Render("   \n\n", Options{}, context.temp_allocator), "")
}

@(test)
test_render_table_basic :: proc(t: ^testing.T) {
	src := "| 名称 | 值 |\n| --- | --- |\n| alpha | 1 |\n| beta | 2 |\n"
	out := Render(src, Options{}, context.temp_allocator)
	testing.expect(t, strings.contains(out, "│ 名称"))
	testing.expect(t, strings.contains(out, "├"))
	testing.expect(t, strings.contains(out, "┼"))
	testing.expect(t, strings.contains(out, "┤"))
	testing.expect(t, strings.contains(out, "│ alpha"))
	testing.expect(t, strings.contains(out, "│ beta"))
	// 无色模式不输出 ANSI。
	testing.expect(t, !strings.contains(out, "\x1b["))
}

@(test)
test_render_table_alignment :: proc(t: ^testing.T) {
	src := "| 左 | 中 | 右 |\n| :--- | :---: | ---: |\n| a | b | 1 |\n| long | long | 100 |\n"
	out := Render(src, Options{}, context.temp_allocator)
	lines := strings.split(out, "\n", context.temp_allocator)
	testing.expect(t, len(lines) >= 4)
	row := lines[2]
	// 左对齐挤到左边，右对齐挤到右边，居中两侧留白。
	testing.expect(t, strings.contains(row, "│ a    │"))
	testing.expect(t, strings.contains(row, "│  b   │"))
	testing.expect(t, strings.contains(row, "│   1 │"))
}

@(test)
test_render_table_escaped_pipe :: proc(t: ^testing.T) {
	src := "| 语法 | 说明 |\n| --- | --- |\n| `a \\| b` | 转义竖线 |\n"
	out := Render(src, Options{}, context.temp_allocator)
	testing.expect(t, strings.contains(out, "`a | b`"))
	testing.expect(t, strings.contains(out, "转义竖线"))
	// 转义和行内代码里的竖线不切列：整行仍是 2 列。
	lines := strings.split(out, "\n", context.temp_allocator)
	last := lines[len(lines) - 2]
	testing.expect_value(t, strings.count(last, BOX_V), 3)
}

@(test)
test_render_table_fits_width :: proc(t: ^testing.T) {
	src := "| 第一列很长的标题 | 第二列 | 第三列 |\n| --- | --- | --- |\n| 一段很长很长的中文内容需要折行显示 | short | tail |\n"
	out := Render(src, Options{width = 40}, context.temp_allocator)
	lines := strings.split(out, "\n", context.temp_allocator)
	for line in lines {
		if len(strings.trim_space(line)) > 0 {
			testing.expect(t, display_width(line) <= 40)
		}
	}
	testing.expect(t, utf8.valid_string(out))
}

@(test)
test_render_table_after_paragraph :: proc(t: ^testing.T) {
	src := "说明\n| a | b |\n| --- | --- |\n| 1 | 2 |\n后记\n"
	out := Render(src, Options{}, context.temp_allocator)
	testing.expect(t, strings.contains(out, "说明\n\n"))
	testing.expect(t, strings.contains(out, "│ a │ b │"))
	testing.expect(t, strings.contains(out, "│ 1 │ 2 │"))
	testing.expect(t, strings.contains(out, "\n\n后记"))
}

@(test)
test_render_table_requires_matching_columns :: proc(t: ^testing.T) {
	src := "| a | b |\n| --- |\n| 1 | 2 |\n"
	out := Render(src, Options{}, context.temp_allocator)
	testing.expect(t, !strings.contains(out, BOX_V))
	testing.expect(t, strings.contains(out, "| a | b |"))
}

@(test)
test_render_table_multiline_utf8 :: proc(t: ^testing.T) {
	src := "| 列一 | 列二 | 列三 |\n| --- | --- | --- |\n| 这是一段包含很多中文并且需要折成好几行的长文本 | 另一段也很长很长的中文单元格内容 | 第三段同样很长的中文内容需要折行 |\n"
	out := Render(src, Options{width = 36, color = true}, context.temp_allocator)
	testing.expect(t, utf8.valid_string(out))
	lines := strings.split(out, "\n", context.temp_allocator)
	for line in lines {
		if len(strings.trim_space(line)) > 0 {
			testing.expect(t, display_width(line) <= 36)
		}
	}
}
