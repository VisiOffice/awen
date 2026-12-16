package cli

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// Handles `awen automations <subcommand> ...`:
//   awen automations list <workspace_id> [agent_actor_id]
//   awen automations get <automation_id>
//   awen automations create <workspace_id> <agent_actor_id> <channel_id> <schedule> <prompt...> [--tz <timezone>] [--disabled]
//   awen automations update <automation_id> [--schedule <cron>] [--tz <timezone>] [--channel <channel_id>] [--prompt <text>] [--enable|--disable]
//   awen automations delete <automation_id>
//   awen automations run <automation_id>
run_automations_cmd :: proc(client: Client, args: []string) {
	if len(args) == 0 {
		print_automations_usage()
		os.exit(1)
	}

	sub := args[0]
	switch sub {
	case "list":
		if len(args) < 2 {
			fmt.eprintln(`{"error":"usage: awen automations list <workspace_id> [agent_actor_id]"}`)
			os.exit(1)
		}
		path := fmt.tprintf("/v1/workspaces/%s/automations", args[1])
		if len(args) >= 3 && args[2] != "" {
			path = fmt.tprintf("%s?agent_actor_id=%s", path, url_encode_query(args[2]))
		}
		st, body, err := client_request(client, "GET", path)
		emit_and_exit(st, body, err)

	case "get":
		if len(args) < 2 {
			fmt.eprintln(`{"error":"usage: awen automations get <automation_id>"}`)
			os.exit(1)
		}
		st, body, err := client_request(client, "GET", fmt.tprintf("/v1/automations/%s", args[1]))
		emit_and_exit(st, body, err)

	case "create":
		tz := "UTC"
		enabled := true
		pos := make([dynamic]string, 0, len(args), context.temp_allocator)
		i := 1
		for i < len(args) {
			a := args[i]
			if a == "--tz" || a == "--timezone" {
				if i + 1 >= len(args) {
					fmt.eprintln(`{"error":"--tz requires a value"}`)
					os.exit(1)
				}
				tz = args[i + 1]
				i += 2
			} else if a == "--disabled" {
				enabled = false
				i += 1
			} else {
				append(&pos, a)
				i += 1
			}
		}
		if len(pos) < 5 {
			fmt.eprintln(`{"error":"usage: awen automations create <workspace_id> <agent_actor_id> <channel_id> <schedule> <prompt...> [--tz <timezone>] [--disabled]"}`)
			os.exit(1)
		}
		Payload :: struct {
			agent_actor_id: string `json:"agent_actor_id"`,
			channel_id:     string `json:"channel_id"`,
			schedule:       string `json:"schedule"`,
			timezone:       string `json:"timezone"`,
			prompt:         string `json:"prompt"`,
			enabled:        bool   `json:"enabled"`,
		}
		prompt := strings.join(pos[4:], " ", context.temp_allocator)
		pb, _ := json.marshal(
			Payload{
				agent_actor_id = pos[1],
				channel_id     = pos[2],
				schedule       = pos[3],
				timezone       = tz,
				prompt         = prompt,
				enabled        = enabled,
			},
			allocator = context.temp_allocator,
		)
		st, body, err := client_request(client, "POST", fmt.tprintf("/v1/workspaces/%s/automations", pos[0]), string(pb))
		emit_and_exit(st, body, err)

	case "update":
		if len(args) < 3 {
			fmt.eprintln(`{"error":"usage: awen automations update <automation_id> [--schedule <cron>] [--tz <timezone>] [--channel <channel_id>] [--prompt <text>] [--enable|--disable]"}`)
			os.exit(1)
		}
		auto_id := args[1]
		patch := make(json.Object, 8, context.temp_allocator)
		i := 2
		for i < len(args) {
			flag := args[i]
			switch flag {
			case "--schedule":
				if i + 1 >= len(args) {
					fmt.eprintln(`{"error":"--schedule requires a value"}`)
					os.exit(1)
				}
				patch["schedule"] = args[i + 1]
				i += 2
			case "--tz", "--timezone":
				if i + 1 >= len(args) {
					fmt.eprintln(`{"error":"--tz requires a value"}`)
					os.exit(1)
				}
				patch["timezone"] = args[i + 1]
				i += 2
			case "--channel", "--channel-id":
				if i + 1 >= len(args) {
					fmt.eprintln(`{"error":"--channel requires a value"}`)
					os.exit(1)
				}
				patch["channel_id"] = args[i + 1]
				i += 2
			case "--prompt":
				if i + 1 >= len(args) {
					fmt.eprintln(`{"error":"--prompt requires a value"}`)
					os.exit(1)
				}
				patch["prompt"] = args[i + 1]
				i += 2
			case "--enable":
				patch["enabled"] = true
				i += 1
			case "--disable":
				patch["enabled"] = false
				i += 1
			case:
				fmt.eprintf(`{"error":"unknown flag: %s"}` + "\n", flag)
				os.exit(1)
			}
		}
		if len(patch) == 0 {
			fmt.eprintln(`{"error":"at least one update flag is required"}`)
			os.exit(1)
		}
		pb, _ := json.marshal(json.Value(patch), allocator = context.temp_allocator)
		st, body, err := client_request(client, "PATCH", fmt.tprintf("/v1/automations/%s", auto_id), string(pb))
		emit_and_exit(st, body, err)

	case "delete":
		if len(args) < 2 {
			fmt.eprintln(`{"error":"usage: awen automations delete <automation_id>"}`)
			os.exit(1)
		}
		st, body, err := client_request(client, "DELETE", fmt.tprintf("/v1/automations/%s", args[1]))
		emit_and_exit(st, body, err)

	case "run":
		if len(args) < 2 {
			fmt.eprintln(`{"error":"usage: awen automations run <automation_id>"}`)
			os.exit(1)
		}
		st, body, err := client_request(client, "POST", fmt.tprintf("/v1/automations/%s/run", args[1]))
		emit_and_exit(st, body, err)

	case:
		print_automations_usage()
		os.exit(1)
	}
}

@(private)
print_automations_usage :: proc() {
	fmt.eprintln(`{"error":"usage: awen automations list|get|create|update|delete|run ..."}`)
}
