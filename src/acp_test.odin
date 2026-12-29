#+test
package pai

import "core:strings"
import "core:testing"

@(test)
acp_quota_banner_detection :: proc(t: ^testing.T) {
	banner := "\n⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 1h3m20s.\n"
	testing.expect(t, acp_quota_banner(banner))
	testing.expect(t, acp_quota_banner("⚠ Quota reached."))
	testing.expect(t, acp_quota_banner("\n⚠️ Individual quota reached. Resets in 5m.\n"))

	pad := strings.repeat(" ", 260)
	defer delete(pad)
	padded := strings.concatenate({pad, "⚠ Quota reached.", pad})
	defer delete(padded)
	testing.expect(t, acp_quota_banner(padded))

	testing.expect(t, !acp_quota_banner("Review note:\n⚠ Individual quota reached."))
	testing.expect(t, !acp_quota_banner("Error: ⚠ Individual quota reached."))
	testing.expect(t, !acp_quota_banner("Individual quota reached."))
	long_pad := strings.repeat("x", 256)
	defer delete(long_pad)
	oversized := strings.concatenate({"⚠ quota reached. ", long_pad})
	defer delete(oversized)
	testing.expect(t, !acp_quota_banner(oversized))
}

@(test)
acp_quota_reason_extraction :: proc(t: ^testing.T) {
	testing.expect(t, acp_quota_reason(nil) == "")

	w: Running
	defer delete(w.answer)
	testing.expect(t, acp_quota_reason(&w) == "")
	w.quota_start = 99
	testing.expect(t, acp_quota_reason(&w) == "")

	append(
		&w.answer,
		..transmute([]byte)string("partial\n\n⚠ Individual quota reached. Resets in 1m.\n"),
	)
	w.quota_start = len("partial\n") + 1
	msg := acp_quota_reason(&w)
	defer delete(msg)
	testing.expect(t, msg == "⚠ Individual quota reached. Resets in 1m.")

	f: Foreground
	defer {
		for m in f.messages {delete(m.text)}
		delete(f.messages)
	}
	m1 := Message{}
	append(&m1.text, ..transmute([]byte)string("\n⚠️ Quota reached. Resets in 2m.\n"))
	append(&f.messages, m1)
	f.quota_message = 1
	w.progress = &f
	v2_msg := acp_quota_reason(&w)
	defer delete(v2_msg)
	testing.expect(t, v2_msg == "⚠️ Quota reached. Resets in 2m.")

	clear_quota(&w)
	testing.expect(t, acp_quota_reason(&w) == "")
}

@(test)
default_idle_limit :: proc(t: ^testing.T) {
	testing.expect(t, limits.idle_seconds == 600)
}
