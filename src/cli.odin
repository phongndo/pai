#+feature dynamic-literals
package pai

import "core:fmt"
import "core:os"
import "core:strings"
import p "core:sys/posix"

VERSION :: "0.8.1"
VERSION_JSON :: `{"schema_version":1,"version":"` + VERSION + `"}`
HELP :: `pai [--json] [--host HOST [--cwd DIR]] COMMAND  ·  sessions in the current directory
  --host HOST                     run on an SSH host with Pai and a matching checkout
  --cwd DIR                       remote path, absolute or relative to its home
  new --host HOST NAME            returns HOST/ID for send, wait, read and stop
  new [--group LABEL] [--name NAME] [--objective TEXT] [--key KEY] [--driver native|acp] [--parent ID] [--from ID:TURN] NAME [--model ID] [--effort LEVEL] [-- ARG ...]
  new NAME --prompt TEXT|-         create and queue the first turn atomically
  new NAME --async --prompt TEXT   return ID:TURN before setup finishes (also --from)
  new NAME --report --prompt TEXT   queue one paid follow-up in the managed parent on completion
  new codex --fork ID              branch a whole native Codex thread
  new [options] -- PROGRAM [ARG ...]   custom ACP command
  send ID [--key KEY] TEXT|-       queue a turn, print ID:TURN
  send ID [--key KEY] --notify TEXT   record an event without running the harness
  send ID:TURN --steer TEXT        direct a running native Codex turn
  send ID [--key KEY] --compact    compact an idle Codex or Pi session
  send ID --answer TICKET PICKS    answer questions by option number (1,2)
  send ID --select TICKET OPTION   answer a permission request
  send ID --key KEY --wake TEXT    submit to a live or cleanly released worker
  send ID --resume                 load a disconnected session
  wait ID[:TURN] ... [--result] [--timeout SECONDS]   first completion or blocker
  wait REF... [--ready | --all] [--brief] [--timeout SECONDS]   collect ready or all outcomes
  wait --group LABEL --event completed --after SEQ   follow group events
  wait ID --after SEQ [--timeout SECONDS]   next 1..50 events, oldest first
  wait [ID] [--children | --project] [--event TYPE] [--after SEQ] [--timeout S]
  wait ID --commands [--timeout SECONDS]   wait for command discovery
  read ID[:TURN] [--limit N | --queue | --context | --capabilities | --commands | --config | --progress | --packet]
  read ID[:TURN] --events [--limit 1..50]
  read ID[:TURN] --brief           bounded answer with size and truncation
  read REF... --progress           inspect up to 64 workers at once
  read ID[:TURN]|--project --grep TEXT [--field prompt|result] [--limit 1..20] [--before TURN]
  stop ID[:TURN] [--close]         cancel work or release an idle agent
  stop ID --prune KEEP             prune older settled turns after closing
  ls [--group LABEL] [--checkpoint | --summary]    compact recovery or counts
  ls [--health]                    list sessions or check workers and limits
  ls [--children ID | --siblings ID] --summary    count states and latest outcomes
  ls --external                    native sessions last observed here
  ls --children [ID] | --siblings [ID]  use @name in place of IDs
  ls --harnesses [--installed]      show known launch commands
  hook add EVENT ./PROGRAM [--timeout S]  register a local callback
  hook ls | hook remove ID          inspect or remove callbacks
  install | uninstall [integrations] [--all | TARGET ...] [--list | --dry-run]
  install zsh | uninstall zsh      manage the fast path in Zsh startup
  install skill [TARGET ...] [--list | --dry-run]   set up the Pai skill
  uninstall skill [TARGET ...] [--dry-run]         undo setup
  --jsonl                         stream local commands, one JSON object per line
  --schema [commands|jsonl]        schemas for replies, stream commands or stream replies
  --shell zsh                      print the optional shell integration
Direct drivers support codex, claude and pi. Use ls --harnesses for ACP commands.
Use --json before the command. Use --workspace DIR before a local command for a prepared isolated checkout. For --packet or --from, optionally supply
--objective, --decisions, --artifacts and --open with short text values.`

env :: proc(k: string) -> string {return os.get_env(k, context.allocator)}

machine, passive: bool
client_error :: proc(msg: string, code := 2, fault := Fault.invalid_request) -> (int, string) {
	return code, encode(Obj{"schema_version" = i64(1), "error" = problem(fault, msg)})
}

die :: proc(msg: string, code := 2, fault := Fault.invalid_request) -> ! {
	if passive {os.exit(0)}
	if machine {fmt.println(encode(Obj{"schema_version" = i64(1), "error" = problem(fault, msg)}))} else {fmt.eprintln("pai:", msg)}
	os.exit(code)
}

// Socket callers supply a physical directory, sender and literal argv.
// Only a local invocation may resolve programs, read stdin or export env.
parse :: proc(
	args: []string,
	cwd, sender: string,
	json_mode: ^bool,
	local: bool,
	stream := false,
) -> (
	r: Request,
	why: string,
	ok: bool,
) {
	r.cwd = cwd
	r.sender = sender
	r.cmd = args[0]
	if !local && r.cmd == "new" {return {}, "launch requires the executable", false}
	a := args[1:]
	r.limit = 1
	take :: proc(a: ^[]string) -> (string, bool) {
		if len(a^) == 0 {return "", false}
		s := a^[0]
		a^ = a^[1:]
		return s, true
	}
	why = "missing argument, see pai --help"
	limit_set := false
	if r.cmd == "read" && len(a) > 0 && a[0] == "--project" {
		r.scope = a[0]
		a = a[1:]
	} else if r.cmd == "send" || r.cmd == "read" || r.cmd == "stop" {
		r.id, r.turn = ref_parts(take(&a) or_return)
		if !valid_ref(args[1]) {return {}, "invalid session reference", false}

	}
	harness := ""
	refs: [dynamic]string
	for len(a) > 0 {
		flag := take(&a) or_return
		if flag == "--json" {
			json_mode^ = true
			continue
		}
		if flag == "--group" && (r.cmd == "ls" || r.cmd == "new" || r.cmd == "wait") {
			if r.group != "" {return {}, "duplicate --group", false}
			r.group = take(&a) or_return
			if !valid_name(r.group) || r.group[0] == '-' {return {}, "invalid group label", false}
			continue
		}
		if (r.cmd == "new" || r.cmd == "read") && flag != "--" {
			switch flag {
			case "--objective":
				r.objective = take(&a) or_return
				continue
			case "--artifacts":
				r.artifacts = take(&a) or_return
				continue
			case "--open":
				r.open = take(&a) or_return
				continue
			case "--decisions":
				r.decisions = take(&a) or_return
				continue
			}
		}
		switch r.cmd {
		case "new":
			switch flag {
			case "--report":
				if r.report {return {}, "duplicate --report", false}
				r.report = true
			case "--name":
				if r.name != "" {return {}, "duplicate name", false}
				r.name = take(&a) or_return
				if !valid_name(
					r.name,
				) {return {}, "invalid name (1..64 letters, digits, _, . or -)", false}
			case "--key":
				if r.key != "" {return {}, "duplicate key", false}
				r.key = take(&a) or_return
				if len(r.key) < 1 ||
				   len(r.key) > 128 {return {}, "key must be 1..128 bytes", false}
			case "--driver":
				if r.driver != "" {return {}, "duplicate --driver", false}
				r.driver = take(&a) or_return
				if r.driver != "native" &&
				   r.driver != "acp" {return {}, "use --driver native or acp", false}
			case "--model":
				if r.model != "" {return {}, "duplicate --model", false}
				r.model = take(&a) or_return
				if !valid_selection(r.model) {return {}, "invalid model", false}
			case "--effort":
				if r.effort != "" {return {}, "duplicate --effort", false}
				r.effort = take(&a) or_return
				if !valid_selection(r.effort) {return {}, "invalid effort", false}
			case "--parent":
				r.parent = take(&a) or_return
				if r.parent == "" ||
				   strings.contains(
					   r.parent,
					   ":",
				   ) {return {}, "--parent takes a session ID", false}
			case "--fork":
				if r.fork_id != "" {return {}, "duplicate --fork", false}
				r.fork_id = take(&a) or_return
				if !valid_ref(r.fork_id) ||
				   strings.contains(r.fork_id, ":") {return {}, "--fork takes a session ID", false}
			case "--async":
				if r.mode != "" {return {}, "duplicate --async", false}
				r.mode = flag
			case "--prompt":
				if r.message != "" {return {}, "duplicate --prompt", false}
				r.message = take(&a) or_return
				if r.message == "-" && !stream {
					r.message = read_bounded(0, 65536) or_else ""
				}
				if !valid_message(
					r.message,
				) {return {}, "prompt must be 1..65536 bytes of UTF-8 text without NUL", false}
			case "--from":
				if r.source != "" {return {}, "duplicate --from", false}
				r.source = take(&a) or_return
				if r.source == "" {return {}, "empty --from", false}
			case "--":
				r.args = a
				a = nil
			case:
				if harness != "" || strings.has_prefix(flag, "-") {
					return {},
						"use pai new NAME [-- ARG ...] or pai new -- PROGRAM [ARG ...]",
						false
				}
				harness = flag
			}
		case "ls":
			if (flag == "--summary" || flag == "--checkpoint") &&
			   r.mode == "" &&
			   r.scope != "--external" {
				r.mode = flag
				continue
			}
			if r.scope != "" {return {}, "unexpected scope argument", false}
			switch flag {
			case "--external":
				if r.mode != "" {return {}, "choose one list scope", false}; r.scope = flag
			case "--children", "--siblings":
				if r.mode != "" &&
				   r.mode != "--summary" &&
				   r.mode != "--checkpoint" {return {}, "choose one list scope", false}
				r.scope = flag
				r.id = sender
				if len(a) > 0 && !strings.has_prefix(a[0], "-") {
					r.id = take(&a) or_return
					if strings.contains(r.id, ":") {return {}, "scope needs a session ID", false}
				}
				if r.id == "" {return {}, "scope needs an ID or PAI_SESSION", false}
			case "--health":
				if r.mode != "" {return {}, "use --health on its own", false}
				r.mode = flag
			case "--harnesses", "--installed":
				if r.mode != "" &&
				   !discovering_harnesses(r) {return {}, "choose one list mode", false}
				if r.mode == "" || flag == "--installed" {r.mode = flag}
			case:
				return {}, "unknown ls option", false
			}
		case "send":
			if r.message != "" ||
			   r.mode != "" {return {}, "quote the message as one argument", false}
			switch flag {
			case "--key":
				if r.key != "" {return {}, "duplicate key", false}
				r.key = take(&a) or_return
				if len(r.key) < 1 ||
				   len(r.key) > 128 {return {}, "key must be 1..128 bytes", false}
			case "--notify", "--steer", "--wake":
				r.mode = flag
				r.message = take(&a) or_return
			case "--select", "--answer":
				r.mode = flag
				r.ticket = take(&a) or_return
				r.option = take(&a) or_return
			case "--resume", "--compact":
				r.mode = flag
			case "-":
				if !local || stream {return {}, "stdin requires a standalone invocation", false}
				r.message = read_bounded(0, 65536) or_else ""
			case:
				if flag == "--" {
					r.message = take(&a) or_return
				} else if strings.has_prefix(flag, "--") {
					return {}, "unknown send option", false
				} else {
					r.message = flag
				}
			}
		case "wait":
			if (flag == "--all" || flag == "--ready") &&
			   r.batch ==
				   "" {r.batch = flag} else if (flag == "--project" || flag == "--children") && r.scope == "" {
				r.scope = flag
			} else if flag == "--event" && r.filter == "" {
				r.filter = take(&a) or_return
				if !known_topic(r.filter) {return {}, "unknown event filter", false}
			} else if flag == "--after" && r.mode == "" {
				r.mode = flag
				r.after = take(&a) or_return
				if r.after != "0" &&
				   !valid_turn(r.after) {return {}, "expected a nonnegative event sequence", false}
			} else if (flag == "--commands" || flag == "--result" || flag == "--brief") &&
			   r.mode == "" {r.mode = flag} else if flag == "--timeout" && r.timeout == 0 {
				value := take(&a) or_return
				if !valid_turn(
					value,
				) {return {}, "timeout must be a decimal number of seconds", false}
				r.timeout = num(value)
				if r.timeout < 1 ||
				   r.timeout > 86400 {return {}, "timeout must be 1..86400 seconds", false}
			} else {
				if strings.has_prefix(flag, "-") ||
				   !valid_ref(
						   flag,
					   ) {return {}, "invalid wait reference or conflicting option", false}
				append(&refs, flag)
			}
		case "read":
			switch flag {
			case "--field":
				if r.field != "" {return {}, "duplicate --field", false}
				r.field = take(&a) or_return
				if r.field != "prompt" &&
				   r.field != "result" {return {}, "expected prompt or result", false}
			case "--limit":
				if limit_set {return {}, "duplicate --limit", false}
				limit_set = true
				value := take(&a) or_return
				if !valid_turn(value) {return {}, "limit must be a decimal number", false}
				r.limit = num(value)
			case "--before":
				if r.after != "" {return {}, "duplicate --before", false}
				r.after = take(&a) or_return
				if !valid_turn(r.after) {return {}, "expected a turn number", false}
			case "--commands",
			     "--queue",
			     "--context",
			     "--capabilities",
			     "--config",
			     "--events",
			     "--progress",
			     "--brief",
			     "--packet",
			     "--grep":
				if r.mode != "" {return {}, "choose one read mode", false}
				r.mode = flag
				if flag == "--grep" {r.message = take(&a) or_return}
			case:
				if strings.has_prefix(flag, "-") ||
				   !valid_ref(flag) {return {}, "invalid read option", false}
				append(&refs, flag)
			}
		case "stop":
			if (flag != "--close" && flag != "--prune") ||
			   r.mode != "" ||
			   r.turn != "" {return {}, "invalid stop option", false}
			if flag == "--prune" {r.option = take(&a) or_return}
			r.mode = flag
		case:
			return {}, "unexpected argument", false
		}
	}
	if len(r.decisions) + len(r.artifacts) + len(r.open) > 0 &&
	   r.source == "" &&
	   r.mode != "--packet" {return {}, "context fields need --packet or --from", false}
	if r.cmd == "read" &&
	   r.objective != "" &&
	   r.mode != "--packet" {return {}, "objective needs --packet", false}
	switch r.cmd {
	case "new":
		if issue := prompt_error(r); issue != "" {return {}, issue, false}
		if r.fork_id != "" {
			if harness != "codex" || r.driver == "acp" || r.source != "" {
				return {}, "--fork needs native Codex and cannot accompany --from", false
			}
			r.driver = "native"
		}
		r.harness = harness
		if harness == "" {
			if r.driver == "native" {return {}, "native driver requires a named harness", false}
			if len(r.args) ==
			   0 {return {}, "use pai new NAME or pai new -- PROGRAM [ARG ...]", false}
			r.driver = "acp"
		}
		if r.parent == "" {r.parent = r.sender}
		if r.source != "" {
			if !valid_ref(r.source, true) {return {}, "--from requires an explicit ID:TURN", false}
		}
	case "send":
		if r.mode != "" &&
		   r.mode != "--notify" &&
		   r.mode != "--compact" &&
		   r.mode != "--wake" &&
		   r.key != "" {return {}, "--key requires a message", false}
		if (r.turn != "") !=
		   (r.mode ==
				   "--steer") {return {}, "only --steer takes and requires an exact turn", false}
		if r.mode == "--wake" &&
		   r.key == "" {return {}, "--wake requires --key before the message", false}
		if (r.mode == "" || r.mode == "--wake") && !valid_message(r.message) {
			return {}, "message must be 1..65536 bytes of UTF-8 text without NUL", false
		}
	case "wait":
		if r.group != "" {
			if r.scope != "" {return {}, "use a group or a wait scope", false}
			r.scope = "--project"
		}

		if r.scope != "" || r.filter != "" {
			if r.mode != "" && r.mode != "--after" {return {}, "invalid event mode", false}
			r.mode = "--after"
			if r.after == "" {r.after = "0"}
			if r.scope == "--project" {
				if len(refs) != 0 {return {}, "--project takes no ID", false}
			} else if len(refs) == 0 && sender != "" {append(&refs, sender)}
		}
		if (len(refs) < 1 && r.scope != "--project") ||
		   len(refs) > 64 {return {}, "wait needs 1..64 turn references", false}
		r.args = refs[:]
	case "read":
		r.args = refs[:]
		if !limit_set {
			if r.mode == "--events" {r.limit = 50}
			if r.mode == "--grep" {r.limit = 5}
		} else if r.mode != "" && r.mode != "--events" && r.mode != "--grep" {
			return {}, "--limit requires history, --events or --grep", false
		}
		if issue := read_error(r); issue != "" {return {}, issue, false}
	case "ls", "stop":
	case:
		return {}, "unknown command, see pai --help", false
	}
	if !valid_collection(r) {return {}, "invalid collection options", false}
	if !local && (r.mode == "--resume" || r.mode == "--wake") {
		return {}, "launch requires the executable", false
	}
	return r, "", true
}

discovering_harnesses :: proc(r: Request) -> bool {
	return r.cmd == "ls" && (r.mode == "--harnesses" || r.mode == "--installed")
}

render_command :: proc(r: Request) -> string {
	if r.cmd == "new" && (r.message != "" || r.mode == "--async") {return "prompt"}
	return r.cmd
}

turn_header :: proc(out: ^strings.Builder, turn: Obj) {
	fmt.sbprintln(out, str(turn["ref"]), str(turn["status"]), str(turn["reason"]))
}

render :: proc(cmd: string, data: Obj, code: int) -> string {
	out: strings.Builder
	if code != 0 {
		if msg := str(obj(data["error"])["message"]); msg != "" && code != 5 {
			fmt.sbprintln(&out, "pai:", msg)
		} else {
			fmt.sbprintln(&out, encode(data))
		}
		return strings.to_string(out)
	}
	switch cmd {
	case "hook":
		if "hooks" in data {
			for v in arr(data["hooks"]) {h := obj(v); fmt.sbprintln(&out, str(h["id"]), str(h["event"]), str(h["state"]), str(h["program"]), cat("pending=", str(h["pending"])), str(h["last_failure"]))}
		} else {fmt.sbprintln(&out, str(data["id"]), str(data["status"]))}
	case "new":
		fmt.sbprintln(&out, str(data["id"]))
	case "prompt":
		fmt.sbprintln(&out, str(data["ref"]))
	case "send", "stop":
		if "count" in data {return cat(encode(data), "\n")}
		if ref := str(data["ref"]); ref != "" && !("native" in data) {
			fmt.sbprintln(&out, ref)
		} else {
			fmt.sbprintln(&out, str(data["status"]))
		}
	case "wait":
		if "items" in data || "brief" in data {return cat(encode(data), "\n")}
		if "result" in
		   data {fmt.sbprintln(&out, str(data["result"]))} else if "commands" in data || "events" in data {
			fmt.sbprintln(&out, encode(data))
		} else {
			fmt.sbprintln(&out, str(data["ref"]), str(data["status"]), str(data["reason"]))
		}
	case "ls":
		if "checkpoint" in data {return cat(encode(data), "\n")}
		if "summary" in data {
			s := obj(data["summary"])
			fmt.sbprintln(&out, s["total"].(i64), "sessions,", s["queued"].(i64), "queued")
			for label in ([]string{"status", "latest"}) {
				fmt.sbprint(&out, label)
				for k, v in obj(s[label]) {fmt.sbprintf(&out, " %s=%d", k, v.(i64))}
				fmt.sbprintln(&out)
			}
			return strings.to_string(out)
		}
		if "harnesses" in data {
			for item in arr(data["harnesses"]) {
				h := obj(item)
				hint := ""
				if successor := str(h["successor"]);
				   successor != "" {hint = cat("  (legacy, use ", successor, ")")}
				fmt.sbprintln(
					&out,
					str(h["name"]),
					"found" if (h["installed"].(bool) or_else false) else "missing",
					str(h["driver"]),
					cat(encode(h["argv"]), hint),
				)
			}
			return strings.to_string(out)
		}
		if "external" in data {
			for item in arr(data["external"]) {s := obj(item); fmt.sbprintln(&out, str(s["id"]), str(s["harness"]), str(s["last_event"]), str(s["seen"]))}
			return strings.to_string(out)
		}
		if "workers" in data {return cat(encode(data), "\n")}
		for item in arr(data["sessions"]) {
			s := obj(item)
			fmt.sbprintln(
				&out,
				str(s["id"]),
				str(s["status"]),
				str(s["program"]),
				str(s["name"]),
				str(s["objective"]),
				cat("parent=", str(s["parent"])),
				cat("queued=", str(s["queued"])),
				str(s["active_ref"]),
			)
		}
	case "read":
		if "matches" in data {
			for v in arr(data["matches"]) {
				m := obj(v)
				fmt.sbprintln(&out, str(m["ref"]), str(m["field"]), encode(m["excerpt"]))
			}
			if cursor := str(data["before"]);
			   cursor != "" {fmt.sbprintln(&out, "more: --before", cursor)}
		} else if "turns" in data {
			for t in arr(data["turns"]) {
				v := obj(t)
				turn_header(&out, v)
				fmt.sbprintln(&out, str(v["result"]))
			}
		} else {fmt.sbprintln(&out, encode(data))}
	}
	return strings.to_string(out)
}

// Resolve launch commands and collect the environment only on the
// machine that will actually run the harness.
invoke :: proc(request: Request) -> (int, string) {
	r := request
	if r.cmd == "new" {
		if r.harness != "" {
			why: string
			fault: Fault
			r.args, r.driver, why, fault = launch_args(r.harness, r.args, r.driver)
			if why != "" {return client_error(why, 2, fault)}
			r.harness = ""
		}
		if r.driver != "acp" &&
		   (strings.has_prefix(r.model, "-") || strings.has_prefix(r.effort, "-")) {
			return client_error("invalid native model or effort")
		}
		if len(r.args) == 0 {return client_error("missing launch command")}
		path := resolve(r.args[0], r.cwd)
		if path ==
		   "" {return client_error(cat("executable not found or not executable: ", r.args[0]), 2, .executable_not_found)}
		r.args[0] = path
	}
	if r.cmd == "new" || r.mode == "--resume" || r.mode == "--wake" {
		r.environment = os.environ(context.allocator) or_else nil
		if r.environment == nil {return client_error("unable to read process environment")}
	}
	if discovering_harnesses(r) {
		return list_harnesses(r.mode == "--installed")
	}
	return call_daemon(r)
}

execute_here :: proc(r: Request) {
	code, payload := invoke(r)
	if machine {fmt.println(payload); os.exit(code)}
	print_reply(render_command(r), obj(decode(payload)), code)
}

print_reply :: proc(cmd: string, data: Obj, code: int) -> ! {
	if machine {
		fmt.println(encode(data))
	} else {
		output := render(cmd, data, code)
		if code == 0 {fmt.print(output)} else {fmt.eprint(output)}
	}
	os.exit(code)
}

cli :: proc(argv: []string) {
	args := argv
	if len(args) == 1 {
		for entry, version in REMOTE_ENTRY {
			if args[0] == entry {serve_remote(version); return}
		}
	}
	if len(args) > 0 && args[0] == "--json" {machine = true; args = args[1:]}
	workspace: string
	if len(args) > 0 && args[0] == "--workspace" {
		if len(args) < 3 ||
		   args[1] == "" ||
		   env("PAI_SESSION") != "" ||
		   env("PAI_HOOK") != "" ||
		   !remote_verb(args[2]) {die("--workspace DIR requires a standalone local command")}
		workspace = args[1]
		args = args[2:]
	}
	host, directory := remote_options(&args)
	if workspace != "" && host != "" {die("--workspace is local only")}
	if len(args) == 2 && remote_verb(args[0]) && (args[1] == "--help" || args[1] == "-h") {
		usage: [dynamic]string
		for line in strings.split(HELP, "\n") {if strings.has_prefix(line, cat("  ", args[0], " ")) {append(&usage, strings.trim_space(line))}}
		help := strings.join(usage[:], "\n")
		if machine {fmt.println(encode(Obj{"schema_version" = i64(1), "version" = VERSION, "usage" = help}))} else {fmt.println(help)}
		return
	}
	if host != "" &&
	   (len(args) == 0 ||
			   !remote_verb(args[0])) {die("expected new, send, wait, read, stop or ls")}
	if len(args) == 0 || args[0] == "--help" || args[0] == "-h" {
		if machine {
			fmt.println(
				encode(
					Obj {
						"schema_version" = i64(1),
						"version" = VERSION,
						"commands" = Arr {
							"new",
							"send",
							"wait",
							"read",
							"stop",
							"ls",
							"install",
							"uninstall",
							"hook",
						},
						"usage" = HELP,
						"exit_codes" = Obj {
							"0" = "ok",
							"1" = "runtime",
							"2" = "usage",
							"3" = "unknown_target",
							"4" = "timeout",
							"5" = "turn_stopped",
							"6" = "operator_required",
						},
					},
				),
			)
		} else {fmt.println(HELP)}
		return
	}
	if len(args) == 1 &&
	   args[0] == "--schema" {fmt.print(#load("response.schema.json", string)); return}
	if len(args) == 2 && args[0] == "--schema" {
		switch args[1] {
		case "commands":
			fmt.println(encode(command_schema()))
		case "jsonl":
			fmt.println(encode(stream_schema()))
		case:
			die("use --schema, --schema commands or --schema jsonl")
		}
		return
	}
	if args[0] == "--version" {
		fmt.println(VERSION_JSON)
		return
	}
	if len(args) == 2 && args[0] == "--shell" && args[1] == "zsh" {
		script := ZSH_SCRIPT
		if machine {fmt.println(encode(Obj{"schema_version" = i64(1), "shell" = "zsh", "script" = script}))} else {fmt.print(script)}
		return
	}
	if len(args) >= 2 && args[0] == "hook" && args[1] == "ingest" {ingest(args[2:]); return}
	if env("PAI_HOOK") != "" &&
	   args[0] != "read" &&
	   args[0] != "ls" &&
	   args[0] != "wait" {die("hook callbacks are read-only", 1, .permission_denied)}
	if args[0] == "install" || args[0] == "uninstall" {skill_cli(args); return}
	if workspace != "" &&
	   p.chdir(cs(workspace)) !=
		   .OK {die("cannot enter prepared workspace", 3, .workspace_unavailable)}
	cwd := os.getwd(context.allocator) or_else ""
	if cwd == "" {die("working directory unavailable")}
	if workspace != "" &&
	   os.set_env("PWD", cwd) != nil {die("cannot set workspace", 3, .workspace_unavailable)}
	if len(args) == 1 && args[0] == "--jsonl" {
		machine = true
		stream_commands(cwd, env("PAI_SESSION"))
		return
	}
	r: Request
	if args[0] == "hook" {r = hook_request(args[1:], cwd, env("PAI_SESSION"))} else {
		why: string; ok: bool
		r, why, ok = parse(args, cwd, env("PAI_SESSION"), &machine, true)
		if !ok {die(why)}
	}
	if target := destination(&r, host); target != "" {
		if workspace != "" {die("--workspace is local only")}
		call_remote(target, directory, r)
	}
	execute_here(r)
}
