package main

import "core:fmt"
import "core:math"
import "core:strings"
import "core:sync"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:protocol"

// #59 Desktop Agents: live status, draft cards, suggestion cards, profile card, spawn & settings.
// Reserved Object_Id range (STRICT): 6_000 .. 6_999.

// Live status indicator IDs (6_000 .. 6_019).
ID_AGENT_STATUS_DOT        :: dagda.Object_Id(6_000)
ID_AGENT_STATUS_LABEL      :: dagda.Object_Id(6_001)
ID_THREAD_AGENT_STATUS_DOT :: dagda.Object_Id(6_002)
ID_THREAD_AGENT_STATUS_LBL :: dagda.Object_Id(6_003)

// Per-visible-row AI badge IDs (6_020 .. 6_117; MAX_VISIBLE_MSGS = 48).
ID_MSG_AI_BADGE_BG_BASE    :: dagda.Object_Id(6_020) // 6_020 .. 6_067
ID_MSG_AI_BADGE_TXT_BASE   :: dagda.Object_Id(6_070) // 6_070 .. 6_117

// Pending Draft Cards IDs (6_120 .. 6_179).
MAX_VISIBLE_DRAFT_CARDS       :: 4
ID_DRAFT_CARD_BG_BASE         :: dagda.Object_Id(6_120) // 6_120 .. 6_123
ID_DRAFT_CARD_BAR_BASE        :: dagda.Object_Id(6_124) // 6_124 .. 6_127
ID_DRAFT_CARD_AGENT_BTN_BASE  :: dagda.Object_Id(6_128) // 6_128 .. 6_131
ID_DRAFT_CARD_BADGE_BASE      :: dagda.Object_Id(6_132) // 6_132 .. 6_135
ID_DRAFT_CARD_THREAD_BTN_BASE :: dagda.Object_Id(6_136) // 6_136 .. 6_139
ID_DRAFT_CARD_BODY_BASE       :: dagda.Object_Id(6_140) // 6_140 .. 6_143
ID_DRAFT_CARD_SEND_BTN_BASE   :: dagda.Object_Id(6_144) // 6_144 .. 6_147
ID_DRAFT_CARD_EDIT_BTN_BASE   :: dagda.Object_Id(6_148) // 6_148 .. 6_151
ID_DRAFT_CARD_DISCARD_BTN_BASE:: dagda.Object_Id(6_152) // 6_152 .. 6_155
ID_DRAFT_CARD_STATUS_BASE     :: dagda.Object_Id(6_156) // 6_156 .. 6_159
ID_DRAFT_EDIT_FLD             :: dagda.Object_Id(6_160)
ID_DRAFT_EDIT_SAVE_BTN        :: dagda.Object_Id(6_161)
ID_DRAFT_EDIT_CANCEL_BTN      :: dagda.Object_Id(6_162)
ID_DRAFT_MORE_LBL             :: dagda.Object_Id(6_163)

// Pending Suggestion Cards IDs (6_250 .. 6_299).
MAX_VISIBLE_SUG_CARDS         :: 4
ID_SUG_CARD_BG_BASE           :: dagda.Object_Id(6_250) // 6_250 .. 6_253
ID_SUG_CARD_BAR_BASE          :: dagda.Object_Id(6_254) // 6_254 .. 6_257
ID_SUG_CARD_AGENT_BTN_BASE    :: dagda.Object_Id(6_258) // 6_258 .. 6_261
ID_SUG_CARD_BADGE_BASE        :: dagda.Object_Id(6_262) // 6_262 .. 6_265
ID_SUG_CARD_THREAD_BTN_BASE   :: dagda.Object_Id(6_266) // 6_266 .. 6_269
ID_SUG_CARD_SUMMARY_BASE      :: dagda.Object_Id(6_270) // 6_270 .. 6_273
ID_SUG_CARD_ACTION_BASE       :: dagda.Object_Id(6_274) // 6_274 .. 6_277
ID_SUG_CARD_ACCEPT_BTN_BASE   :: dagda.Object_Id(6_278) // 6_278 .. 6_281
ID_SUG_CARD_DISMISS_BTN_BASE  :: dagda.Object_Id(6_282) // 6_282 .. 6_285
ID_SUG_MORE_LBL               :: dagda.Object_Id(6_290)

// Channel Details "People" / "Agents" group headers & inspect triggers (6_350 .. 6_379).
ID_CH_DET_PEOPLE_HDR          :: dagda.Object_Id(6_350)
ID_CH_DET_AGENTS_HDR          :: dagda.Object_Id(6_351)
ID_CH_DET_AGENT_INSPECT_BASE  :: dagda.Object_Id(6_360) // 6_360 .. 6_375

// Hover Profile Card Agent extensions (6_400 .. 6_419).
ID_PROFILE_CARD_META_1        :: dagda.Object_Id(6_400)
ID_PROFILE_CARD_META_2        :: dagda.Object_Id(6_401)
ID_PROFILE_CARD_VIEW_BTN      :: dagda.Object_Id(6_402)

// Extended Spawn Agent form IDs (6_450 .. 6_539).
MAX_SPAWN_CHANNELS            :: 16
ID_SPAWN_INSTR_LBL            :: dagda.Object_Id(6_450)
ID_SPAWN_INSTR_FLD            :: dagda.Object_Id(6_451)
ID_SPAWN_AUTO_LBL             :: dagda.Object_Id(6_452)
ID_SPAWN_AUTO_ASK_BTN         :: dagda.Object_Id(6_453)
ID_SPAWN_AUTO_SUG_BTN         :: dagda.Object_Id(6_454)
ID_SPAWN_AUTO_ACT_BTN         :: dagda.Object_Id(6_455)
ID_SPAWN_SEND_LBL             :: dagda.Object_Id(6_456)
ID_SPAWN_SEND_DRAFT_BTN       :: dagda.Object_Id(6_457)
ID_SPAWN_SEND_DIRECT_BTN      :: dagda.Object_Id(6_458)
ID_SPAWN_CH_LBL               :: dagda.Object_Id(6_459)
ID_SPAWN_CH_BTN_BASE          :: dagda.Object_Id(6_460) // 6_460 .. 6_475
ID_SPAWN_OPEN_FULL_BTN        :: dagda.Object_Id(6_480)
ID_SPAWN_BACK_BTN             :: dagda.Object_Id(6_481)
ID_SPAWN_JOINED_LBL           :: dagda.Object_Id(6_482)
ID_ADMIN_AGENT_SETTINGS_BASE  :: dagda.Object_Id(6_500) // 6_500 .. 6_515
ID_ADMIN_AGENT_INSPECT_BASE   :: dagda.Object_Id(6_520) // 6_520 .. 6_535

// Agent Profile Right-Panel IDs (6_550 .. 6_619).
ID_AG_PROF_HEADER_CARD        :: dagda.Object_Id(6_550)
ID_AG_PROF_AV_BG              :: dagda.Object_Id(6_551)
ID_AG_PROF_AV_ICON            :: dagda.Object_Id(6_552)
ID_AG_PROF_NAME               :: dagda.Object_Id(6_553)
ID_AG_PROF_HANDLE             :: dagda.Object_Id(6_554)
ID_AG_PROF_STATUS_PILL        :: dagda.Object_Id(6_555)
ID_AG_PROF_STATUS_LBL         :: dagda.Object_Id(6_556)
ID_AG_PROF_BANNER_BG          :: dagda.Object_Id(6_557)
ID_AG_PROF_BANNER_LBL         :: dagda.Object_Id(6_558)
ID_AG_PROF_META_CARD          :: dagda.Object_Id(6_560)
ID_AG_PROF_META_OWNER         :: dagda.Object_Id(6_561)
ID_AG_PROF_META_AUTO          :: dagda.Object_Id(6_562)
ID_AG_PROF_META_SEND          :: dagda.Object_Id(6_563)
ID_AG_PROF_META_RUNTIME       :: dagda.Object_Id(6_564)
ID_AG_PROF_META_MODEL         :: dagda.Object_Id(6_565)
ID_AG_PROF_META_BUDGET        :: dagda.Object_Id(6_566)
ID_AG_PROF_INSTR_HDR          :: dagda.Object_Id(6_570)
ID_AG_PROF_INSTR_CARD         :: dagda.Object_Id(6_571)
ID_AG_PROF_INSTR_BODY         :: dagda.Object_Id(6_572)
ID_AG_PROF_TOOLS_HDR          :: dagda.Object_Id(6_575)
ID_AG_PROF_TOOLS_CARD         :: dagda.Object_Id(6_576)
ID_AG_PROF_TOOLS_BODY         :: dagda.Object_Id(6_577)
ID_AG_PROF_MSG_BTN            :: dagda.Object_Id(6_580)
ID_AG_PROF_SETTINGS_BTN       :: dagda.Object_Id(6_581)

// Agent Settings Right-Panel IDs (6_650 .. 6_849).
MAX_VISIBLE_AUTOMATIONS       :: 6
ID_AG_SET_TAB_PROFILE         :: dagda.Object_Id(6_650)
ID_AG_SET_TAB_TOOLS           :: dagda.Object_Id(6_651)
ID_AG_SET_TAB_AUTOS           :: dagda.Object_Id(6_652)
ID_AG_SET_HDR_CARD            :: dagda.Object_Id(6_655)
ID_AG_SET_HDR_NAME            :: dagda.Object_Id(6_656)
ID_AG_SET_HDR_STATE           :: dagda.Object_Id(6_657)
ID_AG_SET_PAUSE_BTN           :: dagda.Object_Id(6_658)
ID_AG_SET_REVOKE_BTN          :: dagda.Object_Id(6_659)
ID_AG_SET_REVOKE_CONFIRM_BTN  :: dagda.Object_Id(6_660)
ID_AG_SET_REVOKE_CANCEL_BTN   :: dagda.Object_Id(6_661)
ID_AG_SET_INSTR_LBL           :: dagda.Object_Id(6_670)
ID_AG_SET_INSTR_FLD           :: dagda.Object_Id(6_671)
ID_AG_SET_MODEL_LBL           :: dagda.Object_Id(6_672)
ID_AG_SET_MODEL_FLD           :: dagda.Object_Id(6_673)
ID_AG_SET_AUTO_LBL            :: dagda.Object_Id(6_674)
ID_AG_SET_AUTO_ASK            :: dagda.Object_Id(6_675)
ID_AG_SET_AUTO_SUG            :: dagda.Object_Id(6_676)
ID_AG_SET_AUTO_ACT            :: dagda.Object_Id(6_677)
ID_AG_SET_SEND_LBL            :: dagda.Object_Id(6_678)
ID_AG_SET_SEND_DRAFT          :: dagda.Object_Id(6_679)
ID_AG_SET_SEND_DIRECT         :: dagda.Object_Id(6_680)
ID_AG_SET_RT_LBL              :: dagda.Object_Id(6_681)
ID_AG_SET_RT_HOSTED           :: dagda.Object_Id(6_682)
ID_AG_SET_RT_EXT              :: dagda.Object_Id(6_683)
ID_AG_SET_BUDGET_LBL          :: dagda.Object_Id(6_684)
ID_AG_SET_BUDGET_FLD          :: dagda.Object_Id(6_685)
ID_AG_SET_SAVE_BTN            :: dagda.Object_Id(6_686)

ID_AG_SET_TOOLS_DEF_BTN       :: dagda.Object_Id(6_700)
ID_AG_SET_TOOLS_NONE_BTN      :: dagda.Object_Id(6_701)
ID_AG_SET_TOOLS_SUMMARY       :: dagda.Object_Id(6_702)
ID_AG_SET_TOOL_BTN_BASE       :: dagda.Object_Id(6_710) // 6_710 .. 6_726 (17 tools; reserved through 6_729)
ID_AG_SET_TOOLS_SAVE_BTN      :: dagda.Object_Id(6_730)

ID_AG_SET_AUTO_NEW_BTN        :: dagda.Object_Id(6_750)
ID_AG_SET_AUTO_FORM_CARD      :: dagda.Object_Id(6_751)
ID_AG_SET_AUTO_SCHED_LBL      :: dagda.Object_Id(6_752)
ID_AG_SET_AUTO_SCHED_FLD      :: dagda.Object_Id(6_753)
ID_AG_SET_AUTO_TZ_LBL         :: dagda.Object_Id(6_754)
ID_AG_SET_AUTO_TZ_FLD         :: dagda.Object_Id(6_755)
ID_AG_SET_AUTO_CH_LBL         :: dagda.Object_Id(6_756)
ID_AG_SET_AUTO_CH_CYCLE_BTN   :: dagda.Object_Id(6_757)
ID_AG_SET_AUTO_PROMPT_LBL     :: dagda.Object_Id(6_758)
ID_AG_SET_AUTO_PROMPT_FLD     :: dagda.Object_Id(6_759)
ID_AG_SET_AUTO_SAVE_BTN       :: dagda.Object_Id(6_760)
ID_AG_SET_AUTO_CANCEL_BTN     :: dagda.Object_Id(6_761)
ID_AG_SET_AUTO_EMPTY_LBL      :: dagda.Object_Id(6_762)
ID_AG_SET_AUTO_CARD_BASE      :: dagda.Object_Id(6_770) // 6_770 .. 6_775
ID_AG_SET_AUTO_META_BASE      :: dagda.Object_Id(6_780) // 6_780 .. 6_785
ID_AG_SET_AUTO_PROMPT_BASE    :: dagda.Object_Id(6_790) // 6_790 .. 6_795
ID_AG_SET_AUTO_RUN_BASE       :: dagda.Object_Id(6_800) // 6_800 .. 6_805
ID_AG_SET_AUTO_TOGGLE_BASE    :: dagda.Object_Id(6_810) // 6_810 .. 6_815
ID_AG_SET_AUTO_EDIT_BASE      :: dagda.Object_Id(6_820) // 6_820 .. 6_825
ID_AG_SET_AUTO_DEL_BASE       :: dagda.Object_Id(6_830) // 6_830 .. 6_835

Agent_Settings_Tab :: enum {
	Profile,
	Tools,
	Automations,
}

MAX_UNKNOWN_AGENT_TOOLS :: 16

Draft_Card_Slot :: struct {
	draft_id:       string,
	draft_id_buf:   [96]u8,
	channel_id:     string,
	channel_id_buf: [96]u8,
	thread_root_id: string,
	thread_buf:     [96]u8,
	agent_actor_id: string,
	agent_id_buf:   [96]u8,
	agent_lbl_buf:  [96]u8,
	badge_buf:      [64]u8,
	body_buf:       [1024]u8,
	status_buf:     [256]u8,
	in_thread:      bool,
}

Suggestion_Card_Slot :: struct {
	sug_id:         string,
	sug_id_buf:     [96]u8,
	channel_id:     string,
	channel_id_buf: [96]u8,
	thread_root_id: string,
	thread_buf:     [96]u8,
	agent_actor_id: string,
	agent_id_buf:   [96]u8,
	agent_lbl_buf:  [96]u8,
	badge_buf:      [64]u8,
	summary_buf:    [256]u8,
	action_buf:     [384]u8,
}

Agents_UI_State :: struct {
	// Live status formatted strings (host thread).
	status_buf:          [220]u8,
	thread_status_buf:   [220]u8,

	// Visible draft & suggestion card slots (main channel + thread share MAX_VISIBLE_*).
	draft_slots:             [MAX_VISIBLE_DRAFT_CARDS]Draft_Card_Slot,
	draft_count:             int,
	draft_more_buf:          [64]u8,
	editing_draft_id:        string,
	editing_draft_buf:       [96]u8,
	editing_draft_in_thread: bool,
	draft_edit_emitted:      bool,
	draft_edit_text:         string,
	draft_edit_buf:          [2048]u8,
	last_channel_id:         string,
	last_channel_buf:        [96]u8,
	reset_pending:           bool, // set by worker under app.job_mu; drained on UI thread in build_canvas

	sug_slots:           [MAX_VISIBLE_SUG_CARDS]Suggestion_Card_Slot,
	sug_count:           int,
	sug_more_buf:        [64]u8,

	// Channel details people/agents section headers.
	ch_people_hdr_buf:   [32]u8,
	ch_agents_hdr_buf:   [32]u8,
	ch_agent_ids:        [MAX_CH_DET_VISIBLE_ROWS][64]u8,
	ch_agent_lens:       [MAX_CH_DET_VISIBLE_ROWS]int,
	ch_agent_count:      int,

	// Hover profile card extra buffers for agent metadata.
	hover_meta1_buf:     [128]u8,
	hover_meta2_buf:     [128]u8,

	// Extended Spawn Agent form state.
	spawn_instr_text:    string,
	spawn_instr_buf:     [1024]u8,
	spawn_autonomy:      string, // "on_request" | "suggest" | "act"
	spawn_send_mode:     string, // "draft" | "direct"
	spawn_ch_ids:        [MAX_SPAWN_CHANNELS][64]u8,
	spawn_ch_lens:       [MAX_SPAWN_CHANNELS]int,
	spawn_ch_selected:   [MAX_SPAWN_CHANNELS]bool,
	spawn_ch_labels:     [MAX_SPAWN_CHANNELS][48]u8,
	spawn_ch_count:      int,
	spawn_joined_summary:[160]u8, // protected by app.job_mu
	spawn_joined_ui_buf: [160]u8, // UI-thread snapshot for canvas labels

	// Inspected Agent Profile panel state.
	profile_actor_id:    string,
	profile_actor_buf:   [96]u8,
	prof_name_buf:       [96]u8,
	prof_handle_buf:     [72]u8,
	prof_status_buf:     [48]u8,
	prof_banner_buf:     [180]u8,
	prof_owner_buf:      [96]u8,
	prof_auto_buf:       [64]u8,
	prof_send_buf:       [64]u8,
	prof_runtime_buf:    [96]u8,
	prof_model_buf:      [96]u8,
	prof_budget_buf:     [64]u8,
	prof_instr_buf:      [1024]u8,
	prof_tools_hdr_buf:  [64]u8,
	prof_tools_buf:      [512]u8,

	// Agent Settings panel state.
	settings_actor_id:   string,
	settings_actor_buf:  [96]u8,
	settings_tab:        Agent_Settings_Tab,
	settings_synced_id:  string,
	settings_synced_buf: [96]u8,
	settings_synced_upd: i64,
	settings_saving:     bool,
	settings_confirm_rev:bool,

	set_hdr_name_buf:     [96]u8,
	set_hdr_state_buf:    [64]u8,
	set_instr_text:       string,
	set_instr_buf:        [8192]u8,
	set_instr_dirty:      bool,
	set_instr_truncated:  bool,
	set_model_text:       string,
	set_model_buf:        [128]u8,
	set_budget_text:      string,
	set_budget_buf:       [32]u8,
	set_autonomy:         string,
	set_send_mode:        string,
	set_runtime:          string,
	set_use_def_tools:    bool,
	set_tool_flags:       [len(client.AGENT_TOOL_OPTIONS)]bool,
	set_tools_sum_buf:    [96]u8,
	set_tool_lbl_bufs:    [len(client.AGENT_TOOL_OPTIONS)][48]u8,
	set_extra_tools:      [MAX_UNKNOWN_AGENT_TOOLS][64]u8,
	set_extra_tool_lens:  [MAX_UNKNOWN_AGENT_TOOLS]int,
	set_extra_tool_count: int,

	// Agent Settings -> Automations tab state (protected by auto_mu when accessed from worker).
	auto_mu:             sync.Mutex,
	automations:         [dynamic]protocol.Agent_Automation,
	auto_loading:        bool,
	auto_form_open:      bool,
	auto_edit_id:        string,
	auto_edit_id_buf:    [96]u8,
	auto_sched_text:     string,
	auto_sched_buf:      [64]u8,
	auto_tz_text:        string,
	auto_tz_buf:         [64]u8,
	auto_ch_id:          string,
	auto_ch_id_buf:      [96]u8,
	auto_ch_btn_buf:     [64]u8,
	auto_prompt_text:    string,
	auto_prompt_buf:     [512]u8,
	auto_enabled:        bool,
	auto_vis_ids:        [MAX_VISIBLE_AUTOMATIONS][96]u8,
	auto_vis_lens:       [MAX_VISIBLE_AUTOMATIONS]int,
	auto_vis_count:      int,
	auto_meta_bufs:      [MAX_VISIBLE_AUTOMATIONS][128]u8,
	auto_prompt_bufs:    [MAX_VISIBLE_AUTOMATIONS][128]u8,
}

agents_ui_init :: proc(app: ^Desktop_App) {
	app.agents.spawn_autonomy = "on_request"
	app.agents.spawn_send_mode = "draft"
	app.agents.set_autonomy = "on_request"
	app.agents.set_send_mode = "draft"
	app.agents.set_runtime = "hosted"
	app.agents.set_use_def_tools = true
	for opt, i in client.AGENT_TOOL_OPTIONS {
		app.agents.set_tool_flags[i] = opt.default_safe
	}
	app.agents.automations = make([dynamic]protocol.Agent_Automation)
	app.agents.auto_enabled = true
}

agents_ui_destroy :: proc(app: ^Desktop_App) {
	sync.mutex_lock(&app.agents.auto_mu)
	for au in app.agents.automations {
		client.free_agent_automation(au)
	}
	delete(app.agents.automations)
	app.agents.automations = nil
	sync.mutex_unlock(&app.agents.auto_mu)
}

// Worker-safe workspace/sign-out reset trigger: clears mutex-protected worker state immediately
// and flags UI-thread fields to be reset at the top of the next build_canvas frame.
request_agents_ui_reset_for_workspace :: proc(app: ^Desktop_App) {
	sync.mutex_lock(&app.job_mu)
	app.agents.reset_pending = true
	app.agents.settings_saving = false
	app.agents.spawn_joined_summary = {}
	sync.mutex_unlock(&app.job_mu)

	sync.mutex_lock(&app.agents.auto_mu)
	for au in app.agents.automations {
		client.free_agent_automation(au)
	}
	clear(&app.agents.automations)
	app.agents.auto_loading = false
	sync.mutex_unlock(&app.agents.auto_mu)
}

// Host/UI-thread-only reset of all workspace-scoped agent UI fields.
agents_ui_reset_for_workspace :: proc(app: ^Desktop_App) {
	app.agents.editing_draft_id = ""
	app.agents.editing_draft_in_thread = false
	app.agents.draft_edit_text = ""
	app.agents.last_channel_id = ""
	app.agents.profile_actor_id = ""
	app.agents.settings_actor_id = ""
	app.agents.settings_synced_id = ""
	app.agents.settings_synced_upd = 0
	app.agents.settings_confirm_rev = false
	app.agents.set_instr_dirty = false
	app.agents.set_instr_truncated = false
	app.agents.set_extra_tool_count = 0
	app.agents.auto_form_open = false
	app.agents.auto_edit_id = ""
	app.agents.spawn_ch_count = 0
	app.agents.spawn_joined_ui_buf = {}

	sync.mutex_lock(&app.job_mu)
	app.agents.reset_pending = false
	app.agents.settings_saving = false
	app.agents.spawn_joined_summary = {}
	sync.mutex_unlock(&app.job_mu)

	sync.mutex_lock(&app.agents.auto_mu)
	for au in app.agents.automations {
		client.free_agent_automation(au)
	}
	clear(&app.agents.automations)
	app.agents.auto_loading = false
	sync.mutex_unlock(&app.agents.auto_mu)
}

@(private = "file")
ag_copy_into :: proc(dst: []u8, src: string) -> string {
	n := min(len(src), len(dst))
	if n < len(src) {
		for n > 0 && (src[n] & 0xC0) == 0x80 {
			n -= 1
		}
	}
	if n > 0 {
		copy(dst[:n], src[:n])
	}
	return string(dst[:n])
}

// Formats active live agent statuses into a concise banner string matching Web parity:
//   Single:   "Scout is searching…" or "Scout is searching — Searching pricing docs"
//   Multiple: "Scout is searching…, Builder is replying…"
format_agent_statuses_line :: proc(
	buf: []u8,
	statuses: []protocol.Agent_Status,
	actors: []protocol.Actor,
	name_mode: Prefs_Name_Display,
) -> string {
	if len(statuses) == 0 {
		return ""
	}
	b := strings.builder_make(0, 160, context.temp_allocator)
	for st, i in statuses {
		if i > 0 {
			strings.write_string(&b, ", ")
		}
		name := st.actor_id
		for a in actors {
			if a.id == st.actor_id {
				name = format_actor_label_for_prefs(name_mode, a.display_name, a.handle, context.temp_allocator)
				break
			}
		}
		verb := client.format_agent_status_verb(st.state)
		det := strings.trim_space(st.detail)
		if len(statuses) == 1 && det != "" {
			fmt.sbprintf(&b, "%s is %s — %s", name, verb, truncate_preview(det, 64))
		} else {
			fmt.sbprintf(&b, "%s is %s…", name, verb)
		}
	}
	return ag_copy_into(buf, strings.to_string(b))
}

// Formats the `" · Approved by Alice"` (or `" · Approved & edited by Alice"`) suffix for sent drafts.
format_message_approval_suffix :: proc(
	approval: Maybe(protocol.Message_Approval),
	actors: []protocol.Actor,
	name_mode: Prefs_Name_Display,
	allocator := context.temp_allocator,
) -> string {
	appr, ok := approval.?
	if !ok || appr.approved_by == "" {
		return ""
	}
	approver := appr.approved_by
	for a in actors {
		if a.id == appr.approved_by {
			approver = format_actor_label_for_prefs(name_mode, a.display_name, a.handle, context.temp_allocator)
			break
		}
	}
	if appr.edited {
		return fmt.aprintf(" · Approved & edited by %s", approver, allocator = allocator)
	}
	return fmt.aprintf(" · Approved by %s", approver, allocator = allocator)
}

// Measures height needed for the pending Draft + Suggestion cards stack in the active channel
// (top-level channel cards; capped cleanly so the message timeline always remains usable, and
// returns 0 when available viewport space cannot fit even a single card).
compute_channel_agent_cards_height :: proc(app: ^Desktop_App, channel_id: string, main_w: f32, max_avail_h: f32 = 290) -> f32 {
	if channel_id == "" || max_avail_h <= 0 {
		return 0
	}
	editing_in_main := app.agents.editing_draft_id != "" && !app.agents.editing_draft_in_thread
	editing_first_draft := false
	first_draft_failed := false
	failed_visible_extra: f32 = 0
	sync.mutex_lock(&app.client_state.mu)
	drafts_n := 0
	if dlist, ok := app.client_state.drafts_by_channel[channel_id]; ok {
		for d in dlist {
			if client.is_draft_visible(d.state) {
				if drafts_n == 0 {
					if d.state == "pending" && editing_in_main && d.id == app.agents.editing_draft_id {
						editing_first_draft = true
					}
					if d.state == "failed" {
						first_draft_failed = true
					}
				}
				if drafts_n < 2 && d.state == "failed" {
					failed_visible_extra += 20
				}
				drafts_n += 1
			}
		}
	}
	sugs_n := 0
	if slist, ok := app.client_state.suggestions_by_channel[channel_id]; ok {
		for s in slist {
			if s.state == "pending" {
				sugs_n += 1
			}
		}
	}
	sync.mutex_unlock(&app.client_state.mu)

	if drafts_n == 0 && sugs_n == 0 {
		return 0
	}

	// Ensure at least one card can actually render; otherwise reserve 0 so there is no empty gap.
	first_card_h: f32 = 0
	if drafts_n > 0 {
		if editing_first_draft {
			first_card_h = 144
		} else if first_draft_failed {
			first_card_h = 122
		} else {
			first_card_h = 102
		}
	} else {
		first_card_h = 94
	}
	if max_avail_h < first_card_h {
		return 0
	}

	_ = main_w
	total: f32 = 6 + failed_visible_extra
	vis_d := min(drafts_n, 2)
	for i in 0 ..< vis_d {
		_ = i
		total += 108
	}
	if editing_in_main && vis_d > 0 {
		total += 42
	}
	if drafts_n > vis_d {
		total += 20
	}
	vis_s := min(sugs_n, 2 if vis_d == 0 else 1)
	for i in 0 ..< vis_s {
		_ = i
		total += 100
	}
	if sugs_n > vis_s {
		total += 20
	}
	return min(total, min(max_avail_h, 290))
}

// Renders pending Draft cards (Send / Edit / Discard) and Suggestion cards (Do it / Not now)
// cleanly stacked above the typing indicator / composer bar.
build_channel_agent_cards :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	channel_id: string,
	x, y, w, avail_h: f32,
	thread_filter := "",
	only_thread := false,
) -> f32 {
	if channel_id == "" || avail_h < 40 {
		return 0
	}
	t := app.theme
	pad: f32 = 16 if !only_thread else 14
	iw := w - pad * 2
	if iw < 160 {
		return 0
	}

	// Snapshot drafts, suggestions, actors, and human permission under client_state.mu
	// (clone into context.temp_allocator BEFORE unlocking so concurrent WS frees never UAF).
	sync.mutex_lock(&app.client_state.mu)
	can_resolve := !app.client_state.has_me || app.client_state.me.kind == "human"
	name_mode := prefs_name_display(app)

	drafts := make([dynamic]protocol.Agent_Draft, 0, 4, context.temp_allocator)
	if dlist, ok := app.client_state.drafts_by_channel[channel_id]; ok {
		for d in dlist {
			if !client.is_draft_visible(d.state) {
				continue
			}
			if only_thread {
				if d.thread_root_id != thread_filter {
					continue
				}
			}
			append(&drafts, client.clone_agent_draft(d, context.temp_allocator))
		}
	}

	sugs := make([dynamic]protocol.Agent_Suggestion, 0, 4, context.temp_allocator)
	if slist, ok := app.client_state.suggestions_by_channel[channel_id]; ok {
		for s in slist {
			if s.state != "pending" {
				continue
			}
			if only_thread {
				if s.thread_root_id != thread_filter {
					continue
				}
			}
			append(&sugs, client.clone_agent_suggestion(s, context.temp_allocator))
		}
	}

	actor_names := make(map[string]string, len(app.client_state.actors) + 1, context.temp_allocator)
	for a in app.client_state.actors {
		actor_names[strings.clone(a.id, context.temp_allocator)] = format_actor_label_for_prefs(name_mode, a.display_name, a.handle, context.temp_allocator)
	}
	sync.mutex_unlock(&app.client_state.mu)

	if len(drafts) == 0 && len(sugs) == 0 {
		return 0
	}

	cur_y := y + 4
	max_y := y + avail_h
	max_d := 1 if only_thread else 2
	max_s := 1 if (only_thread || len(drafts) > 0) else 2

	draft_bg := dagda.Color{32, 29, 44, 255} if t.is_dark else dagda.Color{255, 251, 235, 255}
	draft_border := t.amber_star
	sug_bg := dagda.Color{24, 34, 46, 255} if t.is_dark else dagda.Color{240, 249, 255, 255}
	sug_border := t.accent

	// 1. Draft cards
	now_unix := protocol.now_unix()
	shown_d := 0
	for d in drafts {
		if shown_d >= max_d || app.agents.draft_count >= MAX_VISIBLE_DRAFT_CARDS {
			break
		}
		is_sending := d.state == "sending"
		is_failed := d.state == "failed"
		is_pending := d.state == "pending"
		sending_timed_out := d.sending_timed_out || (is_sending && d.resolved_at > 0 && now_unix - d.resolved_at >= 60)

		if !is_pending && app.agents.editing_draft_id == d.id {
			app.agents.editing_draft_id = ""
			app.agents.editing_draft_in_thread = false
			app.agents.draft_edit_text = ""
		}

		is_editing := is_pending &&
			!app.agents.draft_edit_emitted &&
			app.agents.editing_draft_id != "" &&
			app.agents.editing_draft_id == d.id &&
			(only_thread == app.agents.editing_draft_in_thread)
		card_h: f32 = 102
		if is_editing {
			card_h = 144
		} else if is_failed {
			card_h = 122
		}
		if cur_y + card_h > max_y + 4 {
			break
		}
		if is_editing {
			app.agents.draft_edit_emitted = true
		}
		slot := app.agents.draft_count
		app.agents.draft_count += 1
		shown_d += 1

		ds := &app.agents.draft_slots[slot]
		ds.draft_id = ag_copy_into(ds.draft_id_buf[:], d.id)
		ds.channel_id = ag_copy_into(ds.channel_id_buf[:], d.channel_id)
		ds.thread_root_id = ag_copy_into(ds.thread_buf[:], d.thread_root_id)
		ds.agent_actor_id = ag_copy_into(ds.agent_id_buf[:], d.agent_actor_id)
		ds.in_thread = only_thread

		ag_name := actor_names[d.agent_actor_id]
		if ag_name == "" {
			ag_name = d.agent_actor_id
		}
		ag_lbl := fmt.bprintf(ds.agent_lbl_buf[:], "%s", truncate_preview(ag_name, 22))

		card_border := draft_border
		badge_color := t.amber_star
		badge_lbl := ""
		kind_lbl := "Internal note" if d.internal else "Draft"
		if is_sending {
			card_border = t.amber_star if sending_timed_out else t.accent
			badge_color = t.amber_star if sending_timed_out else t.accent_hover
			badge_lbl = fmt.bprintf(ds.badge_buf[:], "AI · %s · %s", kind_lbl, "Sending… (delayed)" if sending_timed_out else "Sending…")
		} else if is_failed {
			card_border = t.danger
			badge_color = t.danger
			badge_lbl = fmt.bprintf(ds.badge_buf[:], "AI · %s · Delivery failed", kind_lbl)
		} else {
			badge_lbl = fmt.bprintf(ds.badge_buf[:], "AI · %s · Pending approval", kind_lbl)
		}

		// Background & accent stripe first.
		add_rect(app, c, ID_DRAFT_CARD_BG_BASE + dagda.Object_Id(slot), "agent_draft.card", {x + pad, cur_y, iw, card_h}, draft_bg, card_border, 1, 9)
		add_rect(app, c, ID_DRAFT_CARD_BAR_BASE + dagda.Object_Id(slot), "agent_draft.stripe", {x + pad, cur_y + 4, 3, card_h - 8}, card_border, radius = 2)

		// Compute header row geometry: [cur_y + 6 .. cur_y + 26].
		hx := x + pad + 12
		hy := cur_y + 6
		ag_w := clamp(math.ceil(sdlhost.measure_text(ag_lbl, 12).width) + 12, 48, min(iw * 0.42, 160))
		th_btn_w: f32 = (!only_thread && d.thread_root_id != "") ? 68 : 0
		badge_x := hx + ag_w + 4
		badge_w := max(x + pad + iw - 10 - th_btn_w - badge_x - (th_btn_w > 0 ? 6 : 0), 0)

		// Emit decorative labels BEFORE interactive buttons so Dagda hit-testing never covers a button.
		if badge_w >= 24 {
			add_label(app, c, ID_DRAFT_CARD_BADGE_BASE + dagda.Object_Id(slot), "agent_draft.badge", badge_lbl, {badge_x, hy, badge_w, 20}, {
				box = .None, color = badge_color, font_size = 11, align = .Left, valign = .Middle, inset = 0,
			})
		}
		if is_editing {
			// Editable body: [cur_y + 32 .. cur_y + 100] (cleanly below header & above buttons).
			add_el(app, c, {
				info   = {id = ID_DRAFT_EDIT_FLD, role = "agent_draft.edit_input"},
				kind   = .Label,
				text   = app.agents.draft_edit_text,
				bounds = {hx, cur_y + 32, iw - 24, 68},
			})
			if c.wrap_n < MAX_WRAP {
				app.wrap_targets[c.wrap_n] = ID_DRAFT_EDIT_FLD
				c.wrap_n += 1
			}
		} else {
			// Draft preview body: [cur_y + 28 .. cur_y + 64] (cleanly below header [6..26] & above buttons/status).
			plain := strip_markdown_for_measure(d.body, context.temp_allocator)
			body_s := fmt.bprintf(ds.body_buf[:], "%s", truncate_preview(plain, 180))
			body_id := ID_DRAFT_CARD_BODY_BASE + dagda.Object_Id(slot)
			add_label(app, c, body_id, "agent_draft.body", body_s, {hx - 16, cur_y + 28, iw - 24 + 32, 36}, {
				box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Top, inset = 0,
			}, rich = true)
			if c.wrap_n < MAX_WRAP {
				app.wrap_targets[c.wrap_n] = body_id
				c.wrap_n += 1
			}
		}

		// Status / error banner for sending and failed external drafts.
		if is_sending {
			status_txt := "Still waiting for delivery confirmation — do not retry blindly" if sending_timed_out else "Sending… waiting for external delivery confirmation"
			status_s := fmt.bprintf(ds.status_buf[:], "%s", status_txt)
			add_label(app, c, ID_DRAFT_CARD_STATUS_BASE + dagda.Object_Id(slot), "agent_draft.status", status_s, {hx, cur_y + 68, iw - 24, 24}, {
				box = .None, color = t.amber_star if sending_timed_out else t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
			})
		} else if is_failed {
			err_txt := d.delivery_error if strings.trim_space(d.delivery_error) != "" else "External delivery failed"
			status_s := fmt.bprintf(ds.status_buf[:], "Delivery failed: %s", truncate_preview(err_txt, 160))
			add_label(app, c, ID_DRAFT_CARD_STATUS_BASE + dagda.Object_Id(slot), "agent_draft.error", status_s, {hx, cur_y + 64, iw - 24, 20}, {
				box = .None, color = t.danger, font_size = 11, align = .Left, valign = .Middle, inset = 0,
			})
		}

		// Interactive header & action buttons emitted AFTER decorative labels.
		add_button(app, c, ID_DRAFT_CARD_AGENT_BTN_BASE + dagda.Object_Id(slot), "agent_draft.agent", ag_lbl, {hx, hy, ag_w, 20}, {
			fill = {0, 0, 0, 0}, hover = t.bg_hover, border = {0, 0, 0, 0}, text = t.text_primary, corner_radius = 5, font_size = 12, align = .Left, inset = 4,
		})
		if th_btn_w > 0 {
			add_button(app, c, ID_DRAFT_CARD_THREAD_BTN_BASE + dagda.Object_Id(slot), "agent_draft.thread_link", "In thread", {x + pad + iw - th_btn_w - 10, hy, th_btn_w, 20}, {
				fill = t.bg_surface, hover = t.bg_hover, border = t.border, text = t.text_secondary, corner_radius = 5, font_size = 10,
			})
		}

		if is_editing {
			by := cur_y + 108
			add_button(app, c, ID_DRAFT_EDIT_SAVE_BTN, "agent_draft.save_send", "Save & Send", {hx, by, 96, 26}, {
				fill = t.online_green, hover = t.online_green, border = t.online_green, text = {255, 255, 255, 255}, corner_radius = 6, font_size = 12,
			})
			add_button(app, c, ID_DRAFT_EDIT_CANCEL_BTN, "agent_draft.cancel_edit", "Cancel", {hx + 104, by, 68, 26}, {
				fill = t.bg_surface, hover = t.bg_hover, border = t.border, text = t.text_secondary, corner_radius = 6, font_size = 12,
			})
		} else if is_failed && can_resolve {
			by := cur_y + 88
			add_button(app, c, ID_DRAFT_CARD_DISCARD_BTN_BASE + dagda.Object_Id(slot), "agent_draft.dismiss", "Dismiss", {hx, by, 76, 26}, {
				fill = t.bg_surface, hover = t.bg_hover, border = t.danger, text = t.danger, corner_radius = 6, font_size = 12,
			})
		} else if is_pending && can_resolve {
			by := cur_y + 68
			add_button(app, c, ID_DRAFT_CARD_SEND_BTN_BASE + dagda.Object_Id(slot), "agent_draft.send", "Send", {hx, by, 66, 26}, {
				fill = t.online_green, hover = t.online_green, border = t.online_green, text = {255, 255, 255, 255}, corner_radius = 6, font_size = 12,
			})
			add_button(app, c, ID_DRAFT_CARD_EDIT_BTN_BASE + dagda.Object_Id(slot), "agent_draft.edit", "Edit", {hx + 74, by, 58, 26}, {
				fill = t.bg_surface, hover = t.bg_hover, border = t.border, text = t.text_primary, corner_radius = 6, font_size = 12,
			})
			add_button(app, c, ID_DRAFT_CARD_DISCARD_BTN_BASE + dagda.Object_Id(slot), "agent_draft.discard", "Discard", {hx + 140, by, 72, 26}, {
				fill = t.bg_surface, hover = t.bg_hover, border = t.danger, text = t.danger, corner_radius = 6, font_size = 12,
			})
		}
		cur_y += card_h + 6
	}
	if len(drafts) > shown_d && !only_thread && cur_y + 18 <= max_y {
		more_s := fmt.bprintf(app.agents.draft_more_buf[:], "+%d more pending draft(s) in this channel", len(drafts) - shown_d)
		add_label(app, c, ID_DRAFT_MORE_LBL, "agent_draft.more", more_s, {x + pad + 4, cur_y, iw - 8, 16}, {
			box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		cur_y += 18
	}

	// 2. Suggestion cards (Do it / Not now)
	shown_s := 0
	for s in sugs {
		if shown_s >= max_s || app.agents.sug_count >= MAX_VISIBLE_SUG_CARDS {
			break
		}
		card_h: f32 = 94
		if cur_y + card_h > max_y + 4 {
			break
		}
		slot := app.agents.sug_count
		app.agents.sug_count += 1
		shown_s += 1

		ss := &app.agents.sug_slots[slot]
		ss.sug_id = ag_copy_into(ss.sug_id_buf[:], s.id)
		ss.channel_id = ag_copy_into(ss.channel_id_buf[:], s.channel_id)
		ss.thread_root_id = ag_copy_into(ss.thread_buf[:], s.thread_root_id)
		ss.agent_actor_id = ag_copy_into(ss.agent_id_buf[:], s.agent_actor_id)

		ag_name := actor_names[s.agent_actor_id]
		if ag_name == "" {
			ag_name = s.agent_actor_id
		}
		ag_lbl := fmt.bprintf(ss.agent_lbl_buf[:], "%s", truncate_preview(ag_name, 22))
		badge_lbl := fmt.bprintf(ss.badge_buf[:], "AI · Suggestion")

		// Background & accent stripe first.
		add_rect(app, c, ID_SUG_CARD_BG_BASE + dagda.Object_Id(slot), "agent_suggestion.card", {x + pad, cur_y, iw, card_h}, sug_bg, sug_border, 1, 9)
		add_rect(app, c, ID_SUG_CARD_BAR_BASE + dagda.Object_Id(slot), "agent_suggestion.stripe", {x + pad, cur_y + 4, 3, card_h - 8}, sug_border, radius = 2)

		hx := x + pad + 12
		hy := cur_y + 6
		ag_w := clamp(math.ceil(sdlhost.measure_text(ag_lbl, 12).width) + 12, 48, min(iw * 0.42, 160))
		th_btn_w: f32 = (!only_thread && s.thread_root_id != "") ? 68 : 0
		badge_x := hx + ag_w + 4
		badge_w := max(x + pad + iw - 10 - th_btn_w - badge_x - (th_btn_w > 0 ? 6 : 0), 0)

		// Emit decorative labels BEFORE interactive buttons with non-overlapping vertical tracks:
		// Header [6..26], Summary [28..44], Action [45..60], Buttons [63..87].
		if badge_w >= 24 {
			add_label(app, c, ID_SUG_CARD_BADGE_BASE + dagda.Object_Id(slot), "agent_suggestion.badge", badge_lbl, {badge_x, hy, badge_w, 20}, {
				box = .None, color = t.accent_hover, font_size = 11, align = .Left, valign = .Middle, inset = 0,
			})
		}
		max_sum := max(int((iw - 24) / 6.5), 28)
		sum_s := fmt.bprintf(ss.summary_buf[:], "%s", truncate_preview(s.summary, max_sum))
		add_label(app, c, ID_SUG_CARD_SUMMARY_BASE + dagda.Object_Id(slot), "agent_suggestion.summary", sum_s, {hx, cur_y + 28, iw - 24, 16}, {
			box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
		if strings.trim_space(s.proposed_action) != "" && strings.trim_space(s.proposed_action) != strings.trim_space(s.summary) {
			act_s := fmt.bprintf(ss.action_buf[:], "%s", truncate_preview(s.proposed_action, max_sum + 8))
			add_label(app, c, ID_SUG_CARD_ACTION_BASE + dagda.Object_Id(slot), "agent_suggestion.action", act_s, {hx, cur_y + 45, iw - 24, 15}, {
				box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
			})
		}

		// Interactive header & action buttons AFTER decorative labels.
		add_button(app, c, ID_SUG_CARD_AGENT_BTN_BASE + dagda.Object_Id(slot), "agent_suggestion.agent", ag_lbl, {hx, hy, ag_w, 20}, {
			fill = {0, 0, 0, 0}, hover = t.bg_hover, border = {0, 0, 0, 0}, text = t.text_primary, corner_radius = 5, font_size = 12, align = .Left, inset = 4,
		})
		if th_btn_w > 0 {
			add_button(app, c, ID_SUG_CARD_THREAD_BTN_BASE + dagda.Object_Id(slot), "agent_suggestion.thread_link", "In thread", {x + pad + iw - th_btn_w - 10, hy, th_btn_w, 20}, {
				fill = t.bg_surface, hover = t.bg_hover, border = t.border, text = t.text_secondary, corner_radius = 5, font_size = 10,
			})
		}
		if can_resolve {
			by := cur_y + 63
			add_button(app, c, ID_SUG_CARD_ACCEPT_BTN_BASE + dagda.Object_Id(slot), "agent_suggestion.accept", "Do it", {hx, by, 72, 24}, {
				fill = t.accent, hover = t.accent_hover, border = t.accent, text = {255, 255, 255, 255}, corner_radius = 6, font_size = 12,
			})
			add_button(app, c, ID_SUG_CARD_DISMISS_BTN_BASE + dagda.Object_Id(slot), "agent_suggestion.dismiss", "Not now", {hx + 80, by, 78, 24}, {
				fill = t.bg_surface, hover = t.bg_hover, border = t.border, text = t.text_secondary, corner_radius = 6, font_size = 12,
			})
		}
		cur_y += card_h + 6
	}
	if len(sugs) > shown_s && !only_thread && cur_y + 18 <= max_y {
		more_s := fmt.bprintf(app.agents.sug_more_buf[:], "+%d more suggestion(s) in this channel", len(sugs) - shown_s)
		add_label(app, c, ID_SUG_MORE_LBL, "agent_suggestion.more", more_s, {x + pad + 4, cur_y, iw - 8, 16}, {
			box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		cur_y += 18
	}

	return cur_y - y
}

// Handles clicks on Draft cards & Suggestion cards.
handle_agent_cards_click :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> bool {
	// Inline draft edit Save & Send / Cancel
	if id == ID_DRAFT_EDIT_SAVE_BTN {
		return submit_edited_draft(app)
	}
	if id == ID_DRAFT_EDIT_CANCEL_BTN {
		app.agents.editing_draft_id = ""
		app.agents.editing_draft_in_thread = false
		app.agents.draft_edit_text = ""
		return true
	}

	// Draft card buttons
	if id >= ID_DRAFT_CARD_SEND_BTN_BASE && id < ID_DRAFT_CARD_SEND_BTN_BASE + dagda.Object_Id(app.agents.draft_count) {
		slot := int(id - ID_DRAFT_CARD_SEND_BTN_BASE)
		ds := &app.agents.draft_slots[slot]
		if ds.draft_id != "" {
			enqueue_job(app, {kind = .Send_Agent_Draft, str1 = ds.channel_id, str2 = ds.draft_id, flag = false})
			return true
		}
	}
	if id >= ID_DRAFT_CARD_EDIT_BTN_BASE && id < ID_DRAFT_CARD_EDIT_BTN_BASE + dagda.Object_Id(app.agents.draft_count) {
		slot := int(id - ID_DRAFT_CARD_EDIT_BTN_BASE)
		ds := &app.agents.draft_slots[slot]
		if ds.draft_id != "" {
			// Load full original draft body from client_state
			full_body := ""
			sync.mutex_lock(&app.client_state.mu)
			if dlist, ok := app.client_state.drafts_by_channel[ds.channel_id]; ok {
				for d in dlist {
					if d.id == ds.draft_id {
						full_body = strings.clone(d.body, context.temp_allocator)
						break
					}
				}
			}
			sync.mutex_unlock(&app.client_state.mu)
			app.agents.editing_draft_id = ag_copy_into(app.agents.editing_draft_buf[:], ds.draft_id)
			app.agents.editing_draft_in_thread = ds.in_thread
			app.agents.draft_edit_text = ag_copy_into(app.agents.draft_edit_buf[:], full_body)
			_ = sdlhost.request_text_selection(ID_DRAFT_EDIT_FLD, len(app.agents.draft_edit_text), len(app.agents.draft_edit_text))
			return true
		}
	}
	if id >= ID_DRAFT_CARD_DISCARD_BTN_BASE && id < ID_DRAFT_CARD_DISCARD_BTN_BASE + dagda.Object_Id(app.agents.draft_count) {
		slot := int(id - ID_DRAFT_CARD_DISCARD_BTN_BASE)
		ds := &app.agents.draft_slots[slot]
		if ds.draft_id != "" {
			if app.agents.editing_draft_id == ds.draft_id {
				app.agents.editing_draft_id = ""
				app.agents.editing_draft_in_thread = false
				app.agents.draft_edit_text = ""
			}
			enqueue_job(app, {kind = .Discard_Agent_Draft, str1 = ds.channel_id, str2 = ds.draft_id})
			return true
		}
	}
	if id >= ID_DRAFT_CARD_AGENT_BTN_BASE && id < ID_DRAFT_CARD_AGENT_BTN_BASE + dagda.Object_Id(app.agents.draft_count) {
		slot := int(id - ID_DRAFT_CARD_AGENT_BTN_BASE)
		aid := app.agents.draft_slots[slot].agent_actor_id
		if aid != "" {
			open_agent_profile_panel(app, aid)
			return true
		}
	}
	if id >= ID_DRAFT_CARD_THREAD_BTN_BASE && id < ID_DRAFT_CARD_THREAD_BTN_BASE + dagda.Object_Id(app.agents.draft_count) {
		slot := int(id - ID_DRAFT_CARD_THREAD_BTN_BASE)
		ds := &app.agents.draft_slots[slot]
		if ds.channel_id != "" && ds.thread_root_id != "" {
			app.right_panel = .Thread
			enqueue_job(app, {kind = .Load_Thread, str1 = ds.channel_id, str2 = ds.thread_root_id})
			return true
		}
	}

	// Suggestion card buttons
	if id >= ID_SUG_CARD_ACCEPT_BTN_BASE && id < ID_SUG_CARD_ACCEPT_BTN_BASE + dagda.Object_Id(app.agents.sug_count) {
		slot := int(id - ID_SUG_CARD_ACCEPT_BTN_BASE)
		ss := &app.agents.sug_slots[slot]
		if ss.sug_id != "" {
			enqueue_job(app, {kind = .Accept_Agent_Suggestion, str1 = ss.channel_id, str2 = ss.sug_id})
			return true
		}
	}
	if id >= ID_SUG_CARD_DISMISS_BTN_BASE && id < ID_SUG_CARD_DISMISS_BTN_BASE + dagda.Object_Id(app.agents.sug_count) {
		slot := int(id - ID_SUG_CARD_DISMISS_BTN_BASE)
		ss := &app.agents.sug_slots[slot]
		if ss.sug_id != "" {
			enqueue_job(app, {kind = .Dismiss_Agent_Suggestion, str1 = ss.channel_id, str2 = ss.sug_id})
			return true
		}
	}
	if id >= ID_SUG_CARD_AGENT_BTN_BASE && id < ID_SUG_CARD_AGENT_BTN_BASE + dagda.Object_Id(app.agents.sug_count) {
		slot := int(id - ID_SUG_CARD_AGENT_BTN_BASE)
		aid := app.agents.sug_slots[slot].agent_actor_id
		if aid != "" {
			open_agent_profile_panel(app, aid)
			return true
		}
	}
	if id >= ID_SUG_CARD_THREAD_BTN_BASE && id < ID_SUG_CARD_THREAD_BTN_BASE + dagda.Object_Id(app.agents.sug_count) {
		slot := int(id - ID_SUG_CARD_THREAD_BTN_BASE)
		ss := &app.agents.sug_slots[slot]
		if ss.channel_id != "" && ss.thread_root_id != "" {
			app.right_panel = .Thread
			enqueue_job(app, {kind = .Load_Thread, str1 = ss.channel_id, str2 = ss.thread_root_id})
			return true
		}
	}

	return false
}

submit_edited_draft :: proc(app: ^Desktop_App) -> bool {
	if app.agents.editing_draft_id == "" {
		return false
	}
	body := strings.trim_space(app.agents.draft_edit_text)
	if body == "" {
		set_status_banner(app, "Draft message cannot be empty")
		return true
	}
	ch_id := ""
	for i in 0 ..< app.agents.draft_count {
		if app.agents.draft_slots[i].draft_id == app.agents.editing_draft_id {
			ch_id = app.agents.draft_slots[i].channel_id
			break
		}
	}
	enqueue_job(app, {
		kind = .Send_Agent_Draft,
		str1 = ch_id,
		str2 = app.agents.editing_draft_id,
		str3 = body,
		flag = true,
	})
	app.agents.editing_draft_id = ""
	app.agents.editing_draft_in_thread = false
	app.agents.draft_edit_text = ""
	return true
}

// Worker handlers for Drafts & Suggestions.
worker_send_agent_draft :: proc(app: ^Desktop_App, job: ^Net_Job) {
	res, err := client.api_send_draft(&app.api, job.str2, job.str3, job.flag)
	defer client.free_agent_draft(res.draft)
	if err != "" {
		set_status_banner(app, "Send draft failed: %s", err)
	} else if client.is_draft_visible(res.draft.state) {
		// External-delivery draft transitioned to `sending` (awaiting delivery confirmation).
		client.state_upsert_draft(&app.client_state, res.draft)
		set_status_banner(app, "Sending draft externally…")
	} else {
		ch_id := res.draft.channel_id if res.draft.channel_id != "" else job.str1
		client.state_remove_draft(&app.client_state, ch_id, job.str2)
		if res.message.id != "" {
			sync.mutex_lock(&app.client_state.mu)
			if res.message.thread_root_id != "" {
				tlist, thas := app.client_state.thread_messages_by_root[res.message.thread_root_id]
				if !thas {
					tlist = make([dynamic]protocol.Message)
				}
				dup := false
				for m in tlist {
					if m.id == res.message.id {
						dup = true
						break
					}
				}
				if !dup {
					append(&tlist, res.message)
					if !thas {
						app.client_state.thread_messages_by_root[strings.clone(res.message.thread_root_id)] = tlist
					} else {
						app.client_state.thread_messages_by_root[res.message.thread_root_id] = tlist
					}
				}
			} else {
				list, has := app.client_state.messages_by_channel[res.message.channel_id]
				if !has {
					list = make([dynamic]protocol.Message)
				}
				dup := false
				for m in list {
					if m.id == res.message.id {
						dup = true
						break
					}
				}
				if !dup {
					append(&list, res.message)
					if !has {
						app.client_state.messages_by_channel[strings.clone(res.message.channel_id)] = list
					} else {
						app.client_state.messages_by_channel[res.message.channel_id] = list
					}
				}
			}
			sync.mutex_unlock(&app.client_state.mu)
		}
		set_status_banner(app, job.flag ? "Draft edited & sent" : "Draft approved & sent")
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

worker_discard_agent_draft :: proc(app: ^Desktop_App, job: ^Net_Job) {
	draft, err := client.api_discard_draft(&app.api, job.str2, context.temp_allocator)
	if err != "" {
		set_status_banner(app, "Discard draft failed: %s", err)
	} else {
		ch_id := draft.channel_id if draft.channel_id != "" else job.str1
		client.state_remove_draft(&app.client_state, ch_id, job.str2)
		set_status_banner(app, "Draft discarded")
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

worker_accept_agent_suggestion :: proc(app: ^Desktop_App, job: ^Net_Job) {
	res, err := client.api_accept_suggestion(&app.api, job.str2, context.temp_allocator)
	if err != "" {
		set_status_banner(app, "Accept suggestion failed: %s", err)
	} else {
		ch_id := res.suggestion.channel_id if res.suggestion.channel_id != "" else job.str1
		client.state_remove_suggestion(&app.client_state, ch_id, job.str2)
		set_status_banner(app, "Suggestion accepted — agent queued to act")
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

worker_dismiss_agent_suggestion :: proc(app: ^Desktop_App, job: ^Net_Job) {
	sug, err := client.api_dismiss_suggestion(&app.api, job.str2, context.temp_allocator)
	if err != "" {
		set_status_banner(app, "Dismiss suggestion failed: %s", err)
	} else {
		ch_id := sug.channel_id if sug.channel_id != "" else job.str1
		client.state_remove_suggestion(&app.client_state, ch_id, job.str2)
		set_status_banner(app, "Suggestion dismissed")
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}
