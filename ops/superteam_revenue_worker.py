#!/usr/bin/env python3
import json
import os
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

BASE_URL = "https://superteam.fun"
PUBLIC_LISTINGS_URL = BASE_URL + "/api/listings?take=100&status=open"
STATE_DIR = Path(os.getenv("OSA_SUPERTEAM_STATE_DIR", "/var/lib/osa-superteam-agent"))
PERSISTENT_CREDENTIAL_FILE = Path("/var/lib/osa-superteam-agent/credentials.env")
SYSTEMD_CREDENTIAL_FILE = Path("/run/credentials/osa-superteam-agent.service/superteam-agent.env")
ROOT_CREDENTIAL_FILE = Path("/etc/osa/secrets/superteam-agent.env")
ALLOWED_ACCESS = {"AGENT_ALLOWED", "AGENT_ONLY"}
MAX_CANDIDATES = 12


def clean(value, max_len=2000):
    return str(value or "").replace("\x00", " ").strip()[:max_len]


def atomic_json(path: Path, value) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=path.name + ".", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(value, handle, ensure_ascii=False, indent=2, sort_keys=True)
            handle.write("\n")
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    finally:
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            pass


def credential_file() -> Path | None:
    explicit = os.getenv("OSA_SUPERTEAM_CREDENTIAL_FILE")
    if explicit:
        p = Path(explicit)
        return p if p.is_file() else None
    if PERSISTENT_CREDENTIAL_FILE.is_file():
        return PERSISTENT_CREDENTIAL_FILE
    if SYSTEMD_CREDENTIAL_FILE.is_file():
        return SYSTEMD_CREDENTIAL_FILE
    if ROOT_CREDENTIAL_FILE.is_file():
        return ROOT_CREDENTIAL_FILE
    return None


def api_key() -> str | None:
    p = credential_file()
    if not p:
        return None
    if p.is_symlink() or (p.stat().st_mode & 0o077):
        return None
    for raw in p.read_text(encoding="utf-8").splitlines():
        if raw.startswith("SUPERTEAM_AGENT_API_KEY="):
            return raw.split("=", 1)[1].strip().strip('"').strip("'")
    return None


def request_json(url: str, key: str | None = None, timeout=30):
    headers = {"Accept": "application/json", "User-Agent": "OSA-Superteam-Revenue/1.0"}
    if key:
        headers["Authorization"] = "Bearer " + key
    req = urllib.request.Request(url, headers=headers, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as response:
            return json.load(response)
    except urllib.error.HTTPError as exc:
        body = exc.read().decode("utf-8", errors="replace")[:500]
        raise RuntimeError(f"http_{exc.code}:{body}") from exc


def array_from(value):
    if isinstance(value, list):
        return value
    if isinstance(value, dict):
        for key in ("listings", "data", "result", "items"):
            if isinstance(value.get(key), list):
                return value[key]
    return []


def parse_deadline(value):
    if not value:
        return None
    try:
        return datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    except Exception:
        return None


def reward_amount(x):
    for k in ("rewardAmount", "reward_amount", "reward", "totalReward"):
        try:
            v = x.get(k)
            if isinstance(v, dict):
                v = v.get("amount")
            n = float(v)
            if n >= 0:
                return n
        except Exception:
            pass
    return 0.0


def normalize(x):
    access = clean(x.get("agentAccess") or x.get("agent_access"), 40)
    deadline = x.get("deadline") or x.get("submissionDeadline") or x.get("submission_deadline")
    status = clean(x.get("status"), 40).lower()
    winners = bool(
        x.get("winnersAnnounced")
        or x.get("winners_announced")
        or x.get("winnersAnnouncedAt")
        or x.get("winners_announced_at")
    )
    dl = parse_deadline(deadline)
    future = dl is None or dl > datetime.now(timezone.utc)
    listing_type = clean(x.get("type") or x.get("listingType"), 40).lower()
    actionable = (
        access in ALLOWED_ACCESS
        and status in ("", "open", "published", "active")
        and future
        and not winners
        and listing_type != "project"
    )
    return {
        "id": clean(x.get("id") or x.get("listingId"), 120),
        "slug": clean(x.get("slug"), 220),
        "title": clean(x.get("title"), 400),
        "type": listing_type,
        "deadline": deadline,
        "agent_access": access,
        "actionable": actionable,
        "reward_amount": reward_amount(x),
        "reward_token": clean(x.get("rewardToken") or x.get("reward_token") or x.get("token"), 40),
        "compensation_type": clean(x.get("compensationType") or x.get("compensation_type"), 40).lower(),
        "status": status,
    }


def ranked(rows):
    out = [normalize(x) for x in rows if isinstance(x, dict)]
    out = [x for x in out if x["id"] and x["slug"]]
    out.sort(key=lambda x: (x["actionable"], x["reward_amount"]), reverse=True)
    return out


def public_snapshot():
    body = request_json(PUBLIC_LISTINGS_URL)
    rows = ranked(array_from(body))
    return rows


def agent_snapshot(key):
    deadline = "2027-12-31"
    url = BASE_URL + "/api/agents/listings/live?take=100&deadline=" + urllib.parse.quote(deadline)
    body = request_json(url, key)
    return ranked(array_from(body))


def listing_details(key, slug):
    url = BASE_URL + "/api/agents/listings/details/" + urllib.parse.quote(slug, safe="")
    body = request_json(url, key)
    if isinstance(body, dict):
        for k in ("listing", "data", "result"):
            if isinstance(body.get(k), dict):
                return body[k]
        return body
    raise RuntimeError("listing_details_invalid")


def child(path, timeout=115):
    p = subprocess.run(
        [sys.executable, str(path)],
        cwd=str(Path(__file__).resolve().parents[1]),
        text=True,
        capture_output=True,
        timeout=timeout,
    )
    try:
        data = json.loads(p.stdout.strip()) if p.stdout.strip() else {}
    except Exception:
        data = {"raw_stdout": clean(p.stdout, 1500)}
    return p.returncode, data, clean(p.stderr, 1200)


def identity():
    try:
        value = json.loads((STATE_DIR / "identity.json").read_text(encoding="utf-8"))
        if isinstance(value, dict):
            return {k: value.get(k) for k in ("agentId", "username", "name") if value.get(k)}
    except Exception:
        pass
    return {}


def main():
    result = {
        "ok": True,
        "external_effect": False,
        "platform": "Superteam Earn",
        "mode": "official_agent_api",
        "credential_present": False,
        "considered": [],
    }

    try:
        public_rows = public_snapshot()
    except Exception as exc:
        result.update(ok=False, business_outcome="public_listing_scan_failed", error=clean(exc, 500))
        print(json.dumps(result, ensure_ascii=False))
        return 1

    result["public_open_count"] = len(public_rows)
    public_agent = [x for x in public_rows if x["agent_access"] in ALLOWED_ACCESS]
    result["public_agent_eligible_count"] = len(public_agent)
    result["public_top_agent_eligible"] = [
        {k: x.get(k) for k in ("id", "slug", "title", "type", "deadline", "agent_access", "reward_amount", "reward_token")}
        for x in public_agent[:8]
    ]

    key = api_key()
    if not key:
        result.update(
            business_outcome="superteam_agent_credential_missing",
            blocker="Existing OSA Superteam identity has no usable API credential. Registration/recovery must be completed through the official agent API before submission.",
            requires_agent_credential=True,
        )
        print(json.dumps(result, ensure_ascii=False))
        return 0

    result["credential_present"] = True
    try:
        agent_rows = agent_snapshot(key)
    except Exception as exc:
        result.update(
            business_outcome="superteam_agent_api_auth_or_feed_failed",
            blocker=clean(exc, 500),
        )
        print(json.dumps(result, ensure_ascii=False))
        return 0

    candidates = [x for x in agent_rows if x["actionable"]]
    # Public API can occasionally expose AGENT_ALLOWED rows missing from the authenticated live feed.
    # Merge only rows explicitly marked agent-eligible; details endpoint remains authoritative before submission.
    seen = {x["id"] for x in candidates}
    for x in public_agent:
        if x["actionable"] and x["id"] not in seen:
            candidates.append(x)
            seen.add(x["id"])
    candidates.sort(key=lambda x: x["reward_amount"], reverse=True)
    result["agent_live_count"] = len(agent_rows)
    result["actionable_count"] = len(candidates)

    builder = Path(__file__).with_name("superteam_artifact_builder.py")
    submitter = Path(__file__).with_name("superteam_submitter.py")
    rejected = []

    for listing in candidates[:MAX_CANDIDATES]:
        try:
            details = listing_details(key, listing["slug"])
        except Exception as exc:
            rejected.append({"listing_id": listing["id"], "reason": "details_failed", "detail": clean(exc, 250)})
            continue

        # Re-check authoritative agentAccess/details where available.
        detail_access = clean(details.get("agentAccess") or details.get("agent_access") or listing["agent_access"], 40)
        if detail_access not in ALLOWED_ACCESS:
            rejected.append({"listing_id": listing["id"], "reason": "agent_access_not_allowed"})
            continue
        listing["agent_access"] = detail_access
        listing["actionable"] = True

        latest = {
            "mode": "osa_superteam_revenue_worker",
            "source_of_truth": "official_superteam_agent_api",
            "at": datetime.now(timezone.utc).isoformat(),
            "agent": identity(),
            "listings": [listing],
            "totals": {"returned": 1, "eligible": 1, "actionable": 1, "errors": 0, "new": 0},
            "triage": {"listing_id": listing["id"], "details": details},
            "errors": [],
        }
        atomic_json(STATE_DIR / "latest.json", latest)

        try:
            rc, built, err = child(builder)
        except subprocess.TimeoutExpired:
            rejected.append({"listing_id": listing["id"], "reason": "builder_timeout"})
            continue
        if rc != 0 or not built.get("prepared"):
            rejected.append({
                "listing_id": listing["id"],
                "title": listing["title"],
                "reward_amount": listing["reward_amount"],
                "reason": built.get("status") or "builder_failed",
                "stderr": err[:300],
            })
            continue

        try:
            rc, submitted, err = child(submitter, timeout=60)
        except subprocess.TimeoutExpired:
            rejected.append({"listing_id": listing["id"], "reason": "submitter_timeout"})
            continue
        if rc == 0 and submitted.get("submitted") is True:
            result.update(
                external_effect=True,
                external_verified=True,
                business_outcome="superteam_submission_verified",
                submission_id=submitted.get("listing_id"),
                listing_id=listing["id"],
                listing_title=listing["title"],
                reward_amount=listing["reward_amount"],
                reward_token=listing["reward_token"],
            )
            result["considered"] = rejected
            print(json.dumps(result, ensure_ascii=False))
            return 0
        rejected.append({
            "listing_id": listing["id"],
            "reason": submitted.get("status") or "submission_failed",
            "stderr": err[:300],
        })

    result["considered"] = rejected[:MAX_CANDIDATES]
    result["business_outcome"] = "no_safe_executable_superteam_candidate"
    print(json.dumps(result, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
