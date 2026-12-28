#+feature dynamic-literals
package pai

import "base:runtime"
import "core:c"
import "core:encoding/json"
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

Phase :: enum {
	Client,
	Waiting,
	Reply,
	Initialize,
	Setup,
	Idle,
	Running,
	Cancelling,
	Dead,
}
Peer :: struct {
	fd:                    p.FD,
	pid:                   p.pid_t,
	phase:                 Phase,
	deadline:              int,
	input, output, answer: [dynamic]byte,
	sid, native:           string,
	turn, rpc:             int,
	refs:                  [dynamic]string,
}

peers: [dynamic]^Peer
heap: runtime.Allocator
start_tick: time.Tick
changed: bool

ms :: proc() -> int {return int(time.tick_since(start_tick) / time.Millisecond)}
keep :: proc(s: string) -> string {return strings.clone(s, heap)}

configure :: proc(fd: p.FD) {
	if p.fcntl(fd, .SETFD, c.int(p.FD_CLOEXEC)) != 0 ||
	   p.fcntl(fd, .SETFL, c.int(p.O_NONBLOCK)) != 0 {
		panic("cannot configure socket")
	}
}

attach :: proc(fd: p.FD) -> ^Peer {
	configure(fd)
	x := new(Peer, heap)
	x.fd = fd
	x.input = make([dynamic]byte, 0, 1024, heap)
	x.output = make([dynamic]byte, 0, 1024, heap)
	x.deadline = ms() + 10000
	append(&peers, x)
	return x
}

agent :: proc(sid: string) -> ^Peer {
	for x in peers {
		if x.pid != 0 && x.phase != .Dead && x.sid == sid {return x}
	}
	return nil
}

drop :: proc(x: ^Peer) {
	p.close(x.fd)
	if x.pid != 0 {
		// The child leads its own process group. Don't leave a blocked adapter alive.
		p.kill(-x.pid, .SIGKILL)
		p.kill(x.pid, .SIGKILL)
		p.waitpid(x.pid, nil, {})
	}
	for ref in x.refs {delete(ref, heap)}
	delete(x.refs)
	delete(x.input)
	delete(x.output)
	delete(x.answer)
	delete(x.sid, heap)
	delete(x.native, heap)
	free(x, heap)
}

write_line :: proc(x: ^Peer, msg: string) {
	append(&x.output, ..transmute([]byte)msg)
	append(&x.output, '\n')
}

reply :: proc(x: ^Peer, data: any, code := 0) {
	x.phase = .Reply
	x.deadline = ms() + 10000
	append(&x.output, byte('0' + code))
	write_line(x, encode(data))
}

fail :: proc(x: ^Peer, msg: string, code := 1) {
	reply(x, Row{"error" = msg}, code)
}

disconnect :: proc(x: ^Peer, why: string) {
	if x.pid != 0 {offline(x, why)}
	x.phase = .Dead
}

launch :: proc(s: Row, environment: []string) -> ^Peer {
	argv, envp: [dynamic]cstring
	for a in arr(decode(s["argv"])) {append(&argv, cs(str(a)))}
	if len(argv) == 0 {return nil}
	append(&argv, nil)
	for e in environment {
		if !strings.has_prefix(e, "PAI_SESSION=") && !strings.has_prefix(e, "PAI_PARENT=") {
			append(&envp, cs(e))
		}
	}
	append(&envp, cs(cat("PAI_SESSION=", s["id"])), cs(cat("PAI_PARENT=", s["parent"])), nil)
	cwd := cs(s["cwd"])
	fds: [2]p.FD
	if p.socketpair(.UNIX, .STREAM, .IP, &fds) != .OK {return nil}
	pid := p.fork()
	if pid == 0 {
		p.setpgid(0, 0)
		p.signal(.SIGPIPE, auto_cast p.SIG_DFL)
		p.close(fds[0])
		if p.chdir(cwd) != .OK || p.dup2(fds[1], 0) < 0 || p.dup2(fds[1], 1) < 0 {p._exit(126)}
		p.close(fds[1])
		p.execve(argv[0], raw_data(argv[:]), raw_data(envp[:]))
		p._exit(127)
	}
	p.close(fds[1])
	if pid < 0 {
		p.close(fds[0])
		return nil
	}
	p.setpgid(pid, pid)
	x := attach(fds[0])
	x.pid = pid
	x.sid = keep(s["id"])
	x.native = keep(s["native"])
	x.phase = .Initialize
	x.deadline = ms() + 60000
	x.answer = make([dynamic]byte, 0, 1024, heap)
	request(
		x,
		"initialize",
		Obj {
			"protocolVersion" = i64(1),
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

io_ready :: proc(x: ^Peer, events: p.Poll_Event) {
	if .OUT in events && len(x.output) > 0 {
		n := p.write(x.fd, raw_data(x.output[:]), c.size_t(len(x.output)))
		if n < 0 && !transient() {
			disconnect(x, "write failed")
			return
		}
		if n > 0 {
			copy(x.output[:], x.output[n:])
			resize(&x.output, len(x.output) - int(n))
			if len(x.output) == 0 && x.phase == .Reply {
				x.phase = .Dead
				return
			}
		}
	}
	if events & {.IN, .HUP, .ERR, .NVAL} == {} {return}
	buf: [16384]byte
	n := p.read(x.fd, &buf[0], len(buf))
	if n < 0 && transient() {return}
	if n <= 0 {
		disconnect(x, "ACP subprocess disconnected")
		return
	}
	if x.phase == .Waiting || x.phase == .Reply {
		x.phase = .Dead
		return
	}
	start := len(x.input)
	append(&x.input, ..buf[:n])
	if len(x.input) > 4 * 1024 * 1024 {
		disconnect(x, "oversized frame")
		return
	}
	consumed := 0
	for b, i in x.input[start:] {
		if b != '\n' {continue}
		end := start + i
		line := string(x.input[consumed:end])
		consumed = end + 1
		if x.phase == .Client {
			r: Request
			if json.unmarshal_string(line, &r, .JSON) != nil {
				fail(x, "invalid request", 2)
			} else {
				handle(x, r)
			}
			delete(x.input)
			x.input = nil
			return
		}
		if len(line) > 0 {receive(x, obj(decode(line)))}
		if len(x.output) > 4 * 1024 * 1024 &&
		   x.phase != .Dead {disconnect(x, "ACP write backlog exceeded")}
		if x.phase == .Dead {return}
	}
	if consumed > 0 {
		copy(x.input[:], x.input[consumed:])
		resize(&x.input, len(x.input) - consumed)
	}
}

serve :: proc() {
	heap = runtime.heap_allocator()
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
	open_store()
	p.unlink("pai.sock")
	listener := p.socket(.UNIX, .STREAM)
	if listener < 0 {return}
	configure(listener)
	addr := address()
	if p.bind(listener, auto_cast &addr, size_of(addr)) != .OK ||
	   p.listen(listener, 128) != .OK {return}
	start_tick = time.tick_now()
	peers = make([dynamic]^Peer, 0, 16, heap)
	for {
		// Only peers and their buffers outlive one pass through the event loop.
		free_all(context.temp_allocator)
		if changed {
			changed = false
			for x in peers {if x.phase == .Waiting {wake(x)}}
		}
		for i := len(peers) - 1; i >= 0; i -= 1 {
			if peers[i].phase == .Dead {
				drop(peers[i])
				unordered_remove(&peers, i)
			}
		}
		fds := make([]p.pollfd, len(peers) + 1)
		fds[0] = {
			fd     = listener,
			events = {.IN},
		}
		delay := -1
		now := ms()
		for x, i in peers {
			fds[i + 1] = {
				fd     = x.fd,
				events = {.IN},
			}
			if len(x.output) > 0 {fds[i + 1].events += {.OUT}}
			if x.deadline != 0 {
				left := max(0, x.deadline - now)
				if delay < 0 || left < delay {delay = left}
			}
		}
		if p.poll(raw_data(fds), p.nfds_t(len(fds)), c.int(delay)) < 0 {
			if transient() {continue}
			return
		}
		for f, i in fds[1:] {
			x := peers[i]
			if x.phase == .Dead {continue}
			if f.revents != {} {io_ready(x, f.revents)}
			if x.phase != .Dead && x.deadline != 0 && ms() >= x.deadline {
				if x.phase == .Waiting {
					fail(x, "wait timed out", 4)
				} else {
					disconnect(x, "ACP deadline expired")
				}
			}
		}
		if .IN in fds[0].revents {
			if fd := p.accept(listener, nil, nil); fd >= 0 {attach(fd)}
		}
	}
}
