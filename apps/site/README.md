# awenchat.app — Awen OSS Landing & Docs Site

Zero-dependency static site for `https://awenchat.app` (~29 KB uncompressed HTML + CSS).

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
