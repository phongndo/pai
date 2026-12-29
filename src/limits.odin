#+feature dynamic-literals
package pai

import "core:crypto/sha2"
import "core:encoding/hex"
import "core:os"
import p "core:sys/posix"

// Read once, from the private daemon directory. An invalid file must
// never silently enable a larger pool or release a live session.
Limits :: struct {
	workers, queue, total_queue, idle_seconds, max_depth, descendants: int,
}
limits := Limits{128, 256, 4096, 0, 8, 512}
invalid_limits: bool

load_limits :: proc() -> bool {
	st: p.stat_t
	if p.lstat("limits.json", &st) != .OK {return p.errno() == .ENOENT}
	if !p.S_ISREG(st.st_mode) ||
	   st.st_uid != p.getuid() ||
	   st.st_mode & {.IWGRP, .IWOTH} != {} ||
	   st.st_size > 4096 {return false}
	data, err := os.read_entire_file("limits.json", context.allocator)
	if err != nil {return false}
	opts, valid := decode(string(data)).(Obj)
	if !valid {return false}
	cfg := limits
	for name, v in opts {
		n, ok := v.(i64)
		if !ok || n < 0 || n > 604800 || (n == 0 && name != "idle_seconds") {return false}
		switch name {
		case "workers":
			if n > 4096 {return false}
			cfg.workers = int(n)
		case "queue":
			cfg.queue = int(n)
		case "total_queue":
			cfg.total_queue = int(n)
		case "max_depth":
			if n > 64 {return false}
			cfg.max_depth = int(n)
		case "descendants":
			cfg.descendants = int(n)
		case "idle_seconds":
			cfg.idle_seconds = int(n)
		case:
			return false
		}
	}
	limits = cfg
	return true
}

live_count :: proc() -> int {
	count := 0
	for peer in peers {
		if x, ok := peer.(^Agent); ok && x.state != nil {count += 1}
	}
	return count
}

queued_count :: proc() -> int {
	return num(one("select count(*) n from turns where status='queued'")["n"])
}

// The event loop is the only writer. Check after looking up retry keys
// and before reserving any identity or accepting any new work.
admit :: proc(c: ^Client, worker: bool, queued: bool, id := "") -> bool {
	if invalid_limits {fail(c, "invalid limits.json, correct it and restart Pai", 1, .invalid_limits); return false}
	if worker && live_count() + len(children) >= limits.workers {
		fail(c, "worker limit reached, release an idle session", 1, .worker_limit)
		return false
	}
	if queued &&
	   (queued_count() >= limits.total_queue ||
			   (id != "" &&
					   num(
						   one("select count(*) n from turns where id=? and status='queued'", id)["n"],
					   ) >=
						   limits.queue)) {
		fail(c, "queue full, wait for capacity", 1, .queue_full)
		return false
	}
	return true
}

health :: proc(c: ^Client, cwd: string) {
	workers := make(Arr)
	dormant := i64(0)
	for s in query(`select id,program,driver,status,native,protocol,failure,
        (select failure from turns t where t.id=s.id order by turn desc limit 1) last_error,
        (select status from turns t where t.id=s.id order by turn desc limit 1) last_status
        from visible s where cwd=? order by created desc`, cwd) {
		if s["status"] == "offline" || s["status"] == "failed" {dormant += 1}
		auth := "unknown"
		last := s["failure"]
		if last == "" {last = s["last_error"]}
		fault := str(obj(decode(last))["code"])
		if x := agent(s["id"]); x != nil {
			switch x.account {
			case .Present:
				auth = "account_present"
			case .Required:
				auth = "required"
			case .Optional:
				auth = "not_required"
			case .Unknown:
			}
		}
		if fault == "auth_required" {auth = "required"}
		append(
			&workers,
			Obj {
				"id" = s["id"],
				"driver" = s["driver"],
				"status" = s["status"],
				"program" = s["program"],
				"installed" = executable(s["program"], nil) != "",
				"negotiated" = s["native"] != "",
				"protocol" = s["protocol"],
				"auth" = auth,
				"last_turn" = s["last_status"],
				"last_error" = fault,
			},
		)
	}
	reply(
		c,
		Obj {
			"version" = VERSION,
			"live" = i64(live_count()),
			"closing" = i64(len(children)),
			"queued" = i64(queued_count()),
			"limits_valid" = !invalid_limits,
			"limits" = obj(decode(encode(limits))),
			"dormant_here" = dormant,
			"workers" = workers,
		},
	)
}

fingerprint :: proc(text: string) -> string {
	ctx: sha2.Context_256
	digest: [32]byte
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]byte)text)
	sha2.final(&ctx, digest[:])
	b := hex.encode(digest[:])
	return string(b)
}

// Explicit, bounded cleanup. Keep identity, outcome, retry receipts and
// unresolved work. A new event always advances the cursor before deletion.
prune :: proc(c: ^Client, r: Request) {
	if r.sender !=
	   "" {fail(c, "only an operator can prune history", 1, .permission_denied); return}
	if r.turn != "" ||
	   (r.option != "0" &&
			   !valid_turn(
					   r.option,
				   )) {fail(c, "expected a nonnegative retention count", 2); return}
	if agent(r.id) != nil ||
	   closing(r.id) {fail(c, "close the session before pruning", 1, .session_busy); return}
	rows := query(
		`select turn,case when exists (select 1 from receipts r where r.id=t.id and r.turn=t.turn) then prompt else '' end keyed
        from turns t where id=? and status in ('done','incomplete','failed','cancelled') and pruned=''
        order by turn desc limit 65 offset ?`,
		r.id,
		r.option,
	)
	n := min(64, len(rows))
	if n > 0 {
		if streaming_any(rows[:n]) {
			fail(c, "turn result still being read", 1, .session_busy)
			return
		}
		query("begin")
		event(r.id, "", "pruned", dec(n))
		for row in rows[:n] {
			marker := "1"
			if row["keyed"] != "" {marker = fingerprint(row["keyed"])}
			query(
				"update turns set prompt='',result='',reason='',failure='',pruned=? where turn=?",
				marker,
				row["turn"],
			)
			query("delete from events where id=? and turn=?", r.id, row["turn"])
		}
		query("commit")
		query("pragma wal_checkpoint(passive)")
	}
	reply(c, Obj{"id" = r.id, "status" = "pruned", "count" = i64(n), "more" = len(rows) > n})
}
