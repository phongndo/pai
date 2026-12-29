#+feature dynamic-literals
package pai

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:mem/virtual"
import "core:strings"
import p "core:sys/posix"
import "core:time"

when ODIN_OS == .Darwin {
	foreign import sys "system:System"
} else {
	foreign import sys "system:c"
}

foreign sys {
	flock :: proc(fd: p.FD, operation: c.int) -> c.int ---
}

// Peers share transport, never protocol state. A nil state retires the
// endpoint after the current poll batch, keeping all poll indices stable.
Stream :: struct {
	fd, writer:       p.FD,
	slot, write_slot: int,
	input, output:    [dynamic]byte,
	input_arena:      ^virtual.Arena,
	sent:             int,
}
Reading :: struct {
	deadline: int,
}
Starting :: struct {
	sid, ref: string,
}
Waiting :: struct {
	caller_turn:                         int,
	refs:                                [dynamic]string,
	operator, result, brief, batch, all: bool,
	deadline:                            int,
}
Discovering :: struct {
	sid:      string,
	deadline: int,
}
event_watchers: int
Observing :: struct {
	sid, after, cwd, scope, filter, group: string,
	deadline:                              int,
}
Writing :: struct {
	deadline: int,
	pending:  union {
		Result_Cursor,
	},
}
Client :: struct {
	using io: Stream,
	shell:    Shell_Request,
	large:    ^virtual.Arena,
	ahead:    ^Read_Ahead,
	state:    union {
		Reading,
		Starting,
		Releasing,
		Waiting,
		Discovering,
		Observing,
		Writing,
	},
}

Initializing :: struct {
	deadline: int,
}
Opening_Stage :: enum {
	Setup,
	Model,
	Effort,
}
Opening :: struct {
	deadline: int,
	can_load: bool,
	snapshot: string,
	updates:  [dynamic]string,
	buffered: int,
	stage:    Opening_Stage,
}
Awaiting_Commands :: struct {
	deadline: int,
}
Idle :: struct {
	deadline: int,
}
Running :: struct {
	// One-based offset of the final message when the driver identifies it.
	final_start: int,
	// One-based offset of a trailing standalone ACP quota banner chunk.
	quota_start: int,
	turn:        int,
	answer:      [dynamic]byte,
	large:       ^virtual.Arena,
	// A nil progress record is the synchronous ACP v1 prompt.
	progress:    union {
		^Foreground,
		Codex_Work,
		Pi_Work,
		Claude_Work,
	},
}
Cancelling :: struct {
	work:     Running,
	deadline: int,
}
Agent :: struct {
	using io:    Stream,
	pid:         p.pid_t,
	sid, native: string,
	resuming:    bool,
	rpc:         int,
	protocol:    int,
	driver:      Driver,
	account:     enum {
		Unknown,
		Present,
		Required,
		Optional,
	},
	stats_turn:  int,
	state:       union {
		Initializing,
		Opening,
		Awaiting_Commands,
		Idle,
		Running,
		Cancelling,
	},
}

Peer :: union #no_nil {
	^Client,
	^Agent,
}
peers: [dynamic]Peer
// Borrow each live worker's stable key until retire. No scan of clients or
// unrelated harnesses for every outstanding target of a batch wait.
agents: map[string]^Agent
heap: runtime.Allocator
start_tick: time.Tick
// A change can wake another client after the publishing peer has retired.
dirty: map[string]bool

ms :: proc() -> int {return int(time.tick_since(start_tick) / time.Millisecond)}
keep :: proc(s: string) -> string {return strings.clone(s, heap)}

mark_dirty :: proc(id: string) {
	if id not_in dirty {dirty[keep(id)] = true}
}

active :: proc(x: ^Agent) -> ^Running {
	switch &s in x.state {
	case Running:
		return &s
	case Cancelling:
		return &s.work
	case Initializing, Opening, Awaiting_Commands, Idle, nil:
		return nil
	}
	unreachable()
}

stream :: proc(peer: Peer) -> ^Stream {
	switch x in peer {
	case ^Client:
		return &x.io
	case ^Agent:
		return &x.io
	}
	unreachable()
}

// Zero means no timeout, -1 means retired.
deadline :: proc(peer: Peer) -> int {
	switch x in peer {
	case ^Client:
		switch s in x.state {
		case Reading:
			return s.deadline
		case Starting, Releasing:
			return 0 // The adapter owns the setup deadline.
		case Waiting:
			return s.deadline
		case Discovering:
			return s.deadline
		case Observing:
			return s.deadline
		case Writing:
			return s.deadline
		case nil:
			return -1
		}
	case ^Agent:
		switch s in x.state {
		case Initializing:
			return s.deadline
		case Opening:
			return s.deadline
		case Cancelling:
			return s.deadline
		case Awaiting_Commands:
			return s.deadline
		case Idle:
			return s.deadline
		case Running:
			switch progress in s.progress {
			case ^Foreground:
				if end, ok := progress.activity.(Ended); ok {return end.deadline}
			case Pi_Work:
				return progress.deadline
			case Codex_Work:
				return progress.deadline
			case Claude_Work, nil:
			}
			return 0
		case nil:
			return -1
		}
	}
	unreachable()
}

configure :: proc(fd: p.FD) {
	if p.fcntl(fd, .SETFD, c.int(p.FD_CLOEXEC)) != 0 ||
	   p.fcntl(fd, .SETFL, c.int(p.O_NONBLOCK)) != 0 {
		panic("cannot configure socket")
	}
}

attach :: proc(io: ^Stream, fd: p.FD) {
	configure(fd)
	io.fd = fd
	io.writer = fd
	io.input.allocator = heap
	io.output.allocator = heap
}

agent :: proc(sid: string) -> ^Agent {return agents[sid]}

release_wait :: proc(c: ^Client) {
	switch s in c.state {
	case Starting:
		delete(s.sid, heap)
		delete(s.ref, heap)
	case Discovering:
		delete(s.sid, heap)
	case Observing:
		if s.filter == "" {event_watchers -= 1}
		delete(s.after, heap)
		delete(s.cwd, heap)
		delete(s.scope, heap)
		delete(s.filter, heap); delete(s.group, heap)
		delete(s.sid, heap)
	case Waiting:
		for ref in s.refs {delete(ref, heap)}
		delete(s.refs)
	case Reading, Releasing, Writing, nil:
	}
}

drop :: proc(peer: Peer) {
	io := stream(peer)
	if io.fd >= 0 {p.close(io.fd)}
	discard_input(io)
	delete(io.output)
	switch x in peer {
	case ^Agent:
		delete(x.sid, heap)
		delete(x.native, heap)
		free(x, heap)
	case ^Client:
		if x.ahead != nil {ahead_readers -= 1}
		release_large(x.large)
		delete(x.shell.cmd, heap)
		free(x, heap)
	}
}

write_line :: proc(io: ^Stream, msg: string) {
	if io.sent > 0 {
		copy(io.output[:], io.output[io.sent:])
		resize(&io.output, len(io.output) - io.sent)
		io.sent = 0
	}
	append(&io.output, ..transmute([]byte)msg)
	append(&io.output, '\n')
}

// A large bounded buffer gets its own VM reservation. Reserve once
// and populate pages only as chunks arrive. State moves (including
// cancellation) keep allocator addresses stable.
large_buffer :: proc(buf: ^[dynamic]byte, n: int) -> ^virtual.Arena {
	arena := new(virtual.Arena, heap)
	arena.flags = {.Single_Thread}
	old := buf^
	buf^ = make([dynamic]byte, 0, n, virtual.arena_allocator(arena))
	append(buf, ..old[:])
	delete(old)
	return arena
}
release_large :: proc(arena: ^virtual.Arena) {
	if arena != nil {virtual.arena_destroy(arena); free(arena, heap)}
}

discard_input :: proc(io: ^Stream) {
	delete(io.input)
	release_large(io.input_arena)
	io.input_arena = nil
	io.input = make([dynamic]byte, 0, 0, heap)
}
append_answer :: proc(w: ^Running, data: []byte) {
	if w.large == nil && len(w.answer) + len(data) >= 128 * 1024 {
		w.large = large_buffer(&w.answer, 1024 * 1024)
	}
	append(&w.answer, ..data)
}

reply :: proc(c: ^Client, payload: Obj, code := 0) {
	data := payload
	data["schema_version"] = i64(1)
	// A reply can borrow the waiter's exact reference until serialization.
	if c.shell.enabled {
		shell_reply(c, data, code)
	} else {
		// Serialize directly into the socket queue. Account for unescaped
		// payload bytes up front. The builder can still grow for escapes.
		size := len(str(data["result"]))
		for item in arr(data["turns"]) {
			t := obj(item)
			size += len(str(t["prompt"])) + len(str(t["result"]))
		}
		if size >=
		   128 *
			   1024 {c.large = large_buffer(&c.output, size + 2048)} else {reserve(&c.output, size + 512)}
		append(&c.output, byte('0' + code))
		builder := strings.Builder {
			buf = c.output,
		}
		err := json.marshal_to_builder(&builder, data)
		assert(err == nil)
		c.output = builder.buf
		append(&c.output, '\n')
	}
	begin_write(c)
}

begin_write :: proc(c: ^Client) {
	release_wait(c)
	c.state = Writing {
		deadline = ms() + 10000,
	}
}

fail :: proc(c: ^Client, msg: string, code := 1, fault := Fault.invalid_request) {
	reply(c, Obj{"error" = problem(fault, msg)}, code)
}

disconnect :: proc(peer: Peer, why: string, fault := Fault.protocol_error, rpc: Val = nil) {
	switch x in peer {
	case ^Agent:
		offline(x, why, fault, rpc)
		retire(x, false)
	case ^Client:
		release_wait(x)
		x.state = nil
	}
}

launch :: proc(s: Row, environment: []string) -> ^Agent {
	argv, envp: [dynamic]cstring
	driver, ok := driver_kind(s["driver"])
	if !ok {return nil}
	for a in arr(decode(s["argv"])) {append(&argv, cs(str(a)))}
	provisional := native_args(driver, s, &argv)
	if len(argv) == 0 {return nil}
	append(&argv, nil)
	for e in environment {
		if !strings.has_prefix(e, "PAI_SESSION=") && !strings.has_prefix(e, "PAI_PARENT=") {
			append(&envp, cs(e))
		}
	}
	append(&envp, cs(cat("PAI_SESSION=", s["id"])), cs(cat("PAI_PARENT=", s["parent"])), nil)
	cwd := cs(s["cwd"])
	// Native programs can change stdin flags without changing stdout.
	input, output: [2]p.FD
	if p.pipe(&input) != .OK {return nil}
	if p.pipe(&output) != .OK {
		for fd in input {p.close(fd)}
		return nil
	}
	pid := p.fork()
	if pid == 0 {
		p.setpgid(0, 0)
		p.signal(.SIGPIPE, auto_cast p.SIG_DFL)
		p.signal(.SIGTERM, auto_cast p.SIG_DFL)
		if p.chdir(cwd) != .OK ||
		   p.dup2(input[0], 0) < 0 ||
		   p.dup2(output[1], 1) < 0 {p._exit(126)}
		for fd in input {p.close(fd)}
		for fd in output {p.close(fd)}
		p.execve(argv[0], raw_data(argv[:]), raw_data(envp[:]))
		p._exit(127)
	}
	p.close(input[0])
	p.close(output[1])
	if pid < 0 {
		p.close(input[1])
		p.close(output[0])
		return nil
	}
	p.setpgid(pid, pid)
	x := new(Agent, heap)
	attach(&x.io, output[0])
	configure(input[1])
	x.writer = input[1]
	append(&peers, x)
	x.pid = pid
	x.sid = keep(s["id"])
	agents[x.sid] = x
	x.native = keep(s["native"])
	x.resuming = s["native"] != ""
	x.driver = driver
	x.state = Initializing{ms() + 60000}
	if driver != .acp {native_start(x, provisional); return x}
	request(
		x,
		"initialize",
		Obj {
			"protocolVersion" = i64(2),
			"capabilities" = make(Obj),
			"info" = Obj{"name" = "pai", "version" = VERSION},
			"clientCapabilities" = make(Obj),
			"clientInfo" = Obj{"name" = "pai", "version" = VERSION},
		},
	)
	return x
}

transient :: proc() -> bool {
	err := p.errno()
	return err == .EINTR || err == .EAGAIN
}

// Partial writes advance a cursor. Compact only on a new append and never
// retain a large message in an idle connection.
flush :: proc(peer: Peer, io: ^Stream) {
	bytes := io.output[io.sent:]
	n := p.write(io.writer, raw_data(bytes), c.size_t(len(bytes)))
	if n < 0 {
		if !transient() {disconnect(peer, "write failed", .transport_error)}
		return
	}
	io.sent += int(n)
	if io.sent == len(io.output) {
		io.sent = 0
		clear(&io.output)
		if c, ok := peer.(^Client); ok {
			w := &c.state.(Writing)
			if cursor, more := w.pending.(Result_Cursor); more {
				continue_result(c, cursor)
				return
			}
			c.state = nil
			return
		}
		if cap(io.output) > 16384 {delete(io.output); io.output = make([dynamic]byte, 0, 0, heap)}
	}
}

// A progress handler may append events, but cannot reply, disconnect or
// transition a turn. All other frames run after the batch commits.
record_progress :: proc(x: ^Agent, m: Obj, batch: ^bool) -> bool {
	w := active(x)
	if w == nil && x.driver != .acp {return false}
	switch x.driver {
	case .codex:
		return codex_progress(x, w, m, batch)
	case .claude:
		return claude_progress(x, w, m, batch)
	case .pi:
		return pi_progress(x, w, m, batch)
	case .acp:
		return acp_progress(x, w, m, batch)
	}
	unreachable()
}

begin_progress :: proc(batch: ^bool) {
	if !batch^ {query("begin"); batch^ = true}
}

read_frames :: proc(peer: Peer, io: ^Stream) {
	buf: [16384]byte
	n := p.read(io.fd, &buf[0], len(buf))
	if n < 0 && transient() {return}
	if n <= 0 {
		disconnect(peer, "harness disconnected", .transport_error)
		return
	}
	start := len(io.input)
	// Growing a multi-frame buffer through malloc can pin every previous
	// size class after a burst. Reserve address space only as needed.
	if io.input_arena == nil && start + int(n) > len(buf) {
		io.input_arena = large_buffer(&io.input, MAX_FRAME + len(buf))
	}
	append(&io.input, ..buf[:n])
	if c, client := peer.(^Client); client && io.input[0] == 'P' {
		shell_request(c)
		return
	}
	consumed := 0
	batch := false
	for b, i in io.input[start:] {
		if b != '\n' {continue}
		end := start + i
		line := string(io.input[consumed:end])
		consumed = end + 1
		if len(line) > MAX_FRAME {
			if batch {query("commit")}
			disconnect(peer, "oversized frame")
			return
		}
		switch x in peer {
		case ^Client:
			r: Request
			if json.unmarshal_string(line, &r, .JSON) != nil {
				fail(x, "invalid request", 2)
			} else if !unpack_wire(&r) {
				fail(x, "incompatible client, update Pai", 2, .daemon_incompatible)
			} else {
				handle(x, r)
			}
			discard_input(io)
			return
		case ^Agent:
			if len(line) == 0 {continue}
			m := obj(decode(line))
			if record_progress(x, m, &batch) {continue}
			if batch {query("commit"); batch = false}
			if x.driver == .acp {receive(x, m)} else {native_receive(x, m)}
			if x.state == nil {return}
			if len(io.output) - io.sent >
			   MAX_FRAME {disconnect(x, "harness write backlog exceeded"); return}
		}
	}
	if batch {query("commit")}
	if consumed > 0 {
		copy(io.input[:], io.input[consumed:])
		resize(&io.input, len(io.input) - consumed)
	}
	if len(io.input) > MAX_FRAME {disconnect(peer, "oversized frame")}
	if len(io.input) == 0 && cap(io.input) > 16384 {
		discard_input(io)
	}
}

MAX_FRAME :: 4 * 1024 * 1024

// Entry from the poll loop only. No borrowed frames or query rows
// survive a dispatch, even if many peers are ready in the same batch.
io_ready :: proc(peer: Peer, events: p.Poll_Event) {
	defer free_all(context.temp_allocator)
	io := stream(peer)
	if events & {.IN, .HUP, .ERR, .NVAL} != {} {
		if c, ok := peer.(^Client); ok {
			if _, reading := c.state.(Reading); !reading {
				disconnect(peer, "client disconnected")
				return
			}
		}
		read_frames(peer, io)
		if deadline(peer) < 0 {return}
	}
	if len(io.output) > 0 {flush(peer, io)}
}

serve :: proc() {
	heap = runtime.heap_allocator()
	json.set_user_marshalers(new(map[typeid]json.User_Marshaler, heap))
	err := json.register_user_marshaler(typeid_of(string), write_json_text)
	assert(err == .None)
	// Keep a small scratch block across polls. Return burst allocations
	// directly to the OS instead of filling the process heap's free lists.
	scratch := virtual.Arena {
		flags = {.Single_Thread},
	}
	if virtual.arena_init_growing(&scratch, 128 * 1024) != nil {return}
	context.temp_allocator = virtual.arena_allocator(&scratch)
	context.allocator = context.temp_allocator
	// Use short relative socket names even when HOME is a long macOS temp path.
	st: p.stat_t
	if p.stat(".", &st) != .OK ||
	   st.st_uid != p.getuid() ||
	   st.st_mode & (p.S_IRWXG + p.S_IRWXO) != {} {return}
	p.umask(p.S_IRWXG + p.S_IRWXO)
	lock := p.open("daemon.lock", {.RDWR, .CREAT}, p.mode_t{.IRUSR, .IWUSR})
	if lock < 0 || flock(lock, 2 | 4) != 0 {return} 	// LOCK_EX | LOCK_NB
	if p.fcntl(lock, .SETFD, c.int(p.FD_CLOEXEC)) != 0 {return}
	p.ftruncate(lock, 0)
	id := dec(int(p.getpid()))
	p.write(lock, raw_data(id), c.size_t(len(id)))
	p.unlink("pai.sock")
	listener := p.socket(.UNIX, .STREAM)
	if listener < 0 {return}
	configure(listener)
	addr := address()
	if p.bind(listener, auto_cast &addr, size_of(addr)) != .OK ||
	   p.listen(listener, 128) != .OK {return}
	// Queue concurrent connects during recovery. Never accept a request
	// until storage is ready and crash recovery is committed.
	agents = make(map[string]^Agent, 16, heap)
	dirty = make(map[string]bool, 16, heap)
	invalid_limits = !load_limits()
	open_store()
	drain_parents()
	start_tick = time.tick_now()
	if p.pipe(&termination) != .OK {return}
	for fd in termination {configure(fd)}
	p.signal(.SIGTERM, terminate)
	children.allocator = heap; jobs.allocator = heap
	peers = make([dynamic]Peer, 0, 16, heap)
	fds := make([dynamic]p.pollfd, 0, 17, heap)
	for {
		// Compact live peers and rebuild poll slots together. A reply may
		// release a waiter but cannot add a peer during this pass.
		if len(dirty) > 0 {drain_reports(); drain_parents(); free_all(context.temp_allocator)}
		resize(&fds, 2)
		fds[1] = {
			fd     = termination[0],
			events = {.IN},
		}
		fds[0] = {
			fd     = listener,
			events = {.IN},
		}
		delay := -1
		now := ms()
		if hook_enabled {
			run_hooks(now)
			if len(jobs) > 0 || hook_pending {delay = 20}
		}
		if len(children) > 0 {
			reap(now)
			if len(children) > 0 {delay = 10}
		}
		live := 0
		for live < len(peers) {
			peer := peers[live]
			if len(dirty) > 0 {
				if c, ok := peer.(^Client); ok {
					wake(c)
					free_all(context.temp_allocator)
				}
			}
			at := deadline(peer)
			if at < 0 {
				unordered_remove(&peers, live)
				drop(peer)
				continue
			}
			live += 1
			io := stream(peer)
			io.slot = len(fds)
			io.write_slot = 0
			append(&fds, p.pollfd{fd = io.fd, events = {.IN}})
			if len(io.output) > 0 {
				if io.writer == io.fd {
					fds[io.slot].events += {.OUT}
				} else {
					io.write_slot = len(fds)
					append(&fds, p.pollfd{fd = io.writer, events = {.OUT}})
				}
			}
			if at > 0 {
				left := max(0, at - now)
				if delay < 0 || left < delay {delay = left}
			}
		}
		if len(dirty) > 0 {
			for sid in dirty {delete(sid, heap)}
			clear(&dirty)
		}
		free_all(context.temp_allocator)
		if p.poll(raw_data(fds[:]), p.nfds_t(len(fds)), c.int(delay)) < 0 {
			if transient() {continue}
			return
		}
		now = ms()
		if .IN in fds[1].revents {
			p.close(listener)
			shutdown()
			return
		}
		for i in 0 ..< live {
			peer := peers[i]
			if deadline(peer) < 0 {continue}
			io := stream(peer)
			events := fds[io.slot].revents
			if io.write_slot != 0 && fds[io.write_slot].revents != {} {events += {.OUT}}
			if events != {} {io_ready(peer, events)}
			if at := deadline(peer); at > 0 && now >= at {
				if c, ok := peer.(^Client); ok {
					switch _ in c.state {
					case Waiting, Discovering, Observing:
						fail(c, "wait timed out", 4, .wait_timeout)
						continue
					case Reading, Writing, Starting, Releasing, nil:
					}
				}
				if x, ok := peer.(^Agent); ok {
					if _, idle := x.state.(Idle); idle {
						// A pending child report is still work. Check only on expiry so
						// cancelling the child also restores normal idle cleanup.
						if one("select turn from reports where parent=? limit 1", x.sid) != nil {
							x.state = Idle{now + limits.idle_seconds * 1000}
							continue
						}
						offline(x, "idle release", .none)
						retire(x, true)
						continue
					}
					if _, waiting := x.state.(Awaiting_Commands); waiting {
						disconnect(
							x,
							"no command list after reload, queued commands retained",
							.agent_timeout,
						)
						continue
					}
				}
				disconnect(peer, "harness deadline expired", .agent_timeout)
			}
		}
		if .IN in fds[0].revents {
			// Bound each accept batch so a stream of new clients cannot
			// starve existing sessions. The socket is nonblocking.
			for _ in 0 ..< 16 {
				fd := p.accept(listener, nil, nil)
				if fd < 0 {break}
				c := new(Client, heap)
				attach(&c.io, fd)
				c.state = Reading{ms() + 10000}
				append(&peers, c)
				io_ready(c, {.IN})
			}
		}
	}
}
