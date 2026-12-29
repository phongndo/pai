#+feature dynamic-literals
package pai

import "core:strings"

// One ordered table defines both the programmatic surface and how fields
// become literal arguments. The ordinary CLI parser enforces combinations.
// There is deliberately no input for cwd, sender, environment or routing.
Parameter :: struct {
	name: string,
	kind: enum {
		target,
		harness,
		refs,
		argv,
		flag,
		text,
		selector,
		number,
		pair,
		message,
	},
}

command_fields := [?]struct {
	cmd:    string,
	fields: []Parameter,
} {
	{
		"new",
		{
			{"harness", .harness},
			{"name", .text},
			{"group", .text},
			{"report", .flag},
			{"key", .text},
			{"driver", .text},
			{"model", .text},
			{"effort", .text},
			{"parent", .selector},
			{"from", .selector},
			{"fork", .selector},
			{"prompt", .text},
			{"async", .flag},
			{"objective", .text},
			{"decisions", .text},
			{"artifacts", .text},
			{"open", .text},
			{"argv", .argv},
		},
	},
	{
		"send",
		{
			{"id", .target},
			{"key", .text},
			{"message", .message},
			{"notify", .text},
			{"wake", .text},
			{"steer", .text},
			{"resume", .flag},
			{"compact", .flag},
			{"select", .pair},
			{"answer", .pair},
		},
	},
	{
		"wait",
		{
			{"refs", .refs},
			{"group", .text},
			{"brief", .flag},
			{"all", .flag},
			{"ready", .flag},
			{"children", .flag},
			{"project", .flag},
			{"event", .text},
			{"after", .text},
			{"result", .flag},
			{"commands", .flag},
			{"timeout", .number},
		},
	},
	{
		"read",
		{
			{"id", .target},
			{"project", .flag},
			{"grep", .text},
			{"field", .text},
			{"refs", .refs},
			{"brief", .flag},
			{"before", .text},
			{"limit", .number},
			{"events", .flag},
			{"progress", .flag},
			{"queue", .flag},
			{"context", .flag},
			{"capabilities", .flag},
			{"commands", .flag},
			{"config", .flag},
			{"packet", .flag},
			{"objective", .text},
			{"decisions", .text},
			{"artifacts", .text},
			{"open", .text},
		},
	},
	{"stop", {{"id", .target}, {"close", .flag}, {"prune", .number}}},
	{
		"ls",
		{
			{"health", .flag},
			{"summary", .flag},
			{"checkpoint", .flag},
			{"group", .text},
			{"installed", .flag},
			{"harnesses", .flag},
			{"external", .flag},
			{"children", .flag},
			{"siblings", .flag},
			{"id", .target},
		},
	},
}

parameters :: proc(cmd: string) -> []Parameter {
	for spec in command_fields {if spec.cmd == cmd {return spec.fields}}
	return nil
}

bounds :: proc(name: string) -> (int, int) {
	switch name {
	case "prune":
		return 0, max(int)
	case "timeout":
		return 1, 86400
	case "limit":
		return 1, 50
	case "select", "answer":
		return 2, 2
	case "refs":
		return 1, 64
	}
	return 1, 128
}

command_schema :: proc() -> Obj {
	ID_PATTERN :: `^[^/:\s-][^/:\s]*`
	REF_PATTERN :: ID_PATTERN + `(:[1-9][0-9]*)?$`
	present :: proc(k: string) -> Obj {return Obj{"required" = Arr{k}}}
	exclusive :: proc(keys: ..string) -> Obj {
		choices := make(Arr)
		for k in keys {append(&choices, present(k))}
		none := Obj {
			"not" = Obj{"anyOf" = choices},
		}
		append(&choices, none)
		return Obj{"oneOf" = choices}
	}
	commands := make(Arr)
	for spec in command_fields {
		cmd := spec.cmd
		props := Obj {
			"cmd" = Obj{"const" = cmd},
			"tag" = Obj{"type" = "string", "maxLength" = i64(128)},
		}
		for field in spec.fields {
			key := field.name
			lo, hi := bounds(key)
			param := Obj {
				"type"      = "string",
				"minLength" = i64(1),
			}
			switch field.kind {
			case .number:
				param = Obj {
					"type"    = "integer",
					"minimum" = i64(lo),
					"maximum" = i64(hi),
				}
			case .flag:
				param = Obj {
					"const" = true,
				}
			case .argv, .refs, .pair:
				param = Obj {
					"type" = "array",
					"minItems" = i64(lo),
					"maxItems" = i64(hi),
					"items" = Obj{"type" = "string"},
				}
				if field.kind == .refs {param["items"] = Obj {
						"type"    = "string",
						"pattern" = REF_PATTERN,
					}}
			case .target, .selector:
				if key ==
				   "from" {param["pattern"] = ID_PATTERN + `:[1-9][0-9]*$`} else if field.kind == .selector || cmd == "ls" {param["pattern"] = ID_PATTERN + "$"} else {param["pattern"] = REF_PATTERN}
			case .harness:
				param["pattern"] = "^[^-]"
			case .message, .text:
				switch key {
				case "driver":
					param["enum"] = Arr{"native", "acp"}
				case "grep":
					param["maxLength"] = i64(256)
				case "key":
					param["maxLength"] = i64(128)
				case "message", "prompt":
					param["maxLength"] = i64(65536)
				case "field":
					param["enum"] = Arr{"prompt", "result"}
				case "group":
					param["pattern"] = "^[a-zA-Z0-9_.][a-zA-Z0-9_.-]{0,63}$"
				case "name":
					param["pattern"] = "^[a-zA-Z0-9_.-]{1,64}$"
				case "before":
					param["pattern"] = "^[1-9][0-9]*$"
				case "after":
					param["pattern"] = "^(0|[1-9][0-9]*)$"
				}
			}
			props[key] = param
		}
		required := Arr{"cmd"}
		if cmd == "send" || cmd == "stop" {append(&required, "id")}
		rule := Obj {
			"type"                 = "object",
			"properties"           = props,
			"required"             = required,
			"additionalProperties" = false,
		}
		switch cmd {
		case "read":
			rule["oneOf"] = Arr{present("id"), present("refs"), present("project")}
			rule["allOf"] = Arr {
				exclusive(
					"brief",
					"events",
					"progress",
					"queue",
					"context",
					"capabilities",
					"commands",
					"config",
					"packet",
					"grep",
				),
			}
			rule["dependentRequired"] = Obj {
				"project" = Arr{"grep"},
				"before"  = Arr{"grep"},
				"field"   = Arr{"grep"},
				"refs"    = Arr{"progress"},
			}
			rule["if"] = Obj {
				"not" = present("events"),
			}
			rule["then"] = Obj {
				"properties" = Obj{"limit" = Obj{"maximum" = i64(20)}},
			}
		case "new":
			rule["anyOf"] = Arr{present("harness"), present("argv")}
			rule["allOf"] = Arr{exclusive("prompt", "from", "fork")}
			rule["if"] = Obj {
				"anyOf" = Arr{present("async"), present("report")},
			}
			rule["then"] = Obj {
				"anyOf" = Arr{present("prompt"), present("from")},
			}
		case "ls":
			rule["if"] = present("id")
			rule["then"] = Obj {
				"anyOf" = Arr{present("children"), present("siblings")},
			}
			rule["allOf"] = Arr {
				exclusive("checkpoint", "summary", "health", "external", "installed"),
				exclusive("checkpoint", "harnesses"),
				exclusive("group", "health", "external", "installed"),
				exclusive("group", "harnesses"),
				exclusive("summary", "harnesses"),
				exclusive("health", "children", "siblings", "external", "installed"),
				exclusive("health", "children", "siblings", "external", "harnesses"),
			}
		case "stop":
			rule["allOf"] = Arr{exclusive("close", "prune")}
		case "send":
			modes := make(Arr)
			for field in spec.fields[2:] {append(&modes, present(field.name))}
			rule["oneOf"] = modes
			rule["dependentRequired"] = Obj {
				"wake" = Arr{"key"},
			}
		case "wait":
			rule["allOf"] = Arr {
				exclusive("children", "project", "group"),
				exclusive("refs", "group"),
				exclusive("result", "commands", "group", "brief"),
				exclusive("ready", "all", "result", "commands", "event"),
				exclusive("ready", "all", "after"),
				exclusive("ready", "all", "children", "project", "group"),
				exclusive("refs", "project"),
				exclusive("result", "commands", "brief", "after"),
				exclusive("result", "commands", "brief", "project"),
				exclusive("result", "commands", "brief", "event"),
				exclusive("result", "commands", "brief", "children"),
			}
			rule["anyOf"] = Arr {
				present("refs"),
				present("group"),
				present("project"),
				present("children"),
				present("event"),
			}
		}
		append(&commands, rule)
	}
	return Obj {
		"$schema" = "https://json-schema.org/draft/2020-12/schema",
		"$id" = "urn:pai:commands:1",
		"title" = "Pai JSONL commands v1",
		"description" = "One local command per line. Flags use true. Selectors and cursors are strings. CLI combinations, byte limits and session capabilities are checked at execution.",
		"oneOf" = commands,
	}
}

command_args :: proc(o: Obj) -> ([]string, string) {
	cmd := str(o["cmd"])
	fields := parameters(cmd)
	if fields == nil {return nil, "expected new, send, wait, read, stop or ls"}
	if (cmd == "send" || cmd == "stop") && "id" not_in o {return nil, "missing session ID"}
	if cmd == "read" &&
	   (int("project" in o) + int("id" in o) + int("refs" in o) != 1 ||
			   ("refs" in o &&
					   "progress" not_in
						   o)) {return nil, "choose id, refs with progress, or project"}
	if cmd == "ls" &&
	   "id" in o &&
	   "children" not_in o &&
	   "siblings" not_in o {return nil, "unexpected session ID"}
	args := [dynamic]string{cmd}
	count := 1 + int("tag" in o)
	valid :: proc(s: string) -> bool {return !strings.contains(s, "\x00")}
	local_ref :: proc(s: string) -> bool {
		return valid_ref(s) && !strings.has_prefix(s, "-") && strings.index_any(s, "/ \r\t\n") < 0
	}
	for field in fields {
		key := field.name
		v, found := o[key]
		if !found {continue}
		count += 1
		bad := cat("invalid ", key)
		val := str(v)
		if !valid(val) {return nil, bad}
		switch field.kind {
		case .flag:
			if !(v.(bool) or_else false) {return nil, bad}
			append(&args, cat("--", key))
		case .message:
			if val == "" {return nil, bad}
			append(&args, "--", val)
		case .target, .harness:
			if val == "" ||
			   strings.has_prefix(val, "-") ||
			   (field.kind == .target && !local_ref(val)) {return nil, bad}
			append(&args, val)
		case .text, .selector:
			if val == "" || (field.kind == .selector && !local_ref(val)) {return nil, bad}
			append(&args, cat("--", key), val)
		case .number:
			lo, hi := bounds(key)
			n := v.(i64) or_else -1
			if n < i64(lo) || n > i64(hi) {return nil, bad}
			append(&args, cat("--", key), dec(int(n)))
		case .refs, .argv, .pair:
			list := arr(v)
			lo, hi := bounds(key)
			if len(list) < lo || len(list) > hi {return nil, bad}
			if field.kind == .argv {append(&args, "--")}
			if field.kind == .pair {append(&args, cat("--", key))}
			for item in list {
				arg, ok := item.(string)
				if !ok || !valid(arg) || (field.kind == .refs && !local_ref(arg)) {return nil, bad}
				append(&args, arg)
			}
		}
	}
	if count != len(o) {return nil, "unknown field for this command"}
	return args[:], ""
}
