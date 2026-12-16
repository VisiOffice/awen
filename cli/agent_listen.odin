package cli

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

import "awen:protocol"

// Implements:
//   awen agent listen [--wait <secs>] [--once] [--ack-done]
//   awen agent ack <trigger_id> [done|failed]
run_agent_command :: proc(client: Client, args: []string) {
	if len(args) >= 2 && args[1] == "listen" {
		run_agent_listen(client, args[2:])
		return
	}
	if len(args) >= 3 && args[1] == "ack" {
		trigger_id := args[2]
		result := args[3] if len(args) >= 4 else "done"
		if result != "done" && result != "failed" {
			fmt.eprintln(`{"error":"usage: awen agent ack <trigger_id> [done|failed]"}`)
			os.exit(1)
		}
		Payload :: struct {
			result: string `json:"result"`,
		}
		pb, _ := json.marshal(Payload{result = result}, allocator = context.temp_allocator)
		st, body, err := client_request(
			client,
			"POST",
			fmt.tprintf("/v1/agents/me/triggers/%s/ack", url_encode_path_segment(trigger_id)),
			string(pb),
		)
		emit_and_exit(st, body, err)
		return
	}
	fmt.eprintln(`{"error":"usage: awen agent listen [--wait <secs>] [--once] [--ack-done] | awen agent ack <trigger_id> [done|failed]"}`)
	os.exit(1)
}

@(private)
run_agent_listen :: proc(client: Client, flags: []string) {
	wait_secs: i64 = 30
	once := false
	ack_done := false

	for i := 0; i < len(flags); i += 1 {
		switch flags[i] {
		case "--wait":
			if i + 1 >= len(flags) {
				fmt.eprintln(`{"error":"--wait requires an integer number of seconds"}`)
				os.exit(1)
			}
			parsed, pok := strconv.parse_i64(flags[i + 1])
			if !pok || parsed < 0 {
				fmt.eprintln(`{"error":"--wait must be a non-negative integer"}`)
				os.exit(1)
			}
			wait_secs = min(parsed, 60)
			i += 1
		case "--once":
			once = true
		case "--ack-done":
			ack_done = true
		case:
			fmt.eprintf(`{"error":"unknown flag: %s"}` + "\n", flags[i])
			os.exit(1)
		}
	}

	path := fmt.aprintf("/v1/agents/me/triggers?wait=%d", wait_secs)
	defer delete(path)

	for {
		free_all(context.temp_allocator)
		st, body, err := client_request(client, "GET", path)
		if err != "" {
			fmt.eprintf(`{"error":"%s"}` + "\n", err)
			if once {
				os.exit(1)
			}
			time.sleep(1 * time.Second)
			continue
		}
		if st == 401 || st == 403 || st == 400 {
			fmt.eprintln(body)
			os.exit(2)
		}
		if st >= 500 {
			fmt.eprintln(body)
			if once {
				os.exit(2)
			}
			time.sleep(1 * time.Second)
			continue
		}

		delivery: protocol.Agent_Trigger_Delivery
		if uerr := json.unmarshal(transmute([]byte)body, &delivery, allocator = context.temp_allocator); uerr != nil {
			fmt.eprintf(`{"error":"failed to decode trigger delivery"}` + "\n")
			if once {
				os.exit(1)
			}
			time.sleep(1 * time.Second)
			continue
		}

		if tr, has_tr := delivery.trigger.?; has_tr {
			// Emit single compact JSON line to stdout.
			line := strings.trim_space(body)
			fmt.println(line)

			if ack_done {
				ack_st, ack_body, ack_err := client_request(
					client,
					"POST",
					fmt.tprintf("/v1/agents/me/triggers/%s/ack", url_encode_path_segment(tr.id)),
					`{"result":"done"}`,
				)
				if ack_err != "" || ack_st >= 400 {
					fmt.eprintf(`{"error":"ack failed for %s: %s %s"}` + "\n", tr.id, ack_err, ack_body)
				}
			}

			if once {
				os.exit(0)
			}
		} else if once {
			os.exit(0)
		}
	}
}
