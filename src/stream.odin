#+feature dynamic-literals
package pai

import "core:c"
import "core:encoding/json"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import p "core:sys/posix"
import "core:unicode/utf8"

stream_schema :: proc() -> Obj {
	return Obj {
		"$schema" = "https://json-schema.org/draft/2020-12/schema",
		"$id" = "urn:pai:jsonl:1",
		"title" = "Pai JSONL reply v1",
		"type" = "object",
		"required" = Arr{"schema_version", "tag", "exit_code", "response"},
		"properties" = Obj {
			"schema_version" = Obj{"const" = i64(1)},
			"tag" = Obj{"type" = "string"},
			"exit_code" = Obj{"type" = "integer", "minimum" = i64(0), "maximum" = i64(6)},
			"response" = decode(#load("response.schema.json", string)),
		},
	}
}

stream_request :: proc(line, cwd, sender: string, tag: ^string) -> (int, string) {
	o: Obj
	if !utf8.valid_string(line) || json.unmarshal_string(line, &o, .JSON) != nil || o == nil {
		return client_error("expected a single JSON object")
	}
	if v, found := o["tag"]; found {
		label, ok := v.(string)
		if !ok ||
		   len(label) > 128 ||
		   strings.contains(label, "\x00") {return client_error("invalid tag")}
		tag^ = label
	}
	// json.Value narrows integer tokens to i64, even with wrap checking
	// on typed fields. Never let a huge retention count become prune 0.
	parser := json.make_parser(line, .JSON, true)
	for parser.curr_token.kind != .EOF {
		token := parser.curr_token
		if token.kind == .Invalid ||
		   (token.kind == .Integer && token.text != "0" && !valid_turn(token.text)) {
			return client_error("expected a nonnegative 64-bit integer")
		}
		json.advance_token(&parser)
	}
	args, issue := command_args(o)
	if issue != "" {return client_error(issue)}
	r, why, ok := parse(args, cwd, sender, &machine, true, true)
	if !ok {return client_error(why)}
	// Preserve the caller's array contract even for the last member of a batch.
	if r.cmd == "read" && "refs" in o {r.batch = "--progress"}
	// A checkout can be renamed or replaced while stdin is open. Do not
	// address the replacement using the previous directory's identity.
	here, there: p.stat_t
	if p.stat(".", &here) != .OK ||
	   p.lstat(cs(cwd), &there) != .OK ||
	   here.st_dev != there.st_dev ||
	   here.st_ino != there.st_ino {
		return client_error("workspace changed, reopen the stream", 1, .workspace_unavailable)
	}
	return invoke(r)
}

// The next operation starts only once the previous receipt has been
// written. A broken downstream pipe must not launch the rest of a batch.
write_stream :: proc(text: string) {
	s := text
	for len(s) > 0 {
		n := p.write(1, raw_data(s), c.size_t(len(s)))
		if n < 0 && p.errno() == .EINTR {continue}
		if n <= 0 {os.exit(1)}
		s = s[n:]
	}
}

stream_commands :: proc(cwd, sender: string) {
	state_dir()
	// The client may outlive several daemons. It has no children to
	// wait for. start restores the default disposition for the daemon.
	p.signal(.SIGCHLD, auto_cast p.SIG_IGN)
	workspace := p.open(".", {.DIRECTORY})
	if workspace < 0 {die("workspace unavailable", 1, .workspace_unavailable)}
	defer p.close(workspace)
	scratch := virtual.Arena {
		flags = {.Single_Thread},
	}
	if virtual.arena_init_growing(&scratch, 128 * 1024) != nil {die("cannot initialize stream", 1)}
	defer virtual.arena_destroy(&scratch)
	context.temp_allocator = virtual.arena_allocator(&scratch)
	context.allocator = context.temp_allocator
	line: [dynamic]byte
	chunk: [16384]byte
	for {
		n := p.read(0, &chunk[0], len(chunk))
		if n < 0 && p.errno() == .EINTR {continue}
		if n < 0 {os.exit(1)}
		if n == 0 && len(line) == 0 {return}
		// EOF with a partial record is never consent to dispatch it.
		if n == 0 {chunk[0] = '\n'}
		for b in chunk[:max(1, int(n))] {
			if b != '\n' {
				if len(line) <= SHELL_LIMIT {append(&line, b)}
				continue
			}
			tag, payload := "", ""
			code := 0
			if n == 0 || len(line) > SHELL_LIMIT {
				code, payload = client_error(
					"expected a newline-terminated record of at most 256 KiB",
				)
			} else {
				code, payload = stream_request(string(line[:]), cwd, sender, &tag)
			}
			write_stream(
				cat(
					`{"schema_version":1,"tag":`,
					encode(tag),
					`,"exit_code":`,
					dec(code),
					`,"response":`,
				),
			)
			write_stream(payload)
			write_stream("}\n")
			if n == 0 {return}
			if p.fchdir(workspace) != .OK {os.exit(1)}
			line = nil
			free_all(context.temp_allocator)
		}
	}
}
