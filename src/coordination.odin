#+feature dynamic-literals
package pai

import "core:strings"

valid_name :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > 64 {return false}
	for b in s {
		if !(b >= 'a' && b <= 'z' ||
			   b >= 'A' && b <= 'Z' ||
			   b >= '0' && b <= '9' ||
			   b == '_' ||
			   b == '.' ||
			   b == '-') {return false}
	}
	return true
}

// Resolve once, on admission. Receipts, parent links and blocked waits
// always reference durable IDs, even when the caller used a short name.
resolve_names :: proc(c: ^Client, r: ^Request) -> bool {
	resolve_one :: proc(c: ^Client, cwd: string, s: ^string) -> bool {
		if !strings.has_prefix(s^, "@") {return true}
		name, turn := ref_parts(s^)
		if !valid_ref(s^) ||
		   !valid_name(name[1:]) {fail(c, "invalid session name", 2); return false}
		row := one("select id from sessions where cwd=? and name=? and name!=''", cwd, name[1:])
		if row ==
		   nil {fail(c, "unknown name in this directory", 3, .session_not_found); return false}
		s^ = row["id"]
		if turn != "" {s^ = cat(s^, ":", turn)}
		return true
	}
	if r.cmd == "wait" || r.cmd == "read" {
		for &ref in r.args {if !resolve_one(c, r.cwd, &ref) {return false}}
	}
	return(
		resolve_one(c, r.cwd, &r.id) &&
		resolve_one(c, r.cwd, &r.parent) &&
		resolve_one(c, r.cwd, &r.source) &&
		resolve_one(c, r.cwd, &r.fork_id) \
	)
}

can_delegate :: proc(c: ^Client, r: Request) -> bool {
	if r.name != "" {
		if one("select id from sessions where cwd=? and name=? and name!=''", r.cwd, r.name) !=
		   nil {
			fail(c, "name already assigned in this directory", 2, .name_conflict); return false
		}
	}
	if r.source == "" &&
	   len(r.objective) > 1024 {fail(c, "objective exceeds 1024 bytes", 2); return false}
	if r.sender != "" && r.parent != r.sender {
		fail(
			c,
			"a delegated session must name its caller as parent",
			1,
			.permission_denied,
		); return false
	}
	if r.parent == "" {return true}
	// Stable lineage gives every generation the same root-wide budget.
	// Count creations, including released and failed sessions. A retry
	// receipt is checked before this point and never consumes another slot.
	root := one(
		`with recursive path(id,parent,depth) as (
      select id,parent,1 from sessions where id=?
      union all select s.id,s.parent,p.depth+1 from sessions s join path p on s.id=p.parent where p.depth<65)
      select id,depth from path where parent=''`,
		r.parent,
	)
	if root == nil || num(root["depth"]) > limits.max_depth {
		fail(c, "delegation depth exceeded", 1, .delegation_limit); return false
	}
	count := one(
		`with recursive tree(id) as (select id from sessions where parent=?
        union all select s.id from sessions s join tree on s.parent=tree.id)
        select count(*) n from tree`,
		root["id"],
	)
	if num(count["n"]) >= limits.descendants {
		fail(c, "root session delegation budget exhausted", 1, .delegation_limit); return false
	}
	return true
}

// Keep parent and group predicates explicit so SQLite can use the
// children_by_parent and grouped indexes. Only compile-time SQL enters
// the statement cache.
scoped_sessions :: proc(r: Request, parent: string, $columns, $suffix: string) -> [dynamic]Row {
	if r.scope != "" && parent == "" {return nil}
	if parent != "" {
		if r.group == "" {
			return query(
				cstring(
					columns +
					" from visible s where s.parent=?1 and s.cwd=?2 and s.id!=?3" +
					suffix,
				),
				parent,
				r.cwd,
				r.id,
			)
		}
		return query(
			cstring(
				columns +
				" from visible s where s.parent=?1 and s.cwd=?2 and s.id!=?3 and s.group_label!='' and s.group_label=?4" +
				suffix,
			),
			parent,
			r.cwd,
			r.id,
			r.group,
		)
	}
	if r.group == "" {
		return query(
			cstring(columns + " from visible s where s.cwd=?1 and s.id!=?2" + suffix),
			r.cwd,
			r.id,
		)
	}
	return query(
		cstring(
			columns +
			" from visible s where s.cwd=?1 and s.group_label!='' and s.group_label=?2 and s.id!=?3" +
			suffix,
		),
		r.cwd,
		r.group,
		r.id,
	)
}

// Group in SQLite so the wire and request arena grow with the number
// of lifecycle states, not with tool paths, objectives or worker count.
session_summary :: proc(c: ^Client, r: Request, parent: string) {
	status, latest := make(Obj), make(Obj)
	total, queued := i64(0), i64(0)
	SELECT :: `select s.status,coalesce((select status from turns where id=s.id order by turn desc limit 1),'none') latest,
        count(*) n,sum(s.queued) queued`
	rows := scoped_sessions(r, parent, SELECT, " group by s.status,latest")
	for row in rows {
		n := i64(num(row["n"]))
		total += n
		queued += i64(num(row["queued"]))
		status[row["status"]] = (status[row["status"]].(i64) or_else 0) + n
		latest[row["latest"]] = (latest[row["latest"]].(i64) or_else 0) + n
	}
	reply(
		c,
		Obj {
			"summary" = Obj {
				"total" = total,
				"queued" = queued,
				"status" = status,
				"latest" = latest,
			},
		},
	)
}

list_sessions :: proc(c: ^Client, r: Request) {
	parent := ""
	if r.scope != "" {
		s := session(r.id, r.cwd)
		if s == nil {fail(c, "unknown session", 3, .session_not_found); return}
		switch r.scope {
		case "--children":
			parent = r.id
		case "--siblings":
			parent = s["parent"]
		case:
			fail(c, "invalid list scope", 2); return
		}
	}
	if r.mode == "--checkpoint" {checkpoint(c, r, parent); return}
	if r.mode == "--summary" {session_summary(c, r, parent); return}
	rows := scoped_sessions(
		r,
		parent,
		`select id,name,group_label,objective,driver,parent,program,status,can_load,error reason,failure,
        queued,active_ref,(select max(turn) from turns t where t.id=s.id) latest`,
		" order by created desc",
	)
	sessions := make(Arr, 0, len(rows))
	for row in rows {append(&sessions, public_row(row))}
	reply(c, Obj{"sessions" = sessions})
}

// The incoming wait is already registered. Start with all pending
// calls, then remove each wait that has ANY way out. A turn becomes
// independent when its last blocking call is gone. Anything left is
// closed under waiting, even if no single edge is an obvious cycle.
wait_cycle :: proc(caller: int) -> bool {
	running: map[string]int
	pending: map[int]int
	waits: [dynamic]Waiting
	for peer in peers {
		switch x in peer {
		case ^Agent:
			if work := active(x); work != nil {running[x.sid] = work.turn}
		case ^Client:
			w, ok := x.state.(Waiting)
			if !ok || w.caller_turn == 0 {continue}
			// Another peer may already have completed in this poll batch.
			if len(dirty) > 0 {
				wake(x)
				if _, still_waiting := x.state.(Waiting); !still_waiting {continue}
			}
			// A wait-all depends on every unfinished mailbox. Model it as
			// one single-target wait per dependency in the existing fixed point.
			if w.all {
				for ref in w.refs {
					id, t := ref_parts(ref)
					if one(
						   "select turn from turns where id=? and turn=? and status in ('queued','running','cancelling')",
						   id,
						   t,
					   ) ==
					   nil {continue}
					edge := w
					edge.refs = [dynamic]string{ref}
					append(&waits, edge)
					pending[w.caller_turn] += 1
				}
			} else {append(&waits, w); pending[w.caller_turn] += 1}
		}
	}

	// Unsettled references include queued turns. FIFO makes each depend
	// on the current head of its mailbox. Turn IDs are globally unique.
	dependents: map[int][dynamic]int
	ready: [dynamic]int
	for w, i in waits {
		for ref in w.refs {
			id, _ := ref_parts(ref)
			head := running[id]
			if pending[head] == 0 {
				append(&ready, i)
				break
			}
			_, indices, _, _ := map_entry(&dependents, head)
			append(indices, i)
		}
	}
	// Operate on the local snapshot only. Each dependency is visited
	// at most once and this check adds no persistent waiter index.
	for len(ready) > 0 {
		index := pop(&ready)
		turn := waits[index].caller_turn
		if turn == 0 {continue}
		waits[index].caller_turn = 0
		pending[turn] -= 1
		if pending[turn] == 0 {append(&ready, ..dependents[turn][:])}
	}
	return pending[caller] > 0
}

known_topic :: proc(s: string) -> bool {
	switch s {
	case "session.created",
	     "session.ready",
	     "session.resumed",
	     "session.closed",
	     "session.failed",
	     "turn.queued",
	     "turn.started",
	     "turn.completed",
	     "turn.reported",
	     "turn.failed",
	     "turn.uncertain",
	     "turn.cancelled",
	     "turn.incomplete",
	     "permission.requested",
	     "question.requested",
	     "message.received",
	     "children.settled",
	     "completed",
	     "blocked",
	     "native.started",
	     "native.stopped",
	     "native.ended",
	     "native.compacted":
		return true
	}
	return false
}

watch :: proc(c: ^Client, r: Request, until: int) {
	if r.scope != "" && r.scope != "--children" && r.scope != "--project" ||
	   r.filter != "" && !known_topic(r.filter) ||
	   r.after != "0" && !valid_turn(r.after) {fail(c, "invalid event subscription", 2); return}
	id := ""
	if r.scope == "--project" {
		if len(r.args) != 0 {fail(c, "project wait takes no session", 2); return}
	} else {
		if len(r.args) != 1 ||
		   strings.contains(r.args[0], ":") {fail(c, "expected one session", 2); return}
		id = r.args[0]
		if session(id, r.cwd) == nil {fail(c, "unknown session", 3, .session_not_found); return}
	}
	if r.filter == "" {event_watchers += 1}
	c.state = Observing {
		sid      = keep(id),
		after    = keep(r.after),
		cwd      = keep(r.cwd),
		scope    = keep(r.scope),
		filter   = keep(r.filter),
		group    = keep(r.group),
		deadline = until,
	}
	wake(c, true)
}

poll_feed_scoped :: proc(s: Observing, $view, $topic: string) -> [dynamic]Row {
	PAGE :: " order by seq limit 50"
	if s.scope == "--children" {
		if s.group == "" {
			SQL :: cstring(
				"select f.* from " +
				view +
				" f join sessions s on f.id=s.id where s.parent=?1 and s.cwd=?2 and f.seq>?3" +
				topic +
				" union all select f.* from " +
				view +
				" f where f.id=?1 and f.seq>?3 and f.event='children.settled'" +
				topic +
				PAGE,
			)
			when topic == "" {return query(SQL, s.sid, s.cwd, s.after)} else {return query(SQL, s.sid, s.cwd, s.after, s.filter)}
		}
		SQL :: cstring(
			"select f.* from " +
			view +
			" f join sessions s on f.id=s.id where s.parent=?1 and s.cwd=?2 and s.group_label!='' and s.group_label=?4 and f.seq>?3" +
			topic +
			" union all select f.* from " +
			view +
			" f join sessions s on f.id=s.id where s.id=?1 and s.cwd=?2 and s.group_label!='' and s.group_label=?4 and f.seq>?3 and f.event='children.settled'" +
			topic +
			PAGE,
		)
		when topic == "" {return query(SQL, s.sid, s.cwd, s.after, s.group)} else {return query(SQL, s.sid, s.cwd, s.after, s.group, s.filter)}
	}
	if s.group == "" {
		SQL :: cstring(
			"select f.* from " +
			view +
			" f join sources s on f.id=s.id where f.seq>?1 and s.cwd=?2" +
			topic +
			PAGE,
		)
		when topic == "" {return query(SQL, s.after, s.cwd)} else {return query(SQL, s.after, s.cwd, s.filter)}
	}
	SQL :: cstring(
		"select f.* from " +
		view +
		" f join sessions s on f.id=s.id where s.cwd=?2 and s.group_label!='' and s.group_label=?3 and f.seq>?1" +
		topic +
		PAGE,
	)
	when topic == "" {return query(SQL, s.after, s.cwd, s.group)} else {return query(SQL, s.after, s.cwd, s.group, s.filter)}
}

poll_feed :: proc(c: ^Client, s: Observing) {
	// watch already verified a single session's workspace. Scoped feeds
	// branch explicitly so SQLite uses children_by_parent and grouped indexes.
	TOPIC_3 :: ` and (case ?3 when 'completed' then f.event in ('turn.completed','turn.failed','turn.cancelled','turn.uncertain','turn.incomplete')
        when 'blocked' then f.event in ('permission.requested','question.requested') else f.event=?3 end)`
	TOPIC_4 :: ` and (case ?4 when 'completed' then f.event in ('turn.completed','turn.failed','turn.cancelled','turn.uncertain','turn.incomplete')
        when 'blocked' then f.event in ('permission.requested','question.requested') else f.event=?4 end)`
	TOPIC_5 :: ` and (case ?5 when 'completed' then f.event in ('turn.completed','turn.failed','turn.cancelled','turn.uncertain','turn.incomplete')
        when 'blocked' then f.event in ('permission.requested','question.requested') else f.event=?5 end)`
	PAGE :: " order by seq limit 50"
	rows: [dynamic]Row
	if s.scope == "" {
		if s.filter == "" {
			rows = query("select * from feed where id=? and seq>?" + PAGE, s.sid, s.after)
		} else {
			rows = query(
				"select f.* from signals_feed f where f.id=?1 and f.seq>?2" + TOPIC_3 + PAGE,
				s.sid,
				s.after,
				s.filter,
			)
		}
	} else if s.filter == "" {
		rows = poll_feed_scoped(s, "feed", "")
	} else if s.scope == "--children" {
		if s.group == "" {
			rows = poll_feed_scoped(s, "signals_feed", TOPIC_4)
		} else {
			rows = poll_feed_scoped(s, "signals_feed", TOPIC_5)
		}
	} else if s.group == "" {
		rows = poll_feed_scoped(s, "signals_feed", TOPIC_3)
	} else {
		rows = poll_feed_scoped(s, "signals_feed", TOPIC_4)
	}
	if len(rows) > 0 {
		reply(
			c,
			Obj {
				"id" = s.sid,
				"cursor" = rows[len(rows) - 1]["seq"],
				"events" = event_rows(rows[:]),
			},
		)
	} else if s.filter != "" || s.scope != "" {
		// Only advance our private scan position. The caller owns the
		// durable cursor and can replay after a lost reply or timeout.
		high := one("select max(seq) seq from events")["seq"]
		if num(high) > num(s.after) {
			delete(s.after, heap)
			state := &c.state.(Observing)
			state.after = keep(high)
		}
	}
}

// A persistent candidate list survives crashes between turn completion
// and the next poll. Emit once when the last direct mailbox drains.
drain_parents :: proc() {
	if one("select id from settling limit 1") == nil {return}
	query("begin")
	for row in query(`select id from settling p where not exists(
        select 1 from sessions s join turns t using(id) where s.parent=p.id and t.status in ('running','queued','cancelling'))`) {
		event(row["id"], "", "children_settled")
	}
	query("delete from settling")
	query("commit")
}
