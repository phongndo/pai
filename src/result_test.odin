#+test
package pai

import "base:runtime"
import "core:testing"

@(test)
read_ahead_budget :: proc(t: ^testing.T) {
	before := ahead_readers
	defer ahead_readers = before
	c: Client
	c.output.allocator = runtime.nil_allocator()
	for _ in 0 ..< AHEAD_LIMIT {try_read_ahead(&c)}
	testing.expect(t, c.ahead == nil)
	testing.expect(t, ahead_readers == before)

	c.output.allocator = context.allocator
	try_read_ahead(&c)
	defer free(c.ahead)
	testing.expect(t, c.ahead != nil)
	try_read_ahead(&c)
	testing.expect(t, ahead_readers == before + 1)
}
