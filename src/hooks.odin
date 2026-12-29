#+feature dynamic-literals
package pai

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import p "core:sys/posix"

// The outbox shares the event transaction. Its records are deliberately
// independent of prunable turn bodies. No event trigger or timer without hooks.
Hook_Job :: struct {
	pid:          p.pid_t,
	id, deadline: int,
	expired:      bool,
}
jobs: [dynamic]Hook_Job
hook_enabled, hook_pending: bool

configure_hooks :: proc() {
	hook_pending = true
	enabled := one("select id from hooks limit 1") != nil
	if enabled == hook_enabled {return}
	hook_enabled = enabled
	if !enabled {query("drop trigger if exists queue_hook"); return}
	query(
		`create temp trigger queue_hook after insert on events
        when new.` +
		NON_TOOL +
		`
        begin insert into outbox(hook,seq,id,turn,at)
            select h.id,new.seq,new.id,new.turn,new.at from hooks h
            join sources s on s.cwd=h.cwd join feed f on f.event=h.topic
            where s.id=new.id and f.seq=new.seq;
        end`,
	)
}

hook_digest :: proc(path: string) -> string {
	fd := p.open(cs(path), {.NOFOLLOW, .NONBLOCK})
	if fd < 0 {return ""}
	defer p.close(fd)
	st: p.stat_t
	if p.fstat(fd, &st) != .OK ||
	   !p.S_ISREG(st.st_mode) ||
	   st.st_size <= 0 ||
	   st.st_size > 1024 * 1024 ||
	   st.st_mode & {.IWGRP, .IWOTH} != {} {return ""}
	data := make([]byte, int(st.st_size) + 1)
	if p.read(fd, raw_data(data), c.size_t(len(data))) != c.ssize_t(st.st_size) {return ""}
	return fingerprint(string(data[:len(data) - 1]))
}

hook_request :: proc(a: []string, cwd, sender: string) -> Request {
	r := Request {
		cmd    = "hook",
		cwd    = cwd,
		sender = sender,
		limit  = 1,
	}
	if len(a) == 1 && a[0] == "ls" {r.mode = "ls"; return r}
	if len(a) == 2 &&
	   a[0] == "remove" &&
	   valid_turn(a[1]) {r.mode = "remove"; r.ticket = a[1]; return r}
	if (len(a) != 3 && len(a) != 5) ||
	   a[0] != "add" ||
	   !strings.contains(
			   a[2],
			   "/",
		   ) {die("use hook add EVENT ./PROGRAM [--timeout S], hook ls or hook remove ID")}
	r.mode = "add"; r.filter = a[1]; r.option = resolve(a[2], cwd); r.timeout = 10
	if r.option ==
	   "" {die(cat("executable not found or not executable: ", a[2]), 2, .executable_not_found)}
	if len(a) == 5 {
		if a[3] != "--timeout" || !valid_turn(a[4]) {die("expected --timeout 1..300")}
		r.timeout = num(a[4])
	}
	r.key = hook_digest(r.option)
	if r.key ==
	   "" {die("expected a regular executable up to 1 MiB, no symlinks or shared write access")}
	return r
}

manage_hooks :: proc(c: ^Client, r: Request) {
	if r.sender !=
	   "" {fail(c, "hook registration is operator only", 1, .permission_denied); return}
	switch r.mode {
	case "ls":
		rows := make(Arr)
		for row in query(`select id,topic event,program,timeout,state,seq,last_failure,failure_seq,
            (select count(*) from outbox o where o.hook=h.id) pending from hooks h where cwd=? order by id`, r.cwd) {
			append(&rows, public_row(row))
		}
		reply(c, Obj{"hooks" = rows})
	case "add":
		if !known_topic(r.filter) ||
		   r.filter == "completed" ||
		   r.filter == "blocked" ||
		   r.timeout < 1 ||
		   r.timeout > 300 ||
		   !strings.has_prefix(r.option, "/") ||
		   len(r.key) != 64 {
			fail(c, "expected exact hook topic, executable and timeout 1..300", 2); return
		}
		row := one(
			"select id,digest,timeout from hooks where cwd=? and topic=? and program=?",
			r.cwd,
			r.filter,
			r.option,
		)
		if row == nil {
			if num(one("select count(*) n from hooks")["n"]) >=
			   64 {fail(c, "hook limit reached", 1, .resource_limit); return}
			row = one(
				"insert into hooks(cwd,topic,program,digest,timeout) values(?,?,?,?,?) returning id",
				r.cwd,
				r.filter,
				r.option,
				r.key,
				dec(r.timeout),
			)
			configure_hooks()
		} else if row["digest"] != r.key || num(row["timeout"]) != r.timeout {
			fail(c, "hook changed, remove the old registration first", 2); return
		}
		reply(c, Obj{"id" = row["id"], "status" = "registered"})
	case "remove":
		h := one("select state from hooks where cwd=? and id=?", r.cwd, r.ticket)
		if h == nil {fail(c, "unknown hook", 3); return}
		if h["state"] == "running" {fail(c, "hook still running", 1, .session_busy); return}
		query("begin")
		query("delete from outbox where hook=?", r.ticket)
		query("delete from hooks where id=?", r.ticket)
		query("commit")
		configure_hooks()
		reply(c, Obj{"id" = r.ticket, "status" = "removed"})
	case:
		fail(c, "invalid hook command", 2)
	}
}

start_job :: proc(h: Row) -> p.pid_t {
	meta := Obj {
		"schema_version" = i64(1),
		"seq"            = h["seq"],
		"event"          = h["topic"],
		"id"             = h["id"],
		"at"             = h["at"],
		"turn"           = h["turn"],
	}
	if h["turn"] != "" {meta["ref"] = cat(h["id"], ":", h["turn"])}
	line := cat(encode(meta), "\n")
	home := os.getwd(context.allocator) or_else ""
	exe := os.get_executable_path(context.allocator) or_else ""
	split := strings.last_index_byte(exe, '/')
	if split < 0 || home == "" || len(line) > 512 {return -1}
	argv := [2]cstring{cs(h["program"]), nil}
	envp := [5]cstring {
		cs(cat("PATH=", exe[:split], ":/usr/bin:/bin")),
		cs(cat("PAI_HOME=", home)),
		cs(cat("PAI_HOOK=", h["hook"])),
		cs(cat("PAI_EVENT_SEQ=", h["seq"])),
		nil,
	}
	cwd := cs(h["cwd"])
	input: [2]p.FD
	if p.pipe(&input) != .OK {return -1}
	defer p.close(input[0])
	// At most PIPE_BUF bytes, written to an empty pipe before fork.
	n := p.write(input[1], raw_data(line), c.size_t(len(line)))
	p.close(input[1])
	if n != c.ssize_t(len(line)) {return -1}
	pid := p.fork()
	if pid == 0 {
		p.setpgid(0, 0)
		p.signal(.SIGTERM, auto_cast p.SIG_DFL)
		p.signal(.SIGPIPE, auto_cast p.SIG_DFL)
		p.alarm(c.uint(num(h["timeout"]) + 1))
		if p.chdir(cwd) != .OK || p.dup2(input[0], 0) < 0 {p._exit(126)}
		p.close(input[0])
		if hook_digest(h["program"]) != h["digest"] {p._exit(125)}
		p.execve(argv[0], raw_data(argv[:]), raw_data(envp[:]))
		p._exit(127)
	}
	if pid > 0 {p.setpgid(pid, pid)}
	return pid
}

Hook_Outcome :: enum {
	ok,
	failed,
	timeout,
	launch_failed,
	uncertain,
}

finish_job :: proc(id: int, outcome: Hook_Outcome) {
	if outcome == .ok {
		query("update hooks set state='ok' where id=?", dec(id))
	} else {
		state := fmt.tprint(outcome)
		query(
			"update hooks set state=?,last_failure=?,failure_seq=seq where id=?",
			state,
			state,
			dec(id),
		)
	}
	hook_pending = true
}

run_hooks :: proc(now: int) {
	for i := len(jobs) - 1; i >= 0; i -= 1 {
		job := &jobs[i]
		status: c.int
		rc := p.waitpid(job.pid, &status, {.NOHANG})
		if rc == 0 || (rc < 0 && p.errno() == .EINTR) {
			if !job.expired && now >= job.deadline {
				p.kill(-job.pid, .SIGKILL); p.kill(job.pid, .SIGKILL); job.expired = true
			}
			continue
		}
		state := Hook_Outcome.failed
		if job.expired {state = .timeout} else if rc < 0 {state = .uncertain} else if status == 0 {state = .ok}
		finish_job(job.id, state)
		unordered_remove(&jobs, i)
	}
	if !hook_pending && len(dirty) == 0 {return}
	hook_pending = false
	for h in query(`select o.*,h.program,h.topic,h.timeout,h.cwd,h.digest from hooks h
        join outbox o on o.hook=h.id and o.seq=(select min(seq) from outbox where hook=h.id)
        where h.state not in ('running','uncertain') order by o.seq,h.id limit 4`) {
		if len(jobs) >= 4 {break}
		// An interrupted external side effect is never retried automatically.
		query("begin")
		query("update hooks set state='running',seq=? where id=?", h["seq"], h["hook"])
		query("delete from outbox where hook=? and seq=?", h["hook"], h["seq"])
		query("commit")
		pid := start_job(h)
		id := num(h["hook"])
		if pid < 0 {finish_job(id, .launch_failed); continue}
		append(&jobs, Hook_Job{pid, id, now + num(h["timeout"]) * 1000, false})
	}
}
