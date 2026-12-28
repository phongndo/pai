package pai

import "core:os"
import p "core:sys/posix"

main :: proc() {
	context.allocator = context.temp_allocator
	p.signal(.SIGPIPE, auto_cast p.SIG_IGN)
	if len(os.args) == 2 && os.args[1] == "--daemon" {
		serve()
		return
	}
	cli(os.args[1:])
}
