package apcli

import platform "../ap-core/platform"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

Output_Format :: enum {
	Text,
	Json,
	Stream_Json,
}

// 提示词是不可信输入（stdin 管道、--input-file）；单一请求必须有硬上限。
MAX_PROMPT_BYTES :: 8 * 1024 * 1024

Options :: struct {
	session_id:           Maybe(string),
	continue_session:     bool,
	fork_session:         bool,
	agent:                Maybe(string),
	input_file:           Maybe(string),
	print_prompt:         Maybe(string),
	print0:               bool,
	config_dir:           Maybe(string),
	model:                Maybe(string),
	max_steps:            Maybe(int),
	max_tokens:           Maybe(int),
	context_window:       Maybe(int),
	handoff:              Maybe(string),
	output_format:        Output_Format,
	no_agents_md:         bool,
	no_skills:            bool,
	verbose:              bool,
	debug:                bool,
	help:                 bool,
	version:              bool,
	list_skills:          bool,
	print_system_prompt:  bool,
	session_title:        bool,
}

// 无值旗标：`--verbose` 这类参数带内联值就是用法错误。
set_flag :: proc(name: string, has_inline: bool, target: ^bool) -> Error {
	if has_inline {
		return make_error(.Usage, "%s does not take a value", name)
	}
	target^ = true
	return ok_error()
}

// 取值旗标：每个旗标只允许出现一次，重复出现按用法错误处理。
take_string_option :: proc(
	args: []string,
	i: int,
	name, inline: string,
	has_inline: bool,
	target: ^Maybe(string),
) -> (int, Error) {
	value, next, err := option_value(args, i, inline, has_inline, name)
	if !is_ok(err) {
		return i, err
	}
	if target^ != nil {
		return i, make_error(.Usage, "%s given more than once", name)
	}
	target^ = value
	return next, ok_error()
}

// 整数值旗标：minimum 是下限，what 原样进错误信息。
take_int_option :: proc(
	args: []string,
	i: int,
	name, inline: string,
	has_inline: bool,
	target: ^Maybe(int),
	minimum: int,
	what: string,
) -> (int, Error) {
	value, next, err := option_value(args, i, inline, has_inline, name)
	if !is_ok(err) {
		return i, err
	}
	parsed, ok := strconv.parse_int(value, 10)
	if !ok || parsed < minimum {
		return i, make_error(.Usage, "%s must be %s", name, what)
	}
	if target^ != nil {
		return i, make_error(.Usage, "%s given more than once", name)
	}
	target^ = parsed
	return next, ok_error()
}

parse_args :: proc(args: []string) -> (Options, Error) {
	opts := Options {
		output_format = .Text,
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

		// 默认前进一个参数；取值旗标把自己的 next 设到值之后。
		next := i + 1
		err: Error
		switch name {
		case "-h", "--help":
			opts.help = true
		case "--version":
			opts.version = true
		case "--list-skills":
			err = set_flag(name, has_inline, &opts.list_skills)
		case "--print-system-prompt":
			err = set_flag(name, has_inline, &opts.print_system_prompt)
		case "--session-title":
			err = set_flag(name, has_inline, &opts.session_title)
		case "-s", "--session":
			value, n, verr := option_value(args, i, inline, has_inline, name)
			if !is_ok(verr) {
				err = verr
			} else if len(value) == 0 {
				err = make_error(.Usage, "%s requires a session id", name)
			} else if !platform.session_id_is_safe(value) {
				err = make_error(.Usage, "invalid session id %q", value)
			} else if opts.session_id != nil {
				err = make_error(.Usage, "%s given more than once", name)
			} else {
				opts.session_id = value
				next = n
			}
		case "-c", "--continue":
			err = set_flag(name, has_inline, &opts.continue_session)
		case "--fork-session":
			err = set_flag(name, has_inline, &opts.fork_session)
		case "--agent":
			next, err = take_string_option(args, i, name, inline, has_inline, &opts.agent)
		case "--input-file":
			next, err = take_string_option(args, i, name, inline, has_inline, &opts.input_file)
		case "-p", "--print":
			next, err = take_string_option(args, i, name, inline, has_inline, &opts.print_prompt)
		case "--print0":
			err = set_flag(name, has_inline, &opts.print0)
		case "--config-dir":
			next, err = take_string_option(args, i, name, inline, has_inline, &opts.config_dir)
		case "--model":
			next, err = take_string_option(args, i, name, inline, has_inline, &opts.model)
		case "--max-steps":
			next, err = take_int_option(
				args,
				i,
				name,
				inline,
				has_inline,
				&opts.max_steps,
				1,
				"a positive integer",
			)
		case "--max-tokens":
			next, err = take_int_option(
				args,
				i,
				name,
				inline,
				has_inline,
				&opts.max_tokens,
				1,
				"a positive integer",
			)
		case "--context-window":
			next, err = take_int_option(
				args,
				i,
				name,
				inline,
				has_inline,
				&opts.context_window,
				0,
				"a non-negative integer (0 disables the budget)",
			)
		case "--handoff":
			if opts.handoff != nil {
				err = make_error(.Usage, "--handoff given more than once")
				break
			}
			// 无值形式是「只交接」；带值时那一段文本既是交接的聚焦提示，
			// 也是新 session 的第一个 turn。下一个参数以 - 开头时视为旗标，
			// 需要以 - 开头的提示词请用 --handoff=<文本>。
			if has_inline {
				opts.handoff = inline
			} else if i + 1 < len(args) && !strings.has_prefix(args[i + 1], "-") {
				opts.handoff = args[i + 1]
				next = i + 2
			} else {
				opts.handoff = ""
			}
		case "--output-format":
			value, n, oerr := option_value(args, i, inline, has_inline, name)
			if !is_ok(oerr) {
				err = oerr
				break
			}
			switch value {
			case "text":
				opts.output_format = .Text
			case "json":
				opts.output_format = .Json
			case "stream-json":
				opts.output_format = .Stream_Json
			case:
				err = make_error(
					.Usage,
					"unknown output format %q (expected text, json or stream-json)",
					value,
				)
			}
			next = n
		case "--no-agents-md":
			err = set_flag(name, has_inline, &opts.no_agents_md)
		case "--no-skills":
			err = set_flag(name, has_inline, &opts.no_skills)
		case "--verbose":
			err = set_flag(name, has_inline, &opts.verbose)
		case "--debug":
			err = set_flag(name, has_inline, &opts.debug)
		case "--":
			err = make_error(.Usage, "unexpected argument: %s", arg)
		case:
			err = make_error(.Usage, "unknown argument: %s", arg)
		}
		if !is_ok(err) {
			return opts, err
		}
		i = next
	}

	has_prompt_source := opts.print_prompt != nil || opts.input_file != nil || opts.print0
	if opts.session_id != nil && opts.continue_session {
		return opts, make_error(.Usage, "--session and --continue cannot be used together")
	}
	if opts.fork_session && opts.session_id == nil && !opts.continue_session {
		return opts, make_error(.Usage, "--fork-session requires --session or --continue")
	}
	if opts.handoff != nil {
		if opts.session_id == nil && !opts.continue_session && !opts.fork_session {
			return opts, make_error(.Usage, "--handoff requires --session, --continue or --fork-session")
		}
		if opts.print_system_prompt {
			return opts, make_error(.Usage, "--handoff and --print-system-prompt are mutually exclusive")
		}
	}
	if opts.session_title {
		if opts.session_id == nil && !opts.continue_session {
			return opts, make_error(.Usage, "--session-title requires --session or --continue")
		}
		if opts.fork_session {
			return opts, make_error(.Usage, "--session-title cannot be used with --fork-session")
		}
		if opts.handoff != nil || opts.print_system_prompt {
			return opts, make_error(
				.Usage,
				"--session-title cannot be used with --handoff or --print-system-prompt",
			)
		}
		if has_prompt_source {
			return opts, make_error(
				.Usage,
				"--session-title does not take a prompt from --print, --input-file or --print0",
			)
		}
	}
	if opts.handoff != nil && has_prompt_source {
		// 交接的聚焦提示词就是 --handoff 的值；再传一个提示词来源会静默失效。
		return opts, make_error(
			.Usage,
			"--handoff does not take a prompt from --print, --input-file or --print0",
		)
	}
	prompt_sources := 0
	if opts.print_prompt != nil {
		prompt_sources += 1
	}
	if opts.input_file != nil {
		prompt_sources += 1
	}
	if opts.print0 {
		prompt_sources += 1
	}
	if prompt_sources > 1 {
		return opts, make_error(.Usage, "--print, --input-file and --print0 are mutually exclusive")
	}
	if name, ok := opts.agent.?; ok && len(name) == 0 {
		return opts, make_error(.Usage, "--agent requires a name")
	}
	if dir, ok := opts.config_dir.?; ok && len(dir) == 0 {
		return opts, make_error(.Usage, "--config-dir requires a path")
	}
	if model, ok := opts.model.?; ok && len(model) == 0 {
		return opts, make_error(.Usage, "--model requires a model id")
	}
	return opts, ok_error()
}


// CRLF / 单独 CR → LF；去首尾空白；内部空行与缩进保持不变，结尾恰好一个 \n。
normalize_system_prompt :: proc(text: string) -> (string, Error) {
	b := strings.builder_make()
	i := 0
	for i < len(text) {
		ch := text[i]
		if ch == '\r' {
			if i + 1 < len(text) && text[i + 1] == '\n' {
				i += 1
			}
			strings.write_byte(&b, '\n')
		} else {
			strings.write_byte(&b, ch)
		}
		i += 1
	}
	trimmed := strings.trim_space(strings.to_string(b))
	if len(trimmed) == 0 {
		return "", make_error(.Usage, "prompt text must not be empty")
	}
	return strings.concatenate([]string{trimmed, "\n"}), ok_error()
}

// 约定：$AP_CONFIG/SYSTEM.md 存在时替换内置固定指令段。
// 文件读取与校验放在 CLI 层，engine 只接收规范化后的最终文本。
read_system_prompt_override :: proc(config_dir: string) -> (Maybe(string), Error) {
	path := fmt.tprintf("%s/SYSTEM.md", config_dir)
	if !os.exists(path) {
		return nil, ok_error()
	}
	data, derr := os.read_entire_file_from_path(path, context.allocator)
	if derr != nil {
		return nil, make_error(.Usage, "cannot read $AP_CONFIG/SYSTEM.md %s: %v", path, derr)
	}
	if !platform.valid_utf8(data) {
		return nil, make_error(.Usage, "$AP_CONFIG/SYSTEM.md is not valid UTF-8: %s", path)
	}
	normalized, nerr := normalize_system_prompt(string(data))
	if !is_ok(nerr) {
		return nil, make_error(.Usage, "$AP_CONFIG/SYSTEM.md is empty: %s", path)
	}
	return normalized, ok_error()
}

option_value :: proc(
	args: []string,
	i: int,
	inline: string,
	has_inline: bool,
	name: string,
) -> (string, int, Error) {
	if has_inline {
		return inline, i + 1, ok_error()
	}
	if i + 1 >= len(args) {
		return "", i, make_error(.Usage, "%s requires a value", name)
	}
	next := args[i + 1]
	// `ap --model --debug` 不能把下一个旗标当成值吞掉；需要以 - 开头的值时
	// 用 --name=value 的内联形式。
	if strings.has_prefix(next, "-") {
		return "", i, make_error(
			.Usage,
			"%s requires a value (use %s=<value> for values starting with '-')",
			name,
			name,
		)
	}
	return next, i + 2, ok_error()
}

read_all_stdin :: proc() -> (string, Error) {
	buf := make([dynamic]byte, 0, 4096)
	chunk: [8192]byte
	for {
		n, err := os.read(os.stdin, chunk[:])
		if n > 0 {
			append(&buf, ..chunk[:n])
			if len(buf) > MAX_PROMPT_BYTES {
				return "", make_error(.Usage, "prompt from stdin exceeds %d bytes", MAX_PROMPT_BYTES)
			}
		}
		if err != nil {
			if err == .EOF || err == .Broken_Pipe {
				break
			}
			return "", make_error(.Usage, "failed to read stdin: %v", err)
		}
		if n == 0 {
			break
		}
	}
	if len(buf) == 0 {
		return "", ok_error()
	}
	if !platform.valid_utf8(buf[:]) {
		return "", make_error(.Usage, "prompt from stdin is not valid UTF-8")
	}
	return string(buf[:]), ok_error()
}

read_prompt :: proc(opts: Options, cwd: string) -> (string, Error) {
	prompt: string
	switch {
	case opts.print_prompt != nil:
		value, _ := opts.print_prompt.?
		if len(value) == 0 {
			return "", make_error(.Usage, "--print requires a non-empty prompt")
		}
		if !platform.valid_utf8(transmute([]byte)value) {
			return "", make_error(
				.Usage,
				"--print prompt is not valid UTF-8; on Windows check the console code page or use --input-file",
			)
		}
		prompt = value
	case opts.input_file != nil:
		path, _ := opts.input_file.?
		resolved, rerr := platform.resolve_tool_path(cwd, path)
		if !platform.is_ok(rerr) {
			return "", make_error(.Usage, "%s", rerr.message)
		}
		if info, serr := os.stat(resolved, context.temp_allocator); serr == nil &&
		   info.size > i64(MAX_PROMPT_BYTES) {
			return "", make_error(
				.Usage,
				"--input-file exceeds %d bytes: %s",
				MAX_PROMPT_BYTES,
				resolved,
			)
		}
		data, derr := os.read_entire_file_from_path(resolved, context.allocator)
		if derr != nil {
			return "", make_error(.Usage, "cannot read --input-file %s: %v", resolved, derr)
		}
		if len(data) == 0 {
			return "", make_error(.Usage, "--input-file is empty: %s", resolved)
		}
		if !platform.valid_utf8(data) {
			return "", make_error(.Usage, "--input-file is not valid UTF-8: %s", resolved)
		}
		prompt = string(data)
	case opts.print0:
		data, derr := read_all_stdin()
		if !is_ok(derr) {
			return "", derr
		}
		if len(data) == 0 {
			return "", make_error(.Usage, "--print0 received an empty prompt from stdin")
		}
		prompt = data
	case:
		return "", make_error(
			.Usage,
			"no prompt given; use --print, --input-file, or --print0",
		)
	}
	return prompt, ok_error()
}
