#+feature dynamic-literals
package pai

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import p "core:sys/posix"
import "core:time"
import "core:unicode/utf8"

VERSION :: "0.1.0"
HELP :: `pai [--json] COMMAND  ·  sessions in the current directory
  new [--parent ID] [--from ID:TURN] NAME [-- ARG ...]
  new [options] -- PROGRAM [ARG ...]   custom ACP command
  send ID [--key KEY] TEXT|-       queue a turn, print ID:TURN
  send ID --select TICKET OPTION   answer a permission request
  send ID --resume                 load a disconnected session
  wait ID[:TURN] ... [--timeout SECONDS]   first completion or blocker
  read ID[:TURN] [--limit N | --commands | --events | --packet]
  stop ID[:TURN] [--close]         cancel work or release an idle agent
  ls                               list sessions
  ls --harnesses [--installed]      show known launch commands
Use --json before the command. For --packet or --from, optionally supply
--objective, --decisions, --artifacts and --open with short text values.`

cat :: proc(parts: ..string) -> string {return strings.concatenate(parts)}
Obj :: json.Object
Val :: json.Value
Arr :: json.Array
str :: proc(v: Val) -> string {return v.(string) or_else ""}
obj :: proc(v: Val) -> Obj {return v.(Obj) or_else nil}
arr :: proc(v: Val) -> Arr {return v.(Arr) or_else nil}
num :: proc(s: string) -> int {
	n, _ := strconv.parse_int(s, 10)
	return n
}
dec :: proc(n: int) -> string {return fmt.tprint(n)}
env :: proc(k: string) -> string {return os.get_env(k, context.allocator)}

Request :: struct {
	cmd, cwd, sender, id, turn:            string,
	message, parent, source, key:          string,
	mode, option, ticket:                  string,
	objective, decisions, artifacts, open: string,
	limit, timeout:                        int,
	args, environment:                     []string,
}

machine: bool
die :: proc(msg: string, code := 2) -> ! {
	if machine {fmt.println(encode(Row{"error" = msg}))} else {fmt.eprintln("pai:", msg)}
	os.exit(code)
}

ref_parts :: proc(ref: string) -> (string, string) {
	parts := strings.split_n(ref, ":", 2)
	if len(parts) == 2 {return parts[0], parts[1]}
	return ref, ""
}

resolve :: proc(name, cwd: string) -> string {
	path := executable(name, strings.split(env("PATH"), ":"))
	if path == "" {die(cat("ACP executable not found or not executable: ", name))}
	if strings.has_prefix(path, "/") {return path}
	return cat(cwd, "/", path)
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
		if r.id == "" ||
		   (r.turn == "" && strings.contains(args[1], ":")) {die("invalid session reference")}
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
			if flag == "--timeout" {
				r.timeout = num(take(&a))
				if r.timeout < 1 || r.timeout > 86400 {die("timeout must be 1..86400 seconds")}
			} else {append(&refs, flag)}
		case "read":
			if flag == "--limit" {
				r.limit = num(take(&a))
				if r.limit < 1 || r.limit > 20 {die("limit must be 1..20")}
			} else if r.mode == "" &&
			   (flag == "--commands" ||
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
			_, turn := ref_parts(r.source)
			if num(turn) < 1 {die("--from requires an explicit ID:TURN")}
		}
	case "send":
		if r.mode != "" && r.key != "" {die("--key requires a message")}
		if r.mode == "" &&
		   (len(r.message) == 0 ||
				   len(r.message) > 65536 ||
				   !utf8.valid_string(r.message) ||
				   strings.contains(r.message, "\x00")) {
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
		if msg := str(data["error"]); msg != "" {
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
		fmt.println(str(data["ref"]), str(data["status"]), str(data["reason"]))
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

address :: proc() -> (a: p.sockaddr_un) {
	a.sun_family = .UNIX
	for b, i in "pai.sock" {a.sun_path[i] = c.char(b)}
	when ODIN_OS == .Darwin {a.sun_len = size_of(a)}
	return
}

connect :: proc() -> p.FD {
	fd := p.socket(.UNIX, .STREAM)
	addr := address()
	if p.connect(fd, auto_cast &addr, size_of(addr)) == .OK {return fd}
	p.close(fd)
	return -1
}

start :: proc(exe: string) -> p.FD {
	if fd := connect(); fd >= 0 {return fd}
	argv := [3]cstring{cs(exe), "--daemon", nil}
	empty := [1]cstring{nil}
	inherited: [dynamic]p.FD
	if d := p.opendir("/dev/fd"); d != nil {
		for e := p.readdir(d); e != nil; e = p.readdir(d) {
			n := num(string(cstring(&e.d_name[0])))
			if n > 2 {append(&inherited, p.FD(n))}
		}
		p.closedir(d)
	} else {
		limit := p.FD(p.sysconf(._OPEN_MAX))
		for i: p.FD = 3; i < limit; i += 1 {append(&inherited, i)}
	}
	pid := p.fork()
	if pid == 0 {
		p.setsid()
		null := p.open("/dev/null", {.RDWR})
		for i: p.FD = 0; i < 3; i += 1 {p.dup2(null, i)}
		if null > 2 {p.close(null)}
		// Discard unrelated descriptors inherited from the invoking process.
		for fd in inherited {p.close(fd)}
		p.execve(argv[0], raw_data(argv[:]), raw_data(empty[:]))
		p._exit(1)
	}
	if pid < 0 {die("cannot start daemon", 1)}
	for i in 0 ..< 150 {
		time.sleep(time.Duration(min(i + 1, 20)) * time.Millisecond)
		if fd := connect(); fd >= 0 {return fd}
	}
	die("daemon startup failed, check state directory and permissions", 1)
}

main :: proc() {
	context.allocator = context.temp_allocator
	p.signal(.SIGPIPE, auto_cast p.SIG_IGN)
	args := os.args[1:]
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
	if args[0] == "--daemon" {
		serve()
		return
	}
	r := parse(args)
	if r.cmd == "ls" && r.mode != "" {
		list_harnesses(r.mode == "--installed")
		return
	}
	exe := os.get_executable_path(context.allocator) or_else ""
	home := state_dir()
	p.umask(p.S_IRWXG + p.S_IRWXO)
	p.mkdir(cs(home), p.S_IRWXU)
	st: p.stat_t
	if p.lstat(cs(home), &st) != .OK ||
	   !p.S_ISDIR(st.st_mode) ||
	   st.st_uid != p.getuid() ||
	   st.st_mode & (p.S_IRWXG + p.S_IRWXO) != {} ||
	   p.chdir(cs(home)) != .OK {
		die("expected private state directory (0700) owned by current user")
	}
	wire := cat(encode(r), "\n")
	if len(wire) > 4 * 1024 * 1024 {die("request too large")}
	fd := start(exe)
	for len(wire) > 0 {
		n := p.write(fd, raw_data(wire), c.size_t(len(wire)))
		if n <= 0 {die("IPC write failed, verify with ls and read before retrying", 1)}
		wire = wire[n:]
	}
	out: [dynamic]byte
	buf: [16384]byte
	for {
		n := p.read(fd, &buf[0], len(buf))
		if n <= 0 {break}
		append(&out, ..buf[:n])
		if out[len(out) - 1] == '\n' {break}
	}
	if len(out) < 3 ||
	   out[len(out) - 1] !=
		   '\n' {die("daemon disconnected, verify with ls and read before retrying", 1)}
	code := int(out[0] - '0')
	payload := string(out[1:len(out) - 1])
	if machine {fmt.println(payload)} else {render(r.cmd, obj(decode(payload)), code)}
	os.exit(code)
}
