package pai

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// The package links the archive directly. A plain Odin build uses system SQLite.
when #config(STATIC_SQLITE, false) {
	when ODIN_OS == .Darwin {
		foreign import sqlite "system:System"
	} else {
		foreign import sqlite "system:c"
	}
} else {
	foreign import sqlite "system:sqlite3"
}

foreign sqlite {
	sqlite3_open :: proc(name: cstring, db: ^rawptr) -> c.int ---
	sqlite3_prepare_v2 :: proc(db: rawptr, sql: cstring, n: c.int, stmt: ^rawptr, tail: rawptr) -> c.int ---
	sqlite3_bind_text :: proc(stmt: rawptr, i: c.int, s: cstring, n: c.int, destructor: rawptr) -> c.int ---
	sqlite3_step :: proc(stmt: rawptr) -> c.int ---
	sqlite3_column_count :: proc(stmt: rawptr) -> c.int ---
	sqlite3_column_name :: proc(stmt: rawptr, i: c.int) -> cstring ---
	sqlite3_column_text :: proc(stmt: rawptr, i: c.int) -> cstring ---
	sqlite3_column_bytes :: proc(stmt: rawptr, i: c.int) -> c.int ---
	sqlite3_finalize :: proc(stmt: rawptr) -> c.int ---
	sqlite3_errmsg :: proc(db: rawptr) -> cstring ---
}

db: rawptr
Row :: map[string]string
cs :: strings.clone_to_cstring

// Stop on storage failure. Never issue a prompt if its dispatch cannot be committed.
check_db :: proc(rc: c.int) {
	if rc != 0 {
		fmt.eprintln("sqlite", sqlite3_errmsg(db))
		os.exit(1)
	}
}

query :: proc(sql: cstring, args: ..string) -> (rows: [dynamic]Row) {
	stmt: rawptr
	check_db(sqlite3_prepare_v2(db, sql, -1, &stmt, nil))
	defer sqlite3_finalize(stmt)
	for s, i in args {
		check_db(sqlite3_bind_text(stmt, c.int(i + 1), cs(s), c.int(len(s)), nil))
	}
	for {
		rc := sqlite3_step(stmt)
		if rc == 101 {break}
		if rc != 100 {check_db(rc)}
		r := make(Row)
		for j: c.int = 0; j < sqlite3_column_count(stmt); j += 1 {
			key := strings.clone(string(sqlite3_column_name(stmt, j)))
			ptr := sqlite3_column_text(stmt, j)
			n := int(sqlite3_column_bytes(stmt, j))
			r[key] = strings.clone(string(([^]byte)(ptr)[:n]))
		}
		append(&rows, r)
	}
	return
}

one :: proc(sql: cstring, args: ..string) -> Row {
	rows := query(sql, ..args)
	if len(rows) == 0 {return nil}
	return rows[0]
}

encode :: proc(value: any) -> string {
	b, err := json.marshal(value)
	assert(err == nil)
	return string(b)
}

decode :: proc(s: string) -> json.Value {
	v, err := json.parse_string(s, .JSON, true)
	if err != nil {return nil}
	return v
}

open_store :: proc() {
	check_db(sqlite3_open("pai.db", &db))
	query("pragma journal_mode=WAL")
	query("pragma synchronous=FULL")
	query("begin immediate")
	query(
		`create table if not exists sessions(
		id text primary key, cwd text, parent text, program text, argv text,
		native text default '', can_load integer default 0, commands text default '[]',
		status text default 'starting', error text default '')`,
	)
	query(
		`create table if not exists turns(
		turn integer primary key, id text, sender text, prompt text, status text default 'queued',
		result text default '', reason text default '')`,
	)
	query(
		`create table if not exists receipts(
		id text, sender text, key text, turn integer, primary key(id,sender,key))`,
	)
	query("create index if not exists mailbox on turns(id,status,turn)")
	query("create index if not exists history on turns(id,turn)")
	query(
		`create table if not exists events(
		seq integer primary key, id text, turn integer, kind text, detail text,
		at integer default (unixepoch()))`,
	)
	query("create index if not exists timeline on events(id,seq)")
	query("create temp table pending(ticket integer primary key, id text, rpc text, params text)")
	query(
		`insert into events(id,turn,kind,detail)
		select id,turn,'uncertain','daemon restarted' from turns where status in ('running','cancelling')`,
	)
	query(
		"update turns set status='uncertain', reason='daemon restarted' where status in ('running','cancelling')",
	)
	query(
		"update sessions set status='offline', commands='[]', error='daemon restarted' where status not in ('offline','failed')",
	)
	query("commit")
}

event :: proc(id, turn, kind: string, detail := "") {
	query("insert into events(id,turn,kind,detail) values(?,?,?,?)", id, turn, kind, detail)
	changed = true
}

session :: proc(id, cwd: string) -> Row {
	return one("select * from sessions where id=? and cwd=?", id, cwd)
}

get_turn :: proc(id, turn: string) -> Row {
	return one(
		`select *,id||':'||turn as ref from turns where id=? and (?='' or turn=?)
		order by turn desc limit 1`,
		id,
		turn,
		turn,
	)
}

enqueue :: proc(id, sender, prompt: string, key := "") -> string {
	t :=
		one("insert into turns(id,sender,prompt) values(?,?,?) returning turn", id, sender, prompt)["turn"]
	if key != "" {query("insert into receipts values(?,?,?,?)", id, sender, key, t)}
	event(id, t, "queued", sender)
	return cat(id, ":", t)
}

finish :: proc(x: ^Peer, status, reason: string) {
	t := dec(x.turn)
	query(
		"update turns set status=?,reason=?,result=? where turn=?",
		status,
		reason,
		string(x.answer[:]),
		t,
	)
	query("delete from pending where id=?", x.sid)
	event(x.sid, t, status, reason)
	x.turn = 0
	clear(&x.answer)
}

offline :: proc(x: ^Peer, why: string) {
	query("begin")
	if x.turn != 0 {finish(x, "uncertain", why)}
	status := "offline" if x.native != "" else "failed"
	query("update sessions set status=?,error=?,commands='[]' where id=?", status, why, x.sid)
	event(x.sid, "", status, why)
	query("commit")
}

clip :: proc(s: string, limit: int) -> string {
	n := limit
	if len(s) <= n {return s}
	for n > 0 && s[n] & 0xc0 == 0x80 {n -= 1}
	return cat(s[:n], "…")
}
