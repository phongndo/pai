#+feature dynamic-literals
package pai

import "core:c"
import "core:encoding/json"
import "core:os"
import "core:strings"
import p "core:sys/posix"
import "core:unicode/utf8"

// A host selects one invocation. There is no network listener, host
// registry, local mirror or default route that affects ordinary commands.
remote_verb :: proc(cmd: string) -> bool {
	switch cmd {
	case "new", "send", "wait", "read", "stop", "ls":
		return true
	}
	return false
}

remote_options :: proc(args: ^[]string) -> (host, directory: string) {
	a := args^
	if len(a) == 0 {return}
	// Also accept "new --host HOST" at the point of placement.
	creating := a[0] == "new"
	if creating {a = a[1:]}
	if len(a) == 0 || a[0] != "--host" {return}
	if len(a) < 2 || a[1] == "" {die("--host requires an SSH destination")}
	host = a[1]
	a = a[2:]
	if len(a) > 0 && a[0] == "--cwd" {
		if len(a) < 2 || a[1] == "" {die("--cwd requires a remote directory")}
		directory = a[1]
		a = a[2:]
	}
	if len(a) > 0 && a[0] == "--json" {machine = true; a = a[1:]}
	if creating {
		// Reuse the last consumed flag slot for the verb.
		a = args^[len(args^) - len(a) - 1:]
		a[0] = "new"
	}
	args^ = a
	return
}

// Decide the route using selectors only. A prompt, option, native ID or
// adapter argument containing a slash is never a destination.
destination :: proc(r: ^Request, explicit: string) -> string {
	host := explicit
	bare := false
	take :: proc(ref: ^string, host: ^string, bare: ^bool) {
		if ref^ == "" {return}
		i := strings.index_byte(ref^, '/')
		if i < 0 {bare^ = true; return}
		h, tail := ref^[:i], ref^[i + 1:]
		if h == "" ||
		   !valid_ref(tail) ||
		   strings.contains(tail, "/") {die("invalid host reference")}
		if host^ != "" && host^ != h {die("one host per invocation")}
		host^ = h
		ref^ = tail
	}
	switch r.cmd {
	case "send", "read", "stop", "ls":
		take(&r.id, &host, &bare)
	case "wait":
		for &ref in r.args {take(&ref, &host, &bare)}
	case "new":
		take(&r.parent, &host, &bare)
		take(&r.source, &host, &bare)
		take(&r.fork_id, &host, &bare)
	}
	if host == "" {return ""}
	if bare && explicit == "" {die("do not mix local and remote references")}
	parts := strings.split(host, "@")
	if len(parts) > 2 {die("expected an SSH alias or user@host")}
	for part in parts {
		if !valid_name(part) ||
		   part[0] == '-' ||
		   part == "." ||
		   part == ".." {die("invalid SSH destination")}
	}
	return host
}

remote_directory :: proc(cwd, override: string) -> string {
	if override != "" {return override}
	home := env("HOME")
	if strings.has_prefix(home, "/") {
		physical := p.realpath(cs(home))
		if physical != nil {
			root := strings.trim_right(string(physical), "/")
			if cwd == root {return "."}
			if strings.has_prefix(cwd, cat(root, "/")) {return cwd[len(root) + 1:]}
		}
	}
	die("outside HOME, specify --host HOST --cwd DIR")
}

read_remote :: proc(fd: p.FD, limit: int) -> (string, bool) {
	buf: [dynamic]byte
	chunk: [16384]byte
	for {
		n := p.read(fd, &chunk[0], len(chunk))
		if n < 0 && p.errno() == .EINTR {continue}
		if n < 0 || len(buf) + int(n) > limit {return "", false}
		if n == 0 {return string(buf[:]), true}
		append(&buf, ..chunk[:int(n)])
	}
}

// Only the remote CLI sees its login environment. Never accept an
// environment, operator override or nested routing instructions on stdin.
serve_remote :: proc() {
	machine = true
	body, ok := read_remote(0, MAX_FRAME)
	r: Request
	if !ok ||
	   !utf8.valid_string(body) ||
	   json.unmarshal_string(body, &r, .JSON) != nil ||
	   !remote_verb(r.cmd) ||
	   r.sender != "" ||
	   len(r.environment) != 0 ||
	   r.cwd == "" ||
	   strings.contains(r.cwd, "\x00") {die("invalid remote request")}
	if env("PAI_SESSION") != "" ||
	   env("PAI_HOOK") !=
		   "" {die("remote entry requires a standalone login", 1, .permission_denied)}
	path := r.cwd
	if !strings.has_prefix(path, "/") {
		home := env("HOME")
		if !strings.has_prefix(
			home,
			"/",
		) {die("remote HOME unavailable", 1, .workspace_unavailable)}
		if strings.has_prefix(path, "~/") {path = path[2:]}
		for part in strings.split(path, "/") {
			if part == ".." {die("use an absolute remote path outside HOME")}
		}
		path = cat(home, "/", path)
	}
	if p.chdir(cs(path)) !=
	   .OK {die("remote workspace unavailable, prepare the checkout first", 3, .workspace_unavailable)}
	r.cwd = os.getwd(context.allocator) or_else ""
	if r.cwd == "" {die("remote workspace unavailable", 3, .workspace_unavailable)}
	execute_here(r)
}

// Only Pai addresses are qualified. In particular, a native session ID,
// ticket, provider response, prompt, result or tool ID must stay opaque.
qualify :: proc(data: Obj, host: string) {
	prefix := cat(host, "/")
	fields :: proc(original: Obj, prefix: string) {
		o := original
		for k in ([]string{"id", "ref", "active_ref", "parent", "fork_id", "sender", "source"}) {
			if s := str(o[k]); s != "" {o[k] = cat(prefix, s)}
		}
	}
	fields(data, prefix)
	for k in ([]string{"sessions", "turns", "workers", "events", "external"}) {
		for item in arr(data[k]) {
			o := obj(item)
			fields(o, prefix)
			if k == "events" {
				d := obj(o["data"])
				if sender := str(d["sender"]); sender != "" {d["sender"] = cat(prefix, sender)}
			}
		}
	}
	for &v in arr(data["refs"]) {v = cat(prefix, str(v))}
}

call_remote :: proc(host, dir: string, request: Request) -> ! {
	r := request
	if r.sender != "" || env("PAI_HOOK") != "" {
		die(
			"remote placement requires a standalone caller, managed identities are host-local",
			1,
			.permission_denied,
		)
	}
	r.cwd = remote_directory(r.cwd, dir)
	wire := encode(r)
	if len(wire) > MAX_FRAME {die("remote request too large")}
	// The only remote shell words are constants. Even a multi-line prompt,
	// a custom adapter's argv and the checkout path travel as data.
	argv := [?]cstring {
		"ssh",
		"-T",
		"-oBatchMode=yes",
		"-oConnectTimeout=10",
		"-oForwardAgent=no",
		"-oForwardX11=no",
		"-oClearAllForwardings=yes",
		"--",
		cs(host),
		"pai",
		"--remote-v1",
		nil,
	}
	pair: [2]p.FD
	if p.socketpair(.UNIX, .STREAM, .IP, &pair) !=
	   .OK {die("cannot open SSH stream", 1, .transport_error)}
	pid := p.fork()
	if pid == 0 {
		p.close(pair[0])
		if p.dup2(pair[1], 0) < 0 || p.dup2(pair[1], 1) < 0 {p._exit(126)}
		p.close(pair[1])
		p.signal(.SIGPIPE, auto_cast p.SIG_DFL)
		p.execvp(argv[0], raw_data(argv[:]))
		p._exit(127)
	}
	p.close(pair[1])
	if pid < 0 {die("cannot start SSH", 1, .transport_error)}
	fd := pair[0]
	for wire != "" {
		n := p.write(fd, raw_data(wire), c.size_t(len(wire)))
		if n < 0 && p.errno() == .EINTR {continue}
		if n <= 0 {break}
		wire = wire[int(n):]
	}
	p.shutdown(fd, .WR)
	// History can exceed the single harness frame limit after JSON escaping.
	reply, ok := read_remote(fd, 16 * 1024 * 1024)
	p.close(fd)
	status: c.int
	for p.waitpid(pid, &status, {}) < 0 {
		if p.errno() != .EINTR {die("lost SSH child", 1, .transport_error)}
	}
	if p.WIFEXITED(status) {
		code := int(p.WEXITSTATUS(status))
		if ok &&
		   wire == "" &&
		   code <= 6 &&
		   strings.has_suffix(reply, "\n") &&
		   strings.count(reply, "\n") == 1 {
			data := obj(decode(reply))
			if (data["schema_version"].(i64) or_else 0) == 1 {
				qualify(data, host)
				data["host"] = host
				print_reply(r.cmd, data, code)
			}
		}
		if code == 127 {die("SSH or remote pai not found on PATH", 1, .executable_not_found)}
	}
	if r.cmd == "new" || r.cmd == "send" || r.cmd == "stop" {
		die("lost remote reply, inspect the same host before retrying", 1, .delivery_uncertain)
	}
	die("SSH failed or incompatible remote Pai reply", 1, .transport_error)
}
