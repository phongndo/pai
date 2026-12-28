#+feature dynamic-literals
package pai

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import p "core:sys/posix"

VERSION :: "0.2.1"
VERSION_JSON :: `{"version":"` + VERSION + `"}`
HELP :: `pai [--json] COMMAND  ·  sessions in the current directory
  new [--parent ID] [--from ID:TURN] NAME [--model ID] [--effort LEVEL] [-- ARG ...]
  new [options] -- PROGRAM [ARG ...]   custom ACP command
  send ID [--key KEY] TEXT|-       queue a turn, print ID:TURN
  send ID --select TICKET OPTION   answer a permission request
  send ID --resume                 load a disconnected session
  wait ID[:TURN] ... [--timeout SECONDS]   first completion or blocker
  wait ID --commands [--timeout SECONDS]   wait for command discovery
  read ID[:TURN] [--limit N | --capabilities | --commands | --config | --events | --packet]
  stop ID[:TURN] [--close]         cancel work or release an idle agent
  ls                               list sessions
  ls --harnesses [--installed]      show known launch commands
  install skill [TARGET ...] [--list | --dry-run]   set up the Pai skill
  uninstall skill [TARGET ...] [--dry-run]         undo setup
  --shell zsh                      print the optional shell integration
Use --json before the command. For --packet or --from, optionally supply
--objective, --decisions, --artifacts and --open with short text values.`

env :: proc(k: string) -> string {return os.get_env(k, context.allocator)}

machine: bool
die :: proc(msg: string, code := 2, fault := Fault.invalid_request) -> ! {
	if machine {fmt.println(encode(Obj{"error" = problem(fault, msg)}))} else {fmt.eprintln("pai:", msg)}
	os.exit(code)
}

// Socket callers supply a physical directory, sender and literal argv.
// Only a local invocation may resolve programs, read stdin or export env.
parse :: proc(
	args: []string,
	cwd, sender: string,
	json_mode: ^bool,
	local: bool,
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
	if r.cmd == "send" || r.cmd == "read" || r.cmd == "stop" {
		r.id, r.turn = ref_parts(take(&a) or_return)
		if !valid_ref(args[1]) {return {}, "invalid session reference", false}
		if r.cmd == "send" && r.turn != "" {return {}, "send takes a session ID", false}
	}
	harness := ""
	refs: [dynamic]string
	for len(a) > 0 {
		flag := take(&a) or_return
		if flag == "--json" {
			json_mode^ = true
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
			case "--from":
				r.source = take(&a) or_return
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
			switch flag {
			case "--harnesses":
				if r.mode == "" {r.mode = flag}
			case "--installed":
				r.mode = flag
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
			case "--select":
				r.mode = flag
				r.ticket = take(&a) or_return
				r.option = take(&a) or_return
			case "--resume":
				r.mode = flag
			case "-":
				if !local {return {}, "stdin requires the executable", false}
				buf := make([]byte, 65537)
				n := 0
				for n < len(buf) {
					k := p.read(0, raw_data(buf[n:]), c.size_t(len(buf[n:])))
					if k < 0 && p.errno() == .EINTR {continue}
					if k < 0 {return {}, "stdin read failed", false}
					if k == 0 {break}
					n += int(k)
				}
				r.message = string(buf[:n])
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
			if flag == "--commands" && r.mode == "" {r.mode = flag} else if flag == "--timeout" {
				value := take(&a) or_return
				if !valid_turn(
					value,
				) {return {}, "timeout must be a decimal number of seconds", false}
				r.timeout = num(value)
				if r.timeout < 1 ||
				   r.timeout > 86400 {return {}, "timeout must be 1..86400 seconds", false}
			} else {
				if !valid_ref(flag) {return {}, "invalid wait reference", false}
				append(&refs, flag)
			}
		case "read":
			if flag == "--limit" {
				value := take(&a) or_return
				if !valid_turn(value) {return {}, "limit must be a decimal number", false}
				r.limit = num(value)
				if r.limit < 1 || r.limit > 20 {return {}, "limit must be 1..20", false}
			} else if r.mode == "" &&
			   (flag == "--commands" ||
					   flag == "--capabilities" ||
					   flag == "--config" ||
					   flag == "--events" ||
					   flag ==
						   "--packet") {r.mode = flag} else {return {}, "invalid read option", false}
		case "stop":
			if flag != "--close" || r.turn != "" {return {}, "invalid stop option", false}
			r.mode = flag
		case:
			return {}, "unexpected argument", false
		}
	}
	if len(r.objective) + len(r.decisions) + len(r.artifacts) + len(r.open) > 0 &&
	   r.source == "" &&
	   r.mode != "--packet" {return {}, "context fields need --packet or --from", false}
	switch r.cmd {
	case "new":
		if harness != "" {r.args = launch_args(harness, r.args)}
		if len(r.args) == 0 {return {}, "use pai new NAME or pai new -- PROGRAM [ARG ...]", false}
		r.args[0] = resolve(r.args[0], r.cwd)
		if r.parent == "" {r.parent = r.sender}
		if r.source != "" {
			if !valid_ref(r.source, true) {return {}, "--from requires an explicit ID:TURN", false}
		}
	case "send":
		if r.mode != "" && r.key != "" {return {}, "--key requires a message", false}
		if r.mode == "" && !valid_message(r.message) {
			return {}, "message must be 1..65536 bytes of UTF-8 text without NUL", false
		}
	case "wait":
		if len(refs) < 1 || len(refs) > 64 {return {}, "wait needs 1..64 turn references", false}
		r.args = refs[:]
	case "read", "ls", "stop":
	case:
		return {}, "unknown command, see pai --help", false
	}
	if r.cmd == "new" || r.mode == "--resume" {
		if !local {return {}, "launch requires the executable", false}
		r.environment = os.environ(context.allocator) or_else nil
		if r.environment == nil {return {}, "unable to read process environment", false}
	}
	return r, "", true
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
	case "new":
		fmt.sbprintln(&out, str(data["id"]))
	case "send", "stop":
		if ref := str(data["ref"]); ref != "" && !("native" in data) {
			fmt.sbprintln(&out, ref)
		} else {
			fmt.sbprintln(&out, str(data["status"]))
		}
	case "wait":
		if "commands" in data {
			fmt.sbprintln(&out, encode(data))
		} else {
			fmt.sbprintln(&out, str(data["ref"]), str(data["status"]), str(data["reason"]))
		}
	case "ls":
		for item in arr(data["sessions"]) {
			s := obj(item)
			fmt.sbprintln(
				&out,
				str(s["id"]),
				str(s["status"]),
				str(s["program"]),
				cat("parent=", str(s["parent"])),
				cat("queued=", str(s["queued"])),
			)
		}
	case "read":
		if "turns" in data {
			for t in arr(data["turns"]) {
				v := obj(t)
				fmt.sbprintln(&out, str(v["ref"]), str(v["status"]), str(v["reason"]))
				fmt.sbprintln(&out, str(v["result"]))
			}
		} else {fmt.sbprintln(&out, encode(data))}
	}
	return strings.to_string(out)
}

cli :: proc(argv: []string) {
	args := argv
	if len(args) > 0 && args[0] == "--json" {
		machine = true
		args = args[1:]
	}
	if len(args) == 0 || args[0] == "--help" || args[0] == "-h" {
		fmt.println(HELP)
		return
	}
	if args[0] == "--version" {
		fmt.println(VERSION_JSON)
		return
	}
	if len(args) == 2 && args[0] == "--shell" && args[1] == "zsh" {
		fmt.print(#load("pai.zsh", string))
		return
	}
	if args[0] == "install" || args[0] == "uninstall" {skill_cli(args); return}
	cwd := os.getwd(context.allocator) or_else ""
	if cwd == "" {die("working directory unavailable")}
	r, why, ok := parse(args, cwd, env("PAI_SESSION"), &machine, true)
	if !ok {die(why)}
	if r.cmd == "ls" && r.mode != "" {
		list_harnesses(r.mode == "--installed")
		return
	}
	code, payload := call_daemon(r)
	if machine {fmt.println(payload)} else {
		output := render(r.cmd, obj(decode(payload)), code)
		if code == 0 {fmt.print(output)} else {fmt.eprint(output)}
	}
	os.exit(code)
}
