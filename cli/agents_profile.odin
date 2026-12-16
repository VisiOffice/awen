package cli

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

@(private)
parse_agent_profile_flags :: proc(
	flags: []string,
	obj: ^json.Object,
	allocator := context.temp_allocator,
) -> (
	count: int,
	err_msg: string,
) {
	i := 0
	for i < len(flags) {
		flag := flags[i]
		switch flag {
		case "--instructions":
			if i + 1 >= len(flags) {
				return 0, "--instructions requires a value"
			}
			obj["instructions"] = json.String(flags[i + 1])
			count += 1
			i += 2

		case "--model":
			if i + 1 >= len(flags) {
				return 0, "--model requires a value"
			}
			v := flags[i + 1]
			if v == "" || v == "null" || v == "default" {
				obj["model"] = json.Null{}
			} else {
				obj["model"] = json.String(v)
			}
			count += 1
			i += 2

		case "--clear-model":
			obj["model"] = json.Null{}
			count += 1
			i += 1

		case "--autonomy":
			if i + 1 >= len(flags) {
				return 0, "--autonomy requires a value (on_request|suggest|act)"
			}
			obj["autonomy"] = json.String(flags[i + 1])
			count += 1
			i += 2

		case "--send-mode":
			if i + 1 >= len(flags) {
				return 0, "--send-mode requires a value (draft|direct)"
			}
			obj["send_mode"] = json.String(flags[i + 1])
			count += 1
			i += 2

		case "--runtime":
			if i + 1 >= len(flags) {
				return 0, "--runtime requires a value (hosted|external)"
			}
			obj["runtime"] = json.String(flags[i + 1])
			count += 1
			i += 2

		case "--enabled":
			if i + 1 >= len(flags) {
				return 0, "--enabled requires true or false"
			}
			v := strings.to_lower(flags[i + 1], allocator)
			if v == "true" || v == "1" {
				obj["enabled"] = json.Boolean(true)
			} else if v == "false" || v == "0" {
				obj["enabled"] = json.Boolean(false)
			} else {
				return 0, "--enabled must be true or false"
			}
			count += 1
			i += 2

		case "--pause":
			obj["enabled"] = json.Boolean(false)
			count += 1
			i += 1

		case "--resume":
			obj["enabled"] = json.Boolean(true)
			count += 1
			i += 1

		case "--daily-turn-budget":
			if i + 1 >= len(flags) {
				return 0, "--daily-turn-budget requires an integer or null"
			}
			v := strings.to_lower(flags[i + 1], allocator)
			if v == "null" || v == "none" || v == "unlimited" {
				obj["daily_turn_budget"] = json.Null{}
			} else {
				n, nok := strconv.parse_i64(v)
				if !nok {
					return 0, "--daily-turn-budget must be an integer or null"
				}
				obj["daily_turn_budget"] = json.Integer(n)
			}
			count += 1
			i += 2

		case "--allowed-tools":
			if i + 1 >= len(flags) {
				return 0, "--allowed-tools requires comma-separated tool names, 'default', or 'none'"
			}
			v := strings.trim_space(flags[i + 1])
			low := strings.to_lower(v, allocator)
			if low == "default" || low == "null" {
				obj["allowed_tools"] = json.Null{}
			} else if low == "none" || v == "" {
				obj["allowed_tools"] = make(json.Array, 0, allocator)
			} else {
				parts := strings.split(v, ",", allocator)
				arr := make(json.Array, 0, len(parts), allocator)
				for part in parts {
					trimmed := strings.trim_space(part)
					if trimmed != "" {
						append(&arr, json.String(trimmed))
					}
				}
				obj["allowed_tools"] = arr
			}
			count += 1
			i += 2

		case:
			return 0, fmt.tprintf("unknown flag: %s", flag)
		}
	}
	return count, ""
}

@(private)
emit_cli_error :: proc(msg: string) {
	Err :: struct {
		error: string `json:"error"`,
	}
	b, _ := json.marshal(Err{error = msg}, allocator = context.temp_allocator)
	fmt.eprintln(string(b))
}

run_agents_command :: proc(client: Client, args: []string) {
	if len(args) >= 4 && args[1] == "create" {
		ws_id := args[2]
		handle := args[3]
		dname := handle
		flag_start := 4
		if len(args) >= 5 && !strings.has_prefix(args[4], "--") {
			dname = args[4]
			flag_start = 5
		}
		obj := make(json.Object, 12, context.temp_allocator)
		obj["handle"] = json.String(handle)
		obj["display_name"] = json.String(dname)
		if flag_start < len(args) {
			if _, ferr := parse_agent_profile_flags(args[flag_start:], &obj, context.temp_allocator); ferr != "" {
				emit_cli_error(ferr)
				os.exit(1)
			}
		}
		pb, _ := json.marshal(obj, allocator = context.temp_allocator)
		st, body, err := client_request(client, "POST", fmt.tprintf("/v1/workspaces/%s/agents", ws_id), string(pb))
		emit_and_exit(st, body, err)
	}

	if len(args) >= 4 && args[1] == "profile" && args[2] == "get" {
		actor_id := args[3]
		st, body, err := client_request(client, "GET", fmt.tprintf("/v1/agents/%s/profile", actor_id))
		emit_and_exit(st, body, err)
	}

	if len(args) >= 4 && args[1] == "profile" && args[2] == "set" {
		actor_id := args[3]
		obj := make(json.Object, 10, context.temp_allocator)
		count, ferr := parse_agent_profile_flags(args[4:], &obj, context.temp_allocator)
		if ferr != "" {
			emit_cli_error(ferr)
			os.exit(1)
		}
		if count == 0 {
			fmt.eprintln(`{"error":"usage: awen agents profile set <actor_id> [--instructions TEXT] [--model PROVIDER/MODEL] [--autonomy on_request|suggest|act] [--send-mode draft|direct] [--runtime hosted|external] [--enabled true|false|--pause|--resume] [--daily-turn-budget N|null] [--allowed-tools t1,t2|default|none]"}`)
			os.exit(1)
		}
		pb, _ := json.marshal(obj, allocator = context.temp_allocator)
		st, body, err := client_request(client, "PATCH", fmt.tprintf("/v1/agents/%s/profile", actor_id), string(pb))
		emit_and_exit(st, body, err)
	}

	if len(args) >= 2 && args[1] == "autonomy" {
		run_agents_autonomy_cmd(client, args[2:])
		return
	}

	fmt.eprintln(`{"error":"usage: awen agents create <workspace_id> <handle> [display_name] [flags...] | awen agents profile get <actor_id> | awen agents profile set <actor_id> [flags...] | awen agents autonomy list|get|set|clear ..."}`)
	os.exit(1)
}
