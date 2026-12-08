-- Deterministic market affinity + least-loaded executor routing — 2026-12-08
-- Market-specific company tasks bypass the generic planner and run only their allow-listed worker.
-- External-effect tasks respect the VPS 300s timeout policy.

CREATE OR REPLACE FUNCTION osa_company.pick_fabric_executor()
 RETURNS uuid
 LANGUAGE sql
 SET search_path TO ''
AS $function$
  select a.id
  from public.osa_vps_agents a
  where a.status='online'
    and a.last_seen>now()-interval '5 minutes'
    and coalesce(a.metadata->>'role','') in ('controller','build')
    and coalesce((a.metadata->>'execution_quarantined')::boolean,false)=false
  order by
    (
      select count(*)
      from public.osa_vps_tasks q
      where q.agent_id=a.id and q.state in ('queued','running')
    ) asc,
    case
      when a.name='hostinger-osa-build' then 1
      when coalesce(a.metadata->>'role','')='controller' then 2
      when a.name='hostinger-osa-trading' then 3
      else 4
    end,
    a.last_seen desc
  limit 1
$function$;

CREATE OR REPLACE FUNCTION osa_company.dispatch_incidents(p_date date DEFAULT ((now() AT TIME ZONE 'Africa/Cairo'::text))::date, p_limit integer DEFAULT 3)
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  r record;
  exec_id uuid;
  payload jsonb;
  payload_b64 text;
  cmd text;
  vps_id uuid;
  dispatched integer := 0;
begin
  perform osa_company.reconcile_canonical_revenue_task(p_date);

  for r in
    select
      t.id as task_id,t.task_key,t.title,t.objective,t.blocked_reason,t.division_id,
      t.priority,t.state,t.evidence,
      osa_company.task_execution_contract(
        t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
      ) as contract_type,
      i.incident_key,i.severity,i.executor_vps_agent_id
    from osa_company.tasks t
    join osa_company.incidents i
      on i.source_type='company_task' and i.source_ref=t.id::text
    where t.plan_date=p_date
      and t.state in ('queued','in_progress','blocked')
      and t.priority>=90
      and i.status in ('open','in_progress')
      and osa_company.task_execution_contract(
        t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
      ) not in ('external_wait','canonical_verify','internal_control')
      and (
        coalesce(t.evidence->>'dispatch_vps_task_id','')=''
        or exists(
          select 1 from public.osa_vps_tasks v
          where v.id::text=t.evidence->>'dispatch_vps_task_id'
            and v.state in ('succeeded','failed','cancelled')
        )
      )
      and (
        t.evidence->>'dispatch_last_completed_at' is null
        or (t.evidence->>'dispatch_last_completed_at')::timestamptz <
          now() - case
            when coalesce((t.evidence->>'dispatch_failure_count')::int,0)>=3 then interval '6 hours'
            when coalesce((t.evidence->>'dispatch_failure_count')::int,0)=2 then interval '2 hours'
            when coalesce((t.evidence->>'dispatch_failure_count')::int,0)=1 then interval '1 hour'
            else interval '30 minutes'
          end
      )
    order by
      case i.severity when 'critical' then 1 when 'high' then 2 when 'medium' then 3 else 4 end,
      t.priority desc,t.updated_at asc
    limit greatest(1,least(p_limit,5))
  loop
    exec_id := osa_company.pick_fabric_executor();

    if exec_id is null or not exists(
      select 1 from public.osa_vps_agents a
      where a.id=exec_id and a.status='online' and a.last_seen>now()-interval '5 minutes'
        and coalesce(a.metadata->>'role','') in ('controller','build')
        and coalesce((a.metadata->>'execution_quarantined')::boolean,false)=false
    ) then
      select a.id into exec_id
      from public.osa_vps_agents a
      where a.status='online' and a.last_seen>now()-interval '5 minutes'
        and coalesce(a.metadata->>'role','') in ('controller','build')
        and coalesce((a.metadata->>'execution_quarantined')::boolean,false)=false
      order by
        (select count(*) from public.osa_vps_tasks q
         where q.agent_id=a.id and q.state in ('queued','running')) asc,
        a.last_seen desc
      limit 1;
    end if;

    if exec_id is null then
      update osa_company.incidents
      set details=details||jsonb_build_object(
            'dispatch_blocker','no live inspect-capable VPS executor',
            'checked_at',now()
          ),
          updated_at=now()
      where incident_key=r.incident_key;
      continue;
    end if;

    payload := jsonb_build_object(
      'company_task_id',r.task_id,
      'task_key',r.task_key,
      'division',r.division_id,
      'priority',r.priority,
      'title',left(coalesce(r.title,''),300),
      'objective',left(coalesce(r.objective,''),2400),
      'blocked_reason',osa_company.clean_dispatch_noise(left(coalesce(r.blocked_reason,''),600)),
      'incident_key',r.incident_key,
      'contract_type',r.contract_type,
      'evidence',coalesce(r.evidence,'{}'::jsonb),
      'goal',left(trim(concat_ws(' | ',r.title,r.objective)),3000)
    );

    payload_b64 := replace(encode(convert_to(payload::text,'UTF8'),'base64'),E'\n','');

    if octet_length(payload_b64)>12000 then
      update osa_company.incidents
      set details=details||jsonb_build_object(
            'dispatch_blocker','compact payload still exceeds safe argv budget',
            'payload_bytes',octet_length(payload_b64),
            'checked_at',now()
          ),
          updated_at=now()
      where incident_key=r.incident_key;
      continue;
    end if;

    cmd := format($CMD$
set -uo pipefail
export OSA_AI_PROVIDER_ORDER_OVERRIDE='gemini,ollama'
export OSA_AI_PROVIDER_TIMEOUT_MS='25000'
export OSA_AI_MAX_OUTPUT_TOKENS_OVERRIDE='256'
export OSA_AGENT_ALLOW_WRITE='1'
export OSA_TASKMARKET_ALLOW_PAID_ENTRY='1'
export OSA_TASKMARKET_MAX_MARKETPLACE_FEE_USD='0.001'
export OSA_TASKMARKET_DAILY_MARKETPLACE_FEE_USD='0.01'
cd /opt/osa/gitops/OSA || { echo 'OSA_DISPATCH_LOGICAL_OK=0'; exit 0; }
python3 - %L <<'PY'
import base64, json, os, re, subprocess, sys, types

payload=json.loads(base64.b64decode(sys.argv[1]).decode())
goal=str(payload.get("goal") or payload.get("title") or "")
contract=str(payload.get("contract_type") or "analysis")
external_contract=contract in ("external_effect","external_verify")

def run(cmd, timeout=75):
    try:
        return subprocess.run(cmd, text=True, capture_output=True, timeout=timeout)
    except subprocess.TimeoutExpired as e:
        out=e.stdout.decode(errors="replace") if isinstance(e.stdout,bytes) else (e.stdout or "")
        err=e.stderr.decode(errors="replace") if isinstance(e.stderr,bytes) else (e.stderr or "")
        return types.SimpleNamespace(returncode=124,stdout=out,stderr=(err+"\\nagent_timeout").strip())

ev=payload.get("evidence") or {}
preferred_worker=str(ev.get("worker") or "").strip()
market_worker_allowlist={"taskmarket-worker","makefun-auto-worker","github-bounty-worker","superteam-revenue-worker"}

if preferred_worker:
    if preferred_worker not in market_worker_allowlist:
        print(json.dumps({"ok":False,"contract_type":contract,"failure_class":"MARKET_AFFINITY_REJECTED","preferred_worker":preferred_worker,"task":payload}))
        print("OSA_DISPATCH_LOGICAL_OK=0")
        raise SystemExit(0)
    plan={"plan":[{
      "id":preferred_worker,
      "why":"deterministic market affinity from company task evidence",
      "requires_args":False,
      "enabled":True,
      "access":"write"
    }]}
else:
    plan_p=run(["node","tools/agent-fabric.mjs","plan",goal],30)
    if plan_p.returncode != 0:
        print(json.dumps({"ok":False,"contract_type":contract,"failure_class":"PLAN_FAILED","stage":"plan","stderr":plan_p.stderr[-2000:],"task":payload}))
        print("OSA_DISPATCH_LOGICAL_OK=0")
        raise SystemExit(0)
    try:
        plan=json.loads(plan_p.stdout)
    except Exception:
        print(json.dumps({"ok":False,"contract_type":contract,"failure_class":"PLAN_PARSE_FAILED","stage":"plan_parse","stdout":plan_p.stdout[-2000:],"task":payload}))
        print("OSA_DISPATCH_LOGICAL_OK=0")
        raise SystemExit(0)

items=[x for x in plan.get("plan",[]) if x.get("enabled") is True]
strong=[x for x in items if x.get("why")!="available default agent"]
items=strong if strong else items

if contract=="external_effect":
    items=[
      x for x in items
      if x.get("access") in ("write","financial")
      or x.get("id") in ("basedagents-worker","taskmarket-worker")
    ]
else:
    items=[x for x in items if x.get("access") not in ("write","financial")]
    if external_contract:
        items=[x for x in items if x.get("id")!="ai-helper"]

url_m=re.search(r"https?://[^\s<>\"']+", goal)
public_url=url_m.group(0).rstrip(".,);]") if url_m else None

results=[]
attempted=0
for item in items:
    if attempted>=5:
        break
    aid=item.get("id")
    if not aid:
        continue
    args=[]
    if item.get("requires_args"):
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
    agent_timeout=270 if aid=="makefun-auto-worker" else (260 if aid=="makefun-worker" else (240 if contract=="external_effect" else 75))
    p=run(["node","tools/agent-fabric.mjs","run",aid,*args],agent_timeout)
    attempted+=1
    try:
        out=json.loads(p.stdout) if p.stdout.strip() else {}
    except Exception:
        out={"raw_stdout":p.stdout[-4000:]}
    results.append({"agent":aid,"returncode":p.returncode,"result":out,"stderr":p.stderr[-2000:]})
    if external_contract:
        encoded=json.dumps(out,ensure_ascii=False)
        if re.search(r'"external_(?:effect|verified)"\s*:\s*true|"(?:claim_id|claimed_task|delivery_id|submission_id|accepted_at|settlement_tx|payment_tx|transaction_hash)"\s*:\s*"[^"]+"',encoded,re.I):
            break

if (not external_contract) and not any(
    x.get("returncode")==0 and (x.get("result") or {}).get("ok") is True
    for x in results
):
    p=run(["node","tools/agent-fabric.mjs","run","ai-helper",goal],75)
    try:
        out=json.loads(p.stdout) if p.stdout.strip() else {}
    except Exception:
        out={"raw_stdout":p.stdout[-4000:]}
    results.append({"agent":"ai-helper","returncode":p.returncode,"result":out,"stderr":p.stderr[-2000:]})

def run_ok(x):
    return x.get("returncode")==0 and (x.get("result") or {}).get("ok") is True

def has_effect(obj):
    if isinstance(obj, dict):
        for k,v in obj.items():
            lk=str(k).lower()
            if lk in (
                "claim_id","claimed_task","delivery_id","submission_id",
                "accepted_at","settlement_tx","payment_tx","transaction_hash"
            ) and v not in (None,"",False,0,[] ,{}):
                return True
            if lk in ("external_effect","external_verified") and v is True:
                return True
            if has_effect(v):
                return True
    elif isinstance(obj, list):
        return any(has_effect(v) for v in obj)
    elif isinstance(obj, str):
        try:
            return has_effect(json.loads(obj))
        except Exception:
            return bool(re.search(r'"external_(?:effect|verified)"\s*:\s*true|"(?:claim_id|claimed_task|delivery_id|submission_id|accepted_at|settlement_tx|payment_tx|transaction_hash)"\s*:\s*"[^"]+"',obj,re.I))
    return False

if contract=="analysis":
    ok=any(run_ok(x) for x in results)
    failure_class=None if ok else "NO_SUCCESSFUL_AGENT"
elif contract=="external_verify":
    ok=any(run_ok(x) and x.get("agent")!="ai-helper" for x in results)
    failure_class=None if ok else "NO_BLACKBOX_VERIFIER"
else:
    ok=any(run_ok(x) and has_effect(x.get("result") or {}) for x in results)
    failure_class=None if ok else "NO_EXTERNAL_EFFECT"

print(json.dumps({
    "ok":ok,
    "contract_type":contract,
    "failure_class":failure_class,
    "task":payload,
    "plan":plan.get("plan",[]),
    "runs":results
},ensure_ascii=False))
print("OSA_DISPATCH_LOGICAL_OK=" + ("1" if ok else "0"))
raise SystemExit(0)
PY
$CMD$,payload_b64);

    insert into public.osa_vps_tasks(
      agent_id,command,cwd,timeout_sec,state,operation,risk_level,
      requested_at,requested_by,max_retries,attempt,idempotency_key,metadata
    ) values(
      exec_id,cmd,'/opt/osa/gitops/OSA',case when r.contract_type='external_effect' then 300 else 180 end,'queued','inspect','low',
      now(),'osa_company.execution_dispatcher',1,0,
      'company-dispatch-'||r.task_id::text||'-'||extract(epoch from now())::bigint::text,
      jsonb_build_object(
        'purpose','execute company task through existing agent-fabric',
        'company_task_id',r.task_id,
        'company_task_key',r.task_key,
        'incident_key',r.incident_key,
        'why_now','Task is high-priority, actionable and unresolved',
        'read_only_or_fabric_gated',true,
        'execution_contract',r.contract_type
      )
    )
    returning id into vps_id;

    update osa_company.tasks
    set state='in_progress',
        evidence=coalesce(evidence,'{}'::jsonb)||jsonb_build_object(
          'dispatch_vps_task_id',vps_id,
          'dispatch_started_at',now(),
          'dispatch_executor_vps_agent_id',exec_id,
          'dispatch_via','agent-fabric',
          'dispatch_contract',r.contract_type
        ),
        blocked_reason=osa_company.clean_dispatch_noise(blocked_reason),
        updated_at=now()
    where id=r.task_id;

    update osa_company.incidents
    set status='in_progress',
        executor_vps_agent_id=exec_id,
        last_progress_at=now(),
        details=details||jsonb_build_object(
          'dispatch_vps_task_id',vps_id,
          'dispatch_started_at',now(),
          'dispatch_contract',r.contract_type
        ),
        updated_at=now()
    where incident_key=r.incident_key;

    dispatched:=dispatched+1;
  end loop;

  if dispatched>0 then
    insert into osa_company.company_events(event_type,agent_key,division_id,outcome,payload)
    values(
      'execution_dispatch_cycle','mgr.operations','operations','success',
      jsonb_build_object('dispatched',dispatched,'plan_date',p_date,'at',now())
    );
  end if;

  return dispatched;
end
$function$;
