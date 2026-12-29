#+feature dynamic-literals
package pai

import "core:strings"


// A packet is a bounded snapshot of one chosen exchange. Source references
// remain useful when a recipient needs to retrieve an omitted detail.
packet :: proc(r: Request, ref: string) -> Obj {
	id, turn := ref_parts(ref)
	if session(id, r.cwd) == nil {return nil}
	// Read one lookahead byte to distinguish an exact fit from truncation.
	t := one(
		`select id||':'||turn ref,substr(cast(prompt as blob),1,1025) prompt
		from turns where id=? and turn=? and kind='prompt' and pruned='' and status='done'`,
		id,
		turn,
	)
	if t == nil {return nil}
	result, size, ok := result_window(num(turn), 0, make([]byte, 4097))
	if !ok {return nil}
	p := Obj {
		"schema_version" = i64(1),
		"source"         = t["ref"],
		"workspace"      = r.cwd,
		"objective"      = r.objective,
		"decisions"      = r.decisions,
		"artifacts"      = r.artifacts,
		"open"           = r.open,
		"request"        = clip(t["prompt"], 1024),
		"result"         = clip(result, 4096),
		"truncated"      = len(t["prompt"]) > 1024 || size > 4096,
	}
	if len(encode(p)) > 12288 {return nil}
	return p
}

prompt_error :: proc(r: Request) -> string {
	if r.report &&
	   (r.sender == "" ||
			   r.message == "" &&
				   r.source ==
					   "") {return "--report requires a managed sender and --prompt or --from"}
	if r.mode != "" && r.mode != "--async" {return "invalid launch mode"}
	if r.mode == "--async" &&
	   r.message == "" &&
	   r.source == "" {return "--async requires --prompt or --from"}
	if r.message == "" {return ""}
	if !valid_message(r.message) ||
	   r.source != "" ||
	   r.fork_id != "" {return "invalid prompt or conflicting --from or --fork"}
	if command_name(r.message) != "" {return "discover slash commands before using send"}
	return ""
}

read_error :: proc(r: Request) -> string {
	if len(r.args) > 0 &&
	   (r.mode != "--progress" ||
			   len(r.args) > 63) {return "use --progress with at most 64 targets"}
	if r.field != "" &&
	   (r.mode != "--grep" ||
			   r.field != "prompt" &&
				   r.field != "result") {return "--field prompt|result requires --grep"}
	if r.limit < 1 ||
	   r.limit >
		   (50 if r.mode == "--events" else 20) {return "limit must be 1..20, or 1..50 for events"}
	if r.mode == "--grep" {
		if (r.turn != "" && (r.after != "" || r.id == "")) ||
		   !valid_message(r.message) ||
		   len(r.message) >
			   256 {return "--grep needs a session or --project and 1..256 bytes of literal text"}
		if r.after != "" && !valid_turn(r.after) {return "invalid --before cursor"}
		if (r.scope == "--project") != (r.id == "") ||
		   (r.scope != "" && r.scope != "--project") {return "choose one search scope"}
	} else if r.scope != "" || r.after != "" {return "--project and --before require --grep"}
	return ""
}

read_session :: proc(c: ^Client, r: Request, s: Row) {
	if r.turn != "" && one("select turn from turns where id=? and turn=?", r.id, r.turn) == nil {
		fail(c, "unknown turn", 3, .turn_not_found); return
	}
	switch r.mode {
	case "--context":
		if r.turn != "" {fail(c, "--context takes a session ID", 2); return}
		report, sample := last_context(r.id)
		reply(
			c,
			Obj {
				"id" = r.id,
				"context" = context_view(sample),
				"session_cost" = sample["cost"],
				"turn" = report["turn"],
				"seq" = report["seq"],
				"at" = report["at"],
			},
		)
	case "--queue":
		if r.turn != "" {fail(c, "--queue takes a session ID", 2); return}
		refs := make(Arr)
		for row in query("select id||':'||turn ref from turns where id=? and status='queued' order by turn limit 256", r.id) {append(&refs, row["ref"])}
		reply(
			c,
			Obj {
				"id" = r.id,
				"active_ref" = s["active_ref"],
				"queued" = s["queued"],
				"refs" = refs,
				"truncated" = num(s["queued"]) > len(refs),
			},
		)
	case "--capabilities":
		reply(c, capabilities(s))
	case "--config":
		options := one("select options from settings where id=?", r.id)["options"]
		reply(
			c,
			Obj {
				"id" = r.id,
				"status" = s["status"],
				"model" = s["model"],
				"effort" = s["effort"],
				"options" = decode(options if options != "" else "[]"),
			},
		)
	case "--commands":
		reply(c, command_list(s))
	case "--events":
		reply(c, history(r.id, r.turn, r.limit))
	case "--brief":
		t := r.turn
		if t == "" {t = one("select max(turn) t from turns where id=?", r.id)["t"]}
		if t == "" {fail(c, "unknown turn", 3, .turn_not_found); return}
		send_brief(c, r.id, t, 0)
	case "--progress":
		if len(r.args) > 0 || r.batch == "--progress" {batch_progress(c, r, s); return}
		reply(c, progress(r, s))
	case "--grep":
		search_history(c, r)
	case "--packet":
		p := packet(r, cat(r.id, ":", r.turn))
		if p == nil {
			fail(c, "packet requires a completed turn and at most 12 KiB")
			return
		}
		reply(c, p)
	case:
		rows: [dynamic]Row
		if r.turn != "" {
			rows = query(
				`select turn,id||':'||turn ref,sender,status,reason,failure,pruned,kind,prompt
				from turns where id=? and turn=?`,
				r.id,
				r.turn,
			)
		} else {
			rows = query(
				`select turn,id||':'||turn ref,sender,status,reason,failure,pruned,kind,
				substr(cast(prompt as blob),1,12289) prompt
				from turns where id=? order by turn desc limit ?`,
				r.id,
				dec(r.limit),
			)
		}
		if r.turn != "" && len(rows) == 0 {
			fail(c, "unknown turn", 3, .turn_not_found)
			return
		}
		reply_turns(c, s, rows[:], r.turn == "")
	}
}

wait_for_start :: proc(c: ^Client, id: string, ref := "") {
	c.state = Starting{keep(id), keep(ref)}
}

wake :: proc(c: ^Client, immediate := false) {
	switch state in c.state {
	case Starting:
		if !immediate && !dirty[state.sid] {return}
		s := one(
			"select id,name,group_label,objective,parent,native,driver,fork_id,status,error reason,failure,can_load,model,effort from visible left join settings using(id) where id=?",
			state.sid,
		)
		if s["status"] == "starting" {return}
		s["ref"] = state.ref
		if s["status"] == "failed" ||
		   (s["reason"] != "" && s["reason"] != "released" && !immediate) {
			reply(c, public_row(s), 1)
			return
		}
		reply(c, public_row(s))
		return
	case Observing:
		if !immediate && state.scope == "" && !dirty[state.sid] {return}
		poll_feed(c, state)
	case Discovering:
		if !immediate && !dirty[state.sid] {return}
		s := one("select id,status,commands from visible where id=?", state.sid)
		if !connected(s) {
			fail(c, "command discovery unavailable", 1, .session_offline)
		} else if s["commands"] != "" {
			reply(c, command_list(s))
		}
	case Waiting:
		if state.batch {collect_ready(c, state, immediate); return}
		for ref in state.refs {
			id, turn := ref_parts(ref)
			if !immediate && !dirty[id] {continue}
			t := one(
				"select status,reason,failure,pruned from turns where id=? and turn=?",
				id,
				turn,
			)
			status := t["status"]
			if status != "running" && status != "queued" && status != "cancelling" {
				if state.result &&
				   t["pruned"] != "" {fail(c, "turn body pruned", 3, .history_pruned); return}
				delete_key(&t, "pruned")
				t["ref"] = ref
				code := 0 if status == "done" else 5
				if state.brief {send_brief(c, id, turn, code)} else if state.result {
					reply_result(c, public_row(t), num(turn), code)
				} else {
					reply(c, public_row(t), code)
				}
				return
			}
			if wait_blocker(c, state, ref) {return}

		}
	case Reading, Releasing, Writing, nil:
	}
}

wait_blocker :: proc(c: ^Client, state: Waiting, ref: string) -> bool {
	id, turn := ref_parts(ref)
	worker := agent(id)
	if worker == nil {
		reply(
			c,
			Obj {
				"ref" = ref,
				"error" = problem(
					.session_offline,
					"offline with queued work, review history before send ID --resume",
				),
			},
			5,
		)
		return true
	}
	// An earlier permission on this mailbox can block the requested turn.
	if pending := one("select * from pending where id=? order by ticket limit 1", id);
	   pending != nil {
		request := decode(pending["params"])
		blocker := Obj {
			"id"     = id,
			"status" = pending["kind"],
			"ticket" = pending["ticket"],
			"ref"    = cat(id, ":", pending["turn"]),
		}
		// A queued follow-up may depend on an earlier blocked turn.
		// Preserve the caller's exact target for wait-any bookkeeping.
		if pending["turn"] != turn {blocker["requested_ref"] = ref}
		if pending["kind"] == "question" {
			if state.operator {blocker["questions"] = question_list(worker.driver, obj(request))}
		} else {blocker["permission"] = permission_info(obj(request))}
		if state.operator {blocker["request"] = request}
		reply(c, blocker, 6)
		return true
	}
	return false
}

wait_turns :: proc(c: ^Client, r: Request) {
	until := 0
	if r.timeout > 0 {until = ms() + r.timeout * 1000}
	if r.mode == "--after" {watch(c, r, until); return}
	if r.scope != "" || r.filter != "" {fail(c, "invalid wait mode", 2); return}
	if r.mode == "--commands" {
		if len(r.args) != 1 ||
		   strings.contains(r.args[0], ":") {fail(c, "command wait takes one session", 2); return}
		id := r.args[0]
		if session(id, r.cwd) ==
		   nil {fail(c, "unknown session in this directory", 3, .session_not_found); return}
		c.state = Discovering {
			sid      = keep(id),
			deadline = until,
		}
		wake(c, true)
		return
	}
	if r.mode != "" &&
	   r.mode != "--result" &&
	   r.mode != "--brief" {fail(c, "invalid wait mode", 2); return}
	c.state = Waiting {
		operator = r.sender == "",
		result   = r.mode == "--result",
		brief    = r.mode == "--brief",
		batch    = r.batch != "",
		all      = r.batch == "--all",
		refs     = make([dynamic]string, 0, len(r.args), heap),
		deadline = until,
	}
	w := &c.state.(Waiting)
	seen: map[string]bool
	for ref in r.args {
		id, turn := ref_parts(ref)
		if !valid_ref(ref) {fail(c, "invalid wait reference", 2); return}
		t: Row
		if turn == "" {
			t = one(
				"select id||':'||turn ref from turns join sessions using(id) where id=? and cwd=? order by turn desc limit 1",
				id,
				r.cwd,
			)
		} else {
			t = one(
				"select id||':'||turn ref from turns join sessions using(id) where id=? and turn=? and cwd=?",
				id,
				turn,
				r.cwd,
			)
		}
		if t == nil {fail(c, "unknown turn", 3, .turn_not_found); return}
		if w.batch {
			if seen[t["ref"]] {continue}
			seen[t["ref"]] = true
		}
		append(&w.refs, keep(t["ref"]))
	}
	// Pin the caller as well as the targets. A child process can outlive
	// the turn that launched it, even on a still-connected session.
	if r.sender != "" {
		if x := agent(r.sender); x != nil {
			if work := active(x); work != nil {w.caller_turn = work.turn}
		}
	}
	wake(c, true)
	if live, ok := c.state.(Waiting); ok && live.caller_turn != 0 && wait_cycle(live.caller_turn) {
		fail(c, "wait would leave a group of turns waiting on each other", 1, .wait_cycle)
	}
}

// Both launch modes share the same durable receipt. Only the point at
// which the caller stops waiting differs. No second dispatch or retry.
creation_reply :: proc(c: ^Client, r: Request, id, ref: string, replay: bool) {
	if r.mode == "--async" {
		// A failed pipe/fork never handed work to a process. Preserve its
		// original rejection on retry. Later setup failures belong to wait.
		if replay {
			row := one("select failure from sessions where id=? and status='failed'", id)
			if row != nil {
				failure := obj(decode(row["failure"]))
				if str(failure["code"]) == "launch_failed" {
					reply(
						c,
						Obj{"id" = id, "ref" = ref, "status" = "failed", "error" = failure},
						1,
					)
					return
				}
			}
		}
		reply(c, Obj{"id" = id, "ref" = ref, "status" = "accepted"})
		return
	}
	wait_for_start(c, id, ref)
	if replay {wake(c, true)}
}

create :: proc(c: ^Client, r: Request) {
	if len(r.args) == 0 || (r.parent != "" && session(r.parent, r.cwd) == nil) {
		fail(c, "invalid executable or parent in this directory", 3)
		return
	}
	if issue := prompt_error(r); issue != "" {fail(c, issue, 2); return}
	// Names cannot contain the delimiters used in the creation receipt.
	if r.name != "" && !valid_name(r.name) {fail(c, "invalid session name", 2); return}
	// Serialize ordered scalar values, never a map or the launch environment.
	signature := ""
	if r.key != "" {
		signature = encode(
			[]string {
				r.driver,
				encode(r.args),
				r.parent,
				r.source,
				r.fork_id,
				r.model,
				r.effort,
				r.objective,
				r.decisions,
				r.artifacts,
				r.open,
			},
		)
		if r.name != "" {signature = cat(signature, ":", r.name)}
		if r.group != "" ||
		   r.report {signature = cat(signature, ":options:", encode([]string{r.group, "report" if r.report else ""}))}
		if r.message != "" {signature = cat(signature, ":prompt:", fingerprint(r.message))}
		signature = fingerprint(signature)
		receipt := one(
			"select signature,id,ref from creations where cwd=? and sender=? and key=?",
			r.cwd,
			r.sender,
			r.key,
		)
		if receipt != nil {
			if receipt["signature"] !=
			   signature {fail(c, "key already used for a different session", 2, .key_conflict); return}
			creation_reply(c, r, receipt["id"], receipt["ref"], true)
			return
		}
	}
	if !can_delegate(c, r) {return}
	origin := ""
	if r.report {
		parent := agent(r.sender)
		if parent == nil ||
		   !running_parent(parent) {fail(c, "--report needs a running parent turn", 2); return}
		origin = dec(active(parent).turn)
	}
	switch r.driver {
	case "acp", "codex", "claude", "pi":
	case:
		fail(c, "unknown driver", 2, .driver_unsupported); return
	}
	if r.fork_id != "" {
		if r.driver != "codex" || r.source != "" {fail(c, "invalid native fork", 2); return}
		src := one(
			`select s.driver,s.native,s.program,s.status,can_load,
			(select status from turns where id=s.id order by turn desc limit 1) latest
			from visible s where id=? and cwd=?`,
			r.fork_id,
			r.cwd,
		)
		if src == nil {fail(c, "unknown fork source", 3, .session_not_found); return}
		if src["driver"] != "codex" || src["program"] != r.args[0] || src["can_load"] != "1" {
			fail(
				c,
				"fork requires a persistent thread from this native Codex executable",
				1,
				.driver_unsupported,
			); return
		}
		if (src["status"] != "idle" && src["status"] != "offline") ||
		   src["latest"] != "done" ||
		   closing(r.fork_id) {
			fail(
				c,
				"fork requires a settled session with a completed latest turn",
				1,
				.session_busy,
			); return
		}
	}
	initial := r.message
	if r.source != "" {
		p := packet(r, r.source)
		if p == nil {
			fail(c, "need a completed local turn and packet of at most 12 KiB", 3)
			return
		}
		initial = encode(p)
	}
	if !admit(c, true, initial != "") {return}
	id := one("select lower(hex(randomblob(8))) id")["id"]
	query("begin")
	query(
		"insert into sessions(id,cwd,parent,program,argv,driver,fork_id,commands,name,objective,group_label) values(?,?,?,?,?,?,?,'',?,?,?)",
		id,
		r.cwd,
		r.parent,
		r.args[0],
		encode(r.args),
		r.driver,
		r.fork_id,
		r.name,
		r.objective,
		r.group,
	)
	if r.model != "" || r.effort != "" {
		query(
			"insert into settings(id,requested_model,requested_effort) values(?,?,?)",
			id,
			r.model,
			r.effort,
		)
	}
	event(id, "", "created", r.parent)
	ref := ""
	if initial != "" {ref = enqueue(id, r.sender, initial)}
	if r.report {
		_, t := ref_parts(ref)
		query("insert into reports(turn,parent,origin) values(?,?,?)", t, r.sender, origin)
	}
	if r.key !=
	   "" {query("insert into creations values(?,?,?,?,?,?)", r.cwd, r.sender, r.key, signature, id, ref)}
	query("commit")
	if launch(session(id, r.cwd), r.environment) == nil {
		why := "cannot launch harness"
		err := problem(.launch_failed, why)
		query("begin")
		query(
			"update sessions set status='failed',error=?,failure=? where id=?",
			why,
			encode(err),
			id,
		)
		event(id, "", "failed", why)
		query("commit")
		reply(c, Obj{"id" = id, "ref" = ref, "status" = "failed", "error" = err}, 1)
		return
	}
	creation_reply(c, r, id, ref, false)
}

// Validate the flat IPC envelope once. A prompt, a permission answer and a
// native resume are mutually exclusive, with different data and authority.
Prompt :: struct {
	text, sender, key, kind: string,
}
Choice :: struct {
	ticket, option: string,
	answer:         bool,
}
Resume :: struct {
	environment: []string,
}
Delivery :: union {
	Prompt,
	Choice,
	Resume,
}

delivery :: proc(r: Request) -> Delivery {
	if r.turn != "" {return nil}
	switch r.mode {
	case "", "--wake":
		if r.mode == "--wake" && r.key == "" {return nil}
		if !valid_message(r.message) || r.option != "" || r.ticket != "" {return nil}
		return Prompt{r.message, r.sender, r.key, "prompt"}
	case "--compact":
		if r.message != "" || r.option != "" || r.ticket != "" {return nil}
		return Prompt{"", r.sender, r.key, "compact"}
	case "--select", "--answer":
		if r.message != "" ||
		   r.key != "" ||
		   !valid_turn(r.ticket) ||
		   r.option == "" ||
		   len(r.option) > 1024 {return nil}
		return Choice{r.ticket, r.option, r.mode == "--answer"}
	case "--resume":
		if r.message != "" || r.key != "" || r.option != "" || r.ticket != "" {return nil}
		return Resume{r.environment}
	}
	return nil
}

submit :: proc(c: ^Client, x: ^Agent, s: Row, m: Prompt, r: Request) {
	// Return the original receipt even after an ambiguous disconnect. A key
	// never authorizes another attempt at agent-side effects.
	if m.key != "" {
		t := one(
			`select t.turn,t.prompt,t.pruned,t.kind from receipts r join turns t on r.turn=t.turn
			where r.id=? and r.sender=? and r.key=?`,
			s["id"],
			m.sender,
			m.key,
		)
		if t != nil {
			if t["kind"] != m.kind ||
			   (t["pruned"] == "" && t["prompt"] != m.text) ||
			   (m.kind == "prompt" && t["pruned"] != "" && t["pruned"] != fingerprint(m.text)) {
				fail(c, "key already used with a different prompt", 2, .key_conflict)
				return
			}
			reply(c, Obj{"ref" = cat(s["id"], ":", t["turn"]), "status" = "accepted"})
			return
		}
	}
	if x == nil && r.mode == "--wake" {
		if !can_wake(s) || command_name(m.text) != "" {
			fail(
				c,
				"wake needs a successful last turn and clean release, review history before explicit resume",
				1,
				.session_offline,
			); return
		}
		if !admit(c, true, true, r.id) {return}
		if launch(s, r.environment) ==
		   nil {fail(c, "cannot wake worker", 1, .launch_failed); return}
		query("begin")
		query(
			"update sessions set status='starting',error='',failure='',commands='' where id=?",
			r.id,
		)
		ref := enqueue(r.id, m.sender, m.text, m.key)
		query("commit")
		reply(c, Obj{"ref" = ref, "status" = "accepted"})
		return
	}
	if s["status"] == "starting" {fail(c, "session is starting", 1, .session_busy); return}
	if x == nil || s["status"] != "idle" {
		fail(
			c,
			"session unavailable, check ls and use send ID --wake or send ID --resume",
			1,
			.session_offline,
		)
		return
	}
	if command_name(m.text) != "" &&
	   s["commands"] == "" {fail(c, "command discovery pending", 1, .commands_pending); return}
	if !advertised(m.text, s["commands"]) {
		fail(c, "command not advertised, check read ID --commands", 1, .command_unsupported)
		return
	}
	_, idle := x.state.(Idle)
	if m.kind == "compact" {
		if x.driver != .codex &&
		   x.driver !=
			   .pi {fail(c, "native compaction unavailable", 1, .driver_unsupported); return}
		if !idle {fail(c, "compaction requires an idle session", 1, .session_busy); return}
	}
	if !admit(c, false, !idle, s["id"]) {return}
	query("begin")
	ref := enqueue(s["id"], m.sender, m.text, m.key, m.kind)
	commit_mailbox(x)
	reply(c, Obj{"ref" = ref, "status" = "accepted"})
}

stop :: proc(c: ^Client, x: ^Agent, r: Request) {
	if r.mode == "--close" {
		if x == nil {
			if !closing(r.id) {
				status := one("select status from sessions where id=?", r.id)["status"]
				if status == "offline" || status == "failed" {
					reply(c, Obj{"status" = "offline"})
					return
				}
			}
			fail(c, "close requires an idle agent", 1, .session_busy)
			return
		}
		if _, idle := x.state.(Idle); !idle {
			fail(c, "close requires an idle agent", 1, .session_busy)
			return
		}
		offline(x, "released", .none)
		c.state = Releasing{x.pid}
		retire(x, true)
		return
	}
	if r.turn != "" {
		t := one(
			"select turn,status,id||':'||turn ref from turns where id=? and turn=?",
			r.id,
			r.turn,
		)
		if t["status"] == "queued" {
			query("begin")
			query(
				"update turns set status='cancelled',reason='before dispatch' where turn=?",
				t["turn"],
			)
			event(r.id, t["turn"], "cancelled", "before dispatch")
			if x != nil && awaiting_commands(x) {
				x.state = Idle{}
				commit_mailbox(x)
			} else {
				query("commit")
			}
			reply(c, Obj{"status" = "cancelled", "ref" = t["ref"]})
			return
		}
		if t["status"] != "running" {
			fail(c, "turn not active", 3, .turn_not_active)
			return
		}
	}
	if x == nil {fail(c, "no running turn", 3, .turn_not_active); return}
	work, running := x.state.(Running)
	if !running ||
	   (r.turn != "" &&
			   dec(work.turn) != r.turn) {fail(c, "no running turn", 3, .turn_not_active); return}
	cancel(x, work)
	reply(c, Obj{"status" = "cancelling", "ref" = cat(r.id, ":", dec(work.turn))})
}

handle :: proc(c: ^Client, req: Request) {
	r := req
	if !valid_collection(r) {fail(c, "invalid collection options", 2); return}
	if !resolve_names(c, &r) {return}
	if (r.turn != "" && !valid_turn(r.turn)) || (r.source != "" && !valid_ref(r.source, true)) {
		fail(c, "invalid turn reference", 2); return
	}
	if r.sender != "" && session(r.sender, r.cwd) == nil {
		fail(c, "sender outside this directory", 3)
		return
	}
	if r.cmd == "read" {
		if issue := read_error(r); issue != "" {fail(c, issue, 2); return}
	}
	if (r.cmd != "read" && (r.limit < 1 || r.limit > 20)) ||
	   r.timeout < 0 ||
	   r.timeout > 86400 ||
	   len(r.key) > 128 {
		fail(c, "invalid request bounds", 2)
		return
	}
	if (r.model != "" && !valid_selection(r.model)) ||
	   (r.effort != "" && !valid_selection(r.effort)) {
		fail(c, "invalid model or effort", 2)
		return
	}
	if r.cmd == "wait" && ((len(r.args) == 0 && r.scope != "--project") || len(r.args) > 64) {
		fail(c, "invalid wait targets", 2)
		return
	}
	switch r.cmd {
	case "presence":
		record_presence(c, r)
	case "hook":
		manage_hooks(c, r)
	case "ls":
		if r.mode == "--health" {health(c, r.cwd); return}
		if r.scope == "--external" {list_external(c, r); return}
		list_sessions(c, r)
	case "new":
		create(c, r)
	case "wait":
		wait_turns(c, r)
	case:
		s: Row
		if r.cmd == "read" {
			if r.scope == "--project" {search_history(c, r); return}
			s = one(
				"select id,name,objective,parent,native,driver,fork_id,status,active_ref,queued,error reason,failure,commands,protocol,can_load,model,effort from visible left join settings using(id) where id=? and cwd=?",
				r.id,
				r.cwd,
			)
		} else if r.cmd == "send" && (r.mode == "--resume" || r.mode == "--wake") {
			s = session(r.id, r.cwd)
		} else {
			s = one("select id,status,commands from sessions where id=? and cwd=?", r.id, r.cwd)
		}
		if s == nil {
			fail(c, "unknown session in this directory", 3, .session_not_found)
			return
		}
		switch r.cmd {
		case "send":
			x := agent(r.id)
			if r.mode == "--steer" {steer(c, x, r); return}
			if r.mode == "--notify" {notify(c, r); return}
			switch m in delivery(r) {
			case Prompt:
				submit(c, x, s, m, r)
			case Choice:
				if r.sender != "" {
					fail(c, "only an operator can answer a live ticket", 1, .permission_denied)
					return
				}
				select_option(c, x, m)
			case Resume:
				if closing(r.id) {fail(c, "session is still closing", 1, .session_busy); return}
				if x != nil {
					fail(c, "session already connected", 1, .session_busy)
					return
				}
				if s["status"] != "offline" || s["native"] == "" || s["can_load"] != "1" {
					fail(
						c,
						"need an offline session with native resume support",
						1,
						.resume_unsupported,
					)
					return
				}
				if !admit(c, true, false) {return}
				if launch(s, m.environment) == nil {
					fail(c, "cannot relaunch agent", 1, .launch_failed)
					return
				}
				query(
					"update sessions set status='starting',error='',failure='',commands='' where id=?",
					r.id,
				)
				wait_for_start(c, r.id)
			case nil:
				fail(c, "invalid delivery", 2)
			}
		case "read":
			if r.mode != "" &&
			   r.mode != "--queue" &&
			   r.mode != "--context" &&
			   r.mode != "--events" &&
			   r.mode != "--brief" &&
			   r.mode != "--progress" &&
			   r.mode != "--grep" &&
			   r.mode != "--packet" &&
			   r.mode != "--capabilities" &&
			   r.mode != "--config" &&
			   r.mode != "--commands" {fail(c, "invalid read mode", 2); return}
			read_session(c, r, s)
		case "stop":
			if r.mode == "--prune" {prune(c, r); return}
			if r.mode != "" &&
			   (r.mode != "--close" || r.turn != "") {fail(c, "invalid stop mode", 2); return}
			stop(c, agent(r.id), r)
		case:
			fail(c, "unknown command", 2)
		}
	}
}
