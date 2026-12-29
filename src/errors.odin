#+feature dynamic-literals
package pai

import "core:fmt"

// Stable public codes. A retryable failure means repeating this Pai command
// is safe. It never authorizes replaying a dispatched prompt.
Fault :: enum {
	none,
	skill_conflict,
	invalid_request,
	daemon_incompatible,
	harness_not_found,
	driver_unsupported,
	native_error,
	executable_not_found,
	session_not_found,
	turn_not_found,
	turn_not_active,
	session_busy,
	session_offline,
	resume_unsupported,
	native_session_missing,
	permission_denied,
	stale_permission,
	invalid_option,
	key_conflict,
	commands_pending,
	command_unsupported,
	model_unsupported,
	effort_unsupported,
	config_unconfirmed,
	auth_required,
	quota_exceeded,
	rate_limited,
	acp_unsupported,
	acp_invalid_params,
	acp_error,
	protocol_unsupported,
	protocol_error,
	launch_failed,
	transport_error,
	workspace_unavailable,
	resource_limit,
	name_conflict,
	delegation_limit,
	wait_cycle,
	worker_limit,
	queue_full,
	invalid_limits,
	history_pruned,
	wait_timeout,
	agent_timeout,
	delivery_uncertain,
	turn_failed,
	turn_incomplete,
	turn_cancelled,
}

problem :: proc(fault: Fault, msg: string, rpc: Val = nil) -> Obj {
	assert(fault != .none)
	o := Obj {
		"code"      = fmt.tprint(fault),
		"message"   = msg,
		"retryable" = fault ==
			.worker_limit || fault == .queue_full || fault == .wait_timeout || fault == .commands_pending,
	}
	if rpc != nil {o["rpc_code"] = rpc}
	return o
}

acp_fault :: proc(x: ^Agent, err: Obj) -> Fault {
	code, ok := err["code"].(i64)
	if !ok {return .protocol_error}
	switch code {
	case -32000:
		return .auth_required
	case -32022:
		return .protocol_unsupported
	case -32002:
		if opening, setup := x.state.(Opening);
		   setup && opening.stage == .Setup && x.native != "" {
			return .native_session_missing
		}
	case -32601:
		return .acp_unsupported
	case -32602:
		return .acp_invalid_params
	case -32800:
		return .turn_cancelled
	case 429:
		return .rate_limited
	}
	// Prefer explicit structured provider signals. The only text-level
	// exception is acp_quota_banner in acp.odin for standalone AGY 429
	// warning chunks that arrive with stopReason="end_turn".
	switch str(obj(err["data"])["code"]) {
	case "quota_exceeded", "insufficient_quota":
		return .quota_exceeded
	case "rate_limit_exceeded":
		return .rate_limited
	}
	return .acp_error
}

rpc_message :: proc(err: Obj) -> string {
	return cat("ACP error ", encode(err["code"]), " ", clip(str(err["message"]), 512))
}

// Expand the stored object only at the CLI boundary. Old rows have no
// structured cause. Derive only what the durable lifecycle establishes.
public_row :: proc(r: Row) -> Obj {
	o := make(Obj, len(r))
	for k, v in r {
		if k != "failure" {o[k] = v}
	}
	if r["failure"] != "" {
		o["error"] = decode(r["failure"])
	} else {
		switch r["status"] {
		case "uncertain":
			o["error"] = problem(.delivery_uncertain, r["reason"])
		case "failed":
			o["error"] = problem(.turn_failed if "ref" in r else .launch_failed, r["reason"])
		case "cancelled":
			o["error"] = problem(.turn_cancelled, r["reason"])
		case "incomplete":
			o["error"] = problem(.turn_incomplete, r["reason"])
		}
	}
	return o
}
