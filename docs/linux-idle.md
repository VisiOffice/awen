# Linux idle measurements

The [December 16 readings](linux-idle-2026-12-16.csv) describe short periods with
an open window and no user input. They cannot predict minutes of battery life.
A sign-in screen has different work to do from a connected workspace.

## Test setup

- ThinkPad X1 Carbon Gen 10, Intel Core i7-1270P, 32 GB of RAM, Linux x86-64, AC power.
- One foreground app at a time on a virtual 1440 × 900 Sway display with the
  Pixman compositor. No desktop session bus. Fresh home directories for every
  launch. The test used the local Awen release build and Slack 4.53.304 for Linux.
- Awen ran with `--no-single-instance --no-close-to-tray`. Slack ran with
  `--ozone-platform=wayland`. App rendering paths may differ. Slack's sign-in
  page includes an illustration with animation. These results cover the two
  screens as presented, including any drawing or startup work they did.
- A separate offline Awen development build displayed a channel with eight
  synthetic messages and no connection callback. It does not model background
  network traffic, notifications, or a call.
- We waited 15 seconds after launch, then sampled the process tree once per
  second for 20 seconds. CPU time sums increases in user and system time.
  100% means one fully occupied logical CPU. Short-lived processes may escape
  sampling. The two runs are shown separately to make the variation visible.
- Voluntary context switches are scheduling events. They do not tell us how
  often the processor leaves a sleep state. GPU time sums visible DRM engine
  counters by client. A blank means there was no readable counter. A zero
  only means no increase was observed in those counters.

## Measuring energy on battery

Use `scripts/measure-linux-idle.py` on an unplugged Linux laptop that exposes
remaining battery energy. The tool does not launch, close or sign in to apps.
Measure a no-app baseline, then an already running app with its main PID.
For example, after setting AWEN_PID to the app's PID:

```sh
python3 scripts/measure-linux-idle.py --seconds 900 > baseline.csv
python3 scripts/measure-linux-idle.py --seconds 900 --pid "$AWEN_PID" > awen.csv
```

Repeat with the other client. Match brightness, power profile, network,
screen contents and notification volume. Alternate trial order and repeat.
Compare whole-laptop watts with the no-app baseline and report variability.
Avoid drawing conclusions when the difference is within normal variation.
For an eight-hour memory log, use `--seconds 28800 --interval 60` with the
running app's PID. Separate long sessions from the short startup trials.

The sampler records proportional memory in decimal MB, CPU as a percentage
of one core, voluntary context switches per second, available GPU engine
milliseconds per sample interval and whole-laptop remaining watt-hours.
It skips the power estimate when discharge is absent or interrupted.

## Unplugged follow-up, December 16, 2026

[Download the five-second readings](linux-power-2026-12-16.csv). This trial did
not establish a battery-life difference. The sign of the difference reversed
when comparing only the rounds with the same brightness.

| Whole-laptop average | Round 1 | Round 2 | Round 3 | All rounds |
| --- | ---: | ---: | ---: | ---: |
| No additional window | 9.00 W | 22.80 W | 22.44 W | 18.08 W |
| Awen sign-in | 12.12 W | 23.40 W | 23.40 W | 19.64 W |
| Slack sign-in | 14.76 W | 22.08 W | 23.04 W | 19.96 W |

The existing Slack session and other laptop workloads remained in place.
Each condition used the same virtual display setup as above. Each five-minute
block followed 28 seconds of settling. We rotated the order and used three
blocks per condition. The harness restarted after round one and retained the
completed blocks. We verified the test windows from screenshots. Power was
calculated from the drop in battery Wh divided by the block duration in hours.
The CSV includes 61 readings per block, including both endpoints.

Brightness increased during the first Slack block. In rounds two and three,
brightness held steady, and the averages were 22.62 W for baseline, 23.40 W
with Awen and 22.56 W with Slack. Background work varied considerably. Total
CPU activity averaged roughly 1.2 to 12.7 logical cores across individual blocks
(100 ticks per core per second). The test apps themselves averaged 0.24% of one
core for Awen and 0.35% for Slack across the three rounds. This was a short
sign-in comparison. It cannot predict battery runtime in connected workspaces.
