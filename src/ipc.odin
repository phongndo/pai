package pai

import "base:intrinsics"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:io"
import "core:os"
import "core:simd"
import "core:strconv"
import "core:strings"
import p "core:sys/posix"
import "core:time"
import "core:unicode/utf8"

// Prefix the verb so an old daemon cannot execute a newer request using
// different semantics. No handshake or extra round trip on the hot path.
Wire :: enum {
	Legacy,
	Inspect,
	Dispatch,
	Collect,
}
WIRE := [Wire]string {
	.Legacy   = "5/",
	.Inspect  = "6/",
	.Dispatch = "7/",
	.Collect  = "8/",
}
REMOTE_ENTRY := [Wire]string {
	.Legacy   = "--remote-v1",
	.Inspect  = "--remote-v2",
	.Dispatch = "--remote-v3",
	.Collect  = "--remote-v4",
}

// Choose the oldest peer that can express the request. Use the same
// negotiation for the optional remote hop and for local IPC.
prepare_wire :: proc(r: ^Request) -> Wire {
	if r.group != "" ||
	   r.report ||
	   r.batch != "" ||
	   r.field != "" ||
	   r.mode == "--brief" ||
	   r.mode == "--checkpoint" ||
	   (r.cmd == "read" &&
			   (len(r.args) > 0 || (r.turn != "" && r.mode == "--grep"))) {return .Collect}
	if r.cmd == "ls" && r.mode == "--summary" {return .Dispatch}
	if r.cmd == "new" {
		if r.mode == "--async" {return .Dispatch}
		if r.message != "" {return .Inspect}
	}
	if r.cmd == "read" {
		if r.mode == "--progress" || r.mode == "--grep" {return .Inspect}
		if r.mode == "--events" {
			if r.limit != 50 {return .Inspect}
			// A version 5 daemon rejects limit > 20 and always reads 50 events.
			r.limit = 1
		}
	}
	return .Legacy
}

unpack_wire :: proc(r: ^Request) -> bool {
	for prefix, v in WIRE {
		if !strings.has_prefix(r.cmd, prefix) {continue}
		r.cmd = r.cmd[len(prefix):]
		if v == .Legacy && r.cmd == "read" && r.mode == "--events" {r.limit = 50}
		return true
	}
	return false
}

Request :: struct {
	group, batch, field:                   string `json:",omitempty"`,
	report:                                bool `json:",omitempty"`,
	name, scope, filter:                   string `json:",omitempty"`,
	harness:                               string `json:",omitempty"`,
	driver, fork_id:                       string `json:",omitempty"`,
	cmd, cwd:                              string,
	sender, id, turn:                      string `json:",omitempty"`,
	message, parent, source, key:          string `json:",omitempty"`,
	mode, option, ticket, after:           string `json:",omitempty"`,
	objective, decisions, artifacts, open: string `json:",omitempty"`,
	model, effort:                         string `json:",omitempty"`,
	limit, timeout:                        int,
	args, environment:                     []string `json:",omitempty"`,
}

cat :: proc(parts: ..string) -> string {return strings.concatenate(parts)}
Obj :: json.Object
Val :: json.Value
Arr :: json.Array
str :: proc(v: Val) -> string {return v.(string) or_else ""}
obj :: proc(v: Val) -> Obj {return v.(Obj) or_else nil}
arr :: proc(v: Val) -> Arr {return v.(Arr) or_else nil}
num :: proc(s: string) -> int {
	n, ok := strconv.parse_int(s, 10)
	if !ok {return 0}
	return n
}
dec :: proc(n: int) -> string {return fmt.tprint(n)}

// Copy printable ASCII runs in one write. Keep Odin's JSON escape rules
// for controls, delimiters, Unicode and invalid input. This also keeps
// embedded newlines out of our line-oriented transports.
write_json_text :: proc(w: io.Writer, value: any, _: ^json.Marshal_Options) -> json.Marshal_Error {
	io.write_byte(w, '"') or_return
	write_json_content(w, value.(string)) or_return
	io.write_byte(w, '"') or_return
	return nil
}

// Each slot holds one complete encoding, at most a UTF-16 surrogate
// pair. Key comparisons make collisions harmless, including for U+0000.
JSON_Escape :: struct {
	key:   rune,
	count: u8,
	bytes: [12]byte,
}

JSON_Escapes :: [127]JSON_Escape

// Odin's JSON encoder writes printable multibyte scalars verbatim.
// Classify a miss only once on that path. For escapes and malformed
// input use the standard encoder, including replacement characters.
cached_json_rune :: proc(
	cache: ^JSON_Escapes,
	r: rune,
	raw: string,
) -> (
	encoded: string,
	err: io.Error,
) {
	slot := &cache[int(r) % len(JSON_Escapes)]
	if slot.count == 0 || slot.key != r {
		if len(raw) > 1 && utf8.is_printable(r) {
			slot.count = u8(copy(slot.bytes[:], transmute([]byte)raw))
		} else {
			enc := strings.builder_from_bytes(slot.bytes[:])
			json.write_json_escaped_rune(strings.to_writer(&enc), r) or_return
			slot.count = u8(len(enc.buf))
		}
		slot.key = r
	}
	return string(slot.bytes[:slot.count]), nil
}

write_json_content :: proc(w: io.Writer, s: string, cache: ^JSON_Escapes = nil) -> io.Error {
	start := 0
	for i := 0; i < len(s); {
		if len(s) - i >= 16 {
			v := intrinsics.unaligned_load(cast(^simd.u8x16)raw_data(s[i:]))
			special :=
				simd.lanes_lt(v, simd.u8x16(32)) |
				simd.lanes_gt(v, simd.u8x16(126)) |
				simd.lanes_eq(v, simd.u8x16('"')) |
				simd.lanes_eq(v, simd.u8x16('\\'))
			if simd.reduce_or(special) == 0 {i += 16; continue}
		}
		b := s[i]
		if b >= 32 && b < 127 && b != '"' && b != '\\' {i += 1; continue}
		r, width := utf8.decode_rune_in_string(s[i:])
		encoded: string
		if cache != nil {
			raw := s[i:i + width]
			encoded = cached_json_rune(cache, r, raw) or_return
			if encoded == raw {i += width; continue}
		}
		if i > start {io.write_string(w, s[start:i]) or_return}
		if cache != nil {
			io.write_string(w, encoded) or_return
		} else {
			json.write_json_escaped_rune(w, r) or_return
		}
		i += width
		start = i
	}
	if start < len(s) {io.write_string(w, s[start:]) or_return}
	return nil
}

encode :: proc(value: any) -> string {
	b, err := json.marshal(value)
	assert(err == nil)
	return string(b)
}

decode :: proc(s: string) -> json.Value {
	v, err := json.parse_string(s, .JSON, true)
	if err != nil {return nil}
	return v
}

ref_parts :: proc(ref: string) -> (string, string) {
	if i := strings.index_byte(ref, ':'); i >= 0 {return ref[:i], ref[i + 1:]}
	return ref, ""
}

// SQL integer affinity accepts spellings such as 1e2. A selector is a
// canonical decimal turn number, especially when stopping work.
valid_turn :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 19 || s[0] == '0' {return false}
	for b in transmute([]byte)s {if b < '0' || b > '9' {return false}}
	return len(s) < 19 || s <= "9223372036854775807"
}

valid_ref :: proc(ref: string, exact := false) -> bool {
	id, t := ref_parts(ref)
	return id != "" && (valid_turn(t) || (!exact && id == ref))
}

valid_message :: proc(s: string) -> bool {
	return len(s) > 0 && len(s) <= 65536 && utf8.valid_string(s) && !strings.contains(s, "\x00")
}

read_bounded :: proc(fd: p.FD, limit: int) -> (string, bool) {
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

start :: proc() -> p.FD {
	if fd := connect(); fd >= 0 {return fd}
	exe := os.get_executable_path(context.allocator) or_else ""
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
		p.signal(.SIGCHLD, auto_cast p.SIG_DFL)
		p.setsid()
		null := p.open("/dev/null", {.RDWR})
		for i: p.FD = 0; i < 3; i += 1 {p.dup2(null, i)}
		if null > 2 {p.close(null)}
		// Discard unrelated descriptors inherited from the invoking process.
		for fd in inherited {p.close(fd)}
		p.execve(argv[0], raw_data(argv[:]), raw_data(empty[:]))
		p._exit(1)
	}
	if pid < 0 {return -1}
	for i in 0 ..< 150 {
		time.sleep(time.Duration(min(i + 1, 20)) * time.Millisecond)
		if fd := connect(); fd >= 0 {return fd}
	}
	return -1
}

call_daemon :: proc(r: Request) -> (int, string) {
	home := state_dir()
	p.umask(p.S_IRWXG + p.S_IRWXO)
	dir := cs(home)
	st: p.stat_t
	if p.lstat(dir, &st) != .OK {
		p.mkdir(dir, p.S_IRWXU)
		if p.lstat(dir, &st) != .OK {return client_error("state directory unavailable")}
	}
	if !p.S_ISDIR(st.st_mode) ||
	   st.st_uid != p.getuid() ||
	   st.st_mode & (p.S_IRWXG + p.S_IRWXO) != {} ||
	   p.chdir(dir) != .OK {
		return client_error("expected private state directory (0700) owned by current user")
	}
	lost := Fault.delivery_uncertain
	if r.cmd == "read" || r.cmd == "ls" || r.cmd == "wait" {lost = .transport_error}
	request := r
	request.cmd = cat(WIRE[prepare_wire(&request)], r.cmd)
	wire := cat(encode(request), "\n")
	if len(wire) > MAX_FRAME {return client_error("request too large")}
	fd := start()
	if fd <
	   0 {return client_error("daemon startup failed, check state directory and permissions", 1, .transport_error)}
	defer p.close(fd)
	for len(wire) > 0 {
		n := p.write(fd, raw_data(wire), c.size_t(len(wire)))
		if n < 0 && p.errno() == .EINTR {continue}
		if n <=
		   0 {return client_error("IPC write failed, verify with ls and read before retrying", 1, lost)}
		wire = wire[n:]
	}
	out: [dynamic]byte
	buf: [16384]byte
	for {
		n := p.read(fd, &buf[0], len(buf))
		if n < 0 && p.errno() == .EINTR {continue}
		if n <= 0 {break}
		append(&out, ..buf[:n])
		if out[len(out) - 1] == '\n' {break}
	}
	if len(out) < 3 ||
	   out[len(out) - 1] !=
		   '\n' {return client_error("daemon disconnected, verify with ls and read before retrying", 1, lost)}
	code := int(out[0] - '0')
	payload := string(out[1:len(out) - 1])
	if code != 0 && (obj(decode(payload))["schema_version"].(i64) or_else 0) != 1 {
		return client_error(
			"older Pai daemon, finish its work and restart it",
			1,
			.daemon_incompatible,
		)
	}
	return code, payload
}
