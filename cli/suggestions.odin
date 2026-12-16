package cli

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// CLI commands for proactive agent suggestions and per-channel autonomy overrides (#56).

run_suggestions_cmd :: proc(client: Client, args: []string) {
	if len(args) == 0 {
		fmt.eprintln(`{"error":"usage: awen suggestions create|list|accept|dismiss ..."}`)
		os.exit(1)
	}

	switch args[0] {
	case "create":
		if len(args) < 3 {
			fmt.eprintln(`{"error":"usage: awen suggestions create <channel_id> --summary <text> --action <text> [--thread <root_id>]"}`)
			os.exit(1)
		}
		channel_id := args[1]
		summary := ""
		proposed_action := ""
		thread_root_id := ""
		pos := make([dynamic]string, context.temp_allocator)

		i := 2
		for i < len(args) {
			switch args[i] {
			case "--summary":
				if i + 1 >= len(args) {
					emit_cli_error("--summary requires a value")
					os.exit(1)
				}
				summary = args[i + 1]
				i += 2
			case "--action", "--proposed-action":
				if i + 1 >= len(args) {
					emit_cli_error("--action requires a value")
					os.exit(1)
				}
				proposed_action = args[i + 1]
				i += 2
			case "--thread":
				if i + 1 >= len(args) {
					emit_cli_error("--thread requires a value")
					os.exit(1)
				}
				thread_root_id = args[i + 1]
				i += 2
			case:
				append(&pos, args[i])
				i += 1
			}
		}

		if summary == "" && len(pos) >= 1 {
			summary = pos[0]
		}
		if proposed_action == "" && len(pos) >= 2 {
			proposed_action = strings.join(pos[1:], " ", context.temp_allocator)
		}
		if strings.trim_space(summary) == "" || strings.trim_space(proposed_action) == "" {
			fmt.eprintln(`{"error":"usage: awen suggestions create <channel_id> --summary <text> --action <text> [--thread <root_id>]"}`)
			os.exit(1)
		}

		Payload :: struct {
			channel_id:      string `json:"channel_id"`,
			thread_root_id:  string `json:"thread_root_id,omitempty"`,
			summary:         string `json:"summary"`,
			proposed_action: string `json:"proposed_action"`,
		}
		pb, _ := json.marshal(
			Payload{
				channel_id      = channel_id,
				thread_root_id  = thread_root_id,
				summary         = summary,
				proposed_action = proposed_action,
			},
			allocator = context.temp_allocator,
		)
		st, body, err := client_request(client, "POST", "/v1/agents/me/suggestions", string(pb))
		emit_and_exit(st, body, err)

	case "list":
		if len(args) < 2 {
			fmt.eprintln(`{"error":"usage: awen suggestions list <channel_id>"}`)
			os.exit(1)
		}
		st, body, err := client_request(client, "GET", fmt.tprintf("/v1/channels/%s/suggestions", url_encode_path_segment(args[1])))
		emit_and_exit(st, body, err)

	case "accept":
		if len(args) < 2 {
			fmt.eprintln(`{"error":"usage: awen suggestions accept <suggestion_id>"}`)
			os.exit(1)
		}
		st, body, err := client_request(client, "POST", fmt.tprintf("/v1/suggestions/%s/accept", url_encode_path_segment(args[1])), "{}")
		emit_and_exit(st, body, err)

	case "dismiss":
		if len(args) < 2 {
			fmt.eprintln(`{"error":"usage: awen suggestions dismiss <suggestion_id>"}`)
			os.exit(1)
		}
		st, body, err := client_request(client, "POST", fmt.tprintf("/v1/suggestions/%s/dismiss", url_encode_path_segment(args[1])), "{}")
		emit_and_exit(st, body, err)
	}

	fmt.eprintln(`{"error":"usage: awen suggestions create|list|accept|dismiss ..."}`)
	os.exit(1)
}

run_agents_autonomy_cmd :: proc(client: Client, args: []string) {
	if len(args) >= 2 && args[0] == "list" {
		st, body, err := client_request(client, "GET", fmt.tprintf("/v1/agents/%s/autonomy", url_encode_path_segment(args[1])))
		emit_and_exit(st, body, err)
	}
	if len(args) >= 3 && args[0] == "get" {
		st, body, err := client_request(
			client,
			"GET",
			fmt.tprintf("/v1/agents/%s/channels/%s/autonomy", url_encode_path_segment(args[1]), url_encode_path_segment(args[2])),
		)
		emit_and_exit(st, body, err)
	}
	if len(args) >= 4 && args[0] == "set" {
		Payload :: struct {
			autonomy: string `json:"autonomy"`,
		}
		pb, _ := json.marshal(Payload{autonomy = args[3]}, allocator = context.temp_allocator)
		st, body, err := client_request(
			client,
			"PUT",
			fmt.tprintf("/v1/agents/%s/channels/%s/autonomy", url_encode_path_segment(args[1]), url_encode_path_segment(args[2])),
			string(pb),
		)
		emit_and_exit(st, body, err)
	}
	if len(args) >= 3 && args[0] == "clear" {
		st, body, err := client_request(
			client,
			"DELETE",
			fmt.tprintf("/v1/agents/%s/channels/%s/autonomy", url_encode_path_segment(args[1]), url_encode_path_segment(args[2])),
		)
		emit_and_exit(st, body, err)
	}
	fmt.eprintln(`{"error":"usage: awen agents autonomy list <actor_id> | get <actor_id> <channel_id> | set <actor_id> <channel_id> <on_request|suggest|act> | clear <actor_id> <channel_id>"}`)
	os.exit(1)
}
