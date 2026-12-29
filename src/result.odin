#+feature dynamic-literals
package pai

import "core:encoding/json"
import "core:slice"
import "core:strings"

// The workspace-scoped query resolves globally unique turn rowids.
// A part owns just the encoded header and a range in an immutable body.
// A queued or running turn has an empty snapshot even if it finishes later.
Result_Part :: struct {
	turn, size: int,
	clipped:    bool,
	header:     string,
}

Result_Cursor :: struct {
	remaining: []Result_Part,
	offset:    int,
	wire:      enum {
		Turns,
		Wait,
		Text,
	},
	code:      byte,
}

HISTORY_BYTES :: 64 * 1024
RESULT_CHUNK :: 28 * 1024
Result_Block :: [RESULT_CHUNK + 1]byte

// Opening a SQLite blob at a later offset walks its overflow pages
// from the beginning. Read several windows per walk, but keep the
// socket writes the same size and never hold the blob across poll.
Read_Ahead :: struct {
	turn, start, end: int,
	data:             [4 * RESULT_CHUNK + 1]byte,
}

// Client arenas own these buffers. Limit all readers together to 1 MiB.
// Excess readers use the ordinary stack window and never have to wait.
AHEAD_LIMIT :: (1024 * 1024) / size_of(Read_Ahead)
ahead_readers: int

try_read_ahead :: proc(c: ^Client) {
	if c.ahead != nil || ahead_readers >= AHEAD_LIMIT {return}
	// Only an owned buffer consumes a slot. On failure the caller uses scratch.
	a, err := new(Read_Ahead, c.output.allocator)
	if err != nil || a == nil {return}
	c.ahead = a
	ahead_readers += 1
}

// Prune checks its entire bounded batch before the first mutation.
// A final queued chunk no longer depends on the database.
streaming_any :: proc(rows: []Row) -> bool {
	for peer in peers {
		reader := peer.(^Client) or_continue
		w := reader.state.(Writing) or_continue
		cursor := w.pending.(Result_Cursor) or_continue
		for row in rows {
			turn := num(row["turn"])
			for part in cursor.remaining {
				if part.size > 0 && part.turn == turn {return true}
			}
		}
	}
	return false
}

// Encode a nonempty metadata object with the usual JSON serializer and
// keep it open for one trailing field. Only constants supply field names.
open_object :: proc(out: ^strings.Builder, fields: Obj, tail: string) {
	assert(len(fields) > 0)
	err := json.marshal_to_builder(out, fields)
	assert(err == nil)
	pop(&out.buf)
	strings.write_string(out, tail)
}

// Inspect an entire page in one shared block. Once full, additional
// windows only measure their rows. Small pages use the normal serializer.
reply_turns :: proc(c: ^Client, session_row: Row, rows: []Row, recent: bool) {
	buf: Result_Block = ---
	parts := make([]Result_Part, len(rows))
	items := make(Arr, 0, len(rows))
	used := 0
	for &t, i in rows {
		turn := num(t["turn"])
		delete_key(&t, "turn")
		text, size, ok := result_window(turn, 0, buf[used:])
		if !ok {fail(c, "cannot read stored result", 1, .transport_error); return}
		used += len(text)
		short_prompt := recent && len(t["prompt"]) > 12288
		short_result := recent && size > HISTORY_BYTES
		if short_prompt {t["prompt"] = clip(t["prompt"], 12288)}
		parts[i] = {
			turn    = turn,
			size    = size,
			clipped = short_result,
		}
		item := public_row(t)
		item["pruned"] = t["pruned"] != ""
		item["truncated"] = short_prompt || short_result
		item["prompt_truncated"] = short_prompt
		item["result_truncated"] = short_result
		if used <= RESULT_CHUNK {item["result"] = text}
		append(&items, item)
	}
	data := public_row(session_row)
	delete_key(&data, "commands")
	delete_key(&data, "protocol")
	if used <= RESULT_CHUNK {
		data["turns"] = items
		reply(c, data)
		return
	}
	first := string(buf[:min(parts[0].size, len(buf))])
	stream_results(c, data, 0, parts, first, items)
}

reply_result :: proc(c: ^Client, data: Obj, turn: int, code: int) {
	buf: Result_Block = ---
	text, size, ok := result_window(turn, 0, buf[:])
	if !ok {fail(c, "cannot read stored result", 1, .transport_error); return}
	if size <= RESULT_CHUNK {
		fields := data
		fields["result"] = text
		reply(c, fields, code)
		return
	}
	stream_results(c, data, code, []Result_Part{{turn = turn, size = size}}, text, nil)
}

// Freeze the headers once. Only the current output window and the headers
// of later rows need to outlive this dispatch. Both belong to the client.
stream_results :: proc(
	c: ^Client,
	data: Obj,
	code: int,
	parts: []Result_Part,
	first: string,
	items: Arr,
) {
	c.large = large_buffer(&c.output, 0)
	alloc := c.output.allocator
	cursor := Result_Cursor {
		remaining = slice.clone(parts, alloc),
		code      = byte('0' + code),
	}
	out: strings.Builder
	longest := 0
	if c.shell.enabled && !c.shell.json && code == 0 {
		cursor.wire = .Text
	} else {
		if !c.shell.enabled {strings.write_byte(&out, cursor.code)}
		payload := data
		payload["schema_version"] = i64(1)
		if len(items) == 0 {
			cursor.wire = .Wait
			open_object(&out, payload, `,"result":"`)
		} else {
			cursor.wire = .Turns
			open_object(&out, payload, `,"turns":[`)
		}
	}
	for value, i in items {
		item := obj(value)
		header: strings.Builder
		if cursor.wire == .Text {
			turn_header(&header, item)
		} else {
			if i > 0 {strings.write_byte(&header, ',')}
			delete_key(&item, "result")
			open_object(&header, item, `,"result":"`)
		}
		if i == 0 {
			strings.write_string(&out, strings.to_string(header))
		} else {
			encoded := strings.to_string(header)
			longest = max(longest, len(encoded))
			cursor.remaining[i].header = strings.clone(encoded, alloc)
		}
	}
	// A JSON control byte can expand to six bytes. Reserve address space
	// once, after the headers, and touch only pages actually written.
	first_header := strings.to_string(out)
	reserve(&c.output, max(longest, len(first_header)) + 6 * RESULT_CHUNK + 16)
	append(&c.output, ..transmute([]byte)first_header)
	begin_write(c)
	queue_result(c, cursor, first)
}

continue_result :: proc(c: ^Client, cursor: Result_Cursor) {
	part := cursor.remaining[0]
	if cursor.offset == 0 {append(&c.output, ..transmute([]byte)part.header)}
	if part.size == 0 {queue_result(c, cursor, ""); return}
	buf: Result_Block = ---
	text, ok := refill_result(c, part, cursor.offset, buf[:])
	if !ok {
		// Never append a second status to a partial reply. A missing
		// terminator tells both clients that the transfer failed.
		disconnect(c, "result changed during read", .transport_error)
		return
	}
	queue_result(c, cursor, text)
}

// Return borrowed bytes from the client arena or the caller's stack.
// A cache hit must include the lookahead byte at the next UTF-8 boundary.
refill_result :: proc(
	c: ^Client,
	part: Result_Part,
	offset: int,
	scratch: []byte,
) -> (
	string,
	bool,
) {
	left := part.size - offset
	if !part.clipped && left > HISTORY_BYTES {try_read_ahead(c)}
	window := scratch
	if a := c.ahead; a != nil {
		if a.turn == part.turn && offset >= a.start && offset + min(len(scratch), left) <= a.end {
			return string(a.data[offset - a.start:a.end - a.start]), true
		}
		window = a.data[:]
	}
	text, size, ok := result_window(part.turn, offset, window)
	if !ok || size != part.size {return "", false}
	if a := c.ahead; a != nil {
		a.turn, a.start, a.end = part.turn, offset, offset + len(text)
	}
	return text, true
}

queue_result :: proc(c: ^Client, cursor: Result_Cursor, text: string) {
	part := cursor.remaining[0]
	end := HISTORY_BYTES if part.clipped else part.size
	take := min(end - cursor.offset, RESULT_CHUNK)
	n := take
	// One byte of lookahead keeps scalars intact at either boundary.
	if n < len(text) {
		for n > 0 && text[n] & 0xc0 == 0x80 {n -= 1}
		if n == 0 && take == RESULT_CHUNK {disconnect(c, "invalid stored UTF-8"); return}
	}
	last := cursor.offset + take == end
	body := text[:n]
	if last && part.clipped {body = cat(body, "…")}
	if cursor.wire == .Text {
		append(&c.output, ..transmute([]byte)body)
	} else {
		builder := strings.Builder {
			buf = c.output,
		}
		cache: JSON_Escapes
		err := write_json_content(strings.to_writer(&builder), body, &cache)
		assert(err == nil)
		c.output = builder.buf
	}
	w := &c.state.(Writing)
	next := cursor
	if !last {
		next.offset += n
		w.pending = next
		return
	}
	if cursor.wire == .Text {append(&c.output, '\n')} else {append(&c.output, '"', '}')}
	if len(cursor.remaining) > 1 {
		next.remaining = cursor.remaining[1:]
		next.offset = 0
		w.pending = next
		return
	}
	w.pending = nil
	if cursor.wire == .Turns {append(&c.output, ']', '}')}
	if cursor.wire != .Text {append(&c.output, '\n')}
	if c.shell.enabled {shell_trailer(c, cursor.code)}
}
