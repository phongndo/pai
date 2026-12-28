#+feature dynamic-literals
package pai

import "core:strings"

// Only expose ACP select values for these two categories. Other selectors
// can affect permissions or contain provider-specific data.
Selector :: struct {
	id, category, current: string,
	values:                [dynamic]string,
}

valid_selection :: proc(s: string) -> bool {
	return len(s) > 0 && len(s) <= 1024 && !strings.contains(s, "\x00")
}

selectors :: proc(res: Obj) -> (options: [dynamic]Selector) {
	for item in arr(res["configOptions"]) {
		o := obj(item)
		id, category := str(o["id"]), str(o["category"])
		if category == "" {category = id}
		if category != "model" && category != "thought_level" {continue}
		if !valid_selection(id) || str(o["type"]) != "select" {continue}
		s := Selector {
			id       = id,
			category = category,
			current  = str(o["currentValue"]),
		}
		if !valid_selection(s.current) {continue}
		for entry in arr(o["options"]) {
			v := obj(entry)
			if value := str(v["value"]); valid_selection(value) {
				append(&s.values, value)
			} else {
				for nested in arr(v["options"]) {
					if inner := str(obj(nested)["value"]);
					   valid_selection(inner) {append(&s.values, inner)}
				}
			}
		}
		append(&options, s)
	}
	return
}

selector :: proc(options: []Selector, category: string) -> (result: Selector) {
	for s in options {
		if s.category != category {continue}
		if result.id != "" {return Selector{}} 	// Ambiguous. Never guess.
		result = s
	}
	return
}

save_settings :: proc(id: string, options: [dynamic]Selector) {
	m := selector(options[:], "model")
	e := selector(options[:], "thought_level")
	encoded := encode(options) if len(options) > 0 else "[]"
	if len(encoded) > 65536 {encoded = "[]"}
	query(
		`insert into settings(id,model,effort,options) values(?,?,?,?)
	       on conflict(id) do update set model=excluded.model, effort=excluded.effort, options=excluded.options`,
		id,
		m.current,
		e.current,
		encoded,
	)
}

// Changing model can replace the effort options. Re-evaluate the full ACP
// response after every selection, and never issue the same request twice.
configure_session :: proc(x: ^Agent, state: Opening, options: [dynamic]Selector) -> bool {
	r := one("select requested_model,requested_effort from settings where id=?", x.sid)
	if r == nil {return true}
	next := state
	keys := [2]string{"requested_model", "requested_effort"}
	for key, i in keys {
		want := r[key]
		if want == "" {continue}
		name := "model" if i == 0 else "thought_level"
		s := selector(options[:], name)
		if s.current == want {continue}
		next.stage = .Model if i == 0 else .Effort
		if state.stage >= next.stage {
			disconnect(x, cat("agent did not confirm ", name, " ", want))
			return false
		}
		for value in s.values {
			if value != want {continue}
			x.state = next
			request(
				x,
				"session/set_config_option",
				Obj{"sessionId" = x.native, "configId" = s.id, "value" = value},
			)
			return false
		}
		disconnect(x, cat("agent did not advertise ", name, " ", want))
		return false
	}
	return true
}
