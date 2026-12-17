package server

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

import "awen:protocol"

// Agents in Syncs (#60):
//   - Spoken-name triggers (`sync_mention`) on persisted FINAL `jam.transcript` segments
//     with case-insensitive whole-word handle/display_name matching, per-(agent, Sync) dedupe
//     window, and short-window follow-up folding from the same speaker.
//   - Sync-ended summary triggers (`sync_ended`) for enabled channel-member agents with
//     effective autonomy `"suggest"` or `"act"` when the Sync had >= 1 final transcript.
//   - Listening presence (`Jam.listening_agent_ids`) for enabled member agents while transcribing.
//   - Active Sync context lookup for typed `@mention` triggers during a live Sync.

DEFAULT_SYNC_MENTION_DEDUPE_SECS :: i64(15)
DEFAULT_SYNC_MENTION_FOLD_SECS :: i64(3)
MAX_SYNC_MENTION_FOLD_SEGMENTS :: 10
MAX_SYNC_MENTION_PROMPT_BYTES :: 4096
SYNC_CONTEXT_WINDOW_SECS :: i64(120)
SYNC_CONTEXT_MAX_SEGMENTS :: 30

Sync_Mention_Window :: struct {
	key:              string, // heap-allocated map key
	jam_id:           string, // heap-allocated Sync ID
	trigger_id:       string, // heap-allocated trigger ID
	speaker_actor_id: string, // heap-allocated speaker actor ID
	created_at:       i64,
	last_segment_at:  i64,
	folded_count:     int,
}

init_sync_agents_store :: proc(s: ^Store) {
	s.sync_mention_windows = make(map[string]Sync_Mention_Window)
	s.sync_mention_dedupe_secs = DEFAULT_SYNC_MENTION_DEDUPE_SECS
	s.sync_mention_fold_secs = DEFAULT_SYNC_MENTION_FOLD_SECS
}

@(private)
free_sync_mention_window :: proc(win: Sync_Mention_Window, allocator: mem.Allocator) {
	delete(win.key, allocator)
	delete(win.jam_id, allocator)
	delete(win.trigger_id, allocator)
	delete(win.speaker_actor_id, allocator)
}

@(private)
delete_sync_mention_window_locked :: proc(s: ^Store, key: string) {
	win, ok := s.sync_mention_windows[key]
	if !ok {
		return
	}
	delete_key(&s.sync_mention_windows, key)
	free_sync_mention_window(win, s.sync_mention_windows.allocator)
}

// Removes and frees all `sync_mention_windows` entries associated with `jam_id`. Caller holds `s.mu`.
prune_sync_mention_windows_for_jam_locked :: proc(s: ^Store, jam_id: string) {
	if jam_id == "" {
		return
	}
	keys := make([dynamic]string, 0, 4, context.temp_allocator)
	for k, win in s.sync_mention_windows {
		if win.jam_id == jam_id {
			append(&keys, k)
		}
	}
	for k in keys {
		delete_sync_mention_window_locked(s, k)
	}
}

destroy_sync_agents_store :: proc(s: ^Store) {
	alloc := s.sync_mention_windows.allocator
	for _, win in s.sync_mention_windows {
		free_sync_mention_window(win, alloc)
	}
	delete(s.sync_mention_windows)
}

@(private)
sync_agent_jam_key :: proc(agent_actor_id, jam_id: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s:%s", agent_actor_id, jam_id, allocator = allocator)
}

@(private)
effective_sync_mention_dedupe_secs_locked :: proc(s: ^Store) -> i64 {
	if s.sync_mention_dedupe_secs > 0 {
		return s.sync_mention_dedupe_secs
	}
	return DEFAULT_SYNC_MENTION_DEDUPE_SECS
}

@(private)
effective_sync_mention_fold_secs_locked :: proc(s: ^Store) -> i64 {
	if s.sync_mention_fold_secs > 0 {
		return s.sync_mention_fold_secs
	}
	return DEFAULT_SYNC_MENTION_FOLD_SECS
}

@(private)
is_sync_word_rune :: proc(r: rune) -> bool {
	return unicode.is_letter(r) || unicode.is_digit(r) || r == '_'
}

// Collapses internal whitespace runs to single spaces and lowercases for whole-word matching.
@(private)
normalize_sync_match_text :: proc(raw: string, allocator := context.temp_allocator) -> string {
	lower := strings.to_lower(strings.trim_space(raw), context.temp_allocator)
	if lower == "" {
		return ""
	}
	b := strings.builder_make(0, len(lower), allocator)
	prev_space := false
	for r in lower {
		if unicode.is_space(r) {
			if !prev_space {
				strings.write_byte(&b, ' ')
				prev_space = true
			}
		} else {
			strings.write_rune(&b, r)
			prev_space = false
		}
	}
	return strings.trim_space(strings.to_string(b))
}

// Case-insensitive whole-word match of `needle` inside `text`.
// Rejects partial-word matches like "scoutmaster" or "my_scout" and contractions/possessives
// like "don't" or "scout's" while accepting punctuation/mentions like "Scout, ...", "hey scout?",
// "@scout", and multi-word display names like "Scout Agent".
text_contains_whole_word_ci :: proc(text: string, needle: string) -> bool {
	norm_needle := normalize_sync_match_text(needle, context.temp_allocator)
	if norm_needle == "" {
		return false
	}
	norm_text := normalize_sync_match_text(text, context.temp_allocator)
	if norm_text == "" || len(norm_needle) > len(norm_text) {
		return false
	}

	offset := 0
	for offset <= len(norm_text) - len(norm_needle) {
		idx := strings.index(norm_text[offset:], norm_needle)
		if idx < 0 {
			return false
		}
		match_start := offset + idx
		match_end := match_start + len(norm_needle)

		before_ok := true
		if match_start > 0 {
			prev_r, _ := utf8.decode_last_rune_in_string(norm_text[:match_start])
			if is_sync_word_rune(prev_r) {
				before_ok = false
			}
		}

		after_ok := true
		if match_end < len(norm_text) {
			next_r, next_w := utf8.decode_rune_in_string(norm_text[match_end:])
			if is_sync_word_rune(next_r) {
				after_ok = false
			} else if (next_r == '\'' || next_r == '\u2019') && match_end + next_w < len(norm_text) {
				// Avoid matching contractions/possessives such as "don't" or "scout's".
				after_apos, _ := utf8.decode_rune_in_string(norm_text[match_end + next_w:])
				if unicode.is_letter(after_apos) {
					after_ok = false
				}
			}
		}

		if before_ok && after_ok {
			return true
		}

		// Advance by one rune past `match_start`.
		_, step := utf8.decode_rune_in_string(norm_text[match_start:])
		if step <= 0 {
			step = 1
		}
		offset = match_start + step
	}
	return false
}

// Returns true if spoken transcript `text` addresses `agent` by handle or display name.
transcript_addresses_agent :: proc(text: string, agent: protocol.Actor) -> bool {
	if strings.trim_space(text) == "" {
		return false
	}
	if h := strings.trim_space(agent.handle); h != "" {
		if text_contains_whole_word_ci(text, h) {
			return true
		}
	}
	if dn := strings.trim_space(agent.display_name); dn != "" {
		if text_contains_whole_word_ci(text, dn) {
			return true
		}
	}
	return false
}

// Returns sorted actor IDs of enabled agent channel members currently listening to `j`.
// Only populated when the Sync is active AND live transcription is enabled.
// Caller holds `s.mu`.
collect_listening_agent_ids_locked :: proc(
	s: ^Store,
	j: protocol.Jam,
	allocator := context.temp_allocator,
) -> []string {
	if j.status != "active" || !j.transcribing {
		return nil
	}
	ch, cok := s.channels[j.channel_id]
	if !cok || ch.archived_at != 0 {
		return nil
	}

	out := make([dynamic]string, 0, 4, allocator)
	for _, cm in s.members {
		if cm.channel_id != j.channel_id {
			continue
		}
		ag, aok := s.actors[cm.actor_id]
		if !aok || ag.kind != "agent" || ag.status != "active" || ag.workspace_id != j.workspace_id {
			continue
		}
		if ag.owner_actor_id != "" {
			owner, ook := s.actors[ag.owner_actor_id]
			if !ook || owner.status != "active" {
				continue
			}
		}
		if !agent_is_enabled_locked(s, ag.id) {
			continue
		}
		append(&out, strings.clone(ag.id, allocator))
	}
	if len(out) == 0 {
		return nil
	}
	slice.sort(out[:])
	return out[:]
}

// Returns a copy of `j` with `listening_agent_ids` populated when active and transcribing.
// Caller holds `s.mu`.
hydrate_jam_locked :: proc(
	s: ^Store,
	j: protocol.Jam,
	allocator := context.temp_allocator,
) -> protocol.Jam {
	out := j
	out.listening_agent_ids = collect_listening_agent_ids_locked(s, j, allocator)
	return out
}

// Finds the currently active Sync in `channel_id`, if any. Caller holds `s.mu`.
find_active_jam_in_channel_locked :: proc(s: ^Store, channel_id: string) -> (jam: protocol.Jam, found: bool) {
	for _, j in s.jams {
		if j.channel_id == channel_id && j.status == "active" {
			return j, true
		}
	}
	return {}, false
}

// Collects chronological final transcript segments for `jam_id`.
// When `window_secs > 0 && ref_time > 0`, restricts to segments with `created_at >= ref_time - window_secs`.
// Capped to the most recent `max_segments` segments. Caller holds `s.mu`.
collect_recent_sync_transcripts_locked :: proc(
	s: ^Store,
	jam_id: string,
	ref_time: i64 = 0,
	max_segments := SYNC_CONTEXT_MAX_SEGMENTS,
	window_secs := SYNC_CONTEXT_WINDOW_SECS,
	allocator := context.temp_allocator,
) -> []protocol.Jam_Transcript {
	if jam_id == "" || max_segments <= 0 {
		return nil
	}
	cutoff: i64 = 0
	if window_secs > 0 && ref_time > 0 {
		cutoff = ref_time - window_secs
	}

	out := make([dynamic]protocol.Jam_Transcript, 0, min(max_segments, 16), allocator)
	for i := len(s.jam_transcripts) - 1; i >= 0 && len(out) < max_segments; i -= 1 {
		seg := s.jam_transcripts[i]
		if seg.jam_id != jam_id || !seg.is_final {
			continue
		}
		if cutoff > 0 && seg.created_at < cutoff {
			continue
		}
		append(&out, seg)
	}
	if len(out) == 0 {
		return nil
	}
	slice.reverse(out[:])
	return out[:]
}

// Counts persisted final transcript segments for `jam_id`. Caller holds `s.mu`.
count_final_sync_transcripts_locked :: proc(s: ^Store, jam_id: string) -> int {
	count := 0
	for seg in s.jam_transcripts {
		if seg.jam_id == jam_id && seg.is_final {
			count += 1
		}
	}
	return count
}

@(private)
find_sync_transcript_by_id_locked :: proc(s: ^Store, transcript_id: string) -> (seg: protocol.Jam_Transcript, found: bool) {
	if transcript_id == "" {
		return {}, false
	}
	for i := len(s.jam_transcripts) - 1; i >= 0; i -= 1 {
		if s.jam_transcripts[i].id == transcript_id {
			return s.jam_transcripts[i], true
		}
	}
	return {}, false
}

@(private)
format_sync_mention_prompt_locked :: proc(
	s: ^Store,
	j: protocol.Jam,
	ch: protocol.Channel,
	tr: protocol.Jam_Transcript,
	allocator := context.temp_allocator,
) -> string {
	recent := collect_recent_sync_transcripts_locked(
		s,
		j.id,
		tr.created_at,
		SYNC_CONTEXT_MAX_SEGMENTS,
		SYNC_CONTEXT_WINDOW_SECS,
		context.temp_allocator,
	)

	b := strings.builder_make(0, 512, allocator)
	fmt.sbprintf(
		&b,
		"Live Sync \"%s\" (jam_id=%s) in #%s.\n%s addressed you aloud: \"%s\"",
		j.title,
		j.id,
		ch.name,
		tr.speaker_label,
		strings.trim_space(tr.text),
	)
	if len(recent) > 0 {
		strings.write_string(&b, "\n\nRecent Sync transcript:\n")
		for seg in recent {
			fmt.sbprintf(&b, "- %s: %s\n", seg.speaker_label, strings.trim_space(seg.text))
		}
	}
	return strings.trim_space(strings.to_string(b))
}

@(private)
compute_sync_transcript_hop_count_locked :: proc(
	s: ^Store,
	j: protocol.Jam,
	speaker_actor_id: string,
) -> i32 {
	if speaker_actor_id == "" {
		return 0
	}
	sp, sok := s.actors[speaker_actor_id]
	if !sok || sp.kind != "agent" {
		return 0
	}

	// Agent speaker: carry forward hop count from this agent's latest non-dropped trigger in the channel.
	best_hop: i32 = 0
	for i := len(s.agent_trigger_order) - 1; i >= 0; i -= 1 {
		tid := s.agent_trigger_order[i]
		tr, tok := s.agent_triggers[tid]
		if !tok || tr.channel_id != j.channel_id || tr.state == "dropped" {
			continue
		}
		if tr.agent_actor_id == sp.id {
			if tr.hop_count > best_hop {
				best_hop = tr.hop_count
			}
			break
		}
	}
	return best_hop + 1
}

@(private)
recent_sync_mention_exists_locked :: proc(
	s: ^Store,
	agent_actor_id: string,
	jam_id: string,
	now: i64,
	dedupe_secs: i64,
) -> bool {
	if dedupe_secs <= 0 {
		return false
	}
	wk := sync_agent_jam_key(agent_actor_id, jam_id, context.temp_allocator)
	if win, ok := s.sync_mention_windows[wk]; ok {
		if now - win.created_at < dedupe_secs {
			return true
		}
	}
	// Fallback scan of hydrated triggers (e.g. after Postgres restart).
	for i := len(s.agent_trigger_order) - 1; i >= 0; i -= 1 {
		tid := s.agent_trigger_order[i]
		tr, tok := s.agent_triggers[tid]
		if !tok || tr.kind != "sync_mention" || tr.agent_actor_id != agent_actor_id || tr.jam_id != jam_id {
			continue
		}
		if tr.state == "dropped" {
			continue
		}
		if now - tr.created_at < dedupe_secs {
			return true
		}
		break
	}
	return false
}

@(private)
sanitize_single_line_text :: proc(raw: string, allocator := context.temp_allocator) -> string {
	trimmed := strings.trim_space(raw)
	if trimmed == "" {
		return ""
	}
	b := strings.builder_make(0, len(trimmed), allocator)
	for i := 0; i < len(trimmed); i += 1 {
		ch := trimmed[i]
		if ch == '\r' || ch == '\n' {
			strings.write_byte(&b, ' ')
		} else {
			strings.write_byte(&b, ch)
		}
	}
	return strings.to_string(b)
}

// Returns a UTF-8 safe prefix of `s` that fits within `max_bytes` bytes.
@(private)
truncate_utf8_bytes :: proc(s: string, max_bytes: int) -> string {
	if max_bytes <= 0 {
		return ""
	}
	if len(s) <= max_bytes {
		return s
	}
	end := max_bytes
	for end > 0 && (s[end] & 0xC0) == 0x80 {
		end -= 1
	}
	return s[:end]
}

// Folds a follow-up final segment from the same speaker within `fold_secs` into an existing
// still-pending `sync_mention` trigger for `(agent_actor_id, jam.id)`. Bounded by folded segment
// count, total elapsed dedupe window, and UTF-8 safe prompt byte limit. Caller holds `s.mu`.
@(private)
try_fold_sync_mention_followup_locked :: proc(
	s: ^Store,
	agent_actor_id: string,
	j: protocol.Jam,
	tr: protocol.Jam_Transcript,
	effective_speaker_id: string,
	fold_secs: i64,
	dedupe_secs: i64,
) -> bool {
	if fold_secs <= 0 || effective_speaker_id == "" {
		return false
	}
	wk := sync_agent_jam_key(agent_actor_id, j.id, context.temp_allocator)
	win, ok := s.sync_mention_windows[wk]
	if !ok {
		return false
	}
	if win.speaker_actor_id == "" || win.speaker_actor_id != effective_speaker_id {
		return false
	}
	if win.folded_count >= MAX_SYNC_MENTION_FOLD_SEGMENTS {
		return false
	}
	if tr.created_at - win.last_segment_at > fold_secs || tr.created_at < win.last_segment_at {
		return false
	}
	if dedupe_secs > 0 && tr.created_at - win.created_at > dedupe_secs {
		return false
	}
	existing, tok := s.agent_triggers[win.trigger_id]
	if !tok || existing.kind != "sync_mention" || existing.state != "pending" || existing.jam_id != j.id {
		return false
	}
	if len(existing.prompt) >= MAX_SYNC_MENTION_PROMPT_BYTES {
		return false
	}

	clean_label := sanitize_single_line_text(tr.speaker_label, context.temp_allocator)
	clean_text := sanitize_single_line_text(tr.text, context.temp_allocator)
	if clean_text == "" {
		return false
	}

	prefix := fmt.tprintf("\nFollow-up from %s: \"", clean_label)
	suffix := `"`
	remaining := MAX_SYNC_MENTION_PROMPT_BYTES - len(existing.prompt) - len(prefix) - len(suffix)
	if remaining <= 0 {
		return false
	}
	bounded_text := clean_text
	if len(bounded_text) > remaining {
		if remaining > 3 {
			bounded_text = fmt.tprintf("%s...", truncate_utf8_bytes(bounded_text, remaining - 3))
		} else {
			bounded_text = truncate_utf8_bytes(bounded_text, remaining)
		}
	}

	folded_prompt := fmt.aprintf("%s%s%s%s", existing.prompt, prefix, bounded_text, suffix)
	existing.prompt = folded_prompt
	s.agent_triggers[win.trigger_id] = existing

	win.last_segment_at = tr.created_at
	win.folded_count += 1
	s.sync_mention_windows[wk] = win

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"UPDATE agent_triggers SET prompt = $2 WHERE id = $1 AND state = 'pending'",
			{existing.id, existing.prompt},
		)
	}
	return true
}

// Evaluates a newly persisted FINAL Sync transcript segment against enabled channel-member agents.
// Caller holds `s.mu`.
evaluate_sync_transcript_triggers_locked :: proc(
	s: ^Store,
	j: protocol.Jam,
	tr: protocol.Jam_Transcript,
	event_actor_id: string,
	source_seq: i64,
) {
	if !tr.is_final || strings.trim_space(tr.text) == "" {
		return
	}
	ch, cok := s.channels[j.channel_id]
	if !cok || ch.workspace_id != j.workspace_id || ch.archived_at != 0 {
		return
	}

	candidate_ids := make([dynamic]string, 0, 8, context.temp_allocator)
	for _, cm in s.members {
		if cm.channel_id != ch.id {
			continue
		}
		if ag, agok := s.actors[cm.actor_id]; agok && ag.kind == "agent" {
			append(&candidate_ids, ag.id)
		}
	}
	if len(candidate_ids) == 0 {
		return
	}
	slice.sort(candidate_ids[:])

	effective_speaker_id := tr.speaker_actor_id if tr.speaker_actor_id != "" else event_actor_id
	dedupe_secs := effective_sync_mention_dedupe_secs_locked(s)
	fold_secs := effective_sync_mention_fold_secs_locked(s)
	hop_count := compute_sync_transcript_hop_count_locked(s, j, effective_speaker_id)

	for ag_id in candidate_ids {
		ag := s.actors[ag_id]

		// First: fold immediate follow-up final segments from the same speaker into a still-pending
		// `sync_mention` trigger (even if the follow-up doesn't repeat the agent's name).
		if try_fold_sync_mention_followup_locked(s, ag.id, j, tr, effective_speaker_id, fold_secs, dedupe_secs) {
			continue
		}

		// Otherwise require explicit whole-word spoken address of the agent's handle or display name.
		if !transcript_addresses_agent(tr.text, ag) {
			continue
		}

		// Respect per-(agent, Sync) dedupe window.
		if recent_sync_mention_exists_locked(s, ag.id, j.id, tr.created_at, dedupe_secs) {
			continue
		}

		prompt := format_sync_mention_prompt_locked(s, j, ch, tr, context.temp_allocator)
		created_tr, created := enqueue_agent_trigger_locked(
			s,
			ag.id,
			"sync_mention",
			ch.id,
			"",
			"",
			source_seq,
			hop_count,
			author_id     = effective_speaker_id,
			prompt        = prompt,
			now_override  = tr.created_at,
			jam_id        = j.id,
			transcript_id = tr.id,
		)
		if created && created_tr.state != "dropped" {
			wk_lookup := sync_agent_jam_key(ag.id, j.id, context.temp_allocator)
			delete_sync_mention_window_locked(s, wk_lookup)
			win_alloc := s.sync_mention_windows.allocator
			owned_wk := sync_agent_jam_key(ag.id, j.id, win_alloc)
			s.sync_mention_windows[owned_wk] = Sync_Mention_Window{
				key              = owned_wk,
				jam_id           = strings.clone(j.id, win_alloc),
				trigger_id       = strings.clone(created_tr.id, win_alloc),
				speaker_actor_id = strings.clone(effective_speaker_id, win_alloc),
				created_at       = created_tr.created_at,
				last_segment_at  = tr.created_at,
				folded_count     = 0,
			}
		}
	}
}

@(private)
sync_ended_trigger_exists_locked :: proc(s: ^Store, agent_actor_id, jam_id: string) -> bool {
	for i := len(s.agent_trigger_order) - 1; i >= 0; i -= 1 {
		tid := s.agent_trigger_order[i]
		tr, tok := s.agent_triggers[tid]
		if !tok {
			continue
		}
		if tr.kind == "sync_ended" && tr.agent_actor_id == agent_actor_id && tr.jam_id == jam_id {
			return true
		}
	}
	return false
}

// Enqueues `sync_ended` triggers when a Sync transitions from active to ended, for enabled
// channel-member agents whose effective channel autonomy is `"suggest"` or `"act"`, and ONLY
// when the Sync has at least one persisted final transcript segment. Caller holds `s.mu`.
evaluate_sync_ended_triggers_locked :: proc(
	s: ^Store,
	j: protocol.Jam,
	source_seq: i64,
) {
	ch, cok := s.channels[j.channel_id]
	if !cok || ch.workspace_id != j.workspace_id || ch.archived_at != 0 {
		return
	}

	final_count := count_final_sync_transcripts_locked(s, j.id)
	if final_count <= 0 {
		return
	}

	candidate_ids := make([dynamic]string, 0, 8, context.temp_allocator)
	for _, cm in s.members {
		if cm.channel_id != ch.id {
			continue
		}
		if ag, agok := s.actors[cm.actor_id]; agok && ag.kind == "agent" {
			append(&candidate_ids, ag.id)
		}
	}
	if len(candidate_ids) == 0 {
		return
	}
	slice.sort(candidate_ids[:])

	prompt := fmt.tprintf(
		"Sync \"%s\" (jam_id=%s) in #%s has ended with %d final transcript segment(s). "+
			"Transcript endpoint: GET /v1/jams/%s/transcripts (or call read_sync_transcript). "+
			"Write a concise summary covering key points, decisions, and action items.",
		j.title,
		j.id,
		ch.name,
		final_count,
		j.id,
	)

	now := j.ended_at if j.ended_at > 0 else protocol.now_unix()
	for ag_id in candidate_ids {
		eff_autonomy := agent_effective_autonomy_locked(s, ag_id, ch.id)
		if eff_autonomy != "suggest" && eff_autonomy != "act" {
			continue
		}
		if sync_ended_trigger_exists_locked(s, ag_id, j.id) {
			continue
		}
		_, _ = enqueue_agent_trigger_locked(
			s,
			ag_id,
			"sync_ended",
			ch.id,
			"",
			"",
			source_seq,
			0,
			prompt       = prompt,
			now_override = now,
			jam_id       = j.id,
		)
	}
}
