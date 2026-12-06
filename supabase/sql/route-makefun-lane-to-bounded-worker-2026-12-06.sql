-- Route make.fun company tasks to the bounded makefun-worker.
-- Applied live on 2026-12-06 after root-cause investigation.
-- The current owner prompt and competition slug are carried in task evidence.
-- Psychiatry remains separate.

do $do$
declare d text;
begin
  select pg_get_functiondef('osa_company.dispatch_incidents(date,integer)'::regprocedure) into d;

  d := replace(d,
$old$      'contract_type',r.contract_type,
      'goal',left(trim(concat_ws(' | ',r.title,r.objective)),3000)$old$,
$new$      'contract_type',r.contract_type,
      'evidence',coalesce(r.evidence,'{}'::jsonb),
      'goal',left(trim(concat_ws(' | ',r.title,r.objective)),3000)$new$);

  d := replace(d,
'import base64, json, re, subprocess, sys, types',
'import base64, json, os, re, subprocess, sys, types');

  d := replace(d,
$old$    if item.get("requires_args"):
        if aid=="ai-helper":
            args=[goal]
        elif public_url:
            args=[public_url]
        else:
            results.append({"agent":aid,"ok":False,"skipped":"required argument unavailable"})
            continue
    agent_timeout=180 if contract=="external_effect" else 75$old$,
$new$    if item.get("requires_args"):
        if aid=="makefun-worker":
            ev=payload.get("evidence") or {}
            slug=str(ev.get("competition_slug") or "").strip()
            owner_prompt=str(ev.get("owner_prompt") or "").strip()
            if not slug or not owner_prompt:
                results.append({"agent":aid,"ok":False,"skipped":"makefun competition_slug or exact owner_prompt unavailable"})
                continue
            safe_task=re.sub(r"[^A-Za-z0-9_.-]+","-",str(payload.get("company_task_id") or "task"))[:80]
            prompt_path=f"/tmp/osa-makefun-owner-{safe_task}.txt"
            with open(prompt_path,"w",encoding="utf-8") as fh:
                fh.write(owner_prompt+"\n")
            os.chmod(prompt_path,0o600)
            args=["--competition",slug,"--owner-prompt-file",prompt_path,"--submit"]
        elif aid=="ai-helper":
            args=[goal]
        elif public_url:
            args=[public_url]
        else:
            results.append({"agent":aid,"ok":False,"skipped":"required argument unavailable"})
            continue
    agent_timeout=280 if aid=="makefun-worker" else (180 if contract=="external_effect" else 75)$new$);

  if position('makefun competition_slug or exact owner_prompt unavailable' in d)=0 then
    raise exception 'makefun dispatcher patch failed';
  end if;
  execute d;
end
$do$;
