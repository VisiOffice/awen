# awenchat.app — Awen OSS Landing & Docs Site

Zero-dependency static site for `https://awenchat.app`.

## Local Preview

```bash
python3 -m http.server 8090 --directory apps/site
```

## Deploy to Cloudflare Workers Static Assets

```bash
cd apps/site
wrangler deploy
```

Then attach `awenchat.app` and `www.awenchat.app` as Custom Domains in Cloudflare Workers.

## Homepage

The interactive workspace uses fictional data in `index.html` and `home.js`. No backend or build step is required. The shared documentation pages still use `styles.css`.

## Linux desktop comparisons

The homepage summarizes the sign-in screen tests in `compare.html`. The RAM reduction uses the rounded medians for Awen and Slack. The idle CPU figures are the mean of 180 five-second samples per app in `linux-cpu.csv`, from `docs/linux-power-2026-12-16.csv`. The CPU chart uses a fixed scale of 1% of one core.
The secondary storage chart uses a different metric (unpacked app files).

For the December 16, 2026 sample in `linux-memory.csv`, each app ran alone with a
fresh temporary home on a headless Sway display at 1440 × 900 using the Pixman
renderer. We used software rendering (`LIBGL_ALWAYS_SOFTWARE=1` and
`--ozone-platform=wayland --disable-gpu` for Electron), no session bus, and
no signed-in accounts. Awen used `--no-single-instance --no-close-to-tray`.
We checked the displayed screens after sampling and excluded blank windows.
The offline sample used a separate development Awen build with the connection
callback removed and eight synthetic messages in one channel.

For each launch, sum `Pss` from Linux `/proc/<pid>/smaps_rollup` for the parent and
all descendants at one-second intervals from seconds 8–12. Convert KiB to decimal
MB and round to one decimal place. Report the median of three per-launch medians,
rounded to the nearest MB. Each RAM bar is relative to the largest value in its chart.
Keep the offline sample separate from the pre-sign-in comparison.

## Download links

No page names a release. The HTML links to the latest release page on GitHub and shows no version or file size. `download-detect.js` asks GitHub for the latest release when a page loads and, if that works, swaps in direct download links with the version and sizes. Nothing here needs changing at release time.
