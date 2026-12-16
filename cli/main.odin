package cli

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

env_or :: proc(key, fallback: string) -> string {
	val, ok := os.lookup_env(key, context.temp_allocator)
	if !ok || val == "" {
		return fallback
	}
	return val
}

print_usage :: proc() {
	fmt.println(`awen — agent-first CLI and MCP server for Awen (awenchat.app)

Environment:
  AWEN_URL      Server URL (default: http://127.0.0.1:8080)
  AWEN_TOKEN    Bearer token for human or agent actor

Commands:
  awen health
  awen bootstrap <slug> <handle> [display_name]
  awen me
  awen agents create <workspace_id> <handle> [display_name] [profile flags...]
  awen agents profile get <actor_id>
  awen agents profile set <actor_id> [profile flags...]
  awen agents autonomy list <actor_id>
  awen agents autonomy get <actor_id> <channel_id>
  awen agents autonomy set <actor_id> <channel_id> <on_request|suggest|act>
  awen agents autonomy clear <actor_id> <channel_id>
  awen agent listen [--wait <secs>] [--once] [--ack-done]
  awen agent ack <trigger_id> [done|failed]
  awen automations list <workspace_id> [agent_actor_id]
  awen automations get <automation_id>
  awen automations create <workspace_id> <agent_actor_id> <channel_id> <schedule> <prompt...> [--tz <tz>] [--disabled]
  awen automations update <automation_id> [--schedule <cron>] [--tz <tz>] [--channel <ch_id>] [--prompt <text>] [--enable|--disable]
  awen automations delete <automation_id>
  awen automations run <automation_id>
  awen channels list <workspace_id>
  awen channels create <workspace_id> <name> [kind] [topic]
  awen send <channel_id> <body...>
  awen messages <channel_id> [thread_root_id]
  awen react <message_id> <emoji>
  awen search <workspace_id> <query...>
  awen sync start <channel_id> [title]
  awen sync transcripts <sync_id>
  awen drafts create <channel_id> [--thread <root_id>] <body...>
  awen drafts list <channel_id>
  awen drafts send <draft_id> [edited_body...]
  awen drafts discard <draft_id>
  awen suggestions create <channel_id> --summary <text> --action <text> [--thread <root_id>]
  awen suggestions list <channel_id>
  awen suggestions accept <suggestion_id>
  awen suggestions dismiss <suggestion_id>
  awen import slack <workspace_id> <export_dir_or_zip>
  awen status <channel_id> <state> [detail...] [--thread <thread_root_id>]
  awen mcp                                     Start MCP JSON-RPC 2.0 server over stdio`)
}

emit_and_exit :: proc(status: int, body: string, err: string) {
	if err != "" {
		fmt.eprintf(`{"error":"%s"}` + "\n", err)
		os.exit(1)
	}
	fmt.println(body)
	if status >= 400 {
		os.exit(2)
	}
	os.exit(0)
}

main :: proc() {
	args := os.args[1:]
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" {
		print_usage()
		return
	}

	url := env_or("AWEN_URL", "http://127.0.0.1:8080")
	token := env_or("AWEN_TOKEN", "")
	client, cok := client_init(url, token)
	if !cok {
		fmt.eprintln(`{"error":"invalid AWEN_URL (local CLI expects http://host:port)"}`)
		os.exit(1)
	}
	client.client_name = env_or("AWEN_CLIENT_NAME", "")

	cmd := args[0]
	switch cmd {
	case "mcp":
		run_mcp_server(client)
		return

	case "health":
		st, body, err := client_request(client, "GET", "/v1/health")
		emit_and_exit(st, body, err)

	case "me":
		st, body, err := client_request(client, "GET", "/v1/me")
		emit_and_exit(st, body, err)

	case "bootstrap":
		if len(args) < 3 {
			fmt.eprintln(`{"error":"usage: awen bootstrap <slug> <handle> [display_name]"}`)
			os.exit(1)
		}
		Payload :: struct {
			slug:           string `json:"slug"`,
			workspace_name: string `json:"workspace_name"`,
			handle:         string `json:"handle"`,
			display_name:   string `json:"display_name"`,
		}
		dname := args[3] if len(args) >= 4 else args[2]
		pb, _ := json.marshal(
			Payload{slug = args[1], workspace_name = args[1], handle = args[2], display_name = dname},
			allocator = context.temp_allocator,
		)
		st, body, err := client_request(client, "POST", "/v1/auth/bootstrap", string(pb))
		emit_and_exit(st, body, err)

	case "agents":
		run_agents_command(client, args)

	case "agent":
		run_agent_command(client, args)

	case "channels":
		if len(args) >= 3 && args[1] == "list" {
			st, body, err := client_request(client, "GET", fmt.tprintf("/v1/workspaces/%s/channels", args[2]))
			emit_and_exit(st, body, err)
		}
		if len(args) >= 4 && args[1] == "create" {
			Payload :: struct {
				name:  string `json:"name"`,
				kind:  string `json:"kind"`,
				topic: string `json:"topic"`,
			}
			kind := args[4] if len(args) >= 5 else "public"
			topic := args[5] if len(args) >= 6 else ""
			pb, _ := json.marshal(Payload{name = args[3], kind = kind, topic = topic}, allocator = context.temp_allocator)
			st, body, err := client_request(client, "POST", fmt.tprintf("/v1/workspaces/%s/channels", args[2]), string(pb))
			emit_and_exit(st, body, err)
		}
		fmt.eprintln(`{"error":"usage: awen channels list|create ..."}`)
		os.exit(1)

	case "send":
		if len(args) < 3 {
			fmt.eprintln(`{"error":"usage: awen send <channel_id> <body...>"}`)
			os.exit(1)
		}
		Payload :: struct {
			body: string `json:"body"`,
		}
		msg_body := strings.join(args[2:], " ", context.temp_allocator)
		pb, _ := json.marshal(Payload{body = msg_body}, allocator = context.temp_allocator)
		st, body, err := client_request(client, "POST", fmt.tprintf("/v1/channels/%s/messages", args[1]), string(pb))
		emit_and_exit(st, body, err)

	case "messages":
		if len(args) < 2 {
			fmt.eprintln(`{"error":"usage: awen messages <channel_id> [thread_root_id]"}`)
			os.exit(1)
		}
		path := fmt.tprintf("/v1/channels/%s/messages", args[1])
		if len(args) >= 3 {
			path = fmt.tprintf("%s?thread_root_id=%s", path, url_encode_query(args[2]))
		}
		st, body, err := client_request(client, "GET", path)
		emit_and_exit(st, body, err)

	case "react":
		if len(args) < 3 {
			fmt.eprintln(`{"error":"usage: awen react <message_id> <emoji>"}`)
			os.exit(1)
		}
		Payload :: struct {
			emoji: string `json:"emoji"`,
		}
		pb, _ := json.marshal(Payload{emoji = args[2]}, allocator = context.temp_allocator)
		st, body, err := client_request(client, "POST", fmt.tprintf("/v1/messages/%s/reactions", args[1]), string(pb))
		emit_and_exit(st, body, err)

	case "search":
		if len(args) < 3 {
			fmt.eprintln(`{"error":"usage: awen search <workspace_id> <query...>"}`)
			os.exit(1)
		}
		q := url_encode_query(strings.join(args[2:], " ", context.temp_allocator))
		st, body, err := client_request(client, "GET", fmt.tprintf("/v1/workspaces/%s/search?q=%s", args[1], q))
		emit_and_exit(st, body, err)

	case "sync", "jam":
		if len(args) >= 3 && args[1] == "start" {
			Payload :: struct {
				title: string `json:"title,omitempty"`,
			}
			title := args[3] if len(args) >= 4 else ""
			pb, _ := json.marshal(Payload{title = title}, allocator = context.temp_allocator)
			st, body, err := client_request(client, "POST", fmt.tprintf("/v1/channels/%s/jams", args[2]), string(pb))
			emit_and_exit(st, body, err)
		}
		if len(args) >= 3 && args[1] == "transcripts" {
			st, body, err := client_request(client, "GET", fmt.tprintf("/v1/jams/%s/transcripts", args[2]))
			emit_and_exit(st, body, err)
		}
		fmt.eprintln(`{"error":"usage: awen sync start <channel_id> [title] | awen sync transcripts <sync_id>"}`)
		os.exit(1)

	case "import":
		if len(args) >= 4 && args[1] == "slack" {
			os.exit(run_import_slack(client, args[2], args[3]))
		}
		fmt.eprintln(`{"error":"usage: awen import slack <workspace_id> <export_dir_or_zip>"}`)
		os.exit(1)

	case "drafts":
		if len(args) >= 4 && args[1] == "create" {
			channel_id := args[2]
			thread_root_id := ""
			body_start := 3
			if len(args) >= 6 && args[3] == "--thread" {
				thread_root_id = args[4]
				body_start = 5
			}
			Payload :: struct {
				channel_id:     string `json:"channel_id"`,
				body:           string `json:"body"`,
				thread_root_id: string `json:"thread_root_id,omitempty"`,
			}
			draft_body := strings.join(args[body_start:], " ", context.temp_allocator)
			pb, _ := json.marshal(
				Payload{channel_id = channel_id, body = draft_body, thread_root_id = thread_root_id},
				allocator = context.temp_allocator,
			)
			st, body, err := client_request(client, "POST", "/v1/agents/me/drafts", string(pb))
			emit_and_exit(st, body, err)
		}
		if len(args) >= 3 && args[1] == "list" {
			st, body, err := client_request(client, "GET", fmt.tprintf("/v1/channels/%s/drafts", args[2]))
			emit_and_exit(st, body, err)
		}
		if len(args) >= 3 && args[1] == "send" {
			req_body := "{}"
			if len(args) >= 4 {
				Payload :: struct {
					body: string `json:"body"`,
				}
				edited_body := strings.join(args[3:], " ", context.temp_allocator)
				pb, _ := json.marshal(Payload{body = edited_body}, allocator = context.temp_allocator)
				req_body = string(pb)
			}
			st, body, err := client_request(client, "POST", fmt.tprintf("/v1/drafts/%s/send", args[2]), req_body)
			emit_and_exit(st, body, err)
		}
		if len(args) >= 3 && args[1] == "discard" {
			st, body, err := client_request(client, "POST", fmt.tprintf("/v1/drafts/%s/discard", args[2]), "{}")
			emit_and_exit(st, body, err)
		}
		fmt.eprintln(`{"error":"usage: awen drafts create|list|send|discard ..."}`)
		os.exit(1)

	case "status":
		if len(args) < 3 {
			fmt.eprintln(`{"error":"usage: awen status <channel_id> <thinking|searching|replying|working|idle> [detail...] [--thread <thread_root_id>]"}`)
			os.exit(1)
		}
		Payload :: struct {
			channel_id:     string `json:"channel_id"`,
			thread_root_id: string `json:"thread_root_id,omitempty"`,
			state:          string `json:"state"`,
			detail:         string `json:"detail,omitempty"`,
		}
		thread_root_id := ""
		detail_parts := make([dynamic]string, context.temp_allocator)
		for i := 3; i < len(args); i += 1 {
			if args[i] == "--thread" && i + 1 < len(args) {
				thread_root_id = args[i + 1]
				i += 1
				continue
			}
			append(&detail_parts, args[i])
		}
		detail := strings.join(detail_parts[:], " ", context.temp_allocator)
		pb, _ := json.marshal(
			Payload{
				channel_id     = args[1],
				thread_root_id = thread_root_id,
				state          = args[2],
				detail         = detail,
			},
			allocator = context.temp_allocator,
		)
		st, body, err := client_request(client, "POST", "/v1/agents/me/status", string(pb))
		emit_and_exit(st, body, err)
	case "automations":
		run_automations_cmd(client, args[1:])
		return

	case "suggestions":
		run_suggestions_cmd(client, args[1:])
		return

	case:
		fmt.eprintf(`{"error":"unknown command: %s"}` + "\n", cmd)
		os.exit(1)
	}
}
