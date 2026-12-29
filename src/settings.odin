#+feature dynamic-literals
package pai

import "core:strings"

// Only expose ACP select values for these two categories. Other selectors
// can affect permissions or contain provider-specific data.
Selector :: struct {
	id, category, current: string,
	values:                [dynamic]string,
	method:                string,
}

valid_selection :: proc(s: string) -> bool {
	return len(s) > 0 && len(s) <= 1024 && !strings.contains(s, "\x00")
}

selectors :: proc(res: Obj, protocol: int) -> (options: [dynamic]Selector) {
	id_key := "configId" if protocol == 2 else "id"
	ids: map[string]int
	for item in arr(res["configOptions"]) {ids[str(obj(item)[id_key])] += 1}
	modern_model := false
	for item in arr(res["configOptions"]) {
		o := obj(item)
		id, category := str(o[id_key]), str(o["category"])
		if category == "" {category = id}
		switch category {
		case "reasoning_effort", "reasoning-effort", "thinking_level", "thought_level", "effort":
			category = "thought_level"
		case "model":
			modern_model = true
		case:
			continue
		}
		if ids[id] != 1 {continue}
		if !valid_selection(id) || str(o["type"]) != "select" {continue}
		s := Selector {
			id       = id,
			method   = "session/set_config_option",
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
		if len(s.values) > 0 {append(&options, s)}
	}
	if !modern_model && protocol == 1 {
		models := obj(res["models"])
		s := Selector {
			id       = "model",
			category = "model",
			current  = str(models["currentModelId"]),
			method   = "session/set_model",
		}
		for item in arr(models["availableModels"]) {
			if value := str(obj(item)["modelId"]);
			   valid_selection(value) {append(&s.values, value)}
		}
		if valid_selection(s.current) && len(s.values) > 0 {append(&options, s)}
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

// Config updates replace the config list, but v1 legacy models are a
// separate surface. Preserve a legacy model until a modern one appears.
refresh_settings :: proc(x: ^Agent, u: Obj) {
	options := selectors(u, x.protocol)
	if x.protocol == 1 {
		for item in arr(u["configOptions"]) {
			o := obj(item)
			if str(o["category"]) == "model" || str(o["id"]) == "model" {
				save_settings(x.sid, options)
				return
			}
		}
		previous := one("select options from settings where id=?", x.sid)["options"]
		for entry in arr(decode(previous)) {
			o := obj(entry)
			if str(o["method"]) != "session/set_model" {continue}
			s := Selector {
				id       = "model",
				category = "model",
				method   = "session/set_model",
				current  = str(o["current"]),
			}
			for v in arr(o["values"]) {append(&s.values, str(v))}
			append(&options, s)
		}
	}
	save_settings(x.sid, options)
}

// Changing model can replace the effort options. Re-evaluate the full ACP
// response after every selection, and never issue the same request twice.
configure_session :: proc(
	x: ^Agent,
	state: Opening,
	options: [dynamic]Selector,
	res: Obj,
) -> bool {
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
			disconnect(x, cat("agent did not confirm ", name, " ", want), .config_unconfirmed)
			return false
		}
		for value in s.values {
			if value != want {continue}
			params := Obj {
				"sessionId" = x.native,
				"configId"  = s.id,
				"value"     = value,
			}
			if x.protocol == 2 {params["type"] = "select"}
			if s.method == "session/set_model" {
				// The legacy success response is empty. Retain its advertised
				// options only through the ordered configuration exchange.
				snapshot := encode(
					Obj{"models" = res["models"], "configOptions" = res["configOptions"]},
				)
				if len(snapshot) >
				   262144 {disconnect(x, "legacy options exceed 256 KiB", .resource_limit); return false}
				next.snapshot = keep(snapshot)
				params = Obj {
					"sessionId" = x.native,
					"modelId"   = value,
				}
			}
			x.state = next
			request(x, s.method, params)
			return false
		}
		disconnect(
			x,
			cat("agent did not advertise ", name, " ", want),
			.model_unsupported if i == 0 else .effort_unsupported,
		)
		return false
	}
	return true
}

connected :: proc(s: Row) -> bool {
	switch s["status"] {
	case "idle", "running", "permission", "question", "cancelling":
		return true
	}
	return false
}

discovery :: proc(s: Row) -> string {
	if !connected(s) {return "unknown"}
	if s["commands"] == "" {return "pending"}
	return "unsupported" if s["commands"] == "[]" else "supported"
}

command_list :: proc(s: Row) -> Obj {
	return Obj {
		"id" = s["id"],
		"status" = s["status"],
		"availability" = discovery(s),
		"commands" = decode(s["commands"] if connected(s) && s["commands"] != "" else "[]"),
	}
}

// Report what Pai can actually route. A known resume method is never a
// guarantee that the native agent retained this specific conversation.
// A load method is a protocol capability, not proof the provider saved
// an empty or interrupted session. Only wake after a clean checkpoint.
can_wake :: proc(s: Row) -> bool {
	if s["status"] != "offline" || s["can_load"] != "1" || closing(s["id"]) {return false}
	reason := s["error"] if "error" in s else s["reason"]
	if reason != "released" && reason != "idle release" {return false}
	last := one("select status from turns where id=? order by turn desc limit 1", s["id"])
	return(
		last["status"] == "done" &&
		one("select turn from turns where id=? and status='queued' limit 1", s["id"]) == nil \
	)
}

capabilities :: proc(s: Row) -> Obj {
	live := connected(s)
	protocol := num(s["protocol"])
	_, sample := last_context(s["id"])
	resume, cancel, model, effort := "unknown", "unknown", "unknown", "unknown"
	if s["native"] != "" {resume = "supported" if s["can_load"] == "1" else "unsupported"}
	if live {
		cancel = "supported"
		model, effort = "unsupported", "unsupported"
		if s["model"] != "" {model = "supported"}
		if s["effort"] != "" {effort = "supported"}
		if s["driver"] != "acp" && (model == "unsupported" || effort == "unsupported") {
			for item in arr(decode(one("select options from settings where id=?", s["id"])["options"])) {
				o := obj(item)
				if len(arr(o["values"])) == 0 {continue}
				switch str(o["category"]) {
				case "thought_level":
					effort = "supported"
				case "model":
					model = "supported"
				}
			}
		}
	}
	return Obj {
		"id" = s["id"],
		"status" = s["status"],
		"live" = live,
		"driver" = s["driver"],
		"protocol" = i64(protocol) if s["driver"] == "acp" else nil,
		"resume" = resume,
		"wake" = "live" if live else "eligible" if can_wake(s) else "unavailable",
		"cancel" = cancel,
		"commands" = discovery(s),
		"model" = s["model"],
		"effort" = s["effort"],
		"model_selection" = model,
		"effort_selection" = effort,
		"permissions" = "native_policy" if s["driver"] == "pi" else "operator_once",
		"usage_events" = "unsupported" if s["driver"] == "acp" else "supported",
		"fork" = "supported" if s["driver"] == "codex" && resume == "supported" else "unsupported",
		"steer" = "supported" if live && s["driver"] == "codex" else "unsupported",
		"compact" = "supported" if live && (s["driver"] == "codex" || s["driver"] == "pi") else "unsupported",
		"context_usage" = "reported" if (sample["window"].(i64) or_else 0) > 0 else "unknown",
		"question_mode" = "single_choice" if live && s["driver"] != "acp" else "unsupported",
	}
}
