package aptui

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

make_test_skill :: proc(base, dir_name, front_name, description, body: string, extra: string = "") {
	dir := fmt.tprintf("%s/%s", base, dir_name)
	content := fmt.tprintf("---\nname: %s\ndescription: %s\n%s---\n%s\n", front_name, description, extra, body)
	test_write_file(fmt.tprintf("%s/%s", dir, SKILL_FILE), content)
}

@(test)
test_tui_discover_skills_override_and_sort :: proc(t: ^testing.T) {
	dir := test_temp_dir("tui-skills")
	defer os.remove_all(dir)

	home := fmt.tprintf("%s/home", dir)
	cwd := fmt.tprintf("%s/work", dir)
	global := fmt.tprintf("%s/.agents/skills", home)
	project := fmt.tprintf("%s/.agents/skills", cwd)
	make_test_skill(global, "alpha", "alpha", "global alpha", "global body")
	make_test_skill(global, "delta", "delta", "global delta", "global body")
	make_test_skill(project, "alpha", "alpha", "project alpha", "project body")
	make_test_skill(project, "bravo", "bravo", "project bravo", "project body", "disable-model-invocation: true\n")
	// 不完整或非 UTF-8 的目录要跳过。
	test_write_file(fmt.tprintf("%s/broken/%s", project, SKILL_FILE), "---\nname: broken\n---\nbody\n")
	test_write_file(fmt.tprintf("%s/binary/%s", project, SKILL_FILE), "---\nname: \xFF\xFE\ndescription: x\n---\nbody\n")

	skills := discover_skills_from(home, cwd)
	defer destroy_skills(skills)
	testing.expect_value(t, len(skills), 3)
	if len(skills) != 3 {
		return
	}
	testing.expect_value(t, skills[0].name, "alpha")
	testing.expect_value(t, skills[0].description, "project alpha")
	testing.expect(t, strings.has_suffix(skills[0].location, "/.agents/skills/alpha/SKILL.md"))
	testing.expect_value(t, skills[1].name, "bravo")
	testing.expect(t, skills[1].disable_model_invocation)
	testing.expect_value(t, skills[2].name, "delta")
}

@(test)
test_tui_load_skill_handles_bom_crlf_and_quotes :: proc(t: ^testing.T) {
	dir := test_temp_dir("tui-skill-parse")
	defer os.remove_all(dir)

	test_write_file(
		fmt.tprintf("%s/crlf/%s", dir, SKILL_FILE),
		"\xEF\xBB\xBF---\r\nname: crlf\r\ndescription: \"say \\\"hi\\\"\"\r\n---\r\nline one\r\n",
	)
	skill, ok := load_skill(fmt.tprintf("%s/crlf", dir))
	testing.expect(t, ok)
	if !ok {
		return
	}
	defer destroy_skill(skill)
	testing.expect_value(t, skill.name, "crlf")
	testing.expect_value(t, skill.description, `say "hi"`)
}

@(test)
test_tui_expand_skill :: proc(t: ^testing.T) {
	skills := []Skill_Info {
		{name = "demo-skill", description = "demo", location = `C:\skills\demo-skill\SKILL.md`},
		{name = "manual", description = "manual", location = "C:/skills/manual/SKILL.md", disable_model_invocation = true},
	}

	expanded, ok := expand_skill_in(skills, "/skill:DEMO-SKILL do it ")
	testing.expect(t, ok)
	testing.expect_value(
		t,
		expanded,
		"Use the `demo-skill` skill: read C:/skills/demo-skill/SKILL.md first and follow it.\n\ndo it",
	)
	no_args, no_args_ok := expand_skill_in(skills, "  /skill:demo-skill")
	testing.expect(t, no_args_ok)
	testing.expect_value(
		t,
		no_args,
		"Use the `demo-skill` skill: read C:/skills/demo-skill/SKILL.md first and follow it.",
	)
	_, manual_ok := expand_skill_in(skills, "/skill:manual")
	testing.expect(t, manual_ok)

	_, other_ok := expand_skill_in(skills, "/demo-skill")
	testing.expect(t, !other_ok)
	_, empty_ok := expand_skill_in(skills, "/skill:")
	testing.expect(t, !empty_ok)
	_, missing_ok := expand_skill_in(skills, "/skill:nope")
	testing.expect(t, !missing_ok)
}

@(test)
test_tui_skills_banner :: proc(t: ^testing.T) {
	empty := []Skill_Info {}
	testing.expect_value(t, skills_banner(empty), "[Skills]\n  (none)\n")

	skills := []Skill_Info {
		{name = "alpha"},
		{name = "bravo"},
	}
	testing.expect_value(t, skills_banner(skills), "[Skills]\n  alpha, bravo\n")
}

@(test)
test_tui_resolve_skill_input :: proc(t: ^testing.T) {
	dir := test_temp_dir("tui-resolve-skill")
	defer os.remove_all(dir)

	out_path := fmt.aprintf("%s/out.txt", dir)
	defer delete(out_path)
	file, ferr := os.open(out_path, {.Read, .Write, .Create, .Trunc})
	testing.expect_value(t, ferr, nil)
	if ferr != nil {
		return
	}

	app := App {
		skills = []Skill_Info {
			{name = "alpha", description = "does alpha", location = "C:/skills/alpha/SKILL.md"},
			{name = "bravo", description = "does bravo", location = "C:/skills/bravo/SKILL.md"},
		},
		renderer = {out = file, color = false, at_line_start = true},
	}

	expanded, consumed := resolve_skill_input(&app, "/skill:ALPHA do it")
	testing.expect(t, consumed)
	testing.expect_value(t, expanded, "Use the `alpha` skill: read C:/skills/alpha/SKILL.md first and follow it.\n\ndo it")

	_, plain_consumed := resolve_skill_input(&app, "/new")
	testing.expect(t, !plain_consumed)
	_, hello_consumed := resolve_skill_input(&app, "hello")
	testing.expect(t, !hello_consumed)

	unknown_prompt, unknown_consumed := resolve_skill_input(&app, "/skill:nope arg")
	testing.expect(t, unknown_consumed)
	testing.expect_value(t, unknown_prompt, "")
	missing_prompt, missing_consumed := resolve_skill_input(&app, "/skill:")
	testing.expect(t, missing_consumed)
	testing.expect_value(t, missing_prompt, "")
	os.close(file)

	data, _ := os.read_entire_file_from_path(out_path, context.allocator)
	testing.expect(t, strings.contains(string(data), "unknown skill: nope"))
	testing.expect(t, strings.contains(string(data), "skills: alpha · bravo"))
	testing.expect(t, strings.contains(string(data), "missing skill name"))
}

@(test)
test_tui_unknown_skill_empty_state :: proc(t: ^testing.T) {
	dir := test_temp_dir("tui-resolve-empty")
	defer os.remove_all(dir)

	out_path := fmt.aprintf("%s/out.txt", dir)
	defer delete(out_path)
	file, ferr := os.open(out_path, {.Read, .Write, .Create, .Trunc})
	testing.expect_value(t, ferr, nil)
	if ferr != nil {
		return
	}
	app := App{renderer = {out = file, color = false, at_line_start = true}}
	_, consumed := resolve_skill_input(&app, "/skill:any")
	testing.expect(t, consumed)
	os.close(file)

	data, _ := os.read_entire_file_from_path(out_path, context.allocator)
	testing.expect(t, strings.contains(string(data), "unknown skill: any"))
	testing.expect(t, strings.contains(string(data), "skills: (none)"))
}
