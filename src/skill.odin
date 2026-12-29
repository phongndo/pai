#+feature dynamic-literals
package pai

import "core:c"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:strings"
import p "core:sys/posix"

SKILL :: #load("../skills/pai/SKILL.md", string)

Skill_Target :: struct {
	name, base, override, path: string,
}
skill_targets := [?]Skill_Target {
	{"codex", ".codex", "CODEX_HOME", "skills"},
	{"claude", ".claude", "CLAUDE_CONFIG_DIR", "skills"},
	{"pi", ".pi/agent", "PI_CODING_AGENT_DIR", "skills"},
	{"agy", ".gemini", "", "config/skills"},
	{"opencode", ".config", "XDG_CONFIG_HOME", "opencode/skills"},
	{"fx", ".fx", "", "skills"},
	{"grok", ".grok", "", "skills"},
	{"shared", ".agents", "", "skills"},
	{"copilot", ".copilot", "", "skills"},
	{"kiro", ".kiro", "", "skills"},
	{"muse", ".config", "XDG_CONFIG_HOME", "muse/skills"},
	{"zsh", "", "ZDOTDIR", ".zshrc"},
}

// A checksum detects local edits across Pai upgrades. Never adopt an
// unmarked file, even when someone copied the identical skill by hand.
marked :: proc(body: string) -> string {
	return cat(
		body,
		"\n<!-- Installed by pai ",
		fmt.tprint(hash.fnv64a(transmute([]byte)body)),
		" -->\n",
	)
}

// 0.5.0 installed these exact bytes without a checksum trailer. Keep
// this digest fixed across upgrades. Edited or unowned files stay put.
PI_050 :: "a84b910a62a03795ee8b223c31bac1d44392628a34c8ef89b631af1717580c5c"
PI_MARK :: "\n// Installed by pai v1 sha256="

marked_pi :: proc(body: string) -> string {
	return cat(body, PI_MARK, fingerprint(body), "\n")
}

owned_pi :: proc(data: string) -> bool {
	marker := strings.last_index(data, PI_MARK)
	if marker < 0 {return fingerprint(data) == PI_050}
	return marker > 0 && data == marked_pi(data[:marker])
}

ZSH_SCRIPT :: #load("pai.zsh", string)
ZSH_BEGIN :: "# >>> pai zsh "
ZSH_END :: "# <<< pai zsh <<<"

// Embed the function so opening a shell never executes a PATH lookup's
// result. Record the original file ending to undo even a missing newline.
zsh_block :: proc(origin, script: string) -> string {
	return cat(
		ZSH_BEGIN,
		origin,
		" ",
		fingerprint(cat(origin, "\n", script)),
		"\n",
		script,
		ZSH_END,
		"\n",
	)
}

zsh_config :: proc(
	data: string,
	exists, remove: bool,
) -> (
	body: string,
	keep_empty: bool,
	status: string,
) {
	if strings.contains(data, "\x00") {return "", false, "conflict"}
	script := cat(
		"if (( $+commands[pai] && ! $+functions[pai] && ! $+aliases[pai] )); then\n",
		ZSH_SCRIPT,
		"fi\n",
	)
	start := strings.index(data, ZSH_BEGIN)
	if start < 0 && !strings.contains(data, ZSH_END) {
		for line in strings.split(data, "\n") {
			s := strings.trim_space(line)
			if !strings.has_prefix(s, "#") &&
			   strings.contains(s, "pai --shell zsh") {return "", false, "manual"}
		}
		if remove {return data, false, ""}
		origin := "line"
		if !exists {origin = "new"} else if data == "" {origin = "empty"} else if !strings.has_suffix(data, "\n") {origin = "join"}
		return cat(data, "\n" if origin == "join" else "", zsh_block(origin, script)), false, ""
	}
	if start < 0 ||
	   (start > 0 && data[start - 1] != '\n') ||
	   strings.count(data, ZSH_BEGIN) != 1 ||
	   strings.count(data, ZSH_END) != 1 {return "", false, "conflict"}
	end := strings.index(data, ZSH_END)
	if end <= start ||
	   !strings.has_prefix(data[end:], cat(ZSH_END, "\n")) {return "", false, "conflict"}
	line := strings.index_byte(data[start:end], '\n')
	if line < 0 {return "", false, "conflict"}
	header := strings.fields(data[start:start + line])
	if len(header) != 6 {return "", false, "conflict"}
	origin := header[4]
	after := end + len(ZSH_END) + 1
	if data[start:after] !=
	   zsh_block(origin, data[start + line + 1:end]) {return "", false, "conflict"}
	if !remove {return cat(data[:start], zsh_block(origin, script), data[after:]), false, ""}
	if origin == "join" && start > 0 && after == len(data) {start -= 1}
	return cat(data[:start], data[after:]), origin != "new", ""
}

install_file :: proc(full: string, remove, dry: bool, bridge := "") -> string {
	last := strings.last_index_byte(full, '/')
	if last <= 0 {return "invalid_path"}
	file := cs(full[last + 1:])
	path := full[:last]
	if !strings.has_prefix(path, "/") {return "invalid_path"}
	// HOME itself may resolve through /var or /tmp on macOS. Do not
	// follow symlinks below that trusted root.
	base, tail := "/", path
	home := strings.trim_right(env("HOME"), "/")
	if home != "" && (path == home || strings.has_prefix(path, cat(home, "/"))) {
		base = home
		tail = path[len(home):]
	}
	parent := p.open(cs(base), {.DIRECTORY})
	if parent < 0 {return "error"}
	defer p.close(parent)
	missing := "absent" if remove else "would_install"
	for part in strings.split(tail, "/") {
		if part == "" {continue}
		if part == "." || part == ".." {return "invalid_path"}
		name := cs(part)
		fd := p.openat(parent, name, {.DIRECTORY, .NOFOLLOW})
		if fd < 0 {
			if p.errno() != .ENOENT {return "conflict"}
			if dry || remove {return missing}
			if p.mkdirat(parent, name, p.S_IRWXU) != .OK && p.errno() != .EEXIST {return "error"}
			fd = p.openat(parent, name, {.DIRECTORY, .NOFOLLOW})
			if fd < 0 {return "error"}
		}
		p.close(parent)
		parent = fd
	}
	// Serialize checks and edits between concurrent installers.
	if !dry && flock(parent, 2) != 0 {return "error"}
	st: p.stat_t
	if p.fstat(parent, &st) != .OK ||
	   st.st_uid != p.getuid() ||
	   st.st_mode & {.IWGRP, .IWOTH} != {} {return "conflict"}
	data := ""
	fd := p.openat(parent, file, {.NOFOLLOW, .NONBLOCK})
	exists := fd >= 0
	if exists {
		defer p.close(fd)
		if p.fstat(fd, &st) != .OK ||
		   !p.S_ISREG(st.st_mode) ||
		   st.st_uid != p.getuid() ||
		   st.st_nlink != 1 ||
		   st.st_mode & {.IWGRP, .IWOTH} != {} ||
		   (st.st_size == 0 && bridge != "zsh") ||
		   st.st_size > 262144 {return "conflict"}
		buf := make([]byte, int(st.st_size) + 1)
		if p.read(fd, raw_data(buf), c.size_t(len(buf))) !=
		   c.ssize_t(st.st_size) {return "conflict"}
		data = string(buf[:len(buf) - 1])
	} else {
		if p.errno() != .ENOENT {
			// Home Manager links the startup file into the immutable store.
			// Never follow it or replace the link on an automatic install.
			if bridge == "zsh" {
				buf: [256]byte
				n := p.readlinkat(parent, file, &buf[0], len(buf))
				if n > 0 && strings.has_prefix(string(buf[:n]), "/nix/store/") {return "managed"}
			}
			return "conflict"
		}
		if dry || remove {return missing}
	}
	body := ""
	keep_empty := false
	switch bridge {
	case "":
		if exists {
			end := strings.last_index(data, "\n<!-- Installed by pai ")
			if end < 0 || marked(data[:end]) != data {return "conflict"}
		}
		if !remove {body = marked(SKILL)}
	case "pi":
		extension :: #load("pi-bridge.ts", string)
		if exists && !owned_pi(data) {return "conflict"}
		if !remove {body = marked_pi(extension)}
	case "zsh":
		status: string
		body, keep_empty, status = zsh_config(data, exists, remove)
		if status != "" {return status}
	case:
		valid: bool
		body, valid = bridge_json(bridge, data, remove)
		if !valid {return "conflict"}
	}
	if body == data {return "absent" if remove else "installed"}
	if len(body) > 262144 || (exists && .IWUSR not_in st.st_mode) {return "conflict"}
	if dry {return "would_remove" if remove else "would_update"}
	unchanged :: proc(dir: p.FD, file: cstring, old: p.stat_t, original: string) -> bool {
		current := p.openat(dir, file, {.NOFOLLOW, .NONBLOCK})
		if current < 0 {return false}
		defer p.close(current)
		st: p.stat_t
		if p.fstat(current, &st) != .OK ||
		   st.st_dev != old.st_dev ||
		   st.st_ino != old.st_ino ||
		   st.st_mode != old.st_mode ||
		   st.st_size != old.st_size {return false}
		buf := make([]byte, len(original) + 1)
		return(
			p.read(current, raw_data(buf), c.size_t(len(buf))) == c.ssize_t(len(original)) &&
			string(buf[:len(original)]) == original \
		)
	}
	if body == "" && !keep_empty {
		if !exists || !unchanged(parent, file, st, data) {return "conflict"}
		if p.unlinkat(parent, file, {}) != .OK {return "error"}
		return "removed"
	}
	tmp := cs(cat(".pai-", dec(int(p.getpid()))))
	out := p.openat(parent, tmp, {.WRONLY, .CREAT, .EXCL}, p.mode_t{.IRUSR, .IWUSR})
	if out < 0 {return "error"}
	defer p.unlinkat(parent, tmp, {})
	n: c.ssize_t
	if body != "" {n = p.write(out, raw_data(body), c.size_t(len(body)))}
	mode_ok := !exists || p.fchmod(out, st.st_mode & (p.S_IRWXU + p.S_IRWXG + p.S_IRWXO)) == .OK
	ok := mode_ok && n == c.ssize_t(len(body)) && p.fsync(out) == .OK
	if p.close(out) != .OK || !ok {return "error"}
	if exists {
		if !unchanged(parent, file, st, data) {return "conflict"}
		if p.renameat(parent, tmp, parent, file) != .OK {return "error"}
		return "removed" if remove else "updated"
	}
	if p.linkat(parent, tmp, parent, file, {}) != .OK {return "error"}
	return "installed"
}

integration_base :: proc(t: Skill_Target) -> string {
	if t.override != "" && env(t.override) != "" {return env(t.override)}
	if t.base == "" {return env("HOME")}
	return cat(env("HOME"), "/", t.base)
}

bridge_path :: proc(t: Skill_Target) -> string {
	base := integration_base(t)
	switch t.name {
	case "codex", "fx":
		return cat(base, "/hooks.json")
	case "claude":
		return cat(base, "/settings.json")
	case "grok", "copilot":
		return cat(base, "/hooks/pai.json")
	case "agy":
		return cat(base, "/config/hooks.json")
	case "pi":
		return cat(base, "/extensions/pai.ts")
	}
	return ""
}

detected :: proc(t: Skill_Target, dirs: []string) -> bool {
	if t.name == "shared" {return false}
	if t.name == "agy" && executable("antigravity", dirs) != "" {return true}
	return executable("kiro-cli" if t.name == "kiro" else t.name, dirs) != ""
}

inspect_file :: proc(path: string, bridge := "") -> string {
	switch status := install_file(path, false, true, bridge); status {
	case "would_install":
		return "absent"
	case "would_update":
		return "outdated"
	case:
		return status
	}
}

conflict :: proc(s: string) -> bool {return s == "error" || s == "invalid_path" || s == "conflict"}

skill_cli :: proc(args: []string) {
	if !strings.has_prefix(env("HOME"), "/") {die("set an absolute HOME")}
	remove := args[0] == "uninstall"
	dry, list, all, only_skill := false, false, false, false
	names: [dynamic]string
	dirs := strings.split(env("PATH"), ":")
	for arg, i in args[1:] {
		switch arg {
		case "skill", "integrations":
			if i != 0 {die("put skill or integrations before the target names")}
			only_skill = arg == "skill"
		case "--json":
			machine = true
		case "--dry-run":
			dry = true
		case "--list":
			list = true
		case "--all":
			all = true
		case:
			append(&names, arg)
		}
	}
	if (list || all) && len(names) > 0 || (list && all) {die("choose targets, --list or --all")}
	if !list && !all && len(names) == 0 {
		if machine ||
		   !p.isatty(0) ||
		   !p.isatty(1) {die("specify targets or --all, see pai install --list")}
		fmt.println(
			"Pai",
			args[0],
			"·",
			"skill" if only_skill else "skills, lifecycle observers and Zsh",
		)
		fmt.println(
			"Shared affects every reader of ~/.agents/skills. Native trust settings still apply.",
		)
		for t, i in skill_targets {
			if t.name == "zsh" {
				if !only_skill {
					rc := cat(integration_base(t), "/", t.path)
					fmt.printf(
						"  %2d  %-10s %-10s  shell %s  %s\n",
						i + 1,
						t.name,
						"detected" if detected(t, dirs) else "",
						inspect_file(rc, t.name),
						rc,
					)
				}
				continue
			}
			skill := cat(integration_base(t), "/", t.path, "/pai/SKILL.md")
			path := bridge_path(t)
			bridge := "-" if only_skill || path == "" else inspect_file(path, t.name)
			fmt.printf(
				"  %2d  %-10s %-10s  skill %-10s  observer %s\n",
				i + 1,
				t.name,
				"detected" if detected(t, dirs) else "",
				inspect_file(skill),
				bridge,
			)
		}
		fmt.print("Names or numbers separated by spaces, --all, or Enter to cancel > ")
		buf: [256]byte
		n := p.read(0, &buf[0], len(buf))
		if n <= 0 {return}
		if buf[n - 1] != '\n' {die("selection too long")}
		for name in strings.fields(string(buf[:n])) {append(&names, name)}
		if len(names) == 0 {return}
		if len(names) == 1 && names[0] == "--all" {all = true; clear(&names)}
	}
	selected: [len(skill_targets)]bool
	for name in names {
		found := false
		for t, i in skill_targets {
			if only_skill && t.name == "zsh" {continue}
			if t.name == name || dec(i + 1) == name {selected[i] = true; found = true; break}
		}
		if !found {die(cat("unknown target ", name, ", see pai install --list"))}
	}
	if !list &&
	   env("PAI_SESSION") != "" &&
	   !dry {die("installation is operator only", 1, .permission_denied)}
	rows := make(Arr)
	failed := false
	has_skills := false
	for t, i in skill_targets {
		shell := t.name == "zsh"
		if only_skill && shell {continue}
		available := detected(t, dirs)
		if !list &&
		   !selected[i] &&
		   !(all && t.name != "shared" && (remove || available)) {continue}
		has_skills = has_skills || !shell
		path := cat(integration_base(t), "/", t.path, "" if shell else "/pai/SKILL.md")
		kind := t.name if shell else ""
		bridge := bridge_path(t)
		status := inspect_file(path, kind) if list else install_file(path, remove, true, kind)
		hook := "skill_only" if only_skill else "unsupported"
		if !only_skill && bridge != "" {
			hook =
				inspect_file(bridge, t.name) if list else install_file(bridge, remove, true, t.name)
		}
		if !list && !dry && (remove || (!conflict(status) && !conflict(hook))) {
			status = install_file(path, remove, false, kind)
			if !only_skill &&
			   bridge != "" &&
			   (remove || !conflict(status)) {hook = install_file(bridge, remove, false, t.name)}
		}
		if !list && (conflict(status) || conflict(hook)) {failed = true}
		append(
			&rows,
			Obj {
				"target" = t.name,
				"path" = path,
				"status" = status,
				"shared" = t.name == "shared",
				"detected" = available,
				"bridge_status" = hook,
				"bridge_path" = bridge,
				"bridge_events" = decode(encode(bridge_events(t.name))) if bridge != "" && !only_skill else make(Arr),
			},
		)
		if !machine {
			fmt.printf(
				"%-10s %-10s %-5s %-15s %s\n",
				t.name,
				"detected" if available else "",
				"shell" if shell else "skill",
				status,
				path,
			)
			if shell {
				if status ==
				   "managed" {fmt.println("Zsh config is Nix-managed. Load the integration in your shell configuration.")}
				if !list &&
				   !dry &&
				   !conflict(status) &&
				   status != "managed" &&
				   status != "manual" {fmt.println("Open a new Zsh session to pick up changes.")}
			} else if !only_skill {fmt.printf("%-22s hook  %-15s %s\n", "", hook, bridge)}
		}
	}
	if !machine &&
	   len(rows) ==
		   0 {fmt.println("No supported targets detected on PATH. See pai install --list.")}
	if !machine &&
	   has_skills &&
	   !only_skill &&
	   !remove {fmt.println("Observers need pai on PATH. Restart the harness and review its native trust prompts (Codex /hooks).")}
	result := Obj {
		"schema_version" = i64(1),
		"skill"          = "pai",
		"targets"        = rows,
		"dry_run"        = dry || list,
	}
	if failed {result["error"] = problem(.skill_conflict, "inspect each target, refusing unsafe or modified paths")}
	if machine {fmt.println(encode(result))}
	if failed {os.exit(1)}
}
