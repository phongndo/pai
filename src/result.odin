#+feature dynamic-literals
package pai

import "core:encoding/json"
import "core:strings"

// The rowid was resolved inside the caller's workspace. Only a committed
// result can span writes. It is immutable until explicit prune.
Result_Cursor :: struct {
	turn, offset, size: int,
	wire:               enum {
		Turn,
		Wait,
		Text,
	},
	code:               byte,
}

// Leave room for ordinary metadata in a 32 KiB output buffer.
RESULT_CHUNK :: 28 * 1024
Result_Block :: [RESULT_CHUNK + 1]byte

// Prune checks its entire bounded batch before the first mutation.
// A final queued chunk no longer depends on the database.
streaming_any :: proc(rows: []Row) -> bool {
	for peer in peers {
		reader := peer.(^Client) or_continue
		w := reader.state.(Writing) or_continue
		cursor := w.pending.(Result_Cursor) or_continue
		for row in rows {
			if num(row["turn"]) == cursor.turn {return true}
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

// Short results use the ordinary serializer. Longer replies snapshot
// metadata once and put the streamed string last in its enclosing object.
reply_result :: proc(c: ^Client, data: Obj, turn: int, code: int, item: Obj = nil) {
	buf: Result_Block = ---
	text, size, ok := result_window(turn, 0, buf[:])
	if !ok {fail(c, "cannot read stored result", 1, .transport_error); return}
	if size <= RESULT_CHUNK {
		row := item if item != nil else data
		row["result"] = text
		reply(c, data, code)
		return
	}

	cursor := Result_Cursor {
		turn = turn,
		size = size,
		code = byte('0' + code),
	}
	c.large = large_buffer(&c.output, 32 * 1024)
	out := strings.Builder {
		buf = c.output,
	}
	if c.shell.enabled && !c.shell.json && code == 0 {
		cursor.wire = .Text
		if item != nil {turn_header(&out, item)}
	} else {
		if !c.shell.enabled {strings.write_byte(&out, cursor.code)}
		payload := data
		payload["schema_version"] = i64(1)
		cursor.wire = .Wait
		if item != nil {
			cursor.wire = .Turn
			delete_key(&payload, "turns")
			open_object(&out, payload, `,"turns":[`)
			payload = item
		}
		open_object(&out, payload, `,"result":"`)
	}
	c.output = out.buf
	begin_write(c)
	queue_result(c, cursor, text)
}

continue_result :: proc(c: ^Client, cursor: Result_Cursor) {
	buf: Result_Block = ---
	text, size, ok := result_window(cursor.turn, cursor.offset, buf[:])
	if !ok || size != cursor.size {
		// A partial reply cannot carry a second status. Omit its terminator
		// so both clients detect a transport failure.
		disconnect(c, "result changed during read", .transport_error)
		return
	}
	queue_result(c, cursor, text)
}

queue_result :: proc(c: ^Client, cursor: Result_Cursor, text: string) {
	// The extra byte distinguishes a new scalar from a continuation byte.
	n := min(len(text), RESULT_CHUNK)
	if n < len(text) {
		for n > 0 && text[n] & 0xc0 == 0x80 {n -= 1}
		if n == 0 {disconnect(c, "invalid stored UTF-8"); return}
	}
	if cursor.wire == .Text {
		append(&c.output, ..transmute([]byte)text[:n])
	} else {
		builder := strings.Builder {
			buf = c.output,
		}
		err := write_json_content(strings.to_writer(&builder), text[:n])
		assert(err == nil)
		c.output = builder.buf
	}
	w := &c.state.(Writing)
	if cursor.offset + n < cursor.size {
		next := cursor
		next.offset += n
		w.pending = next
		return
	}
	w.pending = nil
	switch cursor.wire {
	case .Turn:
		append(&c.output, '"', '}', ']', '}')
	case .Wait:
		append(&c.output, '"', '}')
	case .Text:
	}
	append(&c.output, '\n')
	if c.shell.enabled {shell_trailer(c, cursor.code)}
}
