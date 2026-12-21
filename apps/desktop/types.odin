package main

import "core:net"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:protocol"

// App identifiers for single-instance locking, URL scheme, and OS credential store.
APP_ID          :: "app.visioffice.awen"
URL_SCHEME      :: "awen"
CRED_SERVICE    :: "app.visioffice.awen"
CRED_ACCOUNT    :: "device_token"
CRED_SERVER_KEY :: "server_url"

// Default logical window dimensions (HiDPI scaled automatically by Dagda v0.18).
DEFAULT_WIN_W :: f32(1280)
DEFAULT_WIN_H :: f32(820)
RAIL_W        :: f32(54)
SIDEBAR_W     :: f32(246)
RIGHT_PANEL_W :: f32(344)
HEADER_H      :: f32(58)
COMPOSER_H    :: f32(94)
EDIT_BANNER_H :: f32(32)
PENDING_BAR_H :: f32(34)
DATE_DIV_H    :: f32(28)

// Fixed capacities for Dagda's borrowed App slices (host-thread refreshed in build_canvas).
MAX_RAIL_WORKSPACES         :: 9
// Hover Pill (+3) + Preferences (+1) + #40 Composer (+3) + #41/#42 Header (+4) + #43/#44 Sidebar (+3)
NUM_UI_ICONS                :: 25
MAX_TOOLTIPS                :: 96
MAX_ADMIN_AGENTS            :: 16
MAX_DM_PICKER_ROWS          :: 32
MAX_NEW_DM_SELECT           :: 16
MAX_SIDEBAR_CHANNELS        :: 64
MAX_VISIBLE_MSGS            :: 48
MAX_RIGHT_ITEMS             :: 40
MAX_ELEMENTS                :: 2048
MAX_GRAPHICS                :: 640
MAX_LABEL_STYLES            :: 720
MAX_BUTTON_STYLES           :: 960
MAX_SELECTABLE              :: 64
MAX_WRAP                    :: 128
MAX_TEXT_LINKS              :: 256
MAX_STYLED_TEXTS            :: 144
// #35 Formatting, Block Markdown & Hotkeys
MAX_SPANS_PER_MSG           :: 48
MAX_POPOVER_ITEMS           :: 8
MAX_RX_PILLS_PER_MSG        :: 6
EMOJI_PICKER_COUNT          :: 24
MAX_PALETTE_ROWS            :: 64
MAX_MSG_BODY_BUF            :: 2048
MAX_PENDING_ATTACHMENTS     :: 4
MAX_CACHED_IMAGES           :: 32
MAX_MSG_ATTACHMENTS_PER_ROW :: 2
// #34 Search, Schedule, Forward & Drafts
MAX_SCHEDULED_ITEMS         :: 20
MAX_FORWARD_DESTS           :: 32

// Curated common workplace reaction emojis for the anchored emoji picker popover (#29).
EMOJI_PICKER_LIST := [EMOJI_PICKER_COUNT]string{
	"👍", "👎", "❤️", "🚀", "🎉", "👀",
	"🔥", "✅", "😂", "🙌", "💡", "🙏",
	"💯", "⚡", "🤔", "👏", "😎", "✨",
	"🐛", "🛠️", "📌", "💬", "❤️‍🔥", "🥳",
}

// Stable Object_Id allocations (never derived from transient loop indexes).
ID_BG_MAIN           :: dagda.Object_Id(1)
ID_BG_SIDEBAR        :: dagda.Object_Id(2)
ID_BG_HEADER         :: dagda.Object_Id(3)
ID_BG_COMPOSER       :: dagda.Object_Id(4)
ID_BG_RIGHT          :: dagda.Object_Id(5)
ID_BG_SIGNIN_CARD    :: dagda.Object_Id(6)
ID_DIVIDER_LEFT      :: dagda.Object_Id(7)
ID_DIVIDER_RIGHT     :: dagda.Object_Id(8)
ID_DIVIDER_HEADER    :: dagda.Object_Id(9)
ID_DIVIDER_COMPOSER  :: dagda.Object_Id(10)
ID_COMPOSER_CARD     :: dagda.Object_Id(11)

// Sign-in form IDs.
ID_SIGNIN_MARK_BG    :: dagda.Object_Id(18)
ID_SIGNIN_MARK_TXT   :: dagda.Object_Id(19)
ID_SIGNIN_MARK_TAIL  :: dagda.Object_Id(33)
ID_SIGNIN_TITLE      :: dagda.Object_Id(20)
ID_SIGNIN_SUBTITLE   :: dagda.Object_Id(21)
ID_SIGNIN_SERVER_LBL :: dagda.Object_Id(22)
ID_SIGNIN_SERVER_FLD :: dagda.Object_Id(23)
ID_SIGNIN_TOKEN_LBL  :: dagda.Object_Id(24)
ID_SIGNIN_TOKEN_FLD  :: dagda.Object_Id(25)
ID_SIGNIN_REVEAL_BTN :: dagda.Object_Id(26)
ID_SIGNIN_SSO_BTN    :: dagda.Object_Id(27)
ID_SIGNIN_CONNECT    :: dagda.Object_Id(28)
ID_SIGNIN_STATUS     :: dagda.Object_Id(29)
ID_SIGNIN_OR_LINE_L  :: dagda.Object_Id(30)
ID_SIGNIN_OR_LABEL   :: dagda.Object_Id(31)
ID_SIGNIN_OR_LINE_R  :: dagda.Object_Id(32)

// Workspace chrome & header IDs.
ID_WS_MARK_BG        :: dagda.Object_Id(38)
ID_WS_MARK_TXT       :: dagda.Object_Id(39)
ID_WS_TITLE          :: dagda.Object_Id(40)
ID_WS_STATUS_DOT     :: dagda.Object_Id(37)
ID_WS_STATUS         :: dagda.Object_Id(41)
ID_WS_SWITCH_BTN     :: dagda.Object_Id(42)
ID_NAV_THREADS       :: dagda.Object_Id(43)
ID_NAV_ACTIVITY      :: dagda.Object_Id(44)
ID_NAV_LATER         :: dagda.Object_Id(45)
ID_SECTION_STARRED   :: dagda.Object_Id(46)
ID_SECTION_CHANNELS  :: dagda.Object_Id(47)
ID_SECTION_DMS       :: dagda.Object_Id(48)
ID_ME_PILL_BG        :: dagda.Object_Id(49)
ID_ME_AVATAR_BG      :: dagda.Object_Id(53)
ID_ME_AVATAR_TXT     :: dagda.Object_Id(54)
ID_ME_DOT            :: dagda.Object_Id(50)
ID_ME_NAME           :: dagda.Object_Id(51)
ID_ME_STATUS         :: dagda.Object_Id(52)
ID_ACTIVE_CH_BAR     :: dagda.Object_Id(55)

ID_CH_TITLE          :: dagda.Object_Id(60)
ID_CH_TOPIC          :: dagda.Object_Id(61)
ID_BTN_STAR          :: dagda.Object_Id(62)
ID_BTN_PINS          :: dagda.Object_Id(63)
ID_BTN_SEARCH        :: dagda.Object_Id(64)
ID_BTN_SWITCHER      :: dagda.Object_Id(65)
ID_BTN_JAM           :: dagda.Object_Id(66)
ID_BTN_LOAD_OLDER    :: dagda.Object_Id(67)
ID_BTN_NEW_MSGS      :: dagda.Object_Id(68)
ID_EMPTY_STATE       :: dagda.Object_Id(69)
ID_TOAST_BAR         :: dagda.Object_Id(70)
ID_TOAST_LABEL       :: dagda.Object_Id(71)

// Composer & right-panel controls.
ID_COMPOSER_FIELD    :: dagda.Object_Id(80)
ID_COMPOSER_SEND     :: dagda.Object_Id(81)
ID_COMPOSER_HINT     :: dagda.Object_Id(82)
ID_RIGHT_TITLE       :: dagda.Object_Id(83)
ID_RIGHT_CLOSE       :: dagda.Object_Id(84)
ID_SEARCH_FIELD      :: dagda.Object_Id(85)
ID_SEARCH_GO         :: dagda.Object_Id(86)
ID_THREAD_FIELD      :: dagda.Object_Id(87)
ID_THREAD_SEND       :: dagda.Object_Id(88)
ID_THREAD_BROADCAST  :: dagda.Object_Id(89)
ID_SCROLL_TIMELINE   :: dagda.Object_Id(90)
ID_RIGHT_HEADER_DIV  :: dagda.Object_Id(91)
ID_THREAD_ROOT_CARD  :: dagda.Object_Id(92)
ID_THREAD_ROOT_AUTH  :: dagda.Object_Id(93)
ID_THREAD_ROOT_BODY  :: dagda.Object_Id(94)
ID_THREAD_DIV_LBL    :: dagda.Object_Id(95)
ID_THREAD_COMP_DIV   :: dagda.Object_Id(96)

// Menu & tray command IDs.
ID_MENU_SWITCHER     :: dagda.Object_Id(100)
ID_MENU_SEARCH       :: dagda.Object_Id(101)
ID_MENU_THREADS      :: dagda.Object_Id(102)
ID_MENU_ACTIVITY     :: dagda.Object_Id(103)
ID_MENU_LATER        :: dagda.Object_Id(104)
ID_MENU_TOGGLE_SIDE  :: dagda.Object_Id(105)
ID_MENU_MUTE         :: dagda.Object_Id(106)
ID_MENU_SIGNOUT      :: dagda.Object_Id(107)
ID_MENU_SHORTCUTS    :: dagda.Object_Id(108)
ID_MENU_OPEN         :: dagda.Object_Id(109)
ID_MENU_QUIT         :: dagda.Object_Id(110)
ID_MENU_EDIT_FIND    :: dagda.Object_Id(111)
ID_MENU_ACCOUNT      :: dagda.Object_Id(112)

// Autocomplete popover IDs.
ID_AUTOCOMPLETE_POP  :: dagda.Object_Id(150)
ID_POPOVER_ITEM_BASE :: dagda.Object_Id(160) // 160..167

// Inline edit mode banner IDs (200..219).
ID_EDIT_BANNER_BG    :: dagda.Object_Id(200)
ID_EDIT_BANNER_LBL   :: dagda.Object_Id(201)
ID_EDIT_CANCEL_BTN   :: dagda.Object_Id(202)

// Emoji reaction picker popover IDs (220..270).
ID_EMOJI_POP         :: dagda.Object_Id(220)
ID_EMOJI_HEADER      :: dagda.Object_Id(221)
ID_EMOJI_ITEM_BASE   :: dagda.Object_Id(230) // 230..270

// File attachment upload & pending strip IDs (300..349).
ID_COMPOSER_ATTACH      :: dagda.Object_Id(300)
ID_COMPOSER_ATTACH_ICON :: dagda.Object_Id(302)
ID_COMPOSER_SCHED_ICON  :: dagda.Object_Id(303)
ID_COMPOSER_ATTACH_BG   :: dagda.Object_Id(304)
ID_COMPOSER_SCHED_BG    :: dagda.Object_Id(305)
ID_PENDING_ATT_BAR   :: dagda.Object_Id(301)
ID_PENDING_ATT_BASE  :: dagda.Object_Id(310) // 310..319 (up to 4 pending chips: label + remove button)

// Real-time typing indicator & unread divider IDs (350..369).
ID_TYPING_LABEL        :: dagda.Object_Id(350)
ID_UNREAD_DIV_L        :: dagda.Object_Id(351)
ID_UNREAD_DIV_LBL      :: dagda.Object_Id(352)
ID_UNREAD_DIV_R        :: dagda.Object_Id(353)
ID_THREAD_TYPING_LABEL :: dagda.Object_Id(354)

// Entity / Workspace Rail, Dropdown & Sidebar Jump IDs (400..479).
ID_BG_RAIL           :: dagda.Object_Id(400)
ID_DIVIDER_RAIL      :: dagda.Object_Id(401)
ID_RAIL_BAR          :: dagda.Object_Id(402)
ID_RAIL_WS_BASE      :: dagda.Object_Id(410) // 410..418 entity rail buttons
ID_RAIL_WS_TXT_BASE  :: dagda.Object_Id(420) // 420..428 entity rail initials
ID_WS_DROPDOWN_BTN   :: dagda.Object_Id(430)
ID_WS_CHEVRON_ICON   :: dagda.Object_Id(431)
ID_WS_POP            :: dagda.Object_Id(432)
ID_WS_POP_ITEM_BASE  :: dagda.Object_Id(440) // 440..455 workspace dropdown items
ID_WS_POP_DIVIDER    :: dagda.Object_Id(456)
ID_WS_POP_ADMIN      :: dagda.Object_Id(457)
ID_WS_POP_INVITE     :: dagda.Object_Id(458)
ID_SIDEBAR_JUMP      :: dagda.Object_Id(460)
ID_SIDEBAR_JUMP_ICON :: dagda.Object_Id(461)
ID_SIDEBAR_JUMP_KBD  :: dagda.Object_Id(462)
ID_SIDEBAR_JUMP_TXT  :: dagda.Object_Id(463)
ID_NAV_ICON_THREADS  :: dagda.Object_Id(465)
ID_NAV_ICON_ACTIVITY :: dagda.Object_Id(466)
ID_NAV_ICON_LATER    :: dagda.Object_Id(467)
ID_NAV_TXT_THREADS   :: dagda.Object_Id(468)
ID_NAV_TXT_ACTIVITY  :: dagda.Object_Id(469)
ID_NAV_TXT_LATER     :: dagda.Object_Id(470)
ID_BTN_STAR_TXT      :: dagda.Object_Id(471)
ID_BTN_PINS_TXT      :: dagda.Object_Id(472)
ID_BTN_SEARCH_TXT    :: dagda.Object_Id(473)
ID_BTN_JAM_TXT       :: dagda.Object_Id(474)
ID_COMPOSER_SEND_TXT :: dagda.Object_Id(475)

// Sidebar AI Agents nav & quick-create "+" buttons (480..489).
ID_NAV_AGENTS        :: dagda.Object_Id(480)
ID_NAV_ICON_AGENTS   :: dagda.Object_Id(481)
ID_BTN_NEW_CH        :: dagda.Object_Id(482)
ID_BTN_NEW_DM        :: dagda.Object_Id(483)

// Right-panel Workspace Admin & Agents static IDs (500..559).
ID_ADMIN_TAB_BAR         :: dagda.Object_Id(500)
ID_ADMIN_TAB_AGENTS      :: dagda.Object_Id(501)
ID_ADMIN_TAB_SETTINGS    :: dagda.Object_Id(502)
ID_AGENT_TOK_CARD        :: dagda.Object_Id(505)
ID_AGENT_TOK_TITLE       :: dagda.Object_Id(506)
ID_AGENT_TOK_SUB         :: dagda.Object_Id(507)
ID_AGENT_TOK_BOX         :: dagda.Object_Id(508)
ID_AGENT_TOK_VAL         :: dagda.Object_Id(509)
ID_AGENT_TOK_COPY        :: dagda.Object_Id(510)
ID_AGENT_TOK_DISMISS     :: dagda.Object_Id(511)
ID_AGENT_FORM_CARD       :: dagda.Object_Id(515)
ID_AGENT_FORM_TITLE      :: dagda.Object_Id(516)
ID_AGENT_HANDLE_LBL      :: dagda.Object_Id(517)
ID_AGENT_HANDLE_FLD      :: dagda.Object_Id(518)
ID_AGENT_NAME_LBL        :: dagda.Object_Id(519)
ID_AGENT_NAME_FLD        :: dagda.Object_Id(520)
ID_AGENT_SPAWN_BTN       :: dagda.Object_Id(521)
ID_AGENT_NOTE_LBL        :: dagda.Object_Id(522)
ID_AGENT_LIST_HDR        :: dagda.Object_Id(523)
ID_AGENT_EMPTY_LBL       :: dagda.Object_Id(524)
ID_SETTINGS_WS_CARD      :: dagda.Object_Id(530)
ID_SETTINGS_WS_TITLE     :: dagda.Object_Id(531)
ID_WS_NAME_FLD           :: dagda.Object_Id(532)
ID_WS_NAME_SAVE_BTN      :: dagda.Object_Id(533)
ID_SETTINGS_WS_HINT      :: dagda.Object_Id(534)
ID_SETTINGS_META_CARD    :: dagda.Object_Id(535)
ID_SETTINGS_META_SLUG    :: dagda.Object_Id(536)
ID_SETTINGS_META_ROLE    :: dagda.Object_Id(537)
ID_SETTINGS_META_GOV     :: dagda.Object_Id(538)
ID_SETTINGS_PEOPLE_CARD  :: dagda.Object_Id(540)
ID_SETTINGS_PEOPLE_TITLE :: dagda.Object_Id(541)
ID_SETTINGS_PEOPLE_DESC  :: dagda.Object_Id(542)
ID_SETTINGS_INVITE_BTN   :: dagda.Object_Id(543)

// Right-panel Create Channel static IDs (560..579).
ID_NEW_CH_CARD           :: dagda.Object_Id(560)
ID_NEW_CH_NAME_LBL       :: dagda.Object_Id(561)
ID_NEW_CH_NAME_FLD       :: dagda.Object_Id(562)
ID_NEW_CH_VIS_LBL        :: dagda.Object_Id(563)
ID_NEW_CH_PUB_BTN        :: dagda.Object_Id(564)
ID_NEW_CH_PRIV_BTN       :: dagda.Object_Id(565)
ID_NEW_CH_VIS_HINT       :: dagda.Object_Id(566)
ID_NEW_CH_TOPIC_LBL      :: dagda.Object_Id(567)
ID_NEW_CH_TOPIC_FLD      :: dagda.Object_Id(568)
ID_NEW_CH_CANCEL_BTN     :: dagda.Object_Id(569)
ID_NEW_CH_SUBMIT_BTN     :: dagda.Object_Id(570)

// Right-panel New DM static IDs (580..599).
ID_NEW_DM_SUB_LBL        :: dagda.Object_Id(580)
ID_NEW_DM_FILTER_FLD     :: dagda.Object_Id(581)
ID_NEW_DM_EMPTY_LBL      :: dagda.Object_Id(582)
ID_NEW_DM_SEL_LBL        :: dagda.Object_Id(583)
ID_NEW_DM_CLEAR_BTN      :: dagda.Object_Id(584)
ID_NEW_DM_START_BTN      :: dagda.Object_Id(585)
ID_NEW_DM_FOOTER_DIV     :: dagda.Object_Id(586)

// Right-panel Admin Agent dynamic list IDs (600..699).
ID_ADMIN_AGENT_CARD_BASE   :: dagda.Object_Id(600) // 600..615
ID_ADMIN_AGENT_NAME_BASE   :: dagda.Object_Id(620) // 620..635
ID_ADMIN_AGENT_META_BASE   :: dagda.Object_Id(640) // 640..655
ID_ADMIN_AGENT_DM_BASE     :: dagda.Object_Id(660) // 660..675
ID_ADMIN_AGENT_REVOKE_BASE :: dagda.Object_Id(680) // 680..695

// Right-panel New DM dynamic actor rows (700..739).
ID_NEW_DM_ROW_BASE         :: dagda.Object_Id(700) // 700..731

// Dynamic item ID ranges (stable hash-based or slot-addressed).
ID_SIDEBAR_CH_BASE     :: dagda.Object_Id(1_000) // + slot idx mapped via sidebar_ch_ids
ID_SIDEBAR_DOT_BASE    :: dagda.Object_Id(1_200)
ID_SIDEBAR_UNREAD_BASE :: dagda.Object_Id(1_400) // right-aligned unread count pills
ID_SIDEBAR_AV_BG_BASE  :: dagda.Object_Id(1_500) // DM circular initials avatar bg
ID_SIDEBAR_AV_TXT_BASE :: dagda.Object_Id(1_600) // DM circular initials avatar text
ID_SIDEBAR_LOCK_BASE   :: dagda.Object_Id(1_700) // private channel SVG lock icon
ID_SIDEBAR_CH_TXT_BASE :: dagda.Object_Id(1_800) // optically centered sidebar channel/DM labels
ID_RIGHT_ITEM_BASE     :: dagda.Object_Id(2_000)
ID_RIGHT_CARD_BASE     :: dagda.Object_Id(2_200)
ID_RIGHT_SUB_BASE      :: dagda.Object_Id(2_400)
ID_INLINE_LINK_BASE    :: dagda.Object_Id(5_000) // 5000..5255 clickable links/mentions/channels
ID_MSG_ACTION_BASE     :: dagda.Object_Id(10_000)
ID_MSG_EDIT_BASE       :: dagda.Object_Id(12_000)
ID_MSG_DEL_BASE        :: dagda.Object_Id(12_200)
// #34 Search, Schedule, Forward & Drafts (reserved 3_400..3_699 and 12_400..12_699)
ID_COMPOSER_SCHEDULE     :: dagda.Object_Id(3_400)
ID_SEARCH_CHIP_IN        :: dagda.Object_Id(3_410)
ID_SEARCH_CHIP_FROM      :: dagda.Object_Id(3_411)
ID_SEARCH_CHIP_FILE      :: dagda.Object_Id(3_412)
ID_SEARCH_CHIP_LINK      :: dagda.Object_Id(3_413)
ID_SEARCH_CHIP_CLEAR     :: dagda.Object_Id(3_414)
ID_SCHED_FORM_CARD       :: dagda.Object_Id(3_420)
ID_SCHED_FORM_TITLE      :: dagda.Object_Id(3_421)
ID_SCHED_TARGET_LBL      :: dagda.Object_Id(3_422)
ID_SCHED_BODY_LBL        :: dagda.Object_Id(3_423)
ID_SCHED_BODY_FLD        :: dagda.Object_Id(3_424)
ID_SCHED_WHEN_LBL        :: dagda.Object_Id(3_425)
ID_SCHED_PRESET_30M      :: dagda.Object_Id(3_426)
ID_SCHED_PRESET_2H       :: dagda.Object_Id(3_427)
ID_SCHED_PRESET_TOM9     :: dagda.Object_Id(3_428)
ID_SCHED_MINS_LBL        :: dagda.Object_Id(3_429)
ID_SCHED_MINS_FLD        :: dagda.Object_Id(3_430)
ID_SCHED_SUBMIT_BTN      :: dagda.Object_Id(3_431)
ID_SCHED_LIST_HDR        :: dagda.Object_Id(3_432)
ID_SCHED_EMPTY_LBL       :: dagda.Object_Id(3_433)
ID_SCHED_ITEM_CARD_BASE  :: dagda.Object_Id(3_440) // 3_440..3_459
ID_SCHED_ITEM_META_BASE  :: dagda.Object_Id(3_460) // 3_460..3_479
ID_SCHED_ITEM_BODY_BASE  :: dagda.Object_Id(3_480) // 3_480..3_499
ID_SCHED_ITEM_CANCEL_BASE :: dagda.Object_Id(3_500) // 3_500..3_519
ID_FWD_PREVIEW_CARD      :: dagda.Object_Id(3_550)
ID_FWD_PREVIEW_BAR       :: dagda.Object_Id(3_551)
ID_FWD_PREVIEW_META      :: dagda.Object_Id(3_552)
ID_FWD_PREVIEW_BODY      :: dagda.Object_Id(3_553)
ID_FWD_NOTE_LBL          :: dagda.Object_Id(3_554)
ID_FWD_NOTE_FLD          :: dagda.Object_Id(3_555)
ID_FWD_DEST_HDR          :: dagda.Object_Id(3_556)
ID_FWD_EMPTY_LBL         :: dagda.Object_Id(3_557)
ID_FWD_DEST_BTN_BASE     :: dagda.Object_Id(3_570) // 3_570..3_601
ID_MSG_FWD_BASE          :: dagda.Object_Id(12_400) // 12_400..12_447
ID_MSG_LINK_BASE         :: dagda.Object_Id(12_500) // 12_500..12_547
ID_RX_PILL_BASE        :: dagda.Object_Id(14_000)
ID_THREAD_PILL_BASE    :: dagda.Object_Id(15_000)
ID_MSG_CARD_BASE       :: dagda.Object_Id(20_000)
ID_DATE_DIV_BASE       :: dagda.Object_Id(25_000) // 3 sub-elements per visible row (L, label, R)
ID_MSG_ATT_BASE        :: dagda.Object_Id(30_000)
ID_MSG_ROW_BASE        :: dagda.Object_Id(1_000_000)

Right_Panel_Mode :: enum {
	None,
	Thread,
	Pins,
	Threads,
	Activity,
	Later,
	Search,
	Admin,
	New_Channel,
	New_DM,
	// #32 Channel Details
	Channel_Details,
	// #33 Status & Reminders
	Status,
	Reminders,
	// #34 Search, Schedule, Forward & Drafts
	Scheduled,
	Forward,
	// #59 Agents
	Spawn_Agent,
	Agent_Profile,
	Agent_Settings,
	// #37 Native LiveKit Syncs
	Sync,
}

// #34 Search, Schedule, Forward & Drafts
Schedule_Preset :: enum {
	In_30m,
	In_2h,
	Tomorrow_9am,
	Custom_Minutes,
}

// #36 Admin Tabs & Custom Emoji
Admin_Tab :: enum {
	Agents,
	Archived,
	Audit,
	Emoji,
	Settings,
}

Autocomplete_Kind :: enum {
	None,
	Slash,
	Mention,
	Channel,
	Emoji,
}

Net_Job_Kind :: enum {
	None,
	Load_Saved_Creds,
	Connect_Token,
	Exchange_Native_Code,
	Switch_Workspace,
	Select_Channel,
	Load_Older,
	Send_Message,
	Edit_Message,
	Delete_Message,
	Load_Thread,
	Send_Thread_Reply,
	Toggle_Star,
	Pin_Message,
	Bookmark_Message,
	Toggle_Reaction,
	Run_Search,
	Load_Threads_List,
	Load_Activity_List,
	Load_Bookmarks_List,
	Update_Status,
	Set_DND,
	Set_Notif_Level,
	Open_DM_By_Handle,
	Create_DM,
	Start_Jam,
	Leave_Jam,
	Create_Channel,
	Update_Channel_Topic,
	Rename_Channel,
	Archive_Channel,
	// #32 Channel Details
	Update_Channel_Details,
	Unarchive_Channel,
	Load_Channel_Members,
	Add_Channel_Member,
	Remove_Channel_Member,
	Create_Reminder,
	// #33 Status & Reminders
	Load_Reminders_List,
	Delete_Reminder,
	Create_Agent,
	Revoke_Actor,
	Rename_Workspace,
	Sync_Workspace_Meta,
	Upload_File,
	Fetch_Image,
	// Profile pictures (avatars.odin)
	Fetch_Avatar,
	Upload_Avatar,
	Remove_Avatar,
	Open_Attachment,
	Sign_Out,
	// #36 Admin Tabs & Custom Emoji
	Load_Archived_Channels,
	Load_Audit_Logs,
	Upload_Custom_Emoji,
	Delete_Custom_Emoji,
	// #35 Formatting, Block Markdown & Hotkeys
	Mark_All_Read,
	// #34 Search, Schedule, Forward & Drafts
	Load_Scheduled_List,
	Schedule_Message,
	Cancel_Scheduled_Message,
	Forward_Message,
	Hydrate_Workspace_Extras,
	// #59 Agents
	Create_Agent_Full,
	Load_Agent_Profile,
	Update_Agent_Profile,
	Send_Agent_Draft,
	Discard_Agent_Draft,
	Accept_Agent_Suggestion,
	Dismiss_Agent_Suggestion,
	Load_Agent_Automations,
	Create_Agent_Automation,
	Update_Agent_Automation,
	Delete_Agent_Automation,
	Run_Agent_Automation,
	// #37 Native LiveKit Syncs
	Load_Jam_Transcripts,
	Post_Jam_Transcript,
}

Net_Job :: struct {
	kind:      Net_Job_Kind,
	str1:      string,
	str2:      string,
	str3:      string,
	flag:      bool,
	flag2:     bool,
	num:       i64,
	att_ids:   [MAX_PENDING_ATTACHMENTS]string,
	att_count: int,
}

Inline_Target_Kind :: enum {
	Url,
	Mention,
	Channel,
}

Inline_Link_Target :: struct {
	action_id: dagda.Object_Id,
	kind:      Inline_Target_Kind,
	value:     string,
}

Reaction_Pill_Data :: struct {
	emoji:    string,
	count:    int,
	has_mine: bool,
}

Msg_Rx_Pill_Buf :: struct {
	btn_id:    dagda.Object_Id,
	emoji_buf: [32]u8,
	emoji_len: int,
	label_buf: [48]u8,
	has_mine:  bool,
}

// A single visible message row's UI backing strings (keeps borrowed slices valid across rebuild).
Msg_Row_Buf :: struct {
	msg_id:         string,
	channel_id:     string,
	initials_buf:   [4]u8,
	author_buf:     [96]u8,
	author_span:    [1]dagda.Text_Style_Span,
	meta_buf:       [160]u8,
	body_buf:       [MAX_MSG_BODY_BUF]u8,
	unfurl_site:    [64]u8,
	unfurl_title:   [140]u8,
	spans:          [MAX_SPANS_PER_MSG]dagda.Text_Style_Span,
	span_count:     int,
	reply_btn_id:   dagda.Object_Id,
	pin_btn_id:     dagda.Object_Id,
	save_btn_id:    dagda.Object_Id,
	react_btn_id:   dagda.Object_Id,
	edit_btn_id:    dagda.Object_Id,
	del_btn_id:     dagda.Object_Id,
	// #34 Search, Schedule, Forward & Drafts
	fwd_btn_id:     dagda.Object_Id,
	link_btn_id:    dagda.Object_Id,
	rx_pills:       [MAX_RX_PILLS_PER_MSG]Msg_Rx_Pill_Buf,
	rx_pill_count:  int,
	thread_btn_id:  dagda.Object_Id,
	thread_lbl_buf: [32]u8,
	date_buf:       [32]u8,
}

// Snapshot of active channel messages taken on the host thread during build_canvas.
Timeline_Item :: struct {
	row_id:              dagda.Object_Id,
	msg:                 protocol.Message,
	author:              string,
	is_agent:            bool,
	approval_label:      string,
	online:              bool,
	away:                bool,
	is_pinned:           bool,
	is_saved:            bool,
	grouped:             bool,
	date_label:          string,
	show_unread_divider: bool,
	rx_pills:            [MAX_RX_PILLS_PER_MSG]Reaction_Pill_Data,
	rx_count:            int,
}

Awen_Theme :: struct {
	is_dark:         bool,
	bg_rail:         dagda.Color,
	bg_main:         dagda.Color,
	bg_sidebar:      dagda.Color,
	bg_header:       dagda.Color,
	bg_surface:      dagda.Color,
	bg_card:         dagda.Color,
	bg_hover:        dagda.Color,
	bg_active:       dagda.Color,
	border:          dagda.Color,
	border_subtle:   dagda.Color,
	text_primary:    dagda.Color,
	text_secondary:  dagda.Color,
	text_muted:      dagda.Color,
	accent:          dagda.Color,
	accent_hover:    dagda.Color,
	accent_soft:     dagda.Color,
	online_green:    dagda.Color,
	amber_star:      dagda.Color,
	danger:          dagda.Color,
	link_fg:         dagda.Color,
	link_hover:      dagda.Color,
	mention_fg:      dagda.Color,
	mention_bg:      dagda.Color,
	channel_fg:      dagda.Color,
	channel_bg:      dagda.Color,
	code_fg:         dagda.Color,
	code_bg:         dagda.Color,
}

awen_dark_theme :: proc() -> Awen_Theme {
	return {
		is_dark        = true,
		// Midnight-indigo surface separation matching Web (#10111A sidebar / #0D0E14 main / #171923 card / #292744 active)
		bg_rail        = {11, 12, 20, 255},
		bg_main        = {13, 14, 20, 255},
		bg_sidebar     = {16, 17, 26, 255},
		bg_header      = {15, 16, 24, 255},
		bg_surface     = {23, 25, 35, 255},
		bg_card        = {29, 32, 45, 255},
		bg_hover       = {35, 39, 56, 255},
		bg_active      = {41, 39, 68, 255},
		border         = {50, 55, 80, 255},
		border_subtle  = {34, 37, 54, 255},
		text_primary   = {239, 240, 246, 255},
		text_secondary = {161, 166, 189, 255},
		text_muted     = {110, 116, 141, 255},
		accent         = {137, 128, 255, 255},
		accent_hover   = {155, 147, 255, 255},
		accent_soft    = {41, 39, 68, 255},
		online_green   = {66, 214, 164, 255},
		amber_star     = {245, 158, 11, 255},
		danger         = {239, 68, 68, 255},
		link_fg        = {110, 188, 255, 255},
		link_hover     = {166, 216, 255, 255},
		mention_fg     = {180, 190, 254, 255},
		mention_bg     = {40, 42, 82, 255},
		channel_fg     = {190, 176, 255, 255},
		channel_bg     = {45, 41, 82, 255},
		code_fg        = {247, 182, 124, 255},
		code_bg        = {35, 39, 52, 255},
	}
}

awen_light_theme :: proc() -> Awen_Theme {
	return {
		is_dark        = false,
		// #43/#44 Sidebar & Polish: crisp cool-indigo tint on sidebar & rail
		bg_rail        = {232, 235, 246, 255},
		bg_main        = {255, 255, 255, 255},
		bg_sidebar     = {241, 243, 250, 255},
		bg_header      = {252, 253, 255, 255},
		bg_surface     = {241, 244, 249, 255},
		bg_card        = {248, 250, 253, 255},
		bg_hover       = {232, 237, 246, 255},
		bg_active      = {227, 231, 255, 255},
		border         = {220, 226, 238, 255},
		border_subtle  = {236, 240, 247, 255},
		text_primary   = {18, 22, 32, 255},
		text_secondary = {74, 84, 106, 255},
		text_muted     = {122, 133, 156, 255},
		accent         = {79, 70, 229, 255},
		accent_hover   = {67, 56, 202, 255},
		accent_soft    = {232, 235, 255, 255},
		online_green   = {22, 163, 74, 255},
		amber_star     = {217, 119, 6, 255},
		danger         = {220, 38, 38, 255},
		link_fg        = {29, 104, 216, 255},
		link_hover     = {18, 78, 178, 255},
		mention_fg     = {67, 56, 202, 255},
		mention_bg     = {224, 231, 255, 255},
		channel_fg     = {88, 66, 206, 255},
		channel_bg     = {236, 233, 255, 255},
		code_fg        = {182, 68, 28, 255},
		code_bg        = {242, 244, 248, 255},
	}
}

Desktop_App :: struct {
	// Shared client core (protected by client_state.mu).
	client_state:   client.Client_State,
	api:            client.API_Client,
	ws:             client.WS_Client,
	ws_started:     bool,

	// Worker thread synchronization.
	job_mu:         sync.Mutex,
	job_cond:       sync.Cond,
	jobs:           [dynamic]Net_Job,
	stop_worker:    bool,
	worker_thr:     ^thread.Thread,
	rebuild_handle: sdlhost.Rebuild_Handle,

	// Connection & sign-in state (written on worker under job_mu or host thread).
	signed_in:        bool,
	signed_out_notice: bool, // session ended under us: sign-in screen says "You've been signed out"
	connecting:       bool,
	theme_forced:     bool,
	server_url:       string,
	server_buf:       [256]u8,
	token_input:      string,
	token_buf:        [256]u8,
	token_revealed:   bool,
	initial_ws_id:    string,
	status_banner:    string,
	status_buf:       [256]u8,
	close_to_tray:    bool,
	muted_global:     bool,
	sidebar_hidden:   bool,
	// #43/#44 Sidebar & Polish: collapsible sidebar sections & loading state
	sidebar_collapse_starred:  bool,
	sidebar_collapse_channels: bool,
	sidebar_collapse_dms:      bool,
	sidebar_collapse_agents:   bool,
	switching_workspace:       bool,
	loading_history:           bool,
	side:                      Sidebar_Polish_State,
	right_panel:      Right_Panel_Mode,
	thread_broadcast: bool,
	ext_ui:           External_Threads_UI_State,

	// Search & composer text storage (host-thread owned).
	composer_text:       string,
	composer_buf:        [2048]u8,
	// @mention highlights in the message boxes, rebuilt each frame.
	composer_mention_spans: [16]dagda.Text_Style_Span,
	thread_mention_spans:   [16]dagda.Text_Style_Span,
	composer_focused:    bool,
	composer_caret:      int,
	// #35 Formatting, Block Markdown & Hotkeys
	composer_anchor:     int,
	composer_dismiss:    int,
	editing_msg_id:      string,
	editing_msg_buf:     [128]u8,
	editing_channel_id:  string,
	editing_channel_buf: [128]u8,
	thread_text:         string,
	thread_buf:        [1024]u8,
	search_text:       string,
	search_buf:        [256]u8,
	search_hits:       [dynamic]protocol.Search_Hit,
	search_mu:         sync.Mutex,

	// Host-thread snapshot of active timeline for O(1) virtual list lookup.
	timeline_items:          [dynamic]Timeline_Item,
	timeline_id_to_idx:      map[dagda.Object_Id]int,
	timeline_row_had_footer: map[dagda.Object_Id]bool,
	last_notif_seq:     u64,
	last_badge_count:   int,
	notif_timer:        sdlhost.Timer_Id,
	// Away status: when the person last used the app, and whether the window had focus.
	last_input_unix:    i64,
	window_was_focused: bool,
	side_mates:         Sidebar_Teammates,
	unread_below:         int,
	last_msg_count:       int,
	last_timeline_w:      f32,
	last_unread_div_row:  int,
	last_typing_sent_at:        time.Time,
	last_typing_sent_ok:        bool,
	last_typing_ch_buf:         [64]u8,
	last_typing_ch:             string,
	last_thread_typing_sent_at: time.Time,
	last_thread_typing_sent_ok: bool,
	last_thread_typing_root_buf:[64]u8,
	last_thread_typing_root:    string,

	// Entity / Workspace Rail & Dropdown state.
	rail_ws_ids:       [MAX_RAIL_WORKSPACES]string,
	rail_ws_init_bufs: [MAX_RAIL_WORKSPACES][4]u8,
	rail_ws_count:     int,
	ws_picker_open:    bool,
	// Preferences Modal (+1 item for Preferences… in workspace dropdown)
	ws_pop_content:    [MAX_RAIL_WORKSPACES + 5]dagda.Object_Id,
	ws_pop_items:      [MAX_RAIL_WORKSPACES + 3]dagda.Object_Id,
	ws_pop_labels:     [MAX_RAIL_WORKSPACES][96]u8,
	ws_pop_ws_ids:     [MAX_RAIL_WORKSPACES]string,
	ws_pop_count:      int,
	tooltips:          [MAX_TOOLTIPS]dagda.Tooltip,
	tooltip_bufs:      [MAX_TOOLTIPS][96]u8,

	// Workspace Admin, AI Agents, Create Channel & New DM panel state.
	admin_tab:                 Admin_Tab,
	agent_handle_text:         string,
	agent_handle_buf:          [64]u8,
	agent_name_text:           string,
	agent_name_buf:            [96]u8,
	agent_spawning:            bool,
	minted_agent_handle:       string,
	minted_agent_handle_buf:   [64]u8,
	minted_agent_token:        string,
	minted_agent_token_buf:    [256]u8,
	minted_token_copied:       bool,
	minted_token_title_buf:    [96]u8,
	minted_token_preview_buf:  [64]u8,
	admin_agent_ids:           [MAX_ADMIN_AGENTS]string,
	admin_agent_handles:       [MAX_ADMIN_AGENTS]string,
	admin_agent_name_bufs:     [MAX_ADMIN_AGENTS][96]u8,
	admin_agent_meta_bufs:     [MAX_ADMIN_AGENTS][96]u8,
	admin_agent_count:         int,
	admin_tab_agents_buf:      [32]u8,
	admin_list_hdr_buf:        [48]u8,

	ws_rename_text:            string,
	ws_rename_buf:             [96]u8,
	ws_rename_synced_id:       string,
	ws_rename_synced_id_buf:   [64]u8,
	ws_rename_synced_name:     string,
	ws_rename_synced_name_buf: [96]u8,
	ws_renaming:               bool,
	settings_slug_buf:         [96]u8,
	settings_role_buf:         [96]u8,
	settings_gov_buf:          [96]u8,

	new_ch_name_text:          string,
	new_ch_name_buf:           [96]u8,
	new_ch_topic_text:         string,
	new_ch_topic_buf:          [256]u8,
	new_ch_private:            bool,

	new_dm_filter_text:        string,
	new_dm_filter_buf:         [96]u8,
	new_dm_row_actor_ids:      [MAX_DM_PICKER_ROWS]string,
	new_dm_row_labels:         [MAX_DM_PICKER_ROWS][128]u8,
	new_dm_row_count:          int,
	new_dm_selected_ids:       [MAX_NEW_DM_SELECT][64]u8,
	new_dm_selected_lens:      [MAX_NEW_DM_SELECT]int,
	new_dm_selected_count:     int,
	new_dm_sel_buf:            [64]u8,
	new_dm_start_buf:          [48]u8,

	// #36 Admin Tabs & Custom Emoji
	admin_ext:                 Admin_Ext_State,
	// #32 Channel Details
	ch_det:                    Channel_Details_State,
	// #33 Status & Reminders
	sr:                        Status_Reminders_State,
	// Preferences Modal
	prefs:                     Prefs_State,
	// #41/#42 Header & Responsive
	hdr:                       Header_Responsive_State,
	// Final P2 UI Polish
	polish:                    Polish_P2_State,
	// #59 Agents
	agents:                    Agents_UI_State,
	// #34 Search, Schedule, Forward & Drafts
	search_chip_in_buf:        [48]u8,
	scheduled_messages:        [dynamic]protocol.Scheduled_Message,
	scheduled_mu:              sync.Mutex,
	sched_body_text:           string,
	sched_body_buf:            [1024]u8,
	sched_mins_text:           string,
	sched_mins_buf:            [16]u8,
	sched_preset:              Schedule_Preset,
	sched_submitting:          bool,
	sched_target_buf:          [96]u8,
	sched_list_hdr_buf:        [48]u8,
	sched_item_ids:            [MAX_SCHEDULED_ITEMS]string,
	sched_item_meta_bufs:      [MAX_SCHEDULED_ITEMS][96]u8,
	sched_item_body_bufs:      [MAX_SCHEDULED_ITEMS][128]u8,
	sched_item_count:          int,
	fwd_msg_id:                string,
	fwd_msg_id_buf:            [128]u8,
	fwd_source_ch_id:          string,
	fwd_source_ch_id_buf:      [128]u8,
	fwd_source_ch_label:       string,
	fwd_source_ch_label_buf:   [96]u8,
	fwd_author_name:           string,
	fwd_author_name_buf:       [96]u8,
	fwd_body:                  string,
	fwd_body_buf:              [1024]u8,
	fwd_att_summary:           string,
	fwd_att_summary_buf:       [256]u8,
	fwd_preview_meta_buf:      [160]u8,
	fwd_preview_body_buf:      [320]u8,
	fwd_note_text:             string,
	fwd_note_buf:              [512]u8,
	fwd_dest_ch_ids:           [MAX_FORWARD_DESTS]string,
	fwd_dest_labels:           [MAX_FORWARD_DESTS][128]u8,
	fwd_dest_count:            int,
	drafts_by_channel:         map[string]string,
	drafts_by_thread:          map[string]string,
	draft_active_ch_id:        string,
	draft_active_ch_buf:       [128]u8,
	draft_active_thread_id:    string,
	draft_active_thread_buf:   [128]u8,
	drafts_persist_disabled:   bool,
	drafts_path_override:      string,

	// Sidebar channel lookup (slot index -> channel ID).
	sidebar_ch_ids:         [MAX_SIDEBAR_CHANNELS]string,
	sidebar_ch_labels:      [MAX_SIDEBAR_CHANNELS][96]u8,
	sidebar_unread_bufs:    [MAX_SIDEBAR_CHANNELS][12]u8,
	sidebar_dm_init_bufs:   [MAX_SIDEBAR_CHANNELS][4]u8,
	sidebar_ch_count:       int,

	// Right-panel item lookup & string buffers.
	right_item_ch:       [MAX_RIGHT_ITEMS]string,
	right_item_msg:      [MAX_RIGHT_ITEMS]string,
	right_item_labels:   [MAX_RIGHT_ITEMS][140]u8,
	right_item_subs:     [MAX_RIGHT_ITEMS][160]u8,
	right_item_count:    int,
	thread_root_auth:    [96]u8,
	thread_root_body:    [512]u8,
	thread_div_buf:      [48]u8,

	// Autocomplete popover state.
	ac_kind:           Autocomplete_Kind,
	ac_token_at:       int,
	ac_count:          int,
	ac_labels:         [MAX_POPOVER_ITEMS][96]u8,
	ac_inserts:        [MAX_POPOVER_ITEMS][96]u8,
	ac_content:        [MAX_POPOVER_ITEMS * 4]dagda.Object_Id,
	ac_items:          [MAX_POPOVER_ITEMS]dagda.Object_Id,
	// @mention rows: who each row is, so the list can show an avatar and presence.
	ac_people:         [MAX_POPOVER_ITEMS]Mention_Row,
	ac_spans:          [MAX_POPOVER_ITEMS][2]dagda.Text_Style_Span,

	// Emoji reaction picker popover state (#29, #36 Admin Tabs & Custom Emoji).
	emoji_picker_open:    bool,
	emoji_picker_msg_id:  string,
	emoji_picker_msg_buf: [128]u8,
	emoji_picker_content: [EMOJI_PICKER_COUNT + 2 + MAX_PICKER_CUSTOM_EMOJI]dagda.Object_Id,
	emoji_picker_items:   [EMOJI_PICKER_COUNT + MAX_PICKER_CUSTOM_EMOJI]dagda.Object_Id,

	// Hover Pill
	hovered_msg_id:       string,
	hovered_msg_buf:      [128]u8,
	msg_more_menu_open:   bool,
	msg_popover_mode:     Msg_Popover_Mode,
	msg_pill:             Msg_Hover_Pill_State,

	// Inline link targets for the current frame.
	inline_targets:    [MAX_TEXT_LINKS]Inline_Link_Target,
	inline_target_n:   int,

	// File attachments, pending uploads, and LRU image preview cache (see attachments.odin).
	att_mu:              sync.Mutex,
	pending_attachments: [dynamic]Pending_Attachment,
	pending_labels:      [MAX_PENDING_ATTACHMENTS][64]u8,
	image_cache:         [MAX_CACHED_IMAGES]Cached_Att_Image,
	image_lru_clock:     u64,
	next_image_id:       u64,
	att_heights_dirty:   bool,
	// Trailing MAX_AVATAR_IMAGES slots hold profile pictures (avatars.odin).
	dagda_images:        [MAX_CACHED_IMAGES + NUM_UI_ICONS + 1 + MAX_AVATAR_IMAGES]sdlhost.Image_Source,
	avatars:             Avatar_State,
	// #37 Native LiveKit Syncs
	sync_session:        Sync_Session_State,
	sync_ui:             Sync_UI_Buffers,
	att_click_targets:   [MAX_VISIBLE_MSGS * MAX_MSG_ATTACHMENTS_PER_ROW]Att_Click_Target,
	att_click_count:     int,
	att_chip_labels:     [MAX_VISIBLE_MSGS * MAX_MSG_ATTACHMENTS_PER_ROW][96]u8,

	// Per-frame formatted string buffers.
	ws_mark_buf:       [4]u8,
	ws_title_buf:      [96]u8,
	ws_status_buf:     [64]u8,
	me_init_buf:       [4]u8,
	me_name_buf:       [96]u8,
	me_status_buf:     [128]u8,
	ch_title_buf:      [128]u8,
	ch_topic_buf:      [160]u8,
	composer_ph_buf:   [160]u8,
	nav_threads_buf:   [40]u8,
	nav_activity_buf:  [40]u8,
	nav_later_buf:     [40]u8,
	nav_agents_buf:    [40]u8,
	right_title_buf:   [96]u8,
	new_msgs_buf:      [48]u8,
	typing_buf:        [160]u8,
	thread_typing_buf: [160]u8,
	tray_tooltip_buf:  [128]u8,
	row_bufs:          [MAX_VISIBLE_MSGS]Msg_Row_Buf,

	// Theme & Dagda borrowed tables (kept at stable addresses for sdlhost.run).
	theme:             Awen_Theme,
	tokens:            controls.Tokens,
	palette:           dagda.Palette,
	brand_stops:       [2]dagda.Gradient_Stop,
	logo_tile_stops:   [2]dagda.Gradient_Stop,
	gradients:         [2]dagda.Element_Gradient,
	elements:          [MAX_ELEMENTS]dagda.Canvas_Element,
	graphics:          [MAX_GRAPHICS]sdlhost.Graphic,
	label_styles:      [MAX_LABEL_STYLES]dagda.Label_Style_Entry,
	button_styles:     [MAX_BUTTON_STYLES]dagda.Button_Style_Entry,
	// #36 (+1) + #32 (+2) + #33 (+3) + #34 (+3) + #45 (+1) + #59 (+8) + #37 (+1) editable fields
	editable_targets:  [30]dagda.Object_Id,
	multiline_targets: [6]dagda.Object_Id,
	wrap_targets:      [MAX_WRAP]dagda.Object_Id,
	selectable_targets:[MAX_SELECTABLE]dagda.Object_Id,
	field_styles:      [30]dagda.Field_Style,
	// #40 Unified Composer + P2 Thread Composer: per-field seamless transparent styling
	composer_field_colors: [2]sdlhost.Field_Editing_Colors,
	masked_fields:     [1]dagda.Masked_Field,
	placeholders:      [30]sdlhost.Text_Placeholder,
	text_links:        [MAX_TEXT_LINKS]dagda.Text_Link,
	styled_texts:      [MAX_STYLED_TEXTS]dagda.Styled_Text_Entry,
	// Hover Pill + #41/#42 Header & Responsive (popovers[5] = narrow header overflow menu)
	popovers:          [6]dagda.Popover,
	scroll_containers: [1]dagda.Scroll_Container,
	scroll_child_ids:  [MAX_VISIBLE_MSGS * 36 + 8]dagda.Object_Id,

	// Menus, keymap, command palette, tray, URL scheme.
	// Preferences Modal (+1 app menu item, +1 action, +1 action control)
	// Auto-Updater (+1 app menu item, +1 action, +1 action control)
	app_menu_items:    [7]sdlhost.Menu_Item,
	edit_menu_items:   [1]sdlhost.Menu_Item,
	view_menu_items:   [5]sdlhost.Menu_Item,
	help_menu_items:   [1]sdlhost.Menu_Item,
	menus:             [4]sdlhost.Menu,
	menu_checks:       [2]dagda.Menu_Check,
	menu_shortcuts:    [1]sdlhost.Menu_Shortcut,
	tray_items:        [4]sdlhost.Menu_Item,
	tray:              sdlhost.Tray_Config,
	url_schemes:       [1]string,
	menus_hidden:      bool,
	// #36 (+3) + #32 (+1) + #33 (+2) + #35 (+11) + #34 (+1) + Preferences (+1) + #37 (+3) + Auto-Updater (+1) palette actions
	actions:           [52]dagda.Named_Action,
	palette_info:      [52]sdlhost.Palette_Action_Info,
	key_contexts:      [2]sdlhost.Key_Context,
	palette_modes:     [3]sdlhost.Palette_Mode,
	palette_rows:      [MAX_PALETTE_ROWS]sdlhost.Palette_Row,
	palette_labels:    [MAX_PALETTE_ROWS][96]u8,
	palette_details:   [MAX_PALETTE_ROWS][64]u8,
	palette_args:      [MAX_PALETTE_ROWS][96]u8,
	action_controls:   [12]sdlhost.Action_Control,

	// RFC 8252 loopback HTTP callback listener for Browser SSO.
	sso_mu:            sync.Mutex,
	sso_sock:          net.TCP_Socket,
	sso_active:        bool,
	sso_thr:           ^thread.Thread,

	// In-app signed auto-updater (dagda:dagda/update).
	upd:               Updater_UI_State,
}

stable_row_id_for_msg :: proc(msg_id: string) -> dagda.Object_Id {
	h: u64 = 14695981039346656037
	for i := 0; i < len(msg_id); i += 1 {
		h ~= u64(msg_id[i])
		h *= 1099511628211
	}
	return ID_MSG_ROW_BASE + dagda.Object_Id(h & 0x0000_FFFF_FFFF_FFFF)
}

avatar_color_for_name :: proc(name: string) -> dagda.Color {
	AVATAR_PALETTE := [?]dagda.Color{
		{99, 102, 241, 255},  // Indigo
		{14, 165, 233, 255},  // Sky
		{16, 185, 129, 255},  // Emerald
		{245, 158, 11, 255},  // Amber
		{236, 72, 153, 255},  // Rose
		{139, 92, 246, 255},  // Violet
		{20, 184, 166, 255},  // Teal
		{249, 115, 22, 255},  // Orange
	}
	h: u32 = 2166136261
	for i := 0; i < len(name); i += 1 {
		h ~= u32(name[i])
		h *= 16777619
	}
	return AVATAR_PALETTE[h % u32(len(AVATAR_PALETTE))]
}

format_initials :: proc(buf: []u8, name: string) -> string {
	if len(buf) < 2 {
		return "?"
	}
	trimmed := strings.trim_space(name)
	if len(trimmed) == 0 {
		buf[0] = '?'
		return string(buf[:1])
	}
	upper_byte :: proc(b: u8) -> u8 {
		return (b >= 'a' && b <= 'z') ? (b - 32) : b
	}
	buf[0] = upper_byte(trimmed[0])
	if sp := strings.index_byte(trimmed, ' '); sp >= 0 && sp + 1 < len(trimmed) {
		rest := strings.trim_left_space(trimmed[sp + 1:])
		if len(rest) > 0 {
			buf[1] = upper_byte(rest[0])
			return string(buf[:2])
		}
	}
	return string(buf[:1])
}
