#+feature dynamic-literals
package pai

import "core:encoding/json"
import "core:strings"

// Work on spans of an already validated JSON document. Re-encoding
// settings could round numbers, reorder unrelated keys or change escapes.
Member :: struct {
	key:               string,
	start, value, end: int,
}
members :: proc(doc: string) -> [dynamic]Member {
	result: [dynamic]Member
	parser := json.make_parser(doc, .JSON, true)
	object := parser.curr_token.kind == .Open_Brace
	json.advance_token(&parser)
	for parser.curr_token.kind != .Close_Brace && parser.curr_token.kind != .Close_Bracket {
		m := Member {
			start = parser.curr_token.offset,
		}
		if object {
			m.key = str(decode(parser.curr_token.text))
			json.advance_token(&parser)
			json.advance_token(&parser)
		}
		m.value = parser.curr_token.offset
		_, err := json.parse_value(&parser)
		if err != nil {return nil}
		m.end = m.value + len(strings.trim_right_space(doc[m.value:parser.curr_token.offset]))
		append(&result, m)
		if parser.curr_token.kind != .Comma {break}
		json.advance_token(&parser)
	}
	return result
}

field :: proc(doc, key: string) -> string {
	for m in members(doc) {if m.key == key {return doc[m.value:m.end]}}
	return ""
}

// Insert at the end, replace the value alone or remove a single member.
edit_member :: proc(doc, key, value: string, index := -1) -> string {
	items := members(doc)
	for m, i in items {
		if (index < 0 && m.key != key) || (index >= 0 && i != index) {continue}
		if value != "" {return cat(doc[:m.value], value, doc[m.end:])}
		start, end := m.start, m.end
		if i > 0 {start = items[i - 1].end} else if len(items) > 1 {end = items[1].start}
		return cat(doc[:start], doc[end:])
	}
	if value == "" {return doc}
	at := len(strings.trim_right_space(doc)) - 1
	if len(items) > 0 {at = items[len(items) - 1].end}
	return cat(
		doc[:at],
		"," if len(items) > 0 else "",
		cat(encode(key), ":") if key != "" else "",
		value,
		doc[at:],
	)
}

BRIDGE_CMD :: "pai hook ingest "
bridge_entry :: proc(name, kind: string, flags: int, legacy := false) -> string {
	// Track which empty containers Pai created, so uninstall preserves
	// even a pre-existing empty settings file, object or event array.
	command := encode(cat(BRIDGE_CMD, name, " ", kind, " v1-", dec(flags)))
	if name == "copilot" {return cat(`{"type":"command","timeoutSec":4,"bash":`, command, "}")}
	// Codex caps SessionEnd at three seconds and warns on every load.
	timeout := "3" if name == "codex" && kind == "SessionEnd" && !legacy else "4"
	entry := cat(`{"type":"command","timeout":`, timeout, `,"command":`, command, "}")
	if name == "agy" {return entry}
	return cat(`{"hooks":[`, entry, "]}")
}

// Only remove our complete entry. Extra keys, commands, matchers or
// locally edited timeouts are a conflict, even when the marker survived.
same_entry :: proc(a, b: Val) -> bool {
	#partial switch v in a {
	case Obj:
		other, ok := b.(Obj)
		if !ok || len(other) != len(v) {return false}
		for k, item in v {if !(k in other) || !same_entry(item, other[k]) {return false}}
		return true
	case Arr:
		other, ok := b.(Arr)
		if !ok || len(other) != len(v) {return false}
		for item, i in v {if !same_entry(item, other[i]) {return false}}
		return true
	case string:
		return v == str(b)
	case i64:
		return v == (b.(i64) or_else -1)
	case:
		return false
	}
}

bridge_json :: proc(name, original: string, remove: bool) -> (string, bool) {
	doc := original
	if doc == "" {doc = `{"version":1}` if name == "copilot" else "{}"}
	root, valid := decode(doc).(Obj)
	if !valid || (name == "copilot" && (root["version"].(i64) or_else 0) != 1) {return "", false}
	container := "pai-v1" if name == "agy" else "hooks"
	group := field(doc, container)
	flags := 1 if original == "" else 0
	if group == "" {
		if remove {return original, true}
		flags |= 2
		group = "{}"
	}
	if _, ok := decode(group).(Obj); !ok {return "", false}
	changed := false
	for kind in bridge_events(name) {
		list := field(group, kind)
		mask := flags
		if list == "" {
			if remove {continue}
			list = "[]"; mask |= 4
		}
		items, ok := decode(list).(Arr)
		if !ok {return "", false}
		match := -1
		upgrade := false
		for entry, i in items {
			if !strings.contains(encode(entry), BRIDGE_CMD) {continue}
			if match != -1 {return "", false}
			for j in 0 ..< 8 {
				if same_entry(decode(bridge_entry(name, kind, j)), entry) {
					mask = j; match = i; break
				}
				// Adopt only the exact old Pai entry, including its ownership
				// flags. Preserve user-edited commands and other timeouts.
				if name == "codex" &&
				   kind == "SessionEnd" &&
				   same_entry(decode(bridge_entry(name, kind, j, true)), entry) {
					mask = j; match = i; upgrade = true; break
				}
			}
			if match < 0 {return "", false}
		}
		if remove {
			if match < 0 {continue}
			flags |= mask & 3
			list = edit_member(list, "", "", match)
			if len(items) == 1 && mask & 4 != 0 {list = ""}
		} else {
			if match >= 0 && !upgrade {continue}
			list = edit_member(
				list,
				"",
				bridge_entry(name, kind, mask),
				match if upgrade else len(items),
			)
		}
		changed = true
		group = edit_member(group, kind, list)
	}
	if !changed {return original, true}
	if remove && len(members(group)) == 0 && flags & 2 != 0 {group = ""}
	doc = edit_member(doc, container, group)
	updated, ok := decode(doc).(Obj)
	if !ok {return "", false}
	if remove &&
	   flags & 1 != 0 &&
	   (len(updated) == 0 || name == "copilot" && len(updated) == 1) {return "", true}
	return doc, true
}
