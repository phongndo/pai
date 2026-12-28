package pai

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import p "core:sys/posix"

// Offline launch recipes for local installations. The first word is the Pai
// name, followed by alternate names (including the ACP registry ID). These
// literal commands contain no quoting. User-supplied argv is never split.
presets := [?][2]string {
	{"agy antigravity antigravity-acp", "agy acp"},
	{"amp amp-acp", "amp-acp"},
	{"auggie", "auggie --acp"},
	{"autohand", "autohand --acp"},
	{"bob", "bob acp"},
	{"claude claude-acp claude-agent-acp", "claude-agent-acp"},
	{"cline", "cline --acp"},
	{"codebuddy codebuddy-code", "codebuddy --acp"},
	{"codex codex-acp", "codex-acp"},
	{"copilot github-copilot-cli", "copilot --acp --stdio"},
	{"cortex cortex-code", "cortex acp serve"},
	{"corust corust-agent", "corust-agent-acp"},
	{"crow crow-cli", "crow-cli acp"},
	{"cursor", "cursor-agent acp"},
	{"deepagents", "deepagents-acp"},
	{"devin", "devin acp"},
	{"dimcode", "dimcode acp"},
	{"dirac", "dirac --acp"},
	{"droid factory-droid", "droid exec --output-format acp-daemon"},
	{"duo gitlab-duo", "duo acp"},
	{"fast-agent", "fast-agent-acp -x"},
	{"fx", "fx acp"},
	{"gemini", "gemini --acp"},
	{"glm glm-acp-agent", "glm-acp-agent"},
	{"goose", "goose acp"},
	{"grok grok-build", "grok agent stdio"},
	{"harn", "harn serve acp"},
	{"hermes", "hermes acp"},
	{"junie", "junie --acp=true"},
	{"kilo", "kilo acp"},
	{"kimchi", "kimchi --mode acp"},
	{"kimi kimi-code", "kimi acp"},
	{"kiro", "kiro-cli acp"},
	{"minimax minimax-code", "code-acp acp"},
	{"minion minion-code", "minion-code acp"},
	{"muse muse-code", "muse acp"},
	{"nova", "nova acp"},
	{"openclaw", "openclaw acp"},
	{"opencode opencode-v2", "opencode acp"},
	{"openhands", "openhands acp"},
	{"pi pi-acp", "pi-acp"},
	{"pool poolside", "pool acp"},
	{"qoder", "qoder --acp"},
	{"qwen qwen-code", "qwen --acp"},
	{"sigit", "sigit"},
	{"stakpak", "stakpak acp"},
	{"vibe mistral-vibe", "vibe-acp"},
	{"vtcode", "vtcode acp"},
}

Harness :: struct {
	name:                            string,
	aliases, argv:                   []string,
	custom, installed:               bool,
	successor:                       string,
	driver:                          string,
	native_argv, acp_argv:           []string,
	native_installed, acp_installed: bool,
}

matches :: proc(h: Harness, name: string) -> bool {
	if h.name == name {return true}
	for alias in h.aliases {if alias == name {return true}}
	return false
}

state_dir :: proc() -> string {
	home := env("PAI_HOME")
	if home == "" && env("HOME") != "" {home = cat(env("HOME"), "/.pai")}
	if !strings.has_prefix(home, "/") {die("PAI_HOME must be absolute")}
	return home
}

executable :: proc(name: string, dirs: []string) -> string {
	check :: proc(file: string) -> bool {
		st: p.stat_t
		path := cs(file)
		return p.stat(path, &st) == .OK && p.S_ISREG(st.st_mode) && p.access(path, {.X_OK}) == .OK
	}
	if strings.contains(name, "/") {
		if check(name) {return name}
	} else {
		for dir in dirs {
			if dir == "" {continue}
			path := cat(dir, "/", name)
			if check(path) {return path}
		}
	}
	return ""
}

catalog :: proc() -> (entries: [dynamic]Harness) {
	for row in presets {
		names := strings.split(row[0], " ")
		args := strings.split(row[1], " ")
		if names[0] == "agy" {
			dirs := strings.split(env("PATH"), ":")
			if executable("agy", dirs) == "" && executable("antigravity", dirs) != "" {
				args[0] = "antigravity"
			}
		}
		append(&entries, Harness{name = names[0], aliases = names[1:], argv = args})
	}

	// Trust only explicit per-user registrations, never repository files.
	home := state_dir()
	path := cat(home, "/harnesses.json")
	st: p.stat_t
	if p.lstat(cs(path), &st) != .OK {
		if p.errno() == .ENOENT {return}
		die("cannot access harnesses.json")
	}
	if !p.S_ISREG(st.st_mode) ||
	   st.st_uid != p.getuid() ||
	   st.st_size > 65536 ||
	   st.st_mode & {.IWGRP, .IWOTH} != {} ||
	   p.lstat(cs(home), &st) != .OK ||
	   !p.S_ISDIR(st.st_mode) ||
	   st.st_uid != p.getuid() ||
	   st.st_mode & (p.S_IRWXG + p.S_IRWXO) != {} {
		die("expected a private Pai directory and an owner-controlled harnesses.json up to 64 KiB")
	}
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {die("cannot read harnesses.json")}
	config, ok := decode(string(data)).(Obj)
	if !ok {die("harnesses.json must map names to argument arrays")}
	names: [dynamic]string
	for name in config {append(&names, name)}
	slice.sort(names[:])
	for name in names {
		if name == "" || strings.has_prefix(name, "-") {die("invalid harness name")}
		for c in name {
			if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-' || c == '_') {
				die("use lowercase letters, digits, hyphens and underscores in harness names")
			}
		}
		for h in entries {
			if matches(h, name) {die(cat("reserved harness name ", name))}
		}
		args: [dynamic]string
		for v in arr(config[name]) {
			arg, valid := v.(string)
			if !valid ||
			   strings.contains(arg, "\x00") {die("harness arguments must be strings without NUL")}
			append(&args, arg)
		}
		if len(args) == 0 ||
		   args[0] == "" ||
		   (strings.contains(args[0], "/") && !strings.has_prefix(args[0], "/")) {
			die(cat("expected a PATH command or absolute path in harness ", name))
		}
		append(&entries, Harness{name = name, argv = args[:], custom = true})
	}
	return
}

resolve :: proc(name, cwd: string) -> string {
	path := executable(name, strings.split(env("PATH"), ":"))
	if path ==
	   "" {die(cat("executable not found or not executable: ", name), 2, .executable_not_found)}
	if strings.has_prefix(path, "/") {return path}
	return cat(cwd, "/", path)
}

// Explicit adapter aliases always keep the original ACP command. Select
// once on the client. The daemon persists both the driver and the argv.
describe :: proc(h: Harness, dirs: []string) -> Harness {
	item := h
	item.acp_argv = h.argv
	item.acp_installed = executable(h.argv[0], dirs) != ""
	item.driver = "acp"
	item.installed = item.acp_installed
	switch h.name {
	case "codex":
		item.native_argv = strings.split("codex app-server", " ")
	case "pi":
		item.native_argv = strings.split("pi --mode rpc", " ")
	case "claude":
		item.native_argv = strings.split(
			"claude -p --verbose --input-format stream-json --output-format stream-json --permission-prompt-tool stdio",
			" ",
		)
	}
	if len(item.native_argv) > 0 && executable(h.name, dirs) != "" {
		item.native_installed = true
		// Preserve an existing ACP setup unless native is explicitly requested.
		if !item.acp_installed {
			item.driver = h.name
			item.argv = item.native_argv
			item.installed = true
		}
	}
	return item
}

launch_args :: proc(name: string, extra: []string, choice: string) -> ([]string, string) {
	for h in catalog() {
		if matches(h, name) {
			info := describe(h, strings.split(env("PATH"), ":"))
			if choice == "native" && (len(info.native_argv) == 0 || name != h.name) {
				die("no native driver for this name", 2, .driver_unsupported)
			}
			if choice == "native" || (choice == "" && name == h.name && info.driver != "acp") {
				if len(extra) >
				   0 {die("native drivers manage launch flags, use --model or --effort")}
				return info.native_argv, h.name
			}
			args := make([]string, len(h.argv) + len(extra))
			copy(args, h.argv)
			copy(args[len(h.argv):], extra)
			return args, "acp"
		}
	}
	die(
		cat(
			"unknown harness ",
			name,
			", see pai ls --harnesses or use pai new -- PROGRAM [ARG ...]",
		),
		2,
		.harness_not_found,
	)
}

list_harnesses :: proc(installed_only: bool) {
	dirs := strings.split(env("PATH"), ":")
	rows: [dynamic]Harness
	for h in catalog() {
		item := describe(h, dirs)
		if !item.installed && installed_only {continue}
		// A successor may use different accounts and native session IDs.
		// This hint is for discovery only. Never redirect launches or resumes.
		switch item.name {
		case "cursor":
			item.successor = "grok"
		case "gemini":
			item.successor = "agy"
		}
		if machine {
			append(&rows, item)
		} else {
			hint := ""
			if item.successor != "" {hint = cat("  (legacy, use ", item.successor, ")")}
			fmt.printf(
				"%-14s %-8s %s%s\n",
				item.name,
				"found" if item.installed else "missing",
				cat(item.driver, " ", encode(item.argv)),
				hint,
			)
		}
	}
	if machine {
		fmt.println(encode(struct {
				schema_version: int,
				harnesses:      [dynamic]Harness,
			}{1, rows}))
	}
}
