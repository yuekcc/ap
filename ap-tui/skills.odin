package aptui

import client "../ap-core/client"

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

// ap-tui 不 import ap-cli/skills：前端只依赖 ap-core/client。这里按同一份
// 规格扫描两处技能目录，启动时读一次，供横幅展示和 /skill:<name> 展开。
// 规格见 docs/internal/skills.md；ap-cli 与这里必须保持同样的有效性规则。

SKILL_FILE :: "SKILL.md"
SKILLS_SUBDIR :: "skills"
SKILLS_ASSETS_DIR :: ".agents"

SKILL_PREFIX :: "/skill:"
SKILL_USE_TEMPLATE :: "Use the `%s` skill: read %s first and follow it."

Skill_Info :: struct {
	name:                     string,
	description:              string,
	location:                 string,
	disable_model_invocation: bool,
}

discover_skills :: proc(cwd: string) -> []Skill_Info {
	home := ""
	if value, err := os.user_home_dir(context.allocator); err == nil {
		home = value
		defer delete(home)
	}
	return discover_skills_from(home, cwd)
}

discover_skills_from :: proc(home, cwd: string) -> []Skill_Info {
	dirs := make([dynamic]string, 0, 8)
	defer {
		for dir in dirs {
			delete(dir)
		}
		delete(dirs)
	}

	append_skill_root(&dirs, home)
	append_skill_root(&dirs, cwd)
	return load_skill_dirs(dirs[:])
}

append_skill_root :: proc(dirs: ^[dynamic]string, root: string) {
	if len(root) == 0 {
		return
	}
	normalized := skill_trim_trailing_slashes(client.normalize_slashes(root, context.temp_allocator))
	skills_home := fmt.aprintf("%s/%s/%s", normalized, SKILLS_ASSETS_DIR, SKILLS_SUBDIR)
	defer delete(skills_home)
	collect_skill_dirs(dirs, skills_home)
}

collect_skill_dirs :: proc(dirs: ^[dynamic]string, skills_home: string) {
	if !os.is_dir(skills_home) {
		return
	}
	entries, derr := os.read_directory_by_path(skills_home, -1, context.allocator)
	if derr != nil {
		return
	}
	defer os.file_info_slice_delete(entries, context.allocator)

	for entry in entries {
		if entry.type != .Directory {
			continue
		}
		append(dirs, fmt.aprintf("%s/%s", skills_home, entry.name))
	}
}

load_skill_dirs :: proc(dirs: []string) -> []Skill_Info {
	skills := make([dynamic]Skill_Info, 0, 8)
	index_by_name := make(map[string]int, 8)
	defer {
		for key in index_by_name {
			delete(key)
		}
		delete(index_by_name)
	}

	for dir in dirs {
		skill, ok := load_skill(dir)
		if !ok {
			continue
		}
		if at, exists := index_by_name[skill.name]; exists {
			destroy_skill(skills[at])
			skills[at] = skill
			continue
		}
		key, kerr := strings.clone(skill.name, context.allocator)
		if kerr != nil {
			destroy_skill(skill)
			continue
		}
		index_by_name[key] = len(skills)
		append(&skills, skill)
	}

	slice.sort_by(skills[:], proc(a, b: Skill_Info) -> bool {
		return a.name < b.name
	})
	return skills[:]
}

load_skill :: proc(dir: string) -> (skill: Skill_Info, ok: bool) {
	read_path := fmt.tprintf("%s/%s", dir, SKILL_FILE)
	if !os.is_file(read_path) {
		return {}, false
	}
	data, derr := os.read_entire_file_from_path(read_path, context.allocator)
	if derr != nil || !utf8.valid_string(string(data)) {
		if data != nil {
			delete(data)
		}
		return {}, false
	}
	defer delete(data)

	text := string(data)
	if strings.has_prefix(text, "\xEF\xBB\xBF") {
		text = text[3:]
	}
	lines := skill_split_lines(text, context.temp_allocator)
	if len(lines) == 0 || strings.trim_space(lines[0]) != "---" {
		return {}, false
	}

	close_index := -1
	for i in 1 ..< len(lines) {
		if strings.trim_space(lines[i]) == "---" {
			close_index = i
			break
		}
	}
	if close_index < 0 {
		return {}, false
	}

	name := ""
	description := ""
	disable_model_invocation := false
	for i in 1 ..< close_index {
		line := strings.trim_space(lines[i])
		if len(line) == 0 || strings.has_prefix(line, "#") {
			continue
		}
		colon := strings.index_byte(line, ':')
		if colon <= 0 {
			continue
		}
		key := strings.trim_space(line[:colon])
		value := skill_front_value(line[colon + 1:])
		switch key {
		case "name":
			if len(name) == 0 {
				name = value
			}
		case "description":
			if len(description) == 0 {
				description = value
			}
		case "disable-model-invocation":
			disable_model_invocation = strings.equal_fold(strings.trim_space(value), "true")
		}
	}

	has_body := false
	for i in close_index + 1 ..< len(lines) {
		if len(strings.trim_space(lines[i])) > 0 {
			has_body = true
			break
		}
	}
	if len(name) == 0 || len(description) == 0 || !has_body {
		return {}, false
	}

	cloned_name, nerr := strings.clone(name, context.allocator)
	if nerr != nil {
		return {}, false
	}
	cloned_description, derr2 := strings.clone(description, context.allocator)
	if derr2 != nil {
		delete(cloned_name, context.allocator)
		return {}, false
	}
	cloned_location, lerr := strings.clone(fmt.tprintf("%s/%s", dir, SKILL_FILE), context.allocator)
	if lerr != nil {
		delete(cloned_name, context.allocator)
		delete(cloned_description, context.allocator)
		return {}, false
	}
	return Skill_Info {
		name = cloned_name,
		description = cloned_description,
		location = cloned_location,
		disable_model_invocation = disable_model_invocation,
	}, true
}

destroy_skill :: proc(skill: Skill_Info) {
	if len(skill.name) > 0 {
		delete(skill.name, context.allocator)
	}
	if len(skill.description) > 0 {
		delete(skill.description, context.allocator)
	}
	if len(skill.location) > 0 {
		delete(skill.location, context.allocator)
	}
}

destroy_skills :: proc(skills: []Skill_Info) {
	for skill in skills {
		destroy_skill(skill)
	}
	delete(skills)
}

skill_split_lines :: proc(text: string, allocator := context.allocator) -> []string {
	out := make([dynamic]string, 0, 16, allocator)
	start := 0
	for i in 0 ..= len(text) {
		if i == len(text) || text[i] == '\n' {
			line := text[start:i]
			if len(line) > 0 && line[len(line) - 1] == '\r' {
				line = line[:len(line) - 1]
			}
			append(&out, line)
			start = i + 1
		}
	}
	return out[:]
}

skill_front_value :: proc(value: string) -> string {
	trimmed := strings.trim_space(value)
	if len(trimmed) >= 2 {
		if trimmed[0] == '"' && trimmed[len(trimmed) - 1] == '"' {
			return skill_unescape_double_quoted(trimmed[1 : len(trimmed) - 1])
		}
		if trimmed[0] == '\'' && trimmed[len(trimmed) - 1] == '\'' {
			return trimmed[1 : len(trimmed) - 1]
		}
	}
	return trimmed
}

skill_unescape_double_quoted :: proc(value: string) -> string {
	if !strings.contains_rune(value, '\\') {
		return value
	}
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(value); i += 1 {
		if value[i] != '\\' || i + 1 >= len(value) {
			strings.write_byte(&b, value[i])
			continue
		}
		next := value[i + 1]
		switch next {
		case '\\':
			strings.write_byte(&b, '\\')
		case '"':
			strings.write_byte(&b, '"')
		case 'n':
			strings.write_byte(&b, '\n')
		case 't':
			strings.write_byte(&b, '\t')
		case 'r':
			strings.write_byte(&b, '\r')
		case:
			strings.write_byte(&b, '\\')
			strings.write_byte(&b, next)
		}
		i += 1
	}
	return strings.to_string(b)
}

skill_trim_trailing_slashes :: proc(path: string) -> string {
	n := len(path)
	for n > 1 && path[n - 1] == '/' {
		if n == 3 && path[1] == ':' {
			break
		}
		if n == 2 && path[0] == '/' {
			break
		}
		n -= 1
	}
	return path[:n]
}

find_skill :: proc(skills: []Skill_Info, name: string) -> (Skill_Info, bool) {
	for skill in skills {
		if strings.equal_fold(name, skill.name) {
			return skill, true
		}
	}
	return {}, false
}

expand_skill_in :: proc(skills: []Skill_Info, text: string) -> (string, bool) {
	trimmed := strings.trim_left_space(text)
	if !strings.has_prefix(trimmed, SKILL_PREFIX) {
		return "", false
	}
	rest := trimmed[len(SKILL_PREFIX):]
	name := rest
	params := ""
	space := -1
	for i in 0 ..< len(rest) {
		switch rest[i] {
		case ' ', '\t', '\n', '\r':
			space = i
		}
		if space >= 0 {
			break
		}
	}
	if space >= 0 {
		name = rest[:space]
		params = strings.trim_space(rest[space + 1:])
	}
	if len(name) == 0 {
		return "", false
	}
	skill, ok := find_skill(skills, name)
	if !ok {
		return "", false
	}
	location := client.normalize_slashes(skill.location, context.temp_allocator)
	use := fmt.tprintf(SKILL_USE_TEMPLATE, skill.name, location)
	if len(params) > 0 {
		return fmt.tprintf("%s\n\n%s", use, params), true
	}
	return use, true
}

// 处理 /skill: 开头的输入。consumed 为 true 时结果已处理：prompt 非空就发给 ap，
// 为空表示已经向用户报告错误，不发请求。
resolve_skill_input :: proc(app: ^App, line: string) -> (prompt: string, consumed: bool) {
	trimmed := strings.trim_left_space(line)
	if !strings.has_prefix(trimmed, SKILL_PREFIX) {
		return "", false
	}
	if expanded, ok := expand_skill_in(app.skills, trimmed); ok {
		return expanded, true
	}

	rest := trimmed[len(SKILL_PREFIX):]
	name := rest
	space := -1
	for i in 0 ..< len(rest) {
		switch rest[i] {
		case ' ', '\t', '\n', '\r':
			space = i
		}
		if space >= 0 {
			break
		}
	}
	if space >= 0 {
		name = rest[:space]
	}
	if len(name) == 0 {
		renderer_note(app, "missing skill name: use /skill:<name>")
	} else {
		renderer_note(app, fmt.tprintf("unknown skill: %s", name))
	}
	if len(app.skills) == 0 {
		renderer_note(app, "skills: (none)")
	} else {
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, "skills: ")
		for skill, i in app.skills {
			if i > 0 {
				strings.write_string(&b, " · ")
			}
			strings.write_string(&b, skill.name)
		}
		renderer_note(app, strings.to_string(b))
	}
	return "", true
}

skills_banner :: proc(skills: []Skill_Info, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "[Skills]\n  ")
	if len(skills) == 0 {
		strings.write_string(&b, "(none)")
	} else {
		for skill, i in skills {
			if i > 0 {
				strings.write_string(&b, ", ")
			}
			strings.write_string(&b, skill.name)
		}
	}
	strings.write_string(&b, "\n")
	return strings.to_string(b)
}
