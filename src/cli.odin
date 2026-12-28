#+feature dynamic-literals
package pai

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import p "core:sys/posix"

VERSION :: "0.2.0"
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
Use --json before the command. For --packet or --from, optionally supply
--objective, --decisions, --artifacts and --open with short text values.`

env :: proc(k: string) -> string {return os.get_env(k, context.allocator)}

machine: bool
die :: proc(msg: string, code := 2, fault := Fault.invalid_request) -> ! {
	if machine {fmt.println(encode(Obj{"error" = problem(fault, msg)}))} else {fmt.eprintln("pai:", msg)}
	os.exit(code)
}

parse :: proc(args: []string) -> (r: Request) {
	r.cwd = os.getwd(context.allocator) or_else ""
	if r.cwd == "" {die("working directory unavailable")}
	r.sender = env("PAI_SESSION")
	r.cmd = args[0]
	a := args[1:]
	r.limit = 1
	take :: proc(a: ^[]string) -> string {
		if len(a^) == 0 {die("missing argument, see pai --help")}
		s := a^[0]
		a^ = a^[1:]
		return s
	}
	if r.cmd == "send" || r.cmd == "read" || r.cmd == "stop" {
		r.id, r.turn = ref_parts(take(&a))
		if !valid_ref(args[1]) {die("invalid session reference")}
		if r.cmd == "send" && r.turn != "" {die("send takes a session ID")}
	}
	harness := ""
	refs: [dynamic]string
	for len(a) > 0 {
		flag := take(&a)
		if flag == "--json" {
			machine = true
			continue
		}
		if (r.cmd == "new" || r.cmd == "read") && flag != "--" {
			switch flag {
			case "--objective":
				r.objective = take(&a)
				continue
			case "--artifacts":
				r.artifacts = take(&a)
				continue
			case "--open":
				r.open = take(&a)
				continue
			case "--decisions":
				r.decisions = take(&a)
				continue
			}
		}
		switch r.cmd {
		case "new":
			switch flag {
			case "--model":
				if r.model != "" {die("duplicate --model")}
				r.model = take(&a)
				if !valid_selection(r.model) {die("invalid model")}
			case "--effort":
				if r.effort != "" {die("duplicate --effort")}
				r.effort = take(&a)
				if !valid_selection(r.effort) {die("invalid effort")}
			case "--parent":
				r.parent = take(&a)
			case "--from":
				r.source = take(&a)
			case "--":
				r.args = a
				a = nil
			case:
				if harness != "" || strings.has_prefix(flag, "-") {
					die("use pai new NAME [-- ARG ...] or pai new -- PROGRAM [ARG ...]")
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
				die("unknown ls option")
			}
		case "send":
			if r.message != "" || r.mode != "" {die("quote the message as one argument")}
			switch flag {
			case "--key":
				if r.key != "" {die("duplicate key")}
				r.key = take(&a)
				if len(r.key) < 1 || len(r.key) > 128 {die("key must be 1..128 bytes")}
			case "--select":
				r.mode = flag
				r.ticket = take(&a)
				r.option = take(&a)
			case "--resume":
				r.mode = flag
			case "-":
				buf := make([]byte, 65537)
				n := 0
				for n < len(buf) {
					k := p.read(0, raw_data(buf[n:]), c.size_t(len(buf[n:])))
					if k < 0 && p.errno() == .EINTR {continue}
					if k < 0 {die("stdin read failed")}
					if k == 0 {break}
					n += int(k)
				}
				r.message = string(buf[:n])
			case:
				if flag == "--" {
					r.message = take(&a)
				} else if strings.has_prefix(flag, "--") {
					die("unknown send option")
				} else {
					r.message = flag
				}
			}
		case "wait":
			if flag == "--commands" && r.mode == "" {r.mode = flag} else if flag == "--timeout" {
				value := take(&a)
				if !valid_turn(value) {die("timeout must be a decimal number of seconds")}
				r.timeout = num(value)
				if r.timeout < 1 || r.timeout > 86400 {die("timeout must be 1..86400 seconds")}
			} else {
				if !valid_ref(flag) {die("invalid wait reference")}
				append(&refs, flag)
			}
		case "read":
			if flag == "--limit" {
				value := take(&a)
				if !valid_turn(value) {die("limit must be a decimal number")}
				r.limit = num(value)
				if r.limit < 1 || r.limit > 20 {die("limit must be 1..20")}
			} else if r.mode == "" &&
			   (flag == "--commands" ||
					   flag == "--capabilities" ||
					   flag == "--config" ||
					   flag == "--events" ||
					   flag == "--packet") {r.mode = flag} else {die("invalid read option")}
		case "stop":
			if flag != "--close" || r.turn != "" {die("invalid stop option")}
			r.mode = flag
		case:
			die("unexpected argument")
		}
	}
	if len(r.objective) + len(r.decisions) + len(r.artifacts) + len(r.open) > 0 &&
	   r.source == "" &&
	   r.mode != "--packet" {die("context fields need --packet or --from")}
	switch r.cmd {
	case "new":
		if harness != "" {r.args = launch_args(harness, r.args)}
		if len(r.args) == 0 {die("use pai new NAME or pai new -- PROGRAM [ARG ...]")}
		r.args[0] = resolve(r.args[0], r.cwd)
		if r.parent == "" {r.parent = r.sender}
		if r.source != "" {
			if !valid_ref(r.source, true) {die("--from requires an explicit ID:TURN")}
		}
	case "send":
		if r.mode != "" && r.key != "" {die("--key requires a message")}
		if r.mode == "" && !valid_message(r.message) {
			die("message must be 1..65536 bytes of UTF-8 text without NUL")
		}
	case "wait":
		if len(refs) < 1 || len(refs) > 64 {die("wait needs 1..64 turn references")}
		r.args = refs[:]
	case "read", "ls", "stop":
	case:
		die("unknown command, see pai --help")
	}
	if r.cmd == "new" || r.mode == "--resume" {
		r.environment = os.environ(context.allocator) or_else nil
		if r.environment == nil {die("unable to read process environment")}
	}
	return
}

render :: proc(cmd: string, data: Obj, code: int) {
	if code != 0 {
		if msg := str(obj(data["error"])["message"]); msg != "" && code != 5 {
			fmt.eprintln("pai:", msg)
		} else {
			fmt.eprintln(encode(data))
		}
		return
	}
	switch cmd {
	case "new":
		fmt.println(str(data["id"]))
	case "send", "stop":
		if ref := str(data["ref"]); ref != "" && !("native" in data) {
			fmt.println(ref)
		} else {
			fmt.println(str(data["status"]))
		}
	case "wait":
		if "commands" in
		   data {fmt.println(encode(data))} else {fmt.println(str(data["ref"]), str(data["status"]), str(data["reason"]))}
	case "ls":
		for item in arr(data["sessions"]) {
			s := obj(item)
			fmt.println(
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
				fmt.println(str(v["ref"]), str(v["status"]), str(v["reason"]))
				fmt.println(str(v["result"]))
			}
		} else {fmt.println(encode(data))}
	}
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
		fmt.println(encode(Row{"version" = VERSION}))
		return
	}
	r := parse(args)
	if r.cmd == "ls" && r.mode != "" {
		list_harnesses(r.mode == "--installed")
		return
	}
	code, payload := call_daemon(r)
	if machine {fmt.println(payload)} else {render(r.cmd, obj(decode(payload)), code)}
	os.exit(code)
}
