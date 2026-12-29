#+feature dynamic-literals
package pai

import p "core:sys/posix"
import "core:time"

// Only the event loop owns processes. The signal handler wakes poll even if
// termination arrives just before poll enters the kernel.
termination: [2]p.FD

terminate :: proc "c" (_: p.Signal) {
	saved := p.errno()
	b: byte
	p.write(termination[1], &b, 1)
	p.set_errno(saved)
}

Releasing :: struct {
	pid: p.pid_t,
}

Child :: struct {
	pid:   p.pid_t,
	sid:   string,
	stage: enum {
		Eof,
		Term,
		Kill,
	},
	until: int,
}

children: [dynamic]Child

closing :: proc(id: string) -> bool {
	for child in children {
		if child.sid == id {return true}
	}
	return false
}

// A clean release sends EOF first. Faulted transports have already lost
// their protocol state and must stop before any more work is attempted.
retire :: proc(x: ^Agent, graceful: bool) {
	if s, ok := x.state.(Opening); ok {free_opening(s)}
	p.close(x.writer)
	p.close(x.fd)
	x.fd = -1
	delete_key(&agents, x.sid)
	x.state = nil
	child := Child {
		pid   = x.pid,
		until = ms() + 1000,
	}
	if graceful {
		child.sid = keep(x.sid)
	} else {
		p.kill(-x.pid, .SIGKILL)
		p.kill(x.pid, .SIGKILL)
		child.stage = .Kill
	}
	append(&children, child)
}

reap :: proc(now: int) {
	for i := len(children) - 1; i >= 0; i -= 1 {
		child := &children[i]
		rc := p.waitpid(child.pid, nil, {.NOHANG})
		if rc > 0 || (rc < 0 && p.errno() == .ECHILD) {
			if child.sid != "" {
				// Signal any remaining tools in this adapter's process group.
				if rc > 0 {p.kill(-child.pid, .SIGTERM)}
				for peer in peers {
					if c, ok := peer.(^Client); ok {
						if r, waiting := c.state.(Releasing); waiting && r.pid == child.pid {
							reply(c, Obj{"status" = "offline"})
						}
					}
				}
				delete(child.sid, heap)
			}
			unordered_remove(&children, i)
			continue
		}
		if now < child.until {continue}
		switch child.stage {
		case .Eof:
			p.kill(-child.pid, .SIGTERM)
			child.stage = .Term
			child.until = now + 500
		case .Term:
			p.kill(-child.pid, .SIGKILL)
			p.kill(child.pid, .SIGKILL)
			child.stage = .Kill
		case .Kill:
		}
	}
}

shutdown :: proc() {
	for job in jobs {p.kill(-job.pid, .SIGKILL); p.kill(job.pid, .SIGKILL)}
	for job in jobs {p.waitpid(job.pid, nil, {}); finish_job(job.id, .uncertain)}
	for peer in peers {
		if x, ok := peer.(^Agent); ok && x.state != nil {
			offline(x, "daemon stopping")
			retire(x, true)
		}
	}
	until := ms() + 2000
	for len(children) > 0 && ms() < until {
		reap(ms())
		time.sleep(10 * time.Millisecond)
	}
}
