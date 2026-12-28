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

skill_file :: proc(path: string, remove, dry: bool) -> string {
	if !strings.has_prefix(path, "/") {return "invalid_path"}
	// HOME itself may resolve through /var or /tmp on macOS. Do not
	// follow symlinks below that trusted root.
	base, tail := "/", path
	home := env("HOME")
	if strings.has_prefix(path, cat(home, "/")) {base = home; tail = path[len(home):]}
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
	body := marked(SKILL)
	file :: "SKILL.md"
	fd := p.openat(parent, file, {.NOFOLLOW, .NONBLOCK})
	exists := fd >= 0
	if exists {
		defer p.close(fd)
		if p.fstat(fd, &st) != .OK ||
		   !p.S_ISREG(st.st_mode) ||
		   st.st_uid != p.getuid() ||
		   st.st_size <= 0 ||
		   st.st_size > 262144 {return "conflict"}
		buf := make([]byte, int(st.st_size) + 1)
		if p.read(fd, raw_data(buf), c.size_t(len(buf))) !=
		   c.ssize_t(st.st_size) {return "conflict"}
		data := string(buf[:len(buf) - 1])
		end := strings.last_index(data, "\n<!-- Installed by pai ")
		if end < 0 || marked(data[:end]) != data {return "conflict"}
		if remove {
			if dry {return "would_remove"}
			if p.unlinkat(parent, file, {}) != .OK {return "error"}
			return "removed"
		}
		if data == body {return "installed"}
		if dry {return "would_update"}
	} else {
		if p.errno() != .ENOENT {return "conflict"}
		if dry || remove {return missing}
	}
	tmp := cs(cat(".pai-", dec(int(p.getpid()))))
	out := p.openat(parent, tmp, {.WRONLY, .CREAT, .EXCL}, p.mode_t{.IRUSR, .IWUSR})
	if out < 0 {return "error"}
	defer p.unlinkat(parent, tmp, {})
	n := p.write(out, raw_data(body), c.size_t(len(body)))
	if p.close(out) != .OK || n != c.ssize_t(len(body)) {return "error"}
	if exists {
		if p.renameat(parent, tmp, parent, file) != .OK {return "error"}
		return "updated"
	}
	if p.linkat(parent, tmp, parent, file, {}) != .OK {return "error"}
	return "installed"
}

skill_dir :: proc(t: Skill_Target) -> string {
	base := cat(env("HOME"), "/", t.base)
	if t.override != "" && env(t.override) != "" {base = env(t.override)}
	return cat(base, "/", t.path, "/pai")
}

skill_status :: proc(dir: string) -> string {
	switch status := skill_file(dir, false, true); status {
	case "would_install":
		return "absent"
	case "would_update":
		return "outdated"
	case:
		return status
	}
}

skill_cli :: proc(args: []string) {
	if len(args) < 2 || args[1] != "skill" {die("expected install skill or uninstall skill")}
	if !strings.has_prefix(env("HOME"), "/") {die("set an absolute HOME")}
	remove := args[0] == "uninstall"
	dry, list := false, false
	names: [dynamic]string
	for arg in args[2:] {
		switch arg {
		case "--json":
			machine = true
		case "--dry-run":
			dry = true
		case "--list":
			list = true
		case:
			append(&names, arg)
		}
	}
	if list && len(names) != 0 {die("--list takes no targets")}
	if len(names) == 0 && !list {
		if machine ||
		   !p.isatty(0) ||
		   !p.isatty(1) {die("specify targets, see pai install skill --list")}
		fmt.println("Pai skill ·", args[0], "· shared affects all readers of ~/.agents/skills")
		for t, i in skill_targets {
			dir := skill_dir(t)
			fmt.printf("  %d  %-10s %-10s %s\n", i + 1, t.name, skill_status(dir), dir)
		}
		fmt.print("Choose names or numbers separated by spaces (Enter cancels) > ")
		buf: [256]byte
		n := p.read(0, &buf[0], len(buf))
		if n <= 0 {return}
		if buf[n - 1] != '\n' {die("selection too long")}
		for name in strings.fields(string(buf[:n])) {append(&names, name)}
		if len(names) == 0 {return}
	}
	selected: [len(skill_targets)]bool
	for name in names {
		found := false
		for t, i in skill_targets {
			if t.name == name || dec(i + 1) == name {selected[i] = true; found = true; break}
		}
		if !found {die(cat("unknown skill target ", name, ", see pai install skill --list"))}
	}
	rows := make(Arr)
	failed := false
	for t, i in skill_targets {
		if !selected[i] && !list {continue}
		dir := skill_dir(t)
		status := skill_status(dir) if list else skill_file(dir, remove, dry)
		if !list &&
		   (status == "conflict" || status == "error" || status == "invalid_path") {failed = true}
		path := cat(dir, "/SKILL.md")
		append(
			&rows,
			Obj {
				"target" = t.name,
				"path" = path,
				"status" = status,
				"shared" = t.name == "shared",
			},
		)
		if !machine {fmt.printf("%-10s %-15s %s\n", t.name, status, path)}
	}
	reply := Obj {
		"schema_version" = i64(1),
		"skill"          = "pai",
		"targets"        = rows,
		"dry_run"        = dry || list,
	}
	if failed {reply["error"] = problem(.skill_conflict, "inspect each target, refusing unsafe or modified paths")}
	if machine {fmt.println(encode(reply))}
	if failed {os.exit(1)}
}
