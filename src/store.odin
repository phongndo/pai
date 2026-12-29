package pai

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"

// Linux packages embed SQLite. macOS uses the OS library.
when #config(STATIC_SQLITE, false) {
	foreign import sqlite "system:c"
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
	sqlite3_blob_open :: proc(db: rawptr, schema, table, column: cstring, row: i64, write: c.int, blob: ^rawptr) -> c.int ---
	sqlite3_blob_bytes :: proc(blob: rawptr) -> c.int ---
	sqlite3_blob_read :: proc(blob, dst: rawptr, n, offset: c.int) -> c.int ---
	sqlite3_blob_close :: proc(blob: rawptr) -> c.int ---
	sqlite3_reset :: proc(stmt: rawptr) -> c.int ---
	sqlite3_clear_bindings :: proc(stmt: rawptr) -> c.int ---
	sqlite3_exec :: proc(db: rawptr, sql: cstring, callback, data, error: rawptr) -> c.int ---
	sqlite3_errmsg :: proc(db: rawptr) -> cstring ---
}

db: rawptr
statements: map[string]rawptr
Row :: map[string]string
cs :: strings.clone_to_cstring

// Tool progress remains in the full feed. No named subscription or hook
// matches it. Use the identical predicate for SQLite's partial index.
NON_TOOL :: "kind not in ('tool_call','tool_call_update')"

// Stop on storage failure. Never issue a prompt if its dispatch cannot be committed.
check_db :: proc(rc: c.int) {
	if rc != 0 {
		fmt.eprintln("sqlite", sqlite3_errmsg(db))
		os.exit(1)
	}
}

query :: proc(sql: cstring, args: ..string) -> (rows: [dynamic]Row) {
	// Only constant SQL enters this cache. The single event loop runs each
	// statement to completion before the next call. Bound data is borrowed
	// until clear_bindings, before the dispatch arena is reset.
	stmt := statements[string(sql)]
	if stmt == nil {
		check_db(sqlite3_prepare_v2(db, sql, -1, &stmt, nil))
		statements[string(sql)] = stmt
	}
	defer {
		check_db(sqlite3_reset(stmt))
		check_db(sqlite3_clear_bindings(stmt))
	}
	for s, i in args {
		ptr := cstring(raw_data(s)) if len(s) != 0 else cstring("")
		check_db(sqlite3_bind_text(stmt, c.int(i + 1), ptr, c.int(len(s)), nil))
	}
	for {
		rc := sqlite3_step(stmt)
		if rc == 101 {break}
		if rc != 100 {check_db(rc)}
		r := make(Row, int(sqlite3_column_count(stmt)))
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

open_store :: proc() {
	check_db(sqlite3_open("pai.db", &db))
	statements = make(map[string]rawptr, 48, heap)
	// Startup DDL runs once. Only recurring statements enter the cache.
	check_db(
		sqlite3_exec(
			db,
			`
		pragma journal_mode=WAL;
		pragma synchronous=FULL;
		pragma cache_size=-512;
		begin immediate;
		create table if not exists sessions(
			id text primary key, cwd text, parent text, program text, argv text,
			native text default '', can_load integer default 0, commands text default '[]',
			status text default 'starting', error text default '');
		create table if not exists turns(
			turn integer primary key, id text, sender text, prompt text, status text default 'queued',
			result text default '', reason text default '');
		create table if not exists settings(
			id text primary key, requested_model text default '', requested_effort text default '',
			model text default '', effort text default '', options text default '[]');
		create table if not exists creations(
			cwd text,sender text,key text,signature text,id text,ref text,primary key(cwd,sender,key));
		create table if not exists receipts(
			id text, sender text, key text, turn integer, primary key(id,sender,key));
		create index if not exists mailbox on turns(id,status,turn);
		create index if not exists backlog on turns(turn) where status='queued';
        create index if not exists history on turns(id,turn);
		create table if not exists events(
			seq integer primary key, id text, turn integer, kind text, detail text,
			at integer default (unixepoch()));
		create table if not exists notices(id text, sender text, key text, seq integer, primary key(id,sender,key));
        create index if not exists by_turn on events(id,turn);
        create index if not exists timeline on events(id,seq);
        create index if not exists signals on events(id,seq) where ` +
			NON_TOOL +
			`;
        create index if not exists turn_signals on events(id,turn,kind) where ` +
			NON_TOOL +
			`;
        create index if not exists tool_starts on events(id,turn) where kind='tool_call';
        create index if not exists reports on events(id) where kind='context';
		create temp table pending(ticket integer primary key, id text not null, turn integer not null, rpc text not null, params text not null, kind text not null, unique(id,rpc));
		create unique index if not exists one_active on turns(id)
			where status in ('running','cancelling');
		-- Persistent guards also apply to databases made by older Pai builds.
		create trigger if not exists turn_insert before insert on turns
			when new.status is not 'queued' or not exists (select 1 from sessions where id=new.id)
			begin select raise(abort,'invalid new turn'); end;
		create trigger if not exists turn_edge before update of status on turns
			when old.status is null or new.status is null or not (
			(old.status='queued' and new.status in ('running','failed','cancelled')) or
			(old.status='running' and new.status='cancelling') or
			(old.status in ('running','cancelling') and new.status in ('done','cancelled','incomplete','failed','uncertain')))
			begin select raise(abort,'invalid turn transition'); end;
	`,
			nil,
			nil,
			nil,
		),
	)
	// Additive migration under the same lock as recovery. No transcript
	// rewrite and no assumptions about the contents of old error strings.
	if one("select name from pragma_table_info('sessions') where name='failure'") == nil {
		query("alter table sessions add column failure text default ''")
		query("alter table sessions add column protocol integer default 0")
		query("alter table turns add column failure text default ''")
		query("alter table events add column data text default ''")
	}
	if one("select name from pragma_table_info('turns') where name='kind'") == nil {
		query(
			"alter table turns add column kind text not null default 'prompt' check(kind in ('prompt','compact'))",
		)
	}
	if one("select name from pragma_table_info('turns') where name='pruned'") == nil {
		query("alter table turns add column pruned text not null default ''")
	}
	// A derived, integer-only timeline keeps project pages independent of
	// mailbox count. Build once in the migration transaction. Persistent
	// triggers keep it current even if an older Pai writes to this store.
	if one("select 1 from sqlite_master where type='table' and name='project_turns'") == nil {
		query("create table projects(project integer primary key,cwd text unique not null)")
		query(
			"create table project_turns(project integer,turn integer,primary key(project,turn)) without rowid",
		)
		query("insert into projects(cwd) select distinct cwd from sessions where cwd is not null")
		query(
			`insert into project_turns select p.project,t.turn from turns t
			join sessions s on s.id=t.id join projects p on p.cwd=s.cwd where t.pruned=''`,
		)
		query(
			`create trigger index_project after insert on sessions begin
			insert or ignore into projects(cwd) values(new.cwd); end`,
		)
		query(
			`create trigger index_turn after insert on turns when new.pruned='' begin
			insert into project_turns select p.project,new.turn from sessions s
			join projects p on p.cwd=s.cwd where s.id=new.id; end`,
		)
		query(
			`create trigger unindex_turn after update of pruned on turns when new.pruned!='' begin
			delete from project_turns where turn=new.turn and project=(
				select p.project from sessions s join projects p on p.cwd=s.cwd where s.id=new.id
			); end`,
		)
	}
	query("create index if not exists unpruned on turns(id,turn) where pruned=''")
	if one("select name from pragma_table_info('sessions') where name='driver'") == nil {
		query(
			"alter table sessions add column driver text not null default 'acp' check(driver in ('acp','codex','claude','pi'))",
		)
	}
	if one("select name from pragma_table_info('sessions') where name='name'") == nil {
		query("alter table sessions add column name text not null default ''")
		query("alter table sessions add column objective text not null default ''")
	}
	query("create unique index if not exists named on sessions(cwd,name) where name!=''")
	if one("select name from pragma_table_info('sessions') where name='group_label'") == nil {
		query("alter table sessions add column group_label text not null default ''")
	}
	if one("select name from pragma_table_info('turns') where name='final_start'") == nil {
		query("alter table turns add column final_start integer not null default -1")
	}
	if one("select name from pragma_table_info('turns') where name='projection'") == nil {
		query("alter table turns add column projection text not null default 'excerpt'")
	}
	query("create index if not exists grouped on sessions(cwd,group_label) where group_label!=''")

	query("create index if not exists children_by_parent on sessions(parent)")
	if one("select name from pragma_table_info('sessions') where name='fork_id'") == nil {
		query("alter table sessions add column fork_id text not null default ''")
	}
	query(
		"update sessions set failure=? where status not in ('offline','failed')",
		encode(problem(.transport_error, "daemon restarted")),
	)
	check_db(
		sqlite3_exec(
			db,
			`
		create table if not exists settling(id text primary key);
        create temp trigger check_parent after update of status on turns
          when new.status not in ('queued','running','cancelling')
          begin insert or ignore into settling select parent from sessions where id=new.id and parent!='';end;
        create table if not exists presence(id text primary key,cwd text,harness text,last_event text,seen integer);
        create index if not exists last_seen on presence(cwd,seen desc,id);
        create temp view sources as select id,cwd,parent,group_label from sessions union all select id,cwd,'','' from presence;
        create temp table reports(turn integer primary key,parent text,origin integer);
        create temp trigger abort_reports after update of status on turns
          when new.status in ('failed','cancelled','incomplete','uncertain','cancelling')
          begin
            -- Cancelled or never-dispatched work cannot start a paid follow-up.
            delete from reports where turn=new.turn and
              (old.status='queued' or new.status in ('cancelling','cancelled'));
            -- Dropping a queued follow-up does not cancel the current assignment.
            delete from reports where parent=new.id and old.status!='queued';
          end;
        create temp trigger drop_reports after update of status on sessions when new.status in ('offline','failed')
          begin delete from reports where parent=new.id;end;
        create temp view feed as select e.*, case kind
            when 'created' then 'session.created' when 'ready' then 'session.ready'
            when 'resumed' then 'session.resumed' when 'offline' then 'session.closed'
            when 'queued' then 'turn.queued' when 'running' then 'turn.started'
            when 'done' then 'turn.completed' when 'failed' then case when turn='' then 'session.failed' else 'turn.failed' end
            when 'uncertain' then 'turn.uncertain' when 'cancelled' then 'turn.cancelled' when 'incomplete' then 'turn.incomplete'
            when 'permission' then 'permission.requested' when 'question' then 'question.requested'
            when 'notification' then 'message.received' when 'children_settled' then 'children.settled'
            else kind end event from events e;
        create temp view signals_feed as select * from feed where ` +
			NON_TOOL +
			`;
        create table if not exists hooks(id integer primary key autoincrement,
            cwd text,topic text,program text,digest text,timeout integer,
            state text default 'ready',seq integer default 0,last_failure text default '',failure_seq integer default 0,
            unique(cwd,topic,program));
        create table if not exists outbox(hook integer,seq integer,id text,turn integer,at integer,
            primary key(hook,seq)) without rowid;
        -- Only the oldest pending event can start. A terminal result belongs
        -- to exactly that claim. Interrupted attempts pause the registration.
        create trigger if not exists hook_edge before update of state,seq on hooks
          when not coalesce((
            (old.state in ('ready','ok','failed','timeout','launch_failed') and
             new.state='running' and new.seq>old.seq and
             new.seq=(select min(seq) from outbox where hook=old.id)) or
            (old.state='running' and new.seq=old.seq and
             new.state in ('ok','failed','timeout','launch_failed','uncertain'))
          ),0)
          begin select raise(abort,'invalid hook transition'); end;
        update hooks set state='uncertain',last_failure='uncertain',failure_seq=seq where state='running';
        `,
			nil,
			nil,
			nil,
		),
	)
	configure_hooks()
	check_db(
		sqlite3_exec(
			db,
			`
        insert into events(id,turn,kind,detail)
            select id,turn,'uncertain' ,'daemon restarted' from turns where status in ('running','cancelling');
		update turns set status='uncertain', reason='daemon restarted' where status in ('running','cancelling');
		insert into events(id,turn,kind,detail)
			select id,'',case when native='' then 'failed' else 'offline' end,'daemon restarted'
			from sessions where status not in ('offline','failed');
		update sessions set status=case when native='' then 'failed' else 'offline' end,
			commands='[]', error='daemon restarted' where status not in ('offline','failed');
		-- Repair handoffs interrupted before session/new, including older databases.
		insert into events(id,turn,kind,detail)
			select t.id,t.turn,'failed',s.error from turns t join sessions s using(id)
			where s.status='failed' and t.status='queued';
		update turns set status='failed',(reason,failure)=(select error,failure from sessions s where s.id=turns.id)
			where status='queued' and id in (select id from sessions where status='failed');
		create temp trigger failed_start after update of status on sessions when new.status='failed'
			begin
				insert into events(id,turn,kind,detail)
					select id,turn,'failed',new.error from turns where id=new.id and status='queued';
				update turns set status='failed',reason=new.error,failure=new.failure where id=new.id and status='queued';
			end;
		-- Install this guard after recovery so previous versions' live status
		-- values are accepted on upgrade. Older binaries can still reopen the file.
		create temp trigger session_edge before update of status,native on sessions
			when (old.native!='' and new.native is not old.native) or not (
			(old.status='starting' and new.status='failed' and new.native='') or
			(old.status='starting' and new.status='idle' and new.native!='') or
			(old.status='offline' and new.status='starting' and old.can_load=1 and old.native!='') or
			(old.status in ('idle','starting') and new.status='offline' and new.native!=''))
			begin select raise(abort,'invalid session transition'); end;
		-- Session availability belongs to the session. Active work and permission
		-- status are projections, never a second writable copy of a turn state.
		create temp view visible as
			select s.rowid created,s.id,s.group_label,s.name,s.objective,s.native,s.parent,s.fork_id,s.cwd,s.program,s.error,s.failure,s.driver,s.protocol,s.can_load,s.commands,
			(select s.id||':'||turn from turns t where t.id=s.id and t.status in ('running','cancelling')) active_ref,
			(select count(*) from turns t where t.id=s.id and t.status='queued') queued,
			case when exists (select 1 from pending p where p.id=s.id) then (select kind from pending p where p.id=s.id order by ticket limit 1)
			else coalesce((select status from turns t where t.id=s.id
				and t.status in ('running','cancelling')),s.status) end as status
			from sessions s;
		create index if not exists workspace on sessions(cwd);
		commit;
	`,
			nil,
			nil,
			nil,
		),
	)
}

event :: proc(id, turn, kind: string, detail := "", data := "") {
	query(
		"insert into events(id,turn,kind,detail,data) values(?,?,?,?,?)",
		id,
		turn,
		kind,
		detail,
		data,
	)
	if event_watchers > 0 || (kind != "tool_call" && kind != "tool_call_update") {mark_dirty(id)}
}

session :: proc(id, cwd: string) -> Row {
	return one("select * from sessions where id=? and cwd=?", id, cwd)
}

// Measure a TEXT/BLOB column from SQLite's cell header without reading
// overflow pages into memory.
column_bytes :: proc(column: cstring, turn: int) -> int {
	blob: rawptr
	if sqlite3_blob_open(db, "main", "turns", column, i64(turn), 0, &blob) != 0 {return 0}
	defer check_db(sqlite3_blob_close(blob))
	return int(sqlite3_blob_bytes(blob))
}

// Read at most the supplied window. Never hold a SQLite transaction or
// page across poll. A changed length or invalid range ends only this read.
result_window :: proc(turn, offset: int, buf: []byte) -> (text: string, size: int, ok: bool) {
	blob: rawptr
	rc := sqlite3_blob_open(db, "main", "turns", "result", i64(turn), 0, &blob)
	if rc != 0 {
		// Legacy rows may have NULL results. Preserve the empty projection.
		if rc != 1 || offset != 0 {return "", 0, false}
		empty := one("select 1 from turns where turn=? and result is null", dec(turn)) != nil
		return "", 0, empty
	}
	defer check_db(sqlite3_blob_close(blob))
	size = int(sqlite3_blob_bytes(blob))
	if offset < 0 || offset > size {return "", 0, false}
	n := min(size - offset, len(buf))
	if n > 0 && sqlite3_blob_read(blob, raw_data(buf), c.int(n), c.int(offset)) != 0 {
		return "", 0, false
	}
	return string(buf[:n]), size, true
}

enqueue :: proc(id, sender, prompt: string, key := "", kind := "prompt") -> string {
	t :=
		one("insert into turns(id,sender,prompt,kind) values(?,?,?,?) returning turn", id, sender, prompt, kind)["turn"]
	if key != "" {query("insert into receipts values(?,?,?,?)", id, sender, key, t)}
	event(id, t, "queued", sender)
	return cat(id, ":", t)
}

Outcome :: enum {
	done,
	failed,
	incomplete,
	cancelled,
	uncertain,
}
outcomes := [Outcome]string {
	.done       = "done",
	.failed     = "failed",
	.incomplete = "incomplete",
	.cancelled  = "cancelled",
	.uncertain  = "uncertain",
}

finish :: proc(x: ^Agent, work: ^Running, outcome: Outcome, reason: string, failure := "") {
	t := dec(work.turn)
	status := outcomes[outcome]
	projection := "excerpt"
	if work.final_start > 0 && outcome == .done {projection = "final"}
	if f, ok := work.progress.(^Foreground); ok {
		for m in f.messages {
			if outcome == .done && len(strings.trim_space(string(m.text[:]))) > 0 {
				work.final_start = len(work.answer) + 1
				projection = "last_message"
			}
			append_answer(work, m.text[:])
		}
	} else if x.driver == .acp && outcome == .done {
		// ACP 1 lacks message IDs. An explicit worker-supplied marker
		// can straddle chunks. Never guess from prose or blank lines.
		marker :: "[[pai-final]]\n"
		answer := string(work.answer[:])
		if i := strings.last_index(answer, marker);
		   i >= 0 && len(strings.trim_space(answer[i + len(marker):])) > 0 {
			work.final_start = i + len(marker) + 1
			projection = "marked"
		}
	}
	query(
		"update turns set status=?,reason=?,result=?,failure=?,final_start=?,projection=? where turn=? and id=?",
		status,
		reason,
		string(work.answer[:]),
		failure,
		dec(work.final_start - 1),
		projection,
		t,
		x.sid,
	)
	query("delete from pending where id=?", x.sid)
	event(x.sid, t, status, reason)
	if f, ok := work.progress.(^Foreground); ok {release_foreground(f)}
	if t, ok := work.progress.(Codex_Work); ok {
		if t.steer_seq != 0 {event(x.sid, dec(work.turn), "steer_uncertain", dec(t.steer_seq))}
		delete(t.id, heap)
	}
	delete(work.answer); release_large(work.large)
	x.state = Idle{}
}

offline :: proc(x: ^Agent, why: string, fault := Fault.transport_error, rpc: Val = nil) {
	query("begin")
	if work := active(x); work != nil {finish(x, work, .uncertain, why)}
	// The in-memory ID may be provisional while setting up a new model.
	status :=
		"offline" if one("select native from sessions where id=?", x.sid)["native"] != "" else "failed"
	failure := ""
	if fault != .none {failure = encode(problem(fault, why, rpc))}
	query(
		"update sessions set status=?,error=?,failure=?,commands='' where id=?",
		status,
		why,
		failure,
		x.sid,
	)
	event(x.sid, "", status, why)
	query("commit")
}

clip :: proc(s: string, limit: int) -> string {
	n := limit
	if len(s) <= n {return s}
	for n > 0 && s[n] & 0xc0 == 0x80 {n -= 1}
	return cat(s[:n], "…")
}
