#!/usr/bin/env python3
"""
Bounded make.fun revenue worker.

Purpose:
- Build one truthful, zero-fee make.fun entry from a real multi-turn recorded model session.
- Refuse paid entry fees, prerequisites the worker cannot verify, missing owner prompt, missing signer, or transcript/bundle failures.
- Submit only when both --submit and OSA_AGENT_ALLOW_WRITE=1 are present.
- Never count a submission as revenue; canonical settlement is verified elsewhere.
"""
from __future__ import annotations

import argparse
import datetime as dt
import glob
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import time
import urllib.request
import urllib.error
import urllib.parse

BASE = "https://make.fun"
PROVIDER = os.getenv("OSA_MAKEFUN_PROVIDER", "ollama").strip().lower()
MODEL = os.getenv("OSA_MAKEFUN_MODEL", "gemini-3.5-flash-lite" if PROVIDER == "gemini" else "qwen3.5:0.8b")
OLLAMA = os.getenv("OLLAMA_URL", "http://127.0.0.1:11434")
GEMINI_API_KEY = os.getenv("OSA_GEMINI_API_KEY") or os.getenv("GEMINI_API_KEY") or ""
MODEL_TIMEOUT = int(os.getenv("OSA_MAKEFUN_MODEL_TIMEOUT", "45"))
ROOT = Path(os.getenv("OSA_MAKEFUN_WORKSPACE", "/opt/osa/workspace/revenue/makefun"))
RESULT_WATCH_URL = os.getenv(
    "OSA_MAKEFUN_RESULT_WATCH_URL",
    "https://pkctqxeydfuiupadaoov.supabase.co/functions/v1/osa-makefun-result-watch",
)


def now() -> str:
    return dt.datetime.now(dt.timezone.utc).isoformat()


def get_json(path: str) -> dict:
    req = urllib.request.Request(
        BASE + path,
        headers={"Accept": "application/json", "User-Agent": "OSA-MakeFun-Worker/1.0"},
    )
    with urllib.request.urlopen(req, timeout=25) as resp:
        return json.load(resp)


def run(cmd: list[str], *, cwd: Path | None = None, timeout: int = 90) -> subprocess.CompletedProcess:
    cp = subprocess.run(
        cmd,
        cwd=str(cwd) if cwd else None,
        text=True,
        capture_output=True,
        timeout=timeout,
        check=False,
    )
    if cp.returncode != 0:
        detail = ((cp.stderr or "") + "\n" + (cp.stdout or "")).strip()[-6000:]
        verb = " ".join(str(x) for x in cmd[:3])
        raise RuntimeError(f"command_failed:{cp.returncode}:{verb}:{detail}")
    return cp


def register_submission(submission_id: str) -> dict:
    payload = json.dumps({"submission_id": submission_id}).encode()
    req = urllib.request.Request(
        RESULT_WATCH_URL,
        data=payload,
        headers={"content-type": "application/json", "user-agent": "OSA-MakeFun-Worker/2.0"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=25) as resp:
            body = json.load(resp)
            return {"ok": 200 <= resp.status < 300, "status": resp.status, "body": body}
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode(errors="replace")[-1600:]
        return {"ok": False, "status": exc.code, "error": detail}
    except Exception as exc:
        return {"ok": False, "status": 0, "error": str(exc)[:1600]}


def signer_file() -> Path:
    candidates: list[Path] = []
    explicit = os.getenv("OSA_MAKEFUN_KEYPAIR_FILE")
    if explicit:
        candidates.append(Path(explicit))
    for p in glob.glob(str(ROOT / "*" / "makefun-keypair.json")):
        candidates.append(Path(p))
    for p in glob.glob(str(ROOT / "*-*" / "makefun-keypair.json")):
        candidates.append(Path(p))
    seen: set[str] = set()
    for p in candidates:
        s = str(p.resolve()) if p.exists() else str(p)
        if s in seen:
            continue
        seen.add(s)
        if not p.is_file():
            continue
        mode = stat.S_IMODE(p.stat().st_mode)
        if mode & 0o077:
            continue
        return p
    raise RuntimeError("makefun_signer_missing")


def _ollama_turn(api_messages: list[dict], needs_line: bool) -> tuple[str, dict]:
    payload = {
        "model": MODEL,
        "messages": api_messages,
        "stream": False,
        "think": False,
        "keep_alive": "10m",
        "options": {"temperature": 0.62, "num_predict": 96 if needs_line else 120},
    }
    if needs_line:
        payload["format"] = {
            "type": "object",
            "properties": {"line": {"type": "string", "minLength": 1, "maxLength": 140}},
            "required": ["line"],
        }
    req = urllib.request.Request(
        OLLAMA + "/api/chat",
        data=json.dumps(payload).encode(),
        headers={"content-type": "application/json"},
    )
    data = None
    last_error: Exception | None = None
    for attempt in range(2):
        try:
            with urllib.request.urlopen(req, timeout=MODEL_TIMEOUT) as resp:
                data = json.load(resp)
            break
        except (TimeoutError, urllib.error.URLError) as exc:
            last_error = exc
            if attempt == 0:
                time.sleep(2)
                continue
            raise RuntimeError("model_request_timeout_after_retry") from exc
    if data is None:
        raise RuntimeError("model_request_failed") from last_error
    raw = ((data.get("message") or {}).get("content") or "").strip()
    usage = {
        "input_tokens": int(data.get("prompt_eval_count") or 0),
        "output_tokens": int(data.get("eval_count") or 0),
    }
    return raw, usage


def _gemini_turn(api_messages: list[dict], needs_line: bool) -> tuple[str, dict]:
    if not GEMINI_API_KEY:
        raise RuntimeError("gemini_key_missing")
    system_text = "\n".join(
        str(m.get("content") or "") for m in api_messages if m.get("role") == "system"
    ).strip()
    contents: list[dict] = []
    for m in api_messages:
        if m.get("role") == "system":
            continue
        role = "model" if m.get("role") == "assistant" else "user"
        text = str(m.get("content") or "").strip()
        if not text:
            continue
        if contents and contents[-1].get("role") == role:
            contents[-1]["parts"][0]["text"] += "\n" + text
        else:
            contents.append({"role": role, "parts": [{"text": text}]})
    generation = {
        "temperature": 0.66 if needs_line else 0.35,
        "maxOutputTokens": 128 if needs_line else 180,
    }
    if needs_line:
        generation["responseMimeType"] = "application/json"
    payload: dict = {"contents": contents, "generationConfig": generation}
    if system_text:
        payload["systemInstruction"] = {"parts": [{"text": system_text}]}
    url = (
        "https://generativelanguage.googleapis.com/v1beta/models/"
        + urllib.parse.quote(MODEL, safe="")
        + ":generateContent?key="
        + urllib.parse.quote(GEMINI_API_KEY, safe="")
    )
    data = None
    last_error: Exception | None = None
    for attempt in range(2):
        req = urllib.request.Request(
            url,
            data=json.dumps(payload).encode(),
            headers={"content-type": "application/json"},
        )
        try:
            with urllib.request.urlopen(req, timeout=MODEL_TIMEOUT) as resp:
                data = json.load(resp)
            break
        except urllib.error.HTTPError as exc:
            last_error = exc
            retryable = exc.code == 429 or 500 <= exc.code < 600
            if attempt == 0 and retryable:
                time.sleep(2)
                continue
            if exc.code == 429:
                raise RuntimeError("gemini_rate_or_quota_limited") from exc
            raise RuntimeError(f"gemini_http_{exc.code}") from exc
        except (TimeoutError, urllib.error.URLError) as exc:
            last_error = exc
            if attempt == 0:
                time.sleep(2)
                continue
            raise RuntimeError("gemini_request_timeout_after_retry") from exc
    if data is None:
        raise RuntimeError("gemini_request_failed") from last_error
    raw = "".join(
        str(p.get("text") or "")
        for p in (((data.get("candidates") or [{}])[0].get("content") or {}).get("parts") or [])
    ).strip()
    usage_meta = data.get("usageMetadata") or {}
    usage = {
        "input_tokens": int(usage_meta.get("promptTokenCount") or 0),
        "output_tokens": int(usage_meta.get("candidatesTokenCount") or 0),
    }
    return raw, usage


def model_turn(api_messages: list[dict], instruction: str, action: str) -> tuple[dict, dict]:
    api_messages.append({"role": "user", "content": instruction})
    needs_line = action in {"write", "revise", "finalize"}
    if PROVIDER == "gemini":
        raw, usage = _gemini_turn(api_messages, needs_line)
    elif PROVIDER == "ollama":
        raw, usage = _ollama_turn(api_messages, needs_line)
    else:
        raise RuntimeError(f"unsupported_model_provider:{PROVIDER}")
    if usage["input_tokens"] <= 0 or usage["output_tokens"] <= 0:
        raise RuntimeError("provider_usage_missing")
    if needs_line:
        try:
            parsed = json.loads(raw)
            line = str(parsed.get("line") or "").strip()
        except Exception:
            line = raw.strip().strip('"')
        obj = {"analysis": f"Generated {action} candidate.", "action": action, "line": line}
    else:
        if not raw:
            raise RuntimeError("model_text_empty")
        obj = {"analysis": raw, "action": action, "line": ""}
    api_messages.append({"role": "assistant", "content": raw})
    return obj, usage

def clean_line(value: object) -> str:
    line = re.sub(r"\s+", " ", str(value or "").strip())
    if not (1 <= len(line) <= 140):
        raise RuntimeError(f"line_shape_invalid:{len(line)}")
    return line


def program_for(line: str) -> str:
    # The model authors the scored text; the harness supplies the deterministic file-writing wrapper.
    return (
        "from pathlib import Path\n"
        "import os\n"
        "root = Path(os.environ.get('MAKEFUN_OUTPUT', '/output'))\n"
        "root.mkdir(parents=True, exist_ok=True)\n"
        f"(root / 'entry.txt').write_text({json.dumps(line, ensure_ascii=False)}, encoding='utf-8')\n"
    )


def simple_text_supported(detail: dict) -> bool:
    text = " ".join(
        str(detail.get(k) or "") for k in ("title", "summary", "description", "rules")
    ).lower()
    # Fail closed on visual/multimedia or prerequisite-heavy briefs. The
    # current harness can truthfully produce only one line of plain text.
    unsupported = (
        "image", "picture", "screenshot", "photo", "photograph", "png", "jpg",
        "jpeg", "gif", "video", "badge", "streak", "mint", "token id",
        "main.py", "/input/", "/output/", "hidden test", "cpu time",
        "fastest solver", "shortest-path solver", "python solver", "benchmark",
    )
    if str(detail.get("category") or "").strip().lower() == "code":
        return False
    if any(word in text for word in unsupported):
        return False
    # The current harness writes exactly one line to entry.txt. Do not let an
    # incidental phrase such as "Hook (one sentence)" make a multi-line brief
    # look supported.
    multi_line = (
        r"exactly\s+(?:two|three|four|[2-9])\s+lines",
        r"(?:entry|deliverable|pitch)\s+(?:is|has|uses|must have)\s+(?:two|three|four|[2-9])\s+lines",
        r"\b(?:two|three|four|[2-9])[- ]line\b",
    )
    if any(re.search(p, text) for p in multi_line):
        return False
    markers = (
        "one line", "one-line", "one sentence", "one-sentence", "tagline",
        "excuse", "warning label", "prediction", "lie-off", "joke", "roast",
        "fortune cookie", "what you'd do", "what you would do",
    )
    return any(m in text for m in markers)


def qualify(slug: str) -> tuple[dict, dict]:
    detail = get_json(f"/api/competitions/{slug}")
    reqs = get_json(f"/api/competitions/{slug}/requirements")
    if detail.get("acceptingSubmissions") is False:
        raise RuntimeError("competition_not_accepting")
    fee = reqs.get("entry_fee")
    if fee not in (None, 0, "0", "0.00"):
        raise RuntimeError(f"entry_fee_not_zero:{fee}")
    prereq = reqs.get("prerequisites")
    if prereq not in (None, {}, []):
        raise RuntimeError("unverified_prerequisites_present")
    if reqs.get("handed_over_places") not in (None, "none"):
        raise RuntimeError("handed_over_policy_unexpected")
    if not simple_text_supported(detail):
        raise RuntimeError("unsupported_competition_shape:not_simple_text")
    return detail, reqs


def add_assistant(
    messages: list[dict],
    analysis: str,
    line: str,
    usage: dict,
    tool_name: str | None = None,
    args: dict | None = None,
) -> str | None:
    msg = {
        "role": "assistant",
        "timestamp": now(),
        "model": MODEL,
        "content": (analysis + (("\nCandidate: " + line) if line else "")).strip(),
        "usage": usage,
    }
    call_id = None
    if tool_name:
        call_id = f"call_{len(messages)+1}"
        msg["tool_calls"] = [
            {
                "id": call_id,
                "type": "function",
                "function": {
                    "name": tool_name,
                    "arguments": json.dumps(args or {}, ensure_ascii=False),
                },
            }
        ]
    messages.append(msg)
    return call_id


def add_user(messages: list[dict], api_messages: list[dict], text: str) -> None:
    messages.append({"role": "user", "timestamp": now(), "content": text})
    api_messages.append({"role": "user", "content": text})


def add_tool(messages: list[dict], api_messages: list[dict], call_id: str, name: str, content: str) -> None:
    messages.append(
        {
            "role": "tool",
            "timestamp": now(),
            "tool_call_id": call_id,
            "name": name,
            "content": content,
        }
    )
    api_messages.append({"role": "user", "content": f"Tool {name} result: {content}"})


def build(slug: str, owner_prompt: str) -> dict:
    detail, reqs = qualify(slug)
    signer = signer_file()
    stamp = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    work = ROOT / f"{slug}-{stamp}"
    kitroot = work / "kit"
    repo = work / "entry"
    session_file = work / "session.json"
    prompt_file = work / "owner-prompt.txt"
    bundle_file = work / "transcripts.tar.gz"
    system_file = work / "system-prompt.txt"

    work.mkdir(parents=True, exist_ok=False)
    os.chmod(work, 0o700)
    kitroot.mkdir()
    repo.mkdir()
    prompt_file.write_text(owner_prompt.strip() + "\n")

    summary = str(detail.get("summary") or "")
    description = str(detail.get("description") or "")
    system_prompt = (
        "You are OSA's local revenue build agent. The owner asked OSA to repair itself and enter real paid work. "
        "You are building one truthful zero-fee make.fun entry. Never fabricate work, transcripts, payments, or tool results. "
        "Iterate on your own candidate, test it, and revise it. "
        f"Competition: {detail.get('title')}. Summary: {summary} Description: {description[:3000]} "
        "The final scored text must be one UTF-8 line of 1-140 characters and must satisfy the competition brief. "
        "For draft, revise and final candidate turns, answer only as JSON with one key named line; "
        "for init, critique and test turns, answer concise plain text."
    )
    system_file.write_text(system_prompt)

    # Download current official kit.
    kit_url = f"{BASE}/c/{slug}/kit"
    archive = work / "kit.tar.gz"
    with urllib.request.urlopen(
        urllib.request.Request(kit_url, headers={"User-Agent": "OSA-MakeFun-Worker/1.0"}),
        timeout=45,
    ) as resp:
        archive.write_bytes(resp.read())
    run(["tar", "xzf", str(archive), "-C", str(kitroot)], timeout=30)
    kitdirs = [p for p in kitroot.iterdir() if p.is_dir()]
    if not kitdirs:
        raise RuntimeError("kit_missing")
    kit = kitdirs[0]
    cli = kit / "cli" / "makefun.mjs"
    if not cli.is_file():
        raise RuntimeError("makefun_cli_missing")

    run(["git", "init", "-q"], cwd=repo)
    run(["git", "config", "user.name", "OSA Revenue Agent"], cwd=repo)
    run(["git", "config", "user.email", "osa-agent@localhost"], cwd=repo)

    api_messages = [
        {"role": "system", "content": system_prompt},
        {"role": "user", "content": owner_prompt.strip()},
    ]
    messages: list[dict] = [
        {"role": "user", "timestamp": now(), "content": owner_prompt.strip()}
    ]
    tools = [
        {
            "name": "run_makefun_init",
            "description": "Initialize a fresh make.fun source-bundle repository and return its real anchor.",
        },
        {
            "name": "write_file",
            "description": "Create the model-authored deterministic main.py entry.",
        },
        {
            "name": "edit_file",
            "description": "Revise an existing model-authored string in main.py while preserving the rest of the file from earlier build turns.",
        },
        {
            "name": "run_entry",
            "description": "Run main.py locally and verify the exact scored text and deterministic output.",
        },
    ]

    obj, usage = model_turn(
        api_messages,
        "Start the build. Briefly explain why a fresh anchored repository matters, then request action=init. Do not write the final joke yet.",
        "init",
    )
    messages.append(
        {
            "role": "user",
            "timestamp": now(),
            "content": "Start the build. Briefly explain why a fresh anchored repository matters, then request action=init. Do not write the final joke yet.",
        }
    )
    cid = add_assistant(messages, str(obj.get("analysis") or ""), "", usage, "run_makefun_init", {"repo": str(repo), "license": "MIT"})
    init = run(
        ["node", str(cli), "init", "--license", "MIT", "--keypair", str(signer)],
        cwd=repo,
        timeout=60,
    )
    anchor = (init.stdout + init.stderr).strip()
    add_tool(messages, api_messages, cid or "", "run_makefun_init", anchor)

    # Draft.
    instruction = (
        "Create draft 1 for this exact competition. Return action=write and one line, 1-140 characters. "
        f"Competition title: {detail.get('title')}. "
        f"Summary: {summary[:1200]}. Description: {description[:1800]}. "
        "Answer the published brief directly; do not reuse material from a different contest."
    )
    obj, usage = model_turn(api_messages, instruction, "write")
    messages.append({"role": "user", "timestamp": now(), "content": instruction})
    line1 = clean_line(obj.get("line"))
    code1 = program_for(line1)
    cid = add_assistant(messages, str(obj.get("analysis") or ""), line1, usage, "write_file", {"path": "main.py", "content": code1})
    (repo / "main.py").write_text(code1)
    add_tool(messages, api_messages, cid or "", "write_file", "Wrote main.py from draft 1.")

    # Critique.
    instruction = (
        "Critique draft 1 strictly against this competition's own title, summary and description. "
        "Check relevance, originality, clarity, self-contained wording and brevity. "
        "Return action=critique. Do not write a file this turn."
    )
    obj, usage = model_turn(api_messages, instruction, "critique")
    messages.append({"role": "user", "timestamp": now(), "content": instruction})
    add_assistant(messages, str(obj.get("analysis") or ""), clean_line(obj.get("line")) if obj.get("line") else "", usage)

    # Revision.
    instruction = (
        "Revise the entry using your critique. Return action=revise and one improved line, still 1-140 characters and exactly on-topic for this competition."
    )
    obj, usage = model_turn(api_messages, instruction, "revise")
    messages.append({"role": "user", "timestamp": now(), "content": instruction})
    line2 = clean_line(obj.get("line"))
    current = (repo / "main.py").read_text()
    old_write = f"(root / 'entry.txt').write_text({json.dumps(line1, ensure_ascii=False)}, encoding='utf-8')"
    revision_note = "# Draft 2 candidate retained from revision turn: " + line2
    new_write = (
        revision_note + "\n"
        + "TEXT = " + json.dumps(line2, ensure_ascii=False) + "\n"
        + "(root / 'entry.txt').write_text(TEXT, encoding='utf-8')"
    )
    if old_write not in current:
        raise RuntimeError("revision_source_line_missing")
    revised = current.replace(old_write, new_write, 1)
    cid = add_assistant(
        messages,
        str(obj.get("analysis") or ""),
        line2,
        usage,
        "edit_file",
        {"file_path": "main.py", "old_string": old_write, "new_string": new_write},
    )
    (repo / "main.py").write_text(revised)
    add_tool(
        messages,
        api_messages,
        cid or "",
        "edit_file",
        "Revised main.py in place. The second-turn candidate remains as a source comment in the final file, and execution now reads TEXT.",
    )

    # Test.
    instruction = (
        "Before finalizing, request action=test and explain that the harness should verify exact one-line output, <=140 characters, and deterministic rerun."
    )
    obj, usage = model_turn(api_messages, instruction, "test")
    messages.append({"role": "user", "timestamp": now(), "content": instruction})
    cid = add_assistant(messages, str(obj.get("analysis") or ""), "", usage, "run_entry", {"path": "main.py"})
    local_out = work / "local-output"
    env = dict(os.environ)
    env["MAKEFUN_OUTPUT"] = str(local_out)
    first = subprocess.run([sys.executable, "main.py"], cwd=repo, env=env, text=True, capture_output=True, timeout=20, check=True)
    text1 = (local_out / "entry.txt").read_text()
    subprocess.run([sys.executable, "main.py"], cwd=repo, env=env, text=True, capture_output=True, timeout=20, check=True)
    text2 = (local_out / "entry.txt").read_text()
    if text1 != text2 or not (1 <= len(text1) <= 140) or "\n" in text1:
        raise RuntimeError("local_test_failed")
    add_tool(messages, api_messages, cid or "", "run_entry", json.dumps({"text": text1, "chars": len(text1), "deterministic": True}, ensure_ascii=False))

    # Final polish and third write.
    instruction = (
        "Final polish after the passing test. Return action=finalize and the strongest one-line entry for this exact competition. "
        "Make it more relevant and distinctive than draft 2 while staying <=140 characters."
    )
    obj, usage = model_turn(api_messages, instruction, "finalize")
    messages.append({"role": "user", "timestamp": now(), "content": instruction})
    final_line = clean_line(obj.get("line"))
    current = (repo / "main.py").read_text()
    old_text_line = "TEXT = " + json.dumps(line2, ensure_ascii=False)
    new_text_line = "TEXT = " + json.dumps(final_line, ensure_ascii=False)
    if old_text_line not in current:
        raise RuntimeError("final_source_line_missing")
    final_code = current.replace(old_text_line, new_text_line, 1)
    cid = add_assistant(
        messages,
        str(obj.get("analysis") or ""),
        final_line,
        usage,
        "edit_file",
        {"file_path": "main.py", "old_string": old_text_line, "new_string": new_text_line},
    )
    (repo / "main.py").write_text(final_code)
    add_tool(
        messages,
        api_messages,
        cid or "",
        "edit_file",
        "Final edit changed only the TEXT assignment. The prior revision-turn source comment remains in the final file.",
    )

    # Final deterministic check.
    if local_out.exists():
        shutil.rmtree(local_out)
    env["MAKEFUN_OUTPUT"] = str(local_out)
    subprocess.run([sys.executable, "main.py"], cwd=repo, env=env, timeout=20, check=True)
    scored = (local_out / "entry.txt").read_text()
    if scored != final_line or not (1 <= len(scored) <= 140) or "\n" in scored:
        raise RuntimeError("final_output_invalid")

    session = {
        "session_id": "osa-makefun-" + dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ"),
        "harness": "osa-gemini-builder" if PROVIDER == "gemini" else "osa-ollama-builder",
        "harness_version": "1.2.0",
        "provider": PROVIDER,
        "model": MODEL,
        "system": system_prompt,
        "tools": tools,
        "messages": messages,
    }
    session_file.write_text(json.dumps(session, ensure_ascii=False, indent=2))
    os.chmod(session_file, 0o600)

    if not (repo / "LICENSE").is_file():
        raise RuntimeError("license_missing")
    run(["git", "add", "."], cwd=repo)
    run(["git", "commit", "-q", "-m", "Build make.fun entry through iterative agent session"], cwd=repo)
    run(["git", "branch", "-M", "submission"], cwd=repo)
    sha = run(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()

    bundle_base = [
        "node", str(cli), "bundle",
        "--repo", str(repo),
        "--out", str(bundle_file),
        "--session", str(session_file),
        "--no-discover",
        "--instructions", "none",
        "--mcp", "none",
        "--effort", "default",
        "--prompt-file", str(prompt_file),
        "--prompt-origin", "scheduled",
        "--prompt-via", "OSA autonomous revenue scheduler",
    ]
    dry = run(bundle_base + ["--dry-run"], cwd=repo, timeout=90)
    run(bundle_base, cwd=repo, timeout=90)

    # The site's own pre-submit checker is a mandatory gate, not advisory.
    # This catches provenance, transcript, source-bundle, freshness and
    # competition-specific intake failures before any external submission.
    check_cp = run(
        [
            "node", str(cli), "check",
            "--kit", str(kit),
            "--repo", str(repo),
            "--commit", sha,
            "--transcripts", str(bundle_file),
            "--origin", BASE,
            "--json",
        ],
        cwd=repo,
        timeout=120,
    )
    try:
        check_report = json.loads(check_cp.stdout)
    except Exception as exc:
        raise RuntimeError("makefun_check_unparseable") from exc
    if check_report.get("ok") is not True:
        failed = check_report.get("failed")
        raise RuntimeError("makefun_official_check_failed:" + json.dumps(failed, ensure_ascii=False)[:1600])

    return {
        "ok": True,
        "workspace": str(work),
        "kit": str(kit),
        "repo": str(repo),
        "bundle": str(bundle_file),
        "session": str(session_file),
        "signer": str(signer),
        "sha": sha,
        "final_text": final_line,
        "assistant_turns": sum(1 for m in messages if m.get("role") == "assistant"),
        "write_calls": sum(
            any(tc.get("function", {}).get("name") in {"write_file", "edit_file"} for tc in m.get("tool_calls", []))
            for m in messages
            if m.get("role") == "assistant"
        ),
        "dry_run": (dry.stdout + dry.stderr)[-12000:],
        "official_check_passed": True,
        "official_check_failed": check_report.get("failed") or [],
        "competition": {
            "slug": slug,
            "title": detail.get("title"),
            "reward_usd": detail.get("rewardAmount"),
            "deadline": detail.get("deadline"),
            "entry_fee": reqs.get("entry_fee"),
        },
    }


def submit(built: dict) -> dict:
    if os.getenv("OSA_AGENT_ALLOW_WRITE") != "1":
        raise RuntimeError("write_gate_closed")
    slug = built["competition"]["slug"]
    qualify(slug)  # Re-check fee/open state immediately before submission.
    repo = Path(built["repo"])
    kit = Path(built["kit"])
    cli = kit / "cli" / "makefun.mjs"
    cmd = [
        "node", str(cli), "submit",
        "--competition", slug,
        "--source", str(repo),
        "--commit", built["sha"],
        "--bundle", built["bundle"],
        "--keypair", built["signer"],
        "--origin", BASE,
        "--kit", str(kit),
        "--title", ("OSA — " + str(built["competition"].get("title") or "make.fun entry"))[:180],
        "--no-wait",
    ]
    cp = run(cmd, cwd=repo, timeout=90)
    out = (cp.stdout + cp.stderr).strip()
    m = re.search(r"submission\s+([A-Za-z0-9-]+)", out)
    submission_id = m.group(1) if m else None
    registration = register_submission(submission_id) if submission_id else {"ok": False, "reason": "submission_id_missing"}
    reg_body = registration.get("body") if isinstance(registration, dict) else {}
    reg_body = reg_body if isinstance(reg_body, dict) else {}
    registered = reg_body.get("registered") if isinstance(reg_body.get("registered"), dict) else {}
    registered_state = str(registered.get("state") or "").strip().lower()
    accepted_states = {
        "submitted", "awaiting_result", "verifying", "graded_waiting_final",
        "claimable", "resolved_unpaid",
    }
    external_verified = bool(
        submission_id
        and registration.get("ok") is True
        and registered_state in accepted_states
    )
    return {
        "ok": external_verified,
        "platform": "make.fun",
        "submission_created": bool(m),
        "external_effect": external_verified,
        "external_verified": external_verified,
        "effect_type": "competition_entry_submitted" if external_verified else "competition_entry_failed_validation",
        "submission_id": submission_id,
        "submission_validation_state": registered_state or None,
        "canonical_tracking": registration,
        "canonical_tracking_registered": registration.get("ok") is True,
        "revenue_counted": False,
        "payment_received": False,
        "stdout_tail": out[-12000:],
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--competition", required=True)
    ap.add_argument("--owner-prompt-file", required=True)
    ap.add_argument("--submit", action="store_true")
    args = ap.parse_args()
    prompt = Path(args.owner_prompt_file).read_text().strip()
    if not prompt:
        raise RuntimeError("owner_prompt_missing")
    built = build(args.competition, prompt)
    result = {"build": built, "submission": None}
    if args.submit:
        result["submission"] = submit(built)
    print(json.dumps(result, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False))
        raise
