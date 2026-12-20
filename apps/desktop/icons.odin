package main

import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Reserved Image_Id slots for crisp monochrome SVG UI icons (Dagda v0.18 #344).
// Attachment image cache IDs start at 100, so 1..32 never collide.
IMG_ICON_THREADS  :: u64(1)
IMG_ICON_ACTIVITY :: u64(2)
IMG_ICON_LATER    :: u64(3)
IMG_ICON_SEARCH   :: u64(4)
IMG_ICON_LOCK     :: u64(5)
IMG_ICON_CHEVRON  :: u64(6)
IMG_ICON_PLUS     :: u64(7)
IMG_ICON_BOT      :: u64(8)
// #33 Status & Reminders
IMG_ICON_CLOCK      :: u64(9)
// Hover Pill
IMG_ICON_SMILE_PLUS :: u64(10)
IMG_ICON_FORWARD    :: u64(11)
IMG_ICON_MORE       :: u64(12)
// Preferences Modal
IMG_ICON_GEAR       :: u64(13)
// #40 Unified Composer
IMG_ICON_SEND          :: u64(14)
IMG_ICON_SMILE         :: u64(15)
IMG_ICON_AT            :: u64(16)
// #41/#42 Header & Responsive
IMG_ICON_PIN           :: u64(17)
IMG_ICON_HEADPHONES    :: u64(18)
IMG_ICON_STAR          :: u64(19)
IMG_ICON_SIDEBAR       :: u64(20)
// #43/#44 Sidebar & Polish (reserved 22..24)
IMG_ICON_CHEVRON_RIGHT :: u64(22)
IMG_ICON_HASH          :: u64(23)
IMG_ICON_USERS         :: u64(24)
// Official Awen brand mark layers (body + detached coral speech tail)
IMG_LOGO_BODY          :: u64(25)
IMG_LOGO_TAIL          :: u64(26)

AWEN_BRAND_CORAL       :: dagda.Color{249, 104, 56, 255}
AWEN_BRAND_LIGHT_BODY  :: dagda.Color{245, 247, 252, 255}
AWEN_BRAND_NAVY_TILE   :: dagda.Color{25, 32, 47, 255}

// Clean filled/stroked 20x20 Lucide-style SVGs rasterized and tinted by Dagda's SVG engine.
@(private = "file")
SVG_THREADS_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" ` +
	`d="M21 11.5a8.38 8.38 0 0 1-.9 3.8 8.5 8.5 0 0 1-7.6 4.7 8.38 8.38 0 0 1-3.8-.9L3 21l1.9-5.7a8.38 8.38 0 0 1-.9-3.8 8.5 8.5 0 0 1 4.7-7.6 8.38 8.38 0 0 1 3.8-.9h.5a8.48 8.48 0 0 1 8 8v.5z"/>` +
	`</svg>`

@(private = "file")
SVG_ACTIVITY_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" ` +
	`d="M18 8A6 6 0 0 0 6 8c0 7-3 9-3 9h18s-3-2-3-9"/>` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" ` +
	`d="M13.73 21a2 2 0 0 1-3.46 0"/>` +
	`</svg>`

@(private = "file")
SVG_LATER_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" ` +
	`d="M19 21l-7-5-7 5V5a2 2 0 0 1 2-2h10a2 2 0 0 1 2 2z"/>` +
	`</svg>`

@(private = "file")
SVG_SEARCH_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">` +
	`<circle fill="none" stroke="#ffffff" stroke-width="2.2" cx="11" cy="11" r="7"/>` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.2" stroke-linecap="round" d="M21 21l-4.35-4.35"/>` +
	`</svg>`

@(private = "file")
SVG_LOCK_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">` +
	`<rect fill="none" stroke="#ffffff" stroke-width="2.1" x="4" y="11" width="16" height="10" rx="2"/>` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.1" stroke-linecap="round" d="M8 11V7a4 4 0 0 1 8 0v4"/>` +
	`</svg>`

@(private = "file")
SVG_CHEVRON_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.3" stroke-linecap="round" stroke-linejoin="round" d="M6 9l6 6 6-6"/>` +
	`</svg>`

@(private = "file")
SVG_PLUS_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.2" stroke-linecap="round" d="M12 5v14"/>` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.2" stroke-linecap="round" d="M5 12h14"/>` +
	`</svg>`

@(private = "file")
SVG_BOT_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.1" stroke-linecap="round" d="M12 8V4H8"/>` +
	`<rect fill="none" stroke="#ffffff" stroke-width="2.1" x="4" y="8" width="16" height="12" rx="2"/>` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.1" stroke-linecap="round" d="M2 14h2"/>` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.1" stroke-linecap="round" d="M20 14h2"/>` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.1" stroke-linecap="round" d="M9 13v2"/>` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.1" stroke-linecap="round" d="M15 13v2"/>` +
	`</svg>`

// #33 Status & Reminders
@(private = "file")
SVG_CLOCK_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">` +
	`<circle fill="none" stroke="#ffffff" stroke-width="2.1" cx="12" cy="12" r="9"/>` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" d="M12 7v5l3 2"/>` +
	`</svg>`

// Hover Pill
@(private = "file")
SVG_SMILE_PLUS_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.0" stroke-linecap="round" stroke-linejoin="round" d="M22 11v1a10 10 0 1 1-9-10"/>` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.0" stroke-linecap="round" stroke-linejoin="round" d="M8 14s1.5 2 4 2 4-2 4-2"/>` +
	`<circle fill="#ffffff" stroke="none" cx="9" cy="9.5" r="1.25"/>` +
	`<circle fill="#ffffff" stroke="none" cx="15" cy="9.5" r="1.25"/>` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.0" stroke-linecap="round" d="M16 5h6"/>` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.0" stroke-linecap="round" d="M19 2v6"/>` +
	`</svg>`

@(private = "file")
SVG_FORWARD_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" d="M15 14l5-5-5-5"/>` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" d="M4 20v-7a4 4 0 0 1 4-4h12"/>` +
	`</svg>`

@(private = "file")
SVG_MORE_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">` +
	`<circle fill="#ffffff" stroke="none" cx="12" cy="5.5" r="1.8"/>` +
	`<circle fill="#ffffff" stroke="none" cx="12" cy="12" r="1.8"/>` +
	`<circle fill="#ffffff" stroke="none" cx="12" cy="18.5" r="1.8"/>` +
	`</svg>`

// Preferences Modal
@(private = "file")
SVG_GEAR_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">` +
	`<circle fill="none" stroke="#ffffff" stroke-width="2.1" cx="12" cy="12" r="3.2"/>` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.0" stroke-linecap="round" stroke-linejoin="round" ` +
	`d="M19.4 15a1.65 1.65 0 0 0 .33 1.82l.06.06a2 2 0 1 1-2.83 2.83l-.06-.06a1.65 1.65 0 0 0-1.82-.33 1.65 1.65 0 0 0-1 1.51V21a2 2 0 1 1-4 0v-.09a1.65 1.65 0 0 0-1-1.51 1.65 1.65 0 0 0-1.82.33l-.06.06a2 2 0 1 1-2.83-2.83l.06-.06a1.65 1.65 0 0 0 .33-1.82 1.65 1.65 0 0 0-1.51-1H3a2 2 0 1 1 0-4h.09a1.65 1.65 0 0 0 1.51-1 1.65 1.65 0 0 0-.33-1.82l-.06-.06a2 2 0 1 1 2.83-2.83l.06.06a1.65 1.65 0 0 0 1.82.33h.08a1.65 1.65 0 0 0 1-1.51V3a2 2 0 1 1 4 0v.09a1.65 1.65 0 0 0 1 1.51 1.65 1.65 0 0 0 1.82-.33l.06-.06a2 2 0 1 1 2.83 2.83l-.06.06a1.65 1.65 0 0 0-.33 1.82v.08a1.65 1.65 0 0 0 1.51 1H21a2 2 0 1 1 0 4h-.09a1.65 1.65 0 0 0-1.51 1z"/>` +
	`</svg>`

// #40 Unified Composer
@(private = "file")
SVG_SEND_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">` +
	`<path fill="#ffffff" stroke="none" ` +
	`d="M3.4 20.4l17.45-7.48a1 1 0 0 0 0-1.84L3.4 3.6a1 1 0 0 0-1.39.91L2 9.12c0 .5.37.93.87.99L16.5 12 2.87 13.88c-.5.07-.87.5-.87 1l.01 4.61a1 1 0 0 0 1.39.91z"/>` +
	`</svg>`

@(private = "file")
SVG_SMILE_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">` +
	`<circle fill="none" stroke="#ffffff" stroke-width="2.0" cx="12" cy="12" r="9.5"/>` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.0" stroke-linecap="round" stroke-linejoin="round" d="M8.5 14.5s1.4 2 3.5 2 3.5-2 3.5-2"/>` +
	`<circle fill="#ffffff" stroke="none" cx="9" cy="9.5" r="1.35"/>` +
	`<circle fill="#ffffff" stroke="none" cx="15" cy="9.5" r="1.35"/>` +
	`</svg>`

@(private = "file")
SVG_AT_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">` +
	`<circle fill="none" stroke="#ffffff" stroke-width="2.1" cx="12" cy="12" r="4"/>` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" d="M16 8v5a3 3 0 0 0 6 0v-1a10 10 0 1 0-4 8"/>` +
	`</svg>`

// #41/#42 Header & Responsive
@(private = "file")
SVG_PIN_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" ` +
	`d="M12 17v5"/>` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" ` +
	`d="M9 10.76a2 2 0 0 1-1.11 1.79l-1.78.9A2 2 0 0 0 5 15.24V16a1 1 0 0 0 1 1h12a1 1 0 0 0 1-1v-.76a2 2 0 0 0-1.11-1.79l-1.78-.9A2 2 0 0 1 15 10.76V7a1 1 0 0 1 1-1 2 2 0 0 0 0-4H8a2 2 0 0 0 0 4 1 1 0 0 1 1 1z"/>` +
	`</svg>`

@(private = "file")
SVG_HEADPHONES_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" ` +
	`d="M3 14h3a2 2 0 0 1 2 2v3a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-7a9 9 0 0 1 18 0v7a2 2 0 0 1-2 2h-1a2 2 0 0 1-2-2v-3a2 2 0 0 1 2-2h3"/>` +
	`</svg>`

@(private = "file")
SVG_STAR_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" ` +
	`d="M12 2l3.09 6.26L22 9.27l-5 4.87 1.18 6.88L12 17.77l-6.18 3.25L7 14.14 2 9.27l6.91-1.01L12 2z"/>` +
	`</svg>`

@(private = "file")
SVG_SIDEBAR_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">` +
	`<rect fill="none" stroke="#ffffff" stroke-width="2.1" x="3" y="3" width="18" height="18" rx="2"/>` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.1" stroke-linecap="round" d="M9 3v18"/>` +
	`</svg>`

// #43/#44 Sidebar & Polish
@(private = "file")
SVG_CHEVRON_RIGHT_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.3" stroke-linecap="round" stroke-linejoin="round" d="M9 6l6 6-6 6"/>` +
	`</svg>`

@(private = "file")
SVG_HASH_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.3" stroke-linecap="round" stroke-linejoin="round" d="M4 9h16"/>` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.3" stroke-linecap="round" stroke-linejoin="round" d="M4 15h16"/>` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.3" stroke-linecap="round" stroke-linejoin="round" d="M10 3L8 21"/>` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.3" stroke-linecap="round" stroke-linejoin="round" d="M16 3l-2 18"/>` +
	`</svg>`

@(private = "file")
SVG_USERS_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.0" stroke-linecap="round" stroke-linejoin="round" d="M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2"/>` +
	`<circle fill="none" stroke="#ffffff" stroke-width="2.0" cx="9" cy="7" r="4"/>` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.0" stroke-linecap="round" stroke-linejoin="round" d="M22 21v-2a4 4 0 0 0-3-3.87"/>` +
	`<path fill="none" stroke="#ffffff" stroke-width="2.0" stroke-linecap="round" stroke-linejoin="round" d="M16 3.13a4 4 0 0 1 0 7.75"/>` +
	`</svg>`

// Official Awen vector mark: split into two monochrome white SVGs so Dagda tints
// the lowercase 'a' body and the detached coral speech-bubble tail independently.
@(private = "file")
SVG_LOGO_BODY_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512" width="512" height="512">` +
	`<g transform="translate(0 512) scale(0.045714 -0.045714)" fill="#ffffff" stroke="none">` +
	`<path d="M4900 10409 c-1172 -112 -2192 -589 -3011 -1408 -1134 -1135 -1623 -2717 -1330 -4304 360 -1946 1963 -3520 3922 -3851 366 -62 968 -85 1274 -48 607 73 1092 215 1521 443 l115 61 442 492 c243 270 555 617 692 771 138 153 340 378 450 500 488 539 1095 1213 1119 1242 l26 31 -3 2689 c-3 3050 8 2716 -93 2918 -116 234 -295 385 -534 452 -99 28 -1052 27 -1150 0 -303 -86 -517 -302 -605 -612 -23 -81 -21 -79 -68 -47 -466 318 -1206 579 -1867 658 -158 19 -749 28 -900 13z m664 -2404 c1366 -160 2331 -1417 2126 -2770 -189 -1245 -1338 -2154 -2585 -2046 -1800 156 -2809 2132 -1873 3666 490 801 1415 1257 2332 1150z"/>` +
	`</g></svg>`

@(private = "file")
SVG_LOGO_TAIL_STR :: `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512" width="512" height="512">` +
	`<g transform="translate(0 512) scale(0.045714 -0.045714)" fill="#ffffff" stroke="none">` +
	`<path d="M9955 3579 c-204 -221 -864 -956 -1285 -1428 -179 -201 -357 -401 -397 -445 -40 -45 -73 -84 -73 -88 -1 -40 453 -343 701 -468 510 -257 1178 -424 1417 -355 352 102 516 510 328 816 -18 30 -55 90 -83 134 -166 266 -296 598 -372 945 -49 225 -63 372 -70 744 l-6 320 -160 -175z"/>` +
	`</g></svg>`

// Populates the reserved trailing slots of app.dagda_images with monochrome SVG icons.
register_ui_svg_icons :: proc(app: ^Desktop_App) {
	base := MAX_CACHED_IMAGES
	app.dagda_images[base + 0] = {id = IMG_ICON_THREADS,  format = .SVG, bytes = transmute([]byte)string(SVG_THREADS_STR)}
	app.dagda_images[base + 1] = {id = IMG_ICON_ACTIVITY, format = .SVG, bytes = transmute([]byte)string(SVG_ACTIVITY_STR)}
	app.dagda_images[base + 2] = {id = IMG_ICON_LATER,    format = .SVG, bytes = transmute([]byte)string(SVG_LATER_STR)}
	app.dagda_images[base + 3] = {id = IMG_ICON_SEARCH,   format = .SVG, bytes = transmute([]byte)string(SVG_SEARCH_STR)}
	app.dagda_images[base + 4] = {id = IMG_ICON_LOCK,     format = .SVG, bytes = transmute([]byte)string(SVG_LOCK_STR)}
	app.dagda_images[base + 5] = {id = IMG_ICON_CHEVRON,  format = .SVG, bytes = transmute([]byte)string(SVG_CHEVRON_STR)}
	app.dagda_images[base + 6] = {id = IMG_ICON_PLUS,     format = .SVG, bytes = transmute([]byte)string(SVG_PLUS_STR)}
	app.dagda_images[base + 7] = {id = IMG_ICON_BOT,      format = .SVG, bytes = transmute([]byte)string(SVG_BOT_STR)}
	// #33 Status & Reminders
	app.dagda_images[base + 8]  = {id = IMG_ICON_CLOCK,      format = .SVG, bytes = transmute([]byte)string(SVG_CLOCK_STR)}
	// Hover Pill
	app.dagda_images[base + 9]  = {id = IMG_ICON_SMILE_PLUS, format = .SVG, bytes = transmute([]byte)string(SVG_SMILE_PLUS_STR)}
	app.dagda_images[base + 10] = {id = IMG_ICON_FORWARD,    format = .SVG, bytes = transmute([]byte)string(SVG_FORWARD_STR)}
	app.dagda_images[base + 11] = {id = IMG_ICON_MORE,       format = .SVG, bytes = transmute([]byte)string(SVG_MORE_STR)}
	// Preferences Modal
	app.dagda_images[base + 12] = {id = IMG_ICON_GEAR,       format = .SVG, bytes = transmute([]byte)string(SVG_GEAR_STR)}
	// #40 Unified Composer
	app.dagda_images[base + 13] = {id = IMG_ICON_SEND,          format = .SVG, bytes = transmute([]byte)string(SVG_SEND_STR)}
	app.dagda_images[base + 14] = {id = IMG_ICON_SMILE,         format = .SVG, bytes = transmute([]byte)string(SVG_SMILE_STR)}
	app.dagda_images[base + 15] = {id = IMG_ICON_AT,            format = .SVG, bytes = transmute([]byte)string(SVG_AT_STR)}
	// #41/#42 Header & Responsive
	app.dagda_images[base + 16] = {id = IMG_ICON_PIN,           format = .SVG, bytes = transmute([]byte)string(SVG_PIN_STR)}
	app.dagda_images[base + 17] = {id = IMG_ICON_HEADPHONES,    format = .SVG, bytes = transmute([]byte)string(SVG_HEADPHONES_STR)}
	app.dagda_images[base + 18] = {id = IMG_ICON_STAR,          format = .SVG, bytes = transmute([]byte)string(SVG_STAR_STR)}
	app.dagda_images[base + 19] = {id = IMG_ICON_SIDEBAR,       format = .SVG, bytes = transmute([]byte)string(SVG_SIDEBAR_STR)}
	// #43/#44 Sidebar & Polish
	app.dagda_images[base + 20] = {id = IMG_ICON_CHEVRON_RIGHT, format = .SVG, bytes = transmute([]byte)string(SVG_CHEVRON_RIGHT_STR)}
	app.dagda_images[base + 21] = {id = IMG_ICON_HASH,          format = .SVG, bytes = transmute([]byte)string(SVG_HASH_STR)}
	app.dagda_images[base + 22] = {id = IMG_ICON_USERS,         format = .SVG, bytes = transmute([]byte)string(SVG_USERS_STR)}
	// Official Awen brand mark layers
	app.dagda_images[base + 23] = {id = IMG_LOGO_BODY,          format = .SVG, bytes = transmute([]byte)string(SVG_LOGO_BODY_STR)}
	app.dagda_images[base + 24] = {id = IMG_LOGO_TAIL,          format = .SVG, bytes = transmute([]byte)string(SVG_LOGO_TAIL_STR)}
}

// Emits the two-layer vector Awen mark (lowercase 'a' + detached coral speech tail).
// When loading is true, nudges the tail slightly outward along the diagonal cut so
// Dagda's transition engine animates it smoothly (and snaps cleanly under reduced motion).
add_awen_logo_mark :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	body_id: dagda.Object_Id,
	tail_id: dagda.Object_Id,
	bounds: dagda.Rect,
	body_tint: dagda.Color,
	loading := false,
) {
	add_svg_icon(app, c, body_id, "signin.mark_glyph", IMG_LOGO_BODY, bounds, body_tint)
	tail_bounds := bounds
	if loading {
		shift := max(bounds.width * 0.05, 1.5)
		tail_bounds.x += shift
		tail_bounds.y += shift
	}
	add_svg_icon(app, c, tail_id, "signin.mark_tail", IMG_LOGO_TAIL, tail_bounds, AWEN_BRAND_CORAL)
}

// Emits a crisp monochrome tinted SVG icon element (non-interactive; safe to layer over buttons).
add_svg_icon :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	id: dagda.Object_Id,
	role: string,
	img_id: u64,
	bounds: dagda.Rect,
	tint: dagda.Color,
) {
	add_el(app, c, {info = {id = id, role = role}, kind = .Image, bounds = bounds})
	if c.gr_n < MAX_GRAPHICS {
		app.graphics[c.gr_n] = {
			id         = id,
			image_id   = img_id,
			image_fit  = .Fit,
			image_tint = tint,
		}
		c.gr_n += 1
	}
}

// Fallback for configure_ui_font (bundled_font.odin) when the bundled Inter cannot be
// written to the cache: on Linux, prefer a static hinted UI font that ships separate
// Bold/Italic faces (Inter static or Liberation Sans) unless the user set DAGDA_FONT.
// Unhinted variable fonts like AdwaitaSans-Regular.ttf lack separate Bold siblings
// and suffer uneven 1x spacing in Dagda v0.18.
// On macOS, Dagda already loads native SF Pro (.AppleSystemUIFont).
configure_modern_linux_font :: proc() {
	when ODIN_OS == .Linux {
		if existing, ok := os.lookup_env("DAGDA_FONT", context.temp_allocator); ok && len(existing) > 0 {
			return
		}
		Font_Pair :: struct {
			regular: string,
			bold:    string,
		}
		PREFERRED_FONTS := [?]Font_Pair{
			{"/usr/share/fonts/TTF/Inter-Regular.ttf", "/usr/share/fonts/TTF/Inter-Bold.ttf"},
			{"/usr/share/fonts/inter/Inter-Regular.ttf", "/usr/share/fonts/inter/Inter-Bold.ttf"},
			{"/usr/share/fonts/truetype/inter/Inter-Regular.ttf", "/usr/share/fonts/truetype/inter/Inter-Bold.ttf"},
			{"/usr/share/fonts/liberation/LiberationSans-Regular.ttf", "/usr/share/fonts/liberation/LiberationSans-Bold.ttf"},
			{"/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf", "/usr/share/fonts/truetype/liberation/LiberationSans-Bold.ttf"},
		}
		for fp in PREFERRED_FONTS {
			if os.exists(fp.regular) && os.exists(fp.bold) {
				_ = os.set_env("DAGDA_FONT", fp.regular)
				return
			}
		}
	}
}
