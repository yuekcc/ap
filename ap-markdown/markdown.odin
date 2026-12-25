package apmarkdown

import cm "vendor:commonmark"

import "base:runtime"
import "core:encoding/base64"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

// 判断 lines[i] 是否为 GFM 表格的表头行：当前行含 |，下一行是合法分隔行且列数一致。
table_start_at :: proc(lines: []string, i: int) -> bool {
	if i + 1 >= len(lines) || !strings.contains(lines[i], "|") {
		return false
	}
	header, hok := split_table_row(lines[i], context.temp_allocator)
	if !hok || len(header) == 0 {
		return false
	}
	_, align, dok := table_delimiter_cells(lines[i + 1], context.temp_allocator)
	if !dok || len(align) != len(header) {
		return false
	}
	return true
}

RESET  :: "\x1b[0m"
BOLD   :: "\x1b[1m"
DIM    :: "\x1b[2m"
GREEN  :: "\x1b[32m"
YELLOW :: "\x1b[33m"
BLUE   :: "\x1b[34m"
CYAN   :: "\x1b[36m"

// Options 控制终端渲染的折行宽度与颜色。width 是可见列宽上限，0 表示不折行。
Options :: struct {
	width: int,
	color: bool,
}

// 把 CommonMark 文本渲染成带 ANSI 样式的终端文本。解析走 vendor:commonmark，
// 遍历 AST 和排版在这里完成，不调用外部程序。
Render :: proc(text: string, opt: Options, allocator := context.allocator) -> string {
	if len(text) == 0 {
		return ""
	}

	ctx := Context {
		opt = opt,
		alloc = allocator,
	}
	ctx.buf = strings.builder_make(allocator)
	render_markdown_source(&ctx, text)
	out := strings.trim_right(strings.to_string(ctx.buf), "\n")
	if len(out) == 0 {
		return ""
	}
	return strings.concatenate({out, "\n"}, allocator)
}

// 逐行扫描：GFM 表格单独解析，其余连续行交给 CommonMark。
render_markdown_source :: proc(ctx: ^Context, text: string) {
	lines := split_lines(text, context.temp_allocator)
	defer delete(lines)

	i := 0
	block_start := 0
	for i < len(lines) {
		if table_start_at(lines[:], i) {
			render_commonmark_lines(ctx, lines[block_start:i])
			end := i + 2
			for end < len(lines) && len(strings.trim_space(lines[end])) > 0 && strings.contains(lines[end], "|") {
				end += 1
			}
			render_table(ctx, lines[i:end])
			i = end
			block_start = end
			continue
		}
		i += 1
	}
	render_commonmark_lines(ctx, lines[block_start:])
}

render_commonmark_lines :: proc(ctx: ^Context, lines: []string) {
	if len(lines) == 0 {
		return
	}
	block := strings.join(lines, "\n", context.temp_allocator)
	if len(strings.trim_space(block)) == 0 {
		return
	}
	root := cm.parse_document(raw_data(block), len(block), cm.DEFAULT_OPTIONS)
	if root != nil {
		render_node_children(ctx, root)
		cm.node_free(root)
	}
	delete(block, context.temp_allocator)
}

Context :: struct {
	opt:       Options,
	alloc:     runtime.Allocator,
	buf:       strings.Builder,
	indent:    string,
	col:       int,
	bold:      bool,
	dim:       bool,
	fg:        string,
	link_url:  string,
	link_open: bool,
}

render_node_children :: proc(ctx: ^Context, parent: ^cm.Node) {
	node := cm.node_first_child(parent)
	for node != nil {
		render_block(ctx, node)
		node = cm.node_next(node)
	}
}

render_block :: proc(ctx: ^Context, node: ^cm.Node) {
	switch cm.node_get_type(node) {
	case .Paragraph:
		ensure_blank_line(ctx)
		render_inline_children(ctx, node)
		write_line(ctx)
	case .Heading:
		ensure_blank_line(ctx)
		level := int(cm.node_get_heading_level(node))
		if level < 1 {
			level = 1
		}
		prefix := fmt.aprintf("%s ", strings.repeat("#", level, ctx.alloc), allocator = ctx.alloc)
		defer delete(prefix, ctx.alloc)
		paint_md(ctx, BOLD + CYAN, fmt.tprintf("%s%s", ctx.indent, prefix))
		render_inline_children(ctx, node)
		write_line(ctx)
	case .Block_Quote:
		ensure_blank_line(ctx)
		saved := ctx.indent
		ctx.indent = strings.concatenate({saved, "> "}, ctx.alloc)
		defer {
			delete(ctx.indent, ctx.alloc)
			ctx.indent = saved
		}
		child := cm.node_first_child(node)
		for child != nil {
			if cm.node_get_type(child) == .List && !strings.has_suffix(strings.to_string(ctx.buf), "\n") {
				write_md_text(ctx, ctx.indent)
			}
			render_block(ctx, child)
			child = cm.node_next(child)
		}
	case .List:
		ensure_blank_line(ctx)
		saved := ctx.indent
		ordered := cm.node_get_list_type(node) == .Ordered
		marker_width := 2
		if ordered {
			marker_width = len(fmt.aprintf("%d", int(cm.node_get_list_start(node)), allocator = context.temp_allocator)) + 2
		}
		ctx.indent = strings.concatenate({saved, strings.repeat(" ", marker_width, ctx.alloc)}, ctx.alloc)
		defer {
			delete(ctx.indent, ctx.alloc)
			ctx.indent = saved
		}
		number := int(cm.node_get_list_start(node))
		item := cm.node_first_child(node)
		for item != nil {
			prefix := strings.clone("- ", ctx.alloc)
			if ordered {
				prefix = fmt.aprintf("%d. ", number, allocator = ctx.alloc)
				number += 1
			}
			defer delete(prefix, ctx.alloc)
			paint_md(ctx, CYAN, fmt.tprintf("%s%s", saved, prefix))
			render_list_item(ctx, item)
			item = cm.node_next(item)
		}
	case .Code_Block:
		ensure_blank_line(ctx)
		info := cstring_to_string(cm.node_get_fence_info(node), ctx.alloc)
		defer delete(info, ctx.alloc)
		write_md_text(ctx, fmt.tprintf("%s```%s\n", ctx.indent, info))
		literal := cstring_to_string(cm.node_get_literal(node), ctx.alloc)
		defer delete(literal, ctx.alloc)
		for line in split_lines(strings.trim_right(literal, "\n"), ctx.alloc) {
			defer delete(line, ctx.alloc)
			paint_md(ctx, GREEN, fmt.tprintf("%s%s", ctx.indent, line))
			write_line(ctx)
		}
		write_md_text(ctx, fmt.tprintf("%s```\n", ctx.indent))
	case .Thematic_Break:
		ensure_blank_line(ctx)
		write_md_text(ctx, fmt.tprintf("%s───\n", ctx.indent))
	case .HTML_Block, .Custom_Block:
		literal := cstring_to_string(cm.node_get_literal(node), ctx.alloc)
		defer delete(literal, ctx.alloc)
		ensure_blank_line(ctx)
		for line in split_lines(strings.trim_right(literal, "\r\n"), ctx.alloc) {
			defer delete(line, ctx.alloc)
			paint_md(ctx, DIM, fmt.tprintf("%s%s", ctx.indent, line))
			write_line(ctx)
		}
	case .None, .Document, .Item, .Text, .Soft_Break, .Line_Break, .Code, .HTML_Inline, .Custom_Inline, .Emph, .Strong, .Link, .Image:
		render_node_children(ctx, node)
	}
}

render_list_item :: proc(ctx: ^Context, item: ^cm.Node) {
	node := cm.node_first_child(item)
	if node != nil && cm.node_get_type(node) == .Paragraph {
		render_inline_children(ctx, node)
		write_line(ctx)
		node = cm.node_next(node)
	}
	for node != nil {
		render_block(ctx, node)
		node = cm.node_next(node)
	}
}

render_inline_children :: proc(ctx: ^Context, parent: ^cm.Node) {
	node := cm.node_first_child(parent)
	for node != nil {
		render_inline(ctx, node)
		node = cm.node_next(node)
	}
}

render_inline :: proc(ctx: ^Context, node: ^cm.Node) {
	switch cm.node_get_type(node) {
	case .Text:
		write_wrapped(ctx, cstring_to_string(cm.node_get_literal(node), ctx.alloc))
	case .Code:
		code := cstring_to_string(cm.node_get_literal(node), ctx.alloc)
		defer delete(code, ctx.alloc)
		saved_fg := ctx.fg
		if ctx.opt.color {
			ctx.fg = YELLOW
		}
		write_wrapped(ctx, fmt.tprintf("`%s`", code))
		ctx.fg = saved_fg
	case .Soft_Break:
		saved_url := ctx.link_url
		ctx.link_url = ""
		write_wrapped(ctx, " ")
		ctx.link_url = saved_url
	case .Line_Break:
		write_line(ctx)
		write_md_text(ctx, ctx.indent)
	case .Emph, .Strong:
		saved_bold, saved_dim := ctx.bold, ctx.dim
		if cm.node_get_type(node) == .Emph {
			ctx.dim = true
		} else {
			ctx.bold = true
		}
		defer {
			ctx.bold, ctx.dim = saved_bold, saved_dim
		}
		render_inline_children(ctx, node)
	case .Link:
		url := cstring_to_string(cm.node_get_url(node), ctx.alloc)
		defer delete(url, ctx.alloc)
		title := cstring_to_string(cm.node_get_title(node), ctx.alloc)
		defer delete(title, ctx.alloc)
		saved := ctx.link_url
		if len(url) > 0 && !strings.has_prefix(url, "javascript:") && !strings.has_prefix(url, "data:") {
			ctx.link_url = url
		}
		defer ctx.link_url = saved
		render_inline_children(ctx, node)
		if len(title) > 0 {
			saved_url := ctx.link_url
			ctx.link_url = ""
			write_wrapped(ctx, fmt.tprintf(" (%s)", title))
			ctx.link_url = saved_url
		}
	case .Image:
		alt := node_plain_text(node, ctx.alloc)
		defer delete(alt, ctx.alloc)
		url := cstring_to_string(cm.node_get_url(node), ctx.alloc)
		defer delete(url, ctx.alloc)
		label := "图片"
		if len(alt) > 0 {
			label = fmt.tprintf("图片: %s", alt)
		}
		if len(url) > 0 {
			label = fmt.tprintf("%s (%s)", label, url)
		}
		write_wrapped(ctx, fmt.tprintf("[%s]", label))
	case .HTML_Inline, .Custom_Inline:
		write_wrapped(ctx, cstring_to_string(cm.node_get_literal(node), ctx.alloc))
	case .None, .Document, .Block_Quote, .List, .Item, .Code_Block, .HTML_Block, .Custom_Block, .Paragraph, .Heading, .Thematic_Break:
		render_inline_children(ctx, node)
	}
}

cstring_to_string :: proc(s: cstring, allocator := context.allocator) -> string {
	if s == nil {
		return ""
	}
	return strings.clone(string(s), allocator)
}

node_plain_text :: proc(node: ^cm.Node, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	collect_plain_text(&b, node)
	return strings.to_string(b)
}

collect_plain_text :: proc(b: ^strings.Builder, start: ^cm.Node) {
	node := start
	for node != nil {
		switch cm.node_get_type(node) {
		case .Text, .Code, .HTML_Inline:
			strings.write_string(b, cstring_to_string(cm.node_get_literal(node), context.temp_allocator))
		case .Soft_Break, .Line_Break:
			strings.write_string(b, " ")
		case .None, .Document, .Block_Quote, .List, .Item, .Code_Block, .HTML_Block, .Custom_Block, .Paragraph, .Heading, .Thematic_Break, .Custom_Inline, .Emph, .Strong, .Link, .Image:
			collect_plain_text(b, cm.node_first_child(node))
		}
		node = cm.node_next(node)
	}
}

ensure_blank_line :: proc(ctx: ^Context) {
	data := strings.to_string(ctx.buf)
	if len(data) == 0 {
		return
	}
	if strings.has_suffix(data, "\n\n") {
		return
	}
	if strings.has_suffix(data, "\n") {
		write_line(ctx)
		return
	}
	write_line(ctx)
	write_line(ctx)
}

write_line :: proc(ctx: ^Context) {
	strings.write_string(&ctx.buf, "\n")
	ctx.col = 0
}

// 写普通文本，同时按可见列宽更新当前列位置。ANSI 序列不影响列宽。
write_md_text :: proc(ctx: ^Context, text: string) {
	if len(text) == 0 {
		return
	}
	strings.write_string(&ctx.buf, text)
	i := 0
	for i < len(text) {
		if text[i] == 0x1b {
			if n := ansi_len(text[i:]); n > 0 {
				i += n
				continue
			}
		}
		it := utf8.decode_grapheme_iterator_make(text[i:])
		piece, g, ok := utf8.decode_grapheme_iterate(&it)
		if !ok || len(piece) == 0 {
			break
		}
		if piece == "\n" {
			ctx.col = 0
		} else if g.width > 0 {
			ctx.col += g.width
		}
		i += len(piece)
	}
}

ansi_len :: proc(s: string) -> int {
	if len(s) < 2 || s[0] != 0x1b {
		return 0
	}
	switch s[1] {
	case '[':
		i := 2
		for i < len(s) && !(s[i] >= 0x40 && s[i] <= 0x7e) {
			i += 1
		}
		if i < len(s) {
			return i + 1
		}
	case ']':
		i := 2
		for i + 1 < len(s) {
			if s[i] == 0x07 {
				return i + 1
			}
			if s[i] == 0x1b && s[i + 1] == '\\' {
				return i + 2
			}
			i += 1
		}
	}
	return 0
}

paint_md :: proc(ctx: ^Context, code, text: string) {
	if !ctx.opt.color || len(code) == 0 {
		write_md_text(ctx, text)
		return
	}
	write_md_text(ctx, code)
	write_md_text(ctx, text)
	write_md_text(ctx, RESET)
}

// 按当前行内样式输出一段文字，必要时按可见列宽折行并带上缩进。
write_wrapped :: proc(ctx: ^Context, text: string) {
	code := strings.builder_make(context.temp_allocator)
	if ctx.opt.color {
		if len(ctx.link_url) > 0 {
			strings.write_string(&code, BOLD + BLUE)
		}
		if ctx.bold {
			strings.write_string(&code, BOLD)
		}
		if ctx.dim {
			strings.write_string(&code, DIM)
		}
		if len(ctx.fg) > 0 {
			strings.write_string(&code, ctx.fg)
		}
	}
	style := strings.to_string(code)
	if ctx.opt.color && len(ctx.link_url) > 0 {
		write_md_text(ctx, link_osc(ctx.link_url, ctx.alloc))
	}
	for line in split_lines(text, ctx.alloc) {
		defer delete(line, ctx.alloc)
		it := utf8.decode_grapheme_iterator_make(line)
		for {
			piece, g, ok := utf8.decode_grapheme_iterate(&it)
			if !ok || len(piece) == 0 {
				break
			}
			w := g.width
			if piece == "\t" {
				w = 8 - (ctx.col % 8)
				piece = strings.repeat(" ", w, ctx.alloc)
				defer delete(piece, ctx.alloc)
			}
			indent_width := display_width(ctx.indent)
			if ctx.opt.width > 0 && ctx.col + w > ctx.opt.width && ctx.col > indent_width {
				if ctx.opt.color && len(ctx.link_url) > 0 {
					write_md_text(ctx, "\x1b]8;;\x1b\\")
				}
				paint_md(ctx, style, "")
				write_line(ctx)
				write_md_text(ctx, ctx.indent)
				if ctx.opt.color && len(ctx.link_url) > 0 {
					write_md_text(ctx, link_osc(ctx.link_url, ctx.alloc))
				}
			}
			paint_md(ctx, style, piece)
		}
	}
	if ctx.opt.color && len(ctx.link_url) > 0 {
		write_md_text(ctx, "\x1b]8;;\x1b\\")
	}
}

link_osc :: proc(url: string, allocator := context.allocator) -> string {
	encoded, err := base64.encode(transmute([]byte)url, allocator = allocator)
	if err != nil {
		return ""
	}
	defer delete(encoded, allocator)
	return fmt.aprintf("\x1b]8;;%s\x1b\\", encoded, allocator = allocator)
}

split_lines :: proc(text: string, allocator := context.allocator) -> [dynamic]string {
	lines: [dynamic]string
	start := 0
	for i in 0 ..< len(text) {
		if text[i] == '\n' {
			append(&lines, strings.clone(text[start:i], allocator))
			start = i + 1
		}
	}
	if start < len(text) {
		append(&lines, strings.clone(text[start:], allocator))
	}
	if len(lines) == 0 {
		append(&lines, strings.clone("", allocator))
	}
	return lines
}

display_width :: proc(s: string) -> int {
	w := 0
	i := 0
	for i < len(s) {
		if s[i] == 0x1b {
			if n := ansi_len(s[i:]); n > 0 {
				i += n
				continue
			}
		}
		it := utf8.decode_grapheme_iterator_make(s[i:])
		piece, g, ok := utf8.decode_grapheme_iterate(&it)
		if !ok || len(piece) == 0 {
			break
		}
		if g.width > 0 {
			w += g.width
		}
		i += len(piece)
	}
	return w
}
