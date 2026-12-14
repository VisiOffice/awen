#!/usr/bin/env python3
"""
Automated PostgreSQL 17 backup sidecar for Awen.
Runs pg_dump | gzip, uploads to S3 / Cloudflare R2 via AWS SigV4 (path-style),
and prunes snapshots older than AWEN_BACKUP_KEEP_DAYS (always retaining >= 3).
Zero third-party Python dependencies.
"""

import datetime
import gzip
import hashlib
import hmac
import os
import signal
import subprocess
import sys
import tempfile
import time
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

STOP = False


def _handle_signal(_signum, _frame):
    global STOP
    STOP = True


def _hmac_sha256(key: bytes, msg: str) -> bytes:
    return hmac.new(key, msg.encode("utf-8"), hashlib.sha256).digest()


def _sigv4_headers(
    method: str,
    endpoint: str,
    region: str,
    access_key: str,
    secret_key: str,
    path: str,
    query_params: list[tuple[str, str]],
    payload_hash: str,
    content_type: str | None = None,
) -> tuple[str, dict[str, str]]:
    parsed = urllib.parse.urlparse(endpoint.rstrip("/"))
    scheme = parsed.scheme or "https"
    host = parsed.netloc
    now = datetime.datetime.now(datetime.timezone.utc)
    date_stamp = now.strftime("%Y%m%d")
    amz_date = now.strftime("%Y%m%dT%H%M%SZ")

    canonical_uri = urllib.parse.quote(path, safe="/-_.~")
    sorted_q = sorted(query_params, key=lambda kv: (kv[0], kv[1]))
    canonical_query = "&".join(
        f"{urllib.parse.quote(k, safe='-_.~')}={urllib.parse.quote(v, safe='-_.~')}"
        for k, v in sorted_q
    )

    headers_to_sign: list[tuple[str, str]] = [
        ("host", host),
        ("x-amz-content-sha256", payload_hash),
        ("x-amz-date", amz_date),
    ]
    if content_type:
        headers_to_sign.append(("content-type", content_type))
    headers_to_sign.sort(key=lambda kv: kv[0])

    canonical_headers = "".join(f"{k}:{v}\n" for k, v in headers_to_sign)
    signed_headers = ";".join(k for k, _ in headers_to_sign)
    canonical_request = (
        f"{method}\n{canonical_uri}\n{canonical_query}\n"
        f"{canonical_headers}\n{signed_headers}\n{payload_hash}"
    )

    scope = f"{date_stamp}/{region}/s3/aws4_request"
    string_to_sign = (
        f"AWS4-HMAC-SHA256\n{amz_date}\n{scope}\n"
        f"{hashlib.sha256(canonical_request.encode('utf-8')).hexdigest()}"
    )

    k_date = _hmac_sha256(("AWS4" + secret_key).encode("utf-8"), date_stamp)
    k_region = _hmac_sha256(k_date, region)
    k_service = _hmac_sha256(k_region, "s3")
    k_signing = _hmac_sha256(k_service, "aws4_request")
    signature = hmac.new(k_signing, string_to_sign.encode("utf-8"), hashlib.sha256).hexdigest()

    auth = (
        f"AWS4-HMAC-SHA256 Credential={access_key}/{scope}, "
        f"SignedHeaders={signed_headers}, Signature={signature}"
    )

    req_headers = {
        "Authorization": auth,
        "x-amz-content-sha256": payload_hash,
        "x-amz-date": amz_date,
    }
    if content_type:
        req_headers["Content-Type"] = content_type

    url = f"{scheme}://{host}{canonical_uri}"
    if canonical_query:
        url += f"?{canonical_query}"
    return url, req_headers


def _s3_request(
    method: str,
    cfg: dict[str, str],
    path: str,
    query_params: list[tuple[str, str]] | None = None,
    data: bytes | None = None,
    content_type: str | None = None,
) -> tuple[int, bytes]:
    payload_hash = "UNSIGNED-PAYLOAD" if data is not None else hashlib.sha256(b"").hexdigest()
    url, headers = _sigv4_headers(
        method=method,
        endpoint=cfg["endpoint"],
        region=cfg["region"],
        access_key=cfg["access_key"],
        secret_key=cfg["secret_key"],
        path=path,
        query_params=query_params or [],
        payload_hash=payload_hash,
        content_type=content_type,
    )
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=120) as resp:
        return resp.status, resp.read()


def _parse_iso_ts(raw: str) -> datetime.datetime | None:
    try:
        clean = raw.strip().replace("Z", "+00:00")
        return datetime.datetime.fromisoformat(clean)
    except Exception:
        return None


def run_backup_once() -> None:
    db_url = os.environ["AWEN_DATABASE_URL"].strip()
    cfg = {
        "endpoint": os.environ["AWEN_S3_ENDPOINT"].strip(),
        "bucket": (os.environ.get("AWEN_BACKUP_S3_BUCKET") or os.environ["AWEN_S3_BUCKET"]).strip(),
        "region": (os.environ.get("AWEN_S3_REGION") or "auto").strip(),
        "access_key": os.environ["AWEN_S3_ACCESS_KEY"].strip(),
        "secret_key": os.environ["AWEN_S3_SECRET_KEY"].strip(),
    }
    prefix = (os.environ.get("AWEN_BACKUP_PREFIX") or "backups/postgres").strip().strip("/")
    keep_days = int(os.environ.get("AWEN_BACKUP_KEEP_DAYS") or "30")
    min_keep = 3

    now = datetime.datetime.now(datetime.timezone.utc)
    stamp = now.strftime("%Y%m%d-%H%M%SZ")
    object_key = f"{prefix}/awen-{stamp}.sql.gz"

    with tempfile.NamedTemporaryFile(prefix="awen-dump-", suffix=".sql.gz", delete=True) as tmp:
        dump = subprocess.Popen(
            ["pg_dump", "--no-owner", "--no-acl", "--clean", "--if-exists", db_url],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        assert dump.stdout is not None and dump.stderr is not None
        with gzip.GzipFile(fileobj=tmp, mode="wb", compresslevel=9) as gz:
            while True:
                chunk = dump.stdout.read(65536)
                if not chunk:
                    break
                gz.write(chunk)
        stderr_out = dump.stderr.read().decode("utf-8", errors="replace").strip()
        rc = dump.wait()
        if rc != 0:
            raise RuntimeError(f"pg_dump failed (rc={rc}): {stderr_out}")

        tmp.flush()
        tmp.seek(0)
        blob = tmp.read()

    sha256_short = hashlib.sha256(blob).hexdigest()[:12]
    status, _ = _s3_request(
        "PUT",
        cfg,
        f"/{cfg['bucket']}/{object_key}",
        data=blob,
        content_type="application/gzip",
    )
    if status not in (200, 201, 204):
        raise RuntimeError(f"R2 upload failed with HTTP {status}")

    print(
        f"[awen-backup] uploaded s3://{cfg['bucket']}/{object_key} "
        f"({len(blob)} bytes, sha256={sha256_short})",
        flush=True,
    )

    # Prune backups older than keep_days, always retaining at least min_keep newest files.
    if keep_days > 0:
        list_status, xml_body = _s3_request(
            "GET",
            cfg,
            f"/{cfg['bucket']}",
            query_params=[("list-type", "2"), ("prefix", f"{prefix}/awen-")],
        )
        if list_status == 200 and xml_body:
            root = ET.fromstring(xml_body)
            objects: list[tuple[datetime.datetime, str]] = []
            for elem in root.iter():
                if elem.tag.endswith("Contents"):
                    key_el = next((c for c in elem if c.tag.endswith("Key")), None)
                    mod_el = next((c for c in elem if c.tag.endswith("LastModified")), None)
                    if key_el is not None and key_el.text and mod_el is not None and mod_el.text:
                        ts = _parse_iso_ts(mod_el.text)
                        if ts is not None:
                            objects.append((ts, key_el.text))
            objects.sort(key=lambda item: item[0], reverse=True)
            cutoff = now - datetime.timedelta(days=keep_days)
            pruned = 0
            for idx, (ts, key) in enumerate(objects):
                if idx < min_keep:
                    continue
                if ts < cutoff:
                    del_status, _ = _s3_request("DELETE", cfg, f"/{cfg['bucket']}/{key}")
                    if del_status in (200, 204):
                        pruned += 1
            print(
                f"[awen-backup] retention check: {len(objects)} total, {pruned} pruned (keep_days={keep_days})",
                flush=True,
            )


def main() -> int:
    signal.signal(signal.SIGTERM, _handle_signal)
    signal.signal(signal.SIGINT, _handle_signal)

    once = "--once" in sys.argv[1:]
    if once:
        run_backup_once()
        return 0

    interval = max(300, int(os.environ.get("AWEN_BACKUP_INTERVAL_SECS") or "86400"))
    run_on_start = (os.environ.get("AWEN_BACKUP_ON_START") or "true").strip().lower() in ("1", "true", "yes")
    print(
        f"[awen-backup] daemon started (interval={interval}s, on_start={run_on_start})",
        flush=True,
    )

    if run_on_start:
        try:
            run_backup_once()
        except Exception as exc:
            print(f"[awen-backup] ERROR: {exc}", file=sys.stderr, flush=True)

    while not STOP:
        for _ in range(interval):
            if STOP:
                break
            time.sleep(1)
        if STOP:
            break
        try:
            run_backup_once()
        except Exception as exc:
            print(f"[awen-backup] ERROR: {exc}", file=sys.stderr, flush=True)

    print("[awen-backup] shutting down cleanly", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
