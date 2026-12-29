#+feature dynamic-literals
package pai

import "core:strings"
import "core:unicode/utf8"

// Shell builtins can send literal arguments over one local connection.
// Only the command name needs to outlive the request when wait blocks.
Shell_Request :: struct {
	enabled, json: bool,
	cmd:           string,
}

SHELL_LIMIT :: 256 * 1024

shell_request :: proc(c: ^Client) {
	c.shell.enabled = true
	frame := string(c.input[:])
	end := strings.index_byte(frame, '\n')
	if end < 0 && len(frame) < 12 {return}
	if end < 4 || end > 10 || !strings.has_prefix(frame, "P5 ") {
		fail(c, "invalid shell header", 2)
		return
	}
	size := num(frame[3:end])
	body := frame[end + 1:]
	if size <= 0 || size > SHELL_LIMIT || len(body) > size {
		fail(c, "invalid shell frame length", 2)
		return
	}
	if len(body) < size {return}
	defer discard_input(&c.io)
	if !utf8.valid_string(body) || strings.count(body, "\x00") > 144 {
		fail(c, "invalid shell arguments", 2)
		return
	}
	fields := strings.split(body, "\x00")
	if len(fields) < 3 || !strings.has_prefix(fields[0], "/") {
		fail(c, "missing directory or command", 2)
		return
	}
	args := fields[2:]
	if args[0] == "--json" {c.shell.json = true; args = args[1:]}
	if len(args) == 0 {fail(c, "missing command", 2); return}
	if args[0] == "--version" {
		c.shell.json = true
		reply(c, Obj{"version" = VERSION})
		return
	}
	r, why, ok := parse(args, fields[0], fields[1], &c.shell.json, false)
	if !ok {fail(c, why, 2); return}
	if r.cmd == "ls" && r.mode != "" && r.mode != "--health" {
		fail(c, "harness discovery requires the executable", 2)
		return
	}
	if !c.shell.json {c.shell.cmd = keep(r.cmd)}
	handle(c, r)
}

// A final NUL, status and stream distinguish success from a truncated
// response, even for multiline or empty output. Never replay a lost send.
shell_reply :: proc(c: ^Client, data: Obj, code: int) {
	if c.shell.json {
		write_line(&c.io, encode(data))
	} else {
		msg := render(c.shell.cmd, data, code)
		append(&c.output, ..transmute([]byte)msg)
	}
	shell_trailer(c, byte('0' + code))
}

shell_trailer :: proc(c: ^Client, code: byte) {
	stream := byte('o') if c.shell.json || code == '0' else byte('e')
	append(&c.output, 0, code, stream)
}
