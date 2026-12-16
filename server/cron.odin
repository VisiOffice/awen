package server

import "core:strconv"
import "core:strings"
import "core:time"
import "core:time/datetime"
import "core:time/timezone"

// Standard 5-field cron schedule: <minute> <hour> <day-of-month> <month> <day-of-week>
// Also supports standard macros: @hourly, @daily/@midnight, @weekly, @monthly, @yearly/@annually.
Cron_Schedule :: struct {
	minutes:      u64, // bits 0..59
	hours:        u32, // bits 0..23
	dom:          u32, // bits 1..31
	months:       u16, // bits 1..12
	dow:          u8,  // bits 0..6 (0 = Sunday)
	dom_wildcard: bool,
	dow_wildcard: bool,
}

Cron_Timezone :: struct {
	canonical:    string,
	is_fixed:     bool,
	fixed_offset: i64, // seconds east of UTC
	region:       ^datetime.TZ_Region,
}

@(private)
CRON_MONTH_NAMES :: [12]string{
	"JAN", "FEB", "MAR", "APR", "MAY", "JUN",
	"JUL", "AUG", "SEP", "OCT", "NOV", "DEC",
}

@(private)
CRON_DOW_NAMES :: [7]string{
	"SUN", "MON", "TUE", "WED", "THU", "FRI", "SAT",
}

// Parses a standard 5-field cron expression or macro into a Cron_Schedule bitmask.
cron_parse :: proc(expr: string) -> (sched: Cron_Schedule, err_msg: string) {
	trimmed := strings.trim_space(expr)
	if trimmed == "" {
		return {}, "cron schedule is required"
	}

	expanded := trimmed
	switch strings.to_lower(trimmed, context.temp_allocator) {
	case "@hourly":
		expanded = "0 * * * *"
	case "@daily", "@midnight":
		expanded = "0 0 * * *"
	case "@weekly":
		expanded = "0 0 * * 0"
	case "@monthly":
		expanded = "0 0 1 * *"
	case "@yearly", "@annually":
		expanded = "0 0 1 1 *"
	}

	fields := make([dynamic]string, 0, 5, context.temp_allocator)
	i := 0
	for i < len(expanded) {
		for i < len(expanded) && (expanded[i] == ' ' || expanded[i] == '\t') {
			i += 1
		}
		if i >= len(expanded) {
			break
		}
		start := i
		for i < len(expanded) && expanded[i] != ' ' && expanded[i] != '\t' {
			i += 1
		}
		append(&fields, expanded[start:i])
	}

	if len(fields) != 5 {
		return {}, "cron schedule must have exactly 5 fields: minute hour day-of-month month day-of-week"
	}

	min_bits, min_err := parse_cron_field(fields[0], 0, 59, nil, 0, false)
	if min_err != "" {
		return {}, "invalid cron minute field"
	}
	hour_bits, hour_err := parse_cron_field(fields[1], 0, 23, nil, 0, false)
	if hour_err != "" {
		return {}, "invalid cron hour field"
	}
	dom_bits, dom_err := parse_cron_field(fields[2], 1, 31, nil, 0, false)
	if dom_err != "" {
		return {}, "invalid cron day-of-month field"
	}
	month_names := CRON_MONTH_NAMES
	mon_bits, mon_err := parse_cron_field(fields[3], 1, 12, month_names[:], 1, false)
	if mon_err != "" {
		return {}, "invalid cron month field"
	}
	dow_names := CRON_DOW_NAMES
	dow_bits, dow_err := parse_cron_field(fields[4], 0, 7, dow_names[:], 0, true)
	if dow_err != "" {
		return {}, "invalid cron day-of-week field"
	}

	sched = Cron_Schedule{
		minutes      = min_bits,
		hours        = u32(hour_bits),
		dom          = u32(dom_bits),
		months       = u16(mon_bits),
		dow          = u8(dow_bits),
		dom_wildcard = fields[2] == "*",
		dow_wildcard = fields[4] == "*",
	}
	return sched, ""
}

@(private)
parse_cron_atom :: proc(tok: string, min_val, max_val: int, names: []string, name_base: int) -> (val: int, ok: bool) {
	if tok == "" {
		return 0, false
	}
	// Strictly ASCII digits for numeric atoms.
	all_digits := true
	for j := 0; j < len(tok); j += 1 {
		if tok[j] < '0' || tok[j] > '9' {
			all_digits = false
			break
		}
	}
	if all_digits {
		n, pok := strconv.parse_int(tok)
		if !pok || n < min_val || n > max_val {
			return 0, false
		}
		return n, true
	}
	if len(names) > 0 {
		upper := strings.to_upper(tok, context.temp_allocator)
		for name, idx in names {
			if upper == name {
				return name_base + idx, true
			}
		}
	}
	return 0, false
}

@(private)
parse_cron_field :: proc(
	field: string,
	min_val: int,
	max_val: int,
	names: []string,
	name_base: int,
	wrap_7_to_0: bool,
) -> (
	bits: u64,
	err_msg: string,
) {
	if field == "" {
		return 0, "empty field"
	}
	parts := strings.split(field, ",", context.temp_allocator)
	for part in parts {
		if part == "" {
			return 0, "empty list item"
		}
		base := part
		step := 1
		has_step := false

		if slash := strings.index_byte(part, '/'); slash >= 0 {
			base = part[:slash]
			step_str := part[slash + 1:]
			if base == "" || step_str == "" || strings.index_byte(step_str, '/') >= 0 {
				return 0, "invalid step syntax"
			}
			for j := 0; j < len(step_str); j += 1 {
				if step_str[j] < '0' || step_str[j] > '9' {
					return 0, "step must be a positive integer"
				}
			}
			parsed_step, sok := strconv.parse_int(step_str)
			if !sok || parsed_step <= 0 {
				return 0, "step must be positive"
			}
			step = parsed_step
			has_step = true
		}

		range_lo := 0
		range_hi := 0
		if base == "*" {
			range_lo = min_val
			range_hi = 6 if wrap_7_to_0 else max_val
		} else if dash := strings.index_byte(base, '-'); dash >= 0 {
			lo_str := base[:dash]
			hi_str := base[dash + 1:]
			if lo_str == "" || hi_str == "" || strings.index_byte(hi_str, '-') >= 0 {
				return 0, "invalid range syntax"
			}
			lo, lok := parse_cron_atom(lo_str, min_val, max_val, names, name_base)
			hi, hok := parse_cron_atom(hi_str, min_val, max_val, names, name_base)
			if !lok || !hok || lo > hi {
				return 0, "invalid range bounds"
			}
			range_lo = lo
			range_hi = hi
		} else {
			v, vok := parse_cron_atom(base, min_val, max_val, names, name_base)
			if !vok {
				return 0, "invalid field value"
			}
			range_lo = v
			if has_step {
				range_hi = 6 if (wrap_7_to_0 && v <= 6) else max_val
			} else {
				range_hi = v
			}
		}

		for v := range_lo; v <= range_hi; v += step {
			bit_idx := v
			if wrap_7_to_0 && bit_idx == 7 {
				bit_idx = 0
			}
			bits |= u64(1) << u64(bit_idx)
		}
	}

	if bits == 0 {
		return 0, "empty field mask"
	}
	return bits, ""
}

@(private)
parse_fixed_utc_offset :: proc(s: string) -> (offset_sec: i64, ok: bool) {
	rest := s
	if len(rest) >= 4 && strings.equal_fold(rest[:3], "UTC") && (rest[3] == '+' || rest[3] == '-') {
		rest = rest[3:]
	}
	if len(rest) < 2 || (rest[0] != '+' && rest[0] != '-') {
		return 0, false
	}
	sign: i64 = 1 if rest[0] == '+' else -1
	body := rest[1:]

	hh_str := ""
	mm_str := "00"
	if colon := strings.index_byte(body, ':'); colon >= 0 {
		hh_str = body[:colon]
		mm_str = body[colon + 1:]
		if len(hh_str) < 1 || len(hh_str) > 2 || len(mm_str) != 2 {
			return 0, false
		}
	} else if len(body) == 4 {
		hh_str = body[:2]
		mm_str = body[2:]
	} else if len(body) == 1 || len(body) == 2 {
		hh_str = body
	} else {
		return 0, false
	}

	for j := 0; j < len(hh_str); j += 1 {
		if hh_str[j] < '0' || hh_str[j] > '9' {
			return 0, false
		}
	}
	for j := 0; j < len(mm_str); j += 1 {
		if mm_str[j] < '0' || mm_str[j] > '9' {
			return 0, false
		}
	}

	hh, hok := strconv.parse_int(hh_str)
	mm, mok := strconv.parse_int(mm_str)
	if !hok || !mok || hh > 14 || mm > 59 {
		return 0, false
	}
	total := i64(hh) * 3600 + i64(mm) * 60
	if total > 14 * 3600 {
		return 0, false
	}
	return sign * total, true
}

@(private)
is_safe_iana_tz_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > 64 {
		return false
	}
	if strings.equal_fold(name, "local") {
		return false
	}
	if name[0] == '/' || name[len(name) - 1] == '/' {
		return false
	}
	if strings.contains(name, "..") || strings.contains(name, "//") {
		return false
	}
	for i := 0; i < len(name); i += 1 {
		c := name[i]
		ok :=
			(c >= 'A' && c <= 'Z') ||
			(c >= 'a' && c <= 'z') ||
			(c >= '0' && c <= '9') ||
			c == '_' || c == '-' || c == '+' || c == '/'
		if !ok {
			return false
		}
	}
	return true
}

// Loads a timezone specification:
// - "" / "UTC" / "Z" / "Etc/UTC" -> fixed UTC (offset 0)
// - Fixed UTC offset: "+05:30", "-06:00", "+0530", "-06", "UTC+2", "UTC-05:00"
// - IANA timezone name via Odin's core:time/timezone (e.g. "America/Chicago", "Europe/London")
cron_load_timezone :: proc(
	tz_raw: string,
	allocator := context.temp_allocator,
) -> (
	tz: Cron_Timezone,
	err_msg: string,
) {
	trimmed := strings.trim_space(tz_raw)
	if trimmed == "" || trimmed == "UTC" || trimmed == "Z" || trimmed == "Etc/UTC" {
		return Cron_Timezone{
			canonical    = "UTC" if trimmed == "" else trimmed,
			is_fixed     = true,
			fixed_offset = 0,
		}, ""
	}

	if off, ok := parse_fixed_utc_offset(trimmed); ok {
		return Cron_Timezone{
			canonical    = trimmed,
			is_fixed     = true,
			fixed_offset = off,
		}, ""
	}

	if !is_safe_iana_tz_name(trimmed) {
		return {}, "invalid timezone"
	}
	reg, rok := timezone.region_load(trimmed, allocator)
	if !rok {
		return {}, "unknown timezone"
	}
	return Cron_Timezone{
		canonical = trimmed,
		is_fixed  = false,
		region    = reg,
	}, ""
}

cron_destroy_timezone :: proc(tz: ^Cron_Timezone, allocator := context.temp_allocator) {
	if tz != nil && tz.region != nil {
		timezone.region_destroy(tz.region, allocator)
		tz.region = nil
	}
}

// Validates a timezone string and returns its canonical string (defaulting empty to "UTC").
cron_validate_timezone :: proc(tz_raw: string) -> (canonical: string, err_msg: string) {
	tz, err := cron_load_timezone(tz_raw, context.temp_allocator)
	if err != "" {
		return "", err
	}
	defer cron_destroy_timezone(&tz, context.temp_allocator)
	return tz.canonical, ""
}

@(private)
utc_unix_to_local_dt :: proc(utc_sec: i64, tz: Cron_Timezone) -> (dt: datetime.DateTime, ok: bool) {
	if tz.is_fixed {
		return time.time_to_datetime(time.unix(utc_sec + tz.fixed_offset, 0))
	}
	utc_dt, uok := time.time_to_datetime(time.unix(utc_sec, 0))
	if !uok {
		return {}, false
	}
	if tz.region == nil {
		return utc_dt, true
	}
	return timezone.datetime_to_tz(utc_dt, tz.region)
}

@(private)
tz_region_offset_at_utc :: proc(region: ^datetime.TZ_Region, utc_sec: i64) -> (offset: i64, ok: bool) {
	utc_dt, uok := time.time_to_datetime(time.unix(utc_sec, 0))
	if !uok {
		return 0, false
	}
	local_dt, lok := timezone.datetime_to_tz(utc_dt, region)
	if !lok {
		return 0, false
	}
	naive := datetime.DateTime{date = local_dt.date, time = local_dt.time, tz = nil}
	naive_tm, nok := time.datetime_to_time(naive)
	if !nok {
		return 0, false
	}
	return time.to_unix_seconds(naive_tm) - utc_sec, true
}

@(private)
local_wall_matches :: proc(dt: datetime.DateTime, year: i64, month, day, hour, minute: int) -> bool {
	return dt.year == year &&
		int(dt.month) == month &&
		int(dt.day) == day &&
		int(dt.hour) == hour &&
		int(dt.minute) == minute
}

// Resolves a local wall-clock timestamp (year, month, day, hour, minute, 00s) to the earliest
// UTC unix timestamp strictly greater than after_unix. Returns ok=false for non-existent DST
// spring-forward times or when all matching instants are <= after_unix.
@(private)
local_wall_to_utc_after :: proc(
	year: i64,
	month, day, hour, minute: int,
	tz: Cron_Timezone,
	after_unix: i64,
) -> (
	utc_sec: i64,
	ok: bool,
) {
	naive, derr := datetime.components_to_datetime(year, month, day, hour, minute, 0)
	if derr != .None {
		return 0, false
	}
	naive_tm, tok := time.datetime_to_time(naive)
	if !tok {
		return 0, false
	}
	naive_utc := time.to_unix_seconds(naive_tm)

	if tz.is_fixed || tz.region == nil {
		cand := naive_utc - tz.fixed_offset
		if cand > after_unix {
			return cand, true
		}
		return 0, false
	}

	// Two-pass offset estimation, then probe around u2 in ascending order to handle
	// DST fall-back ambiguity (2 valid instants) and spring-forward gaps (0 valid instants).
	o1, o1ok := tz_region_offset_at_utc(tz.region, naive_utc)
	if !o1ok {
		return 0, false
	}
	u1 := naive_utc - o1
	o2, o2ok := tz_region_offset_at_utc(tz.region, u1)
	if !o2ok {
		return 0, false
	}
	u2 := naive_utc - o2

	deltas := [7]i64{-7200, -3600, -1800, 0, 1800, 3600, 7200}
	for d in deltas {
		cand := u2 + d
		if cand <= after_unix {
			continue
		}
		back, bok := utc_unix_to_local_dt(cand, tz)
		if bok && local_wall_matches(back, year, month, day, hour, minute) {
			return cand, true
		}
	}
	return 0, false
}

@(private)
cron_next_bit :: proc(mask: u64, start: int, max_val: int) -> (val: int, found: bool) {
	for v := start; v <= max_val; v += 1 {
		if (mask & (u64(1) << u64(v))) != 0 {
			return v, true
		}
	}
	return 0, false
}

@(private)
cron_day_matches :: proc(sched: Cron_Schedule, year: i64, month, day: int) -> bool {
	ord, err := datetime.components_to_ordinal(year, month, day)
	if err != .None {
		return false
	}
	dow := int(datetime.day_of_week(ord)) // 0 = Sunday .. 6 = Saturday
	dom_ok := (sched.dom & (u32(1) << u32(day))) != 0
	dow_ok := (sched.dow & (u8(1) << u8(dow))) != 0

	if !sched.dom_wildcard && !sched.dow_wildcard {
		return dom_ok || dow_ok
	}
	return dom_ok && dow_ok
}

// Computes the next UTC unix timestamp strictly after `after_unix` matching `sched` in `tz_str`.
cron_next_run :: proc(
	sched: Cron_Schedule,
	tz_str: string,
	after_unix: i64,
) -> (
	next_unix: i64,
	err_msg: string,
) {
	tz, tz_err := cron_load_timezone(tz_str, context.temp_allocator)
	if tz_err != "" {
		return 0, tz_err
	}
	defer cron_destroy_timezone(&tz, context.temp_allocator)

	// Start at the first whole minute strictly after after_unix.
	rem := after_unix %% 60
	start_utc := after_unix + (60 - rem)

	local_dt, lok := utc_unix_to_local_dt(start_utc, tz)
	if !lok {
		return 0, "failed to convert timestamp to timezone"
	}

	year := local_dt.year
	month := int(local_dt.month)
	day := int(local_dt.day)
	hour := int(local_dt.hour)
	minute := int(local_dt.minute)
	max_year := year + 8

	for year <= max_year {
		// 1. Month
		next_mon, mon_ok := cron_next_bit(u64(sched.months), month, 12)
		if !mon_ok {
			year += 1
			month = 1
			day = 1
			hour = 0
			minute = 0
			continue
		}
		if next_mon != month {
			month = next_mon
			day = 1
			hour = 0
			minute = 0
		}

		// 2. Day of month / day of week
		last_day_i8, ld_err := datetime.last_day_of_month(year, i8(month))
		if ld_err != .None {
			return 0, "calendar error"
		}
		last_day := int(last_day_i8)
		if day > last_day {
			month += 1
			if month > 12 {
				year += 1
				month = 1
			}
			day = 1
			hour = 0
			minute = 0
			continue
		}
		if !cron_day_matches(sched, year, month, day) {
			day += 1
			hour = 0
			minute = 0
			continue
		}

		// 3. Hour
		next_hr, hr_ok := cron_next_bit(u64(sched.hours), hour, 23)
		if !hr_ok {
			day += 1
			hour = 0
			minute = 0
			continue
		}
		if next_hr != hour {
			hour = next_hr
			minute = 0
		}

		// 4. Minute
		next_min, min_ok := cron_next_bit(sched.minutes, minute, 59)
		if !min_ok {
			hour += 1
			minute = 0
			if hour >= 24 {
				day += 1
				hour = 0
			}
			continue
		}
		minute = next_min

		// 5. Convert local wall-clock to UTC strictly after after_unix.
		if cand_utc, ok := local_wall_to_utc_after(year, month, day, hour, minute, tz, after_unix); ok {
			return cand_utc, ""
		}

		// Non-existent DST spring-forward minute or fall-back instant already passed: advance 1 minute.
		minute += 1
		if minute >= 60 {
			minute = 0
			hour += 1
			if hour >= 24 {
				hour = 0
				day += 1
			}
		}
	}

	return 0, "cron schedule has no upcoming run time"
}

// Convenience wrapper parsing a schedule string and computing its next UTC run timestamp.
cron_next_run_str :: proc(
	schedule_expr: string,
	tz_str: string,
	after_unix: i64,
) -> (
	next_unix: i64,
	err_msg: string,
) {
	sched, perr := cron_parse(schedule_expr)
	if perr != "" {
		return 0, perr
	}
	return cron_next_run(sched, tz_str, after_unix)
}
