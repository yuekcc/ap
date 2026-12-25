package apmarkdown

import cm "vendor:commonmark"

import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

BOX_H :: "─"
BOX_V :: "│"

Table_Align :: enum {
	Left,
	Center,
	Right,
}

Table_Row :: struct {
	cells: []string,
}

Table :: struct {
	header: Table_Row,
	align:  []Table_Align,
	rows:   []Table_Row,
}

// 判断一行是否为 GFM 表格的分隔行，例如 | :--- | ---: | --- |。
table_delimiter_cells :: proc(line: string, allocator := context.allocator) -> (cells: []string, align: []Table_Align, ok: bool) {
	if !strings.contains(line, "|") {
		return nil, nil, false
	}
	raw, split_ok := split_table_row(line, allocator)
	if !split_ok || len(raw) == 0 {
		return nil, nil, false
	}
	cells = make([]string, len(raw), allocator)
	align = make([]Table_Align, len(raw), allocator)
	for cell, i in raw {
		s := strings.trim_space(cell)
		if len(s) == 0 {
			delete(cells, allocator)
			delete(align, allocator)
			return nil, nil, false
		}
		left := s[0] == ':'
		right := s[len(s) - 1] == ':'
		if left {
			s = s[1:]
		}
		if right && len(s) > 0 {
			s = s[:len(s) - 1]
		}
		if len(s) == 0 {
			delete(cells, allocator)
			delete(align, allocator)
			return nil, nil, false
		}
		dashes := 0
		for k in 0 ..< len(s) {
			if s[k] != '-' {
				delete(cells, allocator)
				delete(align, allocator)
				return nil, nil, false
			}
			dashes += 1
		}
		if dashes < 1 {
			delete(cells, allocator)
			delete(align, allocator)
			return nil, nil, false
		}
		if left && right {
			align[i] = .Center
		} else if right {
			align[i] = .Right
		} else {
			align[i] = .Left
		}
	}
	return cells, align, true
}

// 按 GFM 规则拆一行：忽略行首行尾的 |，跳过 \| 转义和行内代码里的 |。
split_table_row :: proc(raw_line: string, allocator := context.allocator) -> (cells: []string, ok: bool) {
	line := strings.trim_right(raw_line, "\r\n")
	if !strings.contains(line, "|") {
		return nil, false
	}
	s := strings.trim_space(line)
	if len(s) > 0 && s[0] == '|' {
		s = s[1:]
	}
	if len(s) > 0 && s[len(s) - 1] == '|' && !is_escaped(s, len(s) - 1) {
		s = s[:len(s) - 1]
	}

	result := make([dynamic]string, 0, 4, allocator)
	start := 0
	backticks := 0
	for i := 0; i < len(s); {
		if s[i] == '\\' && i + 1 < len(s) {
			i += 2
			continue
		}
		if s[i] == '`' {
			// 统计连续反引号，配对的行内代码区间内不切列。
			run := 0
			for i + run < len(s) && s[i + run] == '`' {
				run += 1
			}
			if backticks == 0 {
				backticks = run
			} else if backticks == run {
				backticks = 0
			}
			i += run
			continue
		}
		if s[i] == '|' && backticks == 0 {
			append(&result, strings.trim_space(s[start:i]))
			start = i + 1
		}
		i += 1
	}
	append(&result, strings.trim_space(s[start:]))
	return result[:], true
}

is_escaped :: proc(s: string, pos: int) -> bool {
	slashes := 0
	for i := pos - 1; i >= 0 && s[i] == '\\'; i -= 1 {
		slashes += 1
	}
	return slashes % 2 == 1
}

// 把转义的 \| 还原成 |，其余内容原样保留，交给 inline 渲染处理格式。
unescape_cell :: proc(cell: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for i := 0; i < len(cell); {
		if cell[i] == '\\' && i + 1 < len(cell) && cell[i + 1] == '|' {
			strings.write_byte(&b, '|')
			i += 2
			continue
		}
		strings.write_byte(&b, cell[i])
		i += 1
	}
	return strings.to_string(b)
}

parse_table :: proc(lines: []string, allocator := context.allocator) -> (t: Table, ok: bool) {
	if len(lines) < 2 {
		return {}, false
	}
	header, hok := split_table_row(lines[0], allocator)
	if !hok || len(header) == 0 {
		return {}, false
	}
	_, align, dok := table_delimiter_cells(lines[1], allocator)
	if !dok || len(align) != len(header) {
		return {}, false
	}
	t.header.cells = header[:len(header)]
	t.align = align[:len(header)]
	rows := make([dynamic]Table_Row, 0, len(lines) - 2, allocator)
	for line in lines[2:] {
		if len(strings.trim_space(line)) == 0 || !strings.contains(line, "|") {
			continue
		}
		row_cells_fixed, rok := split_table_row(line, allocator)
		if !rok {
			continue
		}
		row_cells := make([dynamic]string, 0, len(header), allocator)
		for i := 0; i < len(header); i += 1 {
			if i < len(row_cells_fixed) {
				append(&row_cells, row_cells_fixed[i])
			} else {
				append(&row_cells, "")
			}
		}
		append(&rows, Table_Row{cells = row_cells[:]})
	}
	t.rows = rows[:]
	return t, true
}

// 把一个单元格的 Markdown 渲染成不带首尾换行的 ANSI 文本。
// 不在这里折行，列宽折行统一由 write_table_row 按列宽处理。
render_cell_inline :: proc(cell: string, color: bool, allocator := context.allocator) -> string {
	plain := unescape_cell(cell, context.temp_allocator)
	defer delete(plain, context.temp_allocator)
	if len(strings.trim_space(plain)) == 0 {
		return ""
	}
	root := cm.parse_document(raw_data(plain), len(plain), cm.DEFAULT_OPTIONS)
	if root == nil {
		return ""
	}
	defer cm.node_free(root)

	child := Context {
		opt = Options{width = 0, color = color},
		alloc = allocator,
	}
	child.buf = strings.builder_make(allocator)
	para := cm.node_first_child(root)
	if para != nil {
		render_inline_children(&child, para)
	}
	return strings.trim_right(strings.to_string(child.buf), "\n")
}

render_table :: proc(ctx: ^Context, lines: []string) {
	t, ok := parse_table(lines, ctx.alloc)
	if !ok {
		for line in lines {
			write_md_text(ctx, fmt.tprintf("%s%s\n", ctx.indent, line))
		}
		return
	}
	defer free_table(&t, ctx.alloc)

	ensure_blank_line(ctx)
	indent_width := display_width(ctx.indent)
	widths := table_column_widths(ctx, &t, indent_width)
	defer delete(widths, ctx.alloc)

	write_table_row(ctx, t.header.cells, widths, t.align, true)
	ctx.col = 0
	write_table_separator(ctx, widths)
	for row in t.rows {
		write_table_row(ctx, row.cells, widths, t.align, false)
	}
	write_line(ctx)
}

// 按每个单元格的可见宽度分配列宽：先满足自然宽度，超宽时再按比例压缩。
table_column_widths :: proc(ctx: ^Context, t: ^Table, indent_width: int) -> []int {
	n := len(t.header.cells)
	widths := make([]int, n, ctx.alloc)
	natural := make([]int, n, ctx.alloc)
	defer delete(natural, ctx.alloc)
	natural_total := 0
	for i := 0; i < n; i += 1 {
		nat := cell_natural_width(t.header.cells[i], ctx.opt.color)
		for row in t.rows {
			if i < len(row.cells) {
				nat = max(nat, cell_natural_width(row.cells[i], ctx.opt.color))
			}
		}
		natural[i] = nat
		natural_total += nat
	}

	overhead := indent_width + n * 3 + (n - 1)
	limited := ctx.opt.width > 0
	target := 0
	if limited {
		target = max(n, ctx.opt.width - overhead)
	}

	if !limited || natural_total <= target {
		for i := 0; i < n; i += 1 {
			widths[i] = max(1, natural[i])
		}
		return widths
	}

	// 从平均宽度起步，再按剩余额度逐列补齐，长列得到更多空间。
	base := target / n
	if base < 1 {
		base = 1
	}
	for i := 0; i < n; i += 1 {
		widths[i] = min(natural[i], base)
	}
	remaining := target
	for i := 0; i < n; i += 1 {
		remaining -= widths[i]
	}
	for remaining > 0 {
		changed := false
		for i := 0; i < n; i += 1 {
			if widths[i] < natural[i] {
				widths[i] += 1
				remaining -= 1
				changed = true
				if remaining == 0 {
					break
				}
			}
		}
		if !changed {
			break
		}
	}
	return widths
}

cell_natural_width :: proc(cell: string, color: bool) -> int {
	rendered := render_cell_inline(cell, color, context.temp_allocator)
	defer delete(rendered, context.temp_allocator)
	return max(display_width(rendered), 1)
}

write_table_separator :: proc(ctx: ^Context, widths: []int) {
	write_md_text(ctx, ctx.indent)
	sep: strings.Builder
	strings.write_string(&sep, "├")
	for w, i in widths {
		strings.write_string(&sep, strings.repeat(BOX_H, w + 2, ctx.alloc))
		if i + 1 < len(widths) {
			strings.write_string(&sep, "┼")
		} else {
			strings.write_string(&sep, "┤")
		}
	}
	paint_md(ctx, DIM, strings.to_string(sep))
	write_line(ctx)
}

write_table_row :: proc(ctx: ^Context, cells: []string, widths: []int, align: []Table_Align, header: bool) {
	rendered := make([][]string, len(cells), context.temp_allocator)
	defer {
		for lines in rendered {
			for line in lines {
				delete(line, context.temp_allocator)
			}
			delete(lines, context.temp_allocator)
		}
		delete(rendered, context.temp_allocator)
	}
	max_lines := 1
	for i := 0; i < len(cells); i += 1 {
		cell := cells[i]
		text := render_cell_inline(cell, ctx.opt.color, context.temp_allocator)
		defer delete(text, context.temp_allocator)
		// 换行后的每一行单独按列宽折行，避免跨行内容互相挤压。
		all: [dynamic]string
		for part in split_lines(text, context.temp_allocator) {
			defer delete(part, context.temp_allocator)
			for wrapped_line in wrap_styled_text(part, widths[i], ctx.opt.color, context.temp_allocator) {
				append(&all, wrapped_line)
			}
		}
		if len(all) == 0 {
			append(&all, strings.clone("", context.temp_allocator))
		}
		rendered[i] = all[:]
		max_lines = max(max_lines, len(all))
	}

	code := ""
	if header && ctx.opt.color {
		code = BOLD
	}
	for line_idx in 0 ..< max_lines {
		write_md_text(ctx, ctx.indent)
		paint_md(ctx, DIM, BOX_V)
		for i := 0; i < len(rendered); i += 1 {
			lines := rendered[i]
			text := ""
			if line_idx < len(lines) {
				text = lines[line_idx]
			}
			w := widths[i]
			pad := max(0, w - display_width(text))
			left, right := 0, 0
			if i < len(align) {
				switch align[i] {
				case .Left:
					right = pad
				case .Right:
					left = pad
				case .Center:
					left = pad / 2
					right = pad - left
				}
			} else {
				right = pad
			}
			write_md_text(ctx, " ")
			write_md_text(ctx, strings.repeat(" ", left, context.temp_allocator))
			write_md_text(ctx, text)
			write_md_text(ctx, strings.repeat(" ", right, context.temp_allocator))
			write_md_text(ctx, " ")
			paint_md(ctx, DIM, BOX_V)
		}
		write_line(ctx)
	}
}

// 把已经带 ANSI 样式的文本按可见列宽折行，保留转义序列且不拆开 grapheme。
wrap_styled_text :: proc(text: string, width: int, color: bool, allocator := context.allocator) -> []string {
	lines: [dynamic]string
	if width <= 0 {
		append(&lines, strings.clone(text, allocator))
		return lines[:]
	}
	b := strings.builder_make(allocator)
	active := strings.builder_make(allocator)
	col := 0
	link_url := ""
	i := 0
	for i < len(text) {
		if n := ansi_len(text[i:]); n > 0 {
			seq := text[i : i + n]
			if color && strings.has_prefix(seq, "\x1b]8;;") && seq != "\x1b]8;;\x1b\\" {
				link_url = strings.trim_suffix(strings.trim_prefix(seq, "\x1b]8;;"), "\x1b\\")
			} else if color && seq == "\x1b]8;;\x1b\\" {
				link_url = ""
			} else if strings.has_prefix(seq, "\x1b[") && strings.has_suffix(seq, "m") {
				if seq == "\x1b[0m" || seq == "\x1b[m" {
					strings.builder_reset(&active)
				} else {
					strings.write_string(&active, seq)
				}
			}
			strings.write_string(&b, seq)
			i += n
			continue
		}
		it := utf8.decode_grapheme_iterator_make(text[i:])
		piece, g, ok := utf8.decode_grapheme_iterate(&it)
		if !ok || len(piece) == 0 {
			break
		}
		w := g.width
		if col + w > width && col > 0 {
			if len(link_url) > 0 {
				strings.write_string(&b, "\x1b]8;;\x1b\\")
			}
			if strings.builder_len(active) > 0 {
				strings.write_string(&b, RESET)
			}
			append(&lines, strings.clone(strings.to_string(b), allocator))
			strings.builder_reset(&b)
			col = 0
			if len(link_url) > 0 {
				strings.write_string(&b, link_osc(link_url, allocator))
			}
			if strings.builder_len(active) > 0 {
				strings.write_string(&b, strings.to_string(active))
			}
		}
		strings.write_string(&b, piece)
		col += w
		i += len(piece)
	}
	if strings.builder_len(b) > 0 {
		append(&lines, strings.clone(strings.to_string(b), allocator))
	}
	return lines[:]
}

free_table :: proc(t: ^Table, allocator := context.allocator) {
	delete(t.header.cells, allocator)
	delete(t.align, allocator)
	for row in t.rows {
		delete(row.cells, allocator)
	}
	delete(t.rows, allocator)
}
