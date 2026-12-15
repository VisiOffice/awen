package server

import "core:fmt"
import "core:strings"
import "core:sync"

import "awen:protocol"

// Returns true if the actor is an owner or admin of their workspace.
// Checks explicit `workspace_members` roles (OIDC org mode / managed workspaces),
// and falls back to standalone local bootstrap mode when `workspace_members` has
// no entries for that workspace.
actor_is_workspace_admin_locked :: proc(s: ^Store, actor: protocol.Actor) -> bool {
	if actor.kind != "human" || actor.status != "active" || actor.workspace_id == "" {
		return false
	}

	has_ws_members := false
	for _, wm in s.workspace_members {
		if wm.workspace_id != actor.workspace_id {
			continue
		}
		has_ws_members = true
		if wm.revoked_at != 0 {
			continue
		}
		if wm.actor_id == actor.id || (actor.user_id != "" && wm.user_id == actor.user_id) {
			return wm.role == "owner" || wm.role == "admin"
		}
	}
	if has_ws_members {
		return false
	}

	// Standalone local mode: no `workspace_members` entries exist for this workspace.
	// If any channel owner/admin exists in this workspace (e.g. bootstrap creator on #general),
	// check whether this human holds owner/admin on a workspace channel; otherwise allow any human.
	has_channel_admin := false
	is_channel_admin := false
	for _, cm in s.members {
		if cm.workspace_id != actor.workspace_id {
			continue
		}
		if cm.role == "owner" || cm.role == "admin" {
			has_channel_admin = true
			if cm.actor_id == actor.id {
				is_channel_admin = true
			}
		}
	}
	if has_channel_admin {
		return is_channel_admin
	}
	return true
}

@(private)
actor_workspace_role_locked :: proc(s: ^Store, actor: protocol.Actor) -> string {
	for _, wm in s.workspace_members {
		if wm.workspace_id == actor.workspace_id && wm.revoked_at == 0 {
			if wm.actor_id == actor.id || (actor.user_id != "" && wm.user_id == actor.user_id) {
				return wm.role
			}
		}
	}
	return ""
}

record_audit_log_locked :: proc(
	s: ^Store,
	workspace_id: string,
	actor_id: string,
	action: string,
	target_id: string,
	detail: string,
) -> protocol.Audit_Log_Entry {
	entry := protocol.Audit_Log_Entry{
		id           = protocol.new_id("aud"),
		workspace_id = strings.clone(workspace_id),
		actor_id     = strings.clone(actor_id),
		action       = strings.clone(action),
		target_id    = strings.clone(target_id),
		detail       = strings.clone(detail),
		created_at   = protocol.now_unix(),
	}
	append(&s.audit_logs, entry)

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"INSERT INTO audit_logs (id, workspace_id, actor_id, action, target_id, detail, created_at) VALUES ($1, $2, $3, $4, $5, $6, $7)",
			{
				entry.id,
				entry.workspace_id,
				entry.actor_id,
				entry.action,
				entry.target_id,
				entry.detail,
				fmt.tprintf("%d", entry.created_at),
			},
		)
	}
	return entry
}

store_list_audit_logs :: proc(
	s: ^Store,
	actor: protocol.Actor,
	workspace_id: string,
	limit := 100,
	allocator := context.temp_allocator,
) -> (
	entries: []protocol.Audit_Log_Entry,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if actor.workspace_id != workspace_id || !actor_is_workspace_admin_locked(s, actor) {
		return nil, "forbidden: workspace admin or owner required"
	}

	max_items := limit if (limit > 0 && limit <= 500) else 100
	out := make([dynamic]protocol.Audit_Log_Entry, 0, min(max_items, len(s.audit_logs)), allocator)
	for i := len(s.audit_logs) - 1; i >= 0 && len(out) < max_items; i -= 1 {
		e := s.audit_logs[i]
		if e.workspace_id == workspace_id {
			append(&out, e)
		}
	}
	return out[:], ""
}

store_update_workspace :: proc(
	s: ^Store,
	actor: protocol.Actor,
	workspace_id: string,
	name: string,
) -> (
	ws: protocol.Workspace,
	evt: protocol.Event,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if actor.workspace_id != workspace_id || !actor_is_workspace_admin_locked(s, actor) {
		return {}, {}, "forbidden: workspace admin or owner required"
	}

	existing, ok := s.workspaces[workspace_id]
	if !ok {
		return {}, {}, "workspace not found"
	}

	clean_name := strings.trim_space(name)
	if clean_name == "" {
		return {}, {}, "workspace name is required"
	}
	if len(clean_name) > 80 {
		return {}, {}, "workspace name must be 80 characters or fewer"
	}

	old_name := existing.name
	existing.name = strings.clone(clean_name)
	s.workspaces[workspace_id] = existing

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"UPDATE workspaces SET name = $2 WHERE id = $1",
			{existing.id, existing.name},
		)
	}

	_ = record_audit_log_locked(
		s,
		workspace_id,
		actor.id,
		"workspace.updated",
		workspace_id,
		fmt.tprintf("Renamed workspace from %q to %q", old_name, existing.name),
	)

	evt = append_event_locked(s, workspace_id, "", actor.id, "workspace.updated", existing)

	resp_ws := existing
	resp_ws.role = actor_workspace_role_locked(s, actor)
	return resp_ws, evt, ""
}
