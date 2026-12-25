package main

import apmarkdown "../../ap-markdown"

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:terminal"

Options :: struct {
	file:     string,
	width:    int,
	color:    Maybe(bool),
	no_color: bool,
	help:     bool,
}

parse_args :: proc(args: []string) -> (Options, string) {
	opts := Options{}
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
			opts.help = true
			i += 1
		case "--no-color":
			opts.no_color = true
			i += 1
		case "--color":
			opts.color = true
			i += 1
		case "-w", "--width":
			value := ""
			if has_inline {
				value = inline
				i += 1
			} else if i + 1 < len(args) {
				value = args[i + 1]
				i += 2
			} else {
				return opts, "missing value for --width"
			}
			n, ok := strconv.parse_int(value, 10)
			if !ok || n < 0 {
				return opts, "invalid width: must be a non-negative integer"
			}
			opts.width = n
		case:
			if strings.has_prefix(arg, "-") {
				return opts, fmt.tprintf("unknown argument: %s", arg)
			}
			if len(opts.file) > 0 {
				return opts, "only one file argument is allowed"
			}
			opts.file = arg
			i += 1
		}
	}
	return opts, ""
}

print_usage :: proc() {
	fmt.print(
		`ap-markdown — 在终端预览 ap-markdown 的渲染结果

用法:
  ap-markdown [options] [file]

不指定 file 时从 stdin 读取 Markdown 文本；渲染结果按终端样式输出到 stdout。

选项:
  -w, --width <n>   折行宽度（列数）；0 不折行，默认取终端宽度减 2
  --color           强制开启 ANSI 颜色
  --no-color        关闭 ANSI 颜色
  -h, --help        显示本帮助
`,
	)
}

main :: proc() {
	opts, err := parse_args(os.args)
	if len(err) > 0 {
		fmt.eprintfln("ap-markdown: %s", err)
		fmt.eprintln("hint: run ap-markdown --help for usage")
		os.exit(2)
	}
	if opts.help {
		print_usage()
		return
	}

	data: []byte
	if len(opts.file) > 0 {
		content, rerr := os.read_entire_file_from_path(opts.file, context.allocator)
		if rerr != nil {
			fmt.eprintfln("ap-markdown: cannot read %s: %v", opts.file, rerr)
			os.exit(1)
		}
		data = content
	} else {
		content, rerr := os.read_entire_file_from_file(os.stdin, context.allocator)
		if rerr != nil {
			fmt.eprintfln("ap-markdown: cannot read stdin: %v", rerr)
			os.exit(1)
		}
		data = content
	}
	defer delete(data)

	width := opts.width
	if width == 0 {
		if cols, _, ok := terminal.get_terminal_size(); ok && cols > 2 {
			width = cols - 2
		}
	}

	color := terminal.is_terminal(os.stdout) && terminal.color_enabled
	if c, ok := opts.color.?; ok {
		color = c
	}
	if opts.no_color {
		color = false
	}

	rendered := apmarkdown.Render(string(data), apmarkdown.Options{width = width, color = color})
	fmt.print(rendered)
}
