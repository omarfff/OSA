-- OSA revenue-funnel production snapshot — 2026-11-30
-- Verified production definitions after revenue execution and outcome-semantics repair.
-- Keep Psychiatry domain separate.

-- dispatch_business_blocker
CREATE OR REPLACE FUNCTION osa_company.dispatch_business_blocker(p_stdout text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  select case
    when coalesce(p_stdout,'') ilike '%superteam_agent_credential_missing%'
      and coalesce(p_stdout,'') ilike '%no_safe_executable_candidate%'
      then 'No safe executable TaskMarket candidate in the current live set; Superteam agent credential is missing.'
    when coalesce(p_stdout,'') ilike '%superteam_agent_credential_missing%'
      then 'Superteam agent credential is missing; public discovery works but authenticated agent submission is unavailable.'
    when coalesce(p_stdout,'') ilike '%no_safe_executable_superteam_candidate%'
      then 'No safe executable Superteam candidate in the current live set.'
    when coalesce(p_stdout,'') ilike '%no_safe_executable_candidate%'
      then 'No safe executable TaskMarket candidate in the current live set.'
    when coalesce(p_stdout,'') ilike '%all_market_sources_failed%'
      then 'All configured market discovery sources failed during this run.'
    else 'Execution completed without a verified external effect.'
  end
$function$;

-- dispatch_incidents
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
import base64, json, re, subprocess, sys, types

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
    if attempted>=2:
        break
    aid=item.get("id")
    if not aid:
        continue
    args=[]
    if item.get("requires_args"):
        if aid=="ai-helper":
            args=[goal]
        elif public_url:
            args=[public_url]
        else:
            results.append({"agent":aid,"ok":False,"skipped":"required argument unavailable"})
            continue
    agent_timeout=180 if contract=="external_effect" else 75
    p=run(["node","tools/agent-fabric.mjs","run",aid,*args],agent_timeout)
    attempted+=1
    try:
        out=json.loads(p.stdout) if p.stdout.strip() else {}
    except Exception:
        out={"raw_stdout":p.stdout[-4000:]}
    results.append({"agent":aid,"returncode":p.returncode,"result":out,"stderr":p.stderr[-2000:]})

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
      exec_id,cmd,'/opt/osa/gitops/OSA',240,'queued','inspect','low',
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

-- ensure_first_dollar_microtasks
CREATE OR REPLACE FUNCTION osa_company.ensure_first_dollar_microtasks(p_date date)
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare n integer;
begin
  if not exists(select 1 from osa_company.daily_plans where plan_date=p_date) then return 0; end if;
  insert into osa_company.tasks(
    plan_date,task_key,division_id,assigned_to,reports_to,title,objective,
    priority,state,source,source_ref,evidence_required
  ) values (
    p_date,
    'revenue.first_dollar_microtasks',
    'revenue',
    'emp.revenue-scout',
    'mgr.revenue',
    'First dollar: autonomous paid work',
    'Search worldwide funded task and bounty markets for the shortest lawful path to verified external payment. Prefer zero-spend routes, but do not reject an opportunity merely because it requires safe public research. Existing authenticated accounts may be used through registered writers. Never bypass KYC, identity, 2FA, binding terms, platform controls, or secret protections. Any paid marketplace fee must be bounded by an explicit local payment policy and numeric cap before signing; otherwise record it as a blocker. Hand off executable work to the revenue closer, verify every external submission, and count revenue only after canonical settlement. Keep Psychiatry separate.',
    100,'queued','ceo_governance','microtasks',true
  )
  on conflict(plan_date,task_key) do update set
    title=excluded.title,
    objective=excluded.objective,
    priority=greatest(osa_company.tasks.priority,excluded.priority),
    source_ref=excluded.source_ref,
    updated_at=now();
  get diagnostics n=row_count;
  return n;
end
$function$;

-- reconcile_external_effect_delegation
CREATE OR REPLACE FUNCTION osa_company.reconcile_external_effect_delegation(p_date date DEFAULT ((now() AT TIME ZONE 'Africa/Cairo'::text))::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  cleaned integer:=0;
  requeued integer:=0;
  incidents_opened integer:=0;
begin
  update osa_company.tasks t
  set evidence=(
        coalesce(t.evidence,'{}'::jsonb)
        - 'external_execution_mode'
        - 'external_executor'
        - 'external_executor_automation_id'
        - 'external_executor_scope'
        - 'external_executor_frequency'
        - 'external_executor_last_policy_update'
        - 'generic_vps_dispatch_suppressed'
      ) || jsonb_build_object(
        'internal_external_execution_enabled',true,
        'internal_external_execution_mode','agent_fabric',
        'internal_external_execution_enabled_at',now()
      ),
      updated_at=now()
  where t.plan_date=p_date
    and osa_company.task_execution_contract(
      t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
    )='external_effect'
    and (
      t.evidence ? 'external_executor_automation_id'
      or t.evidence ? 'generic_vps_dispatch_suppressed'
      or t.evidence->>'external_execution_mode'='automation_closing_desk'
    );
  get diagnostics cleaned=row_count;

  update osa_company.tasks t
  set state='queued',
      blocked_reason=null,
      evidence=coalesce(t.evidence,'{}'::jsonb)||jsonb_build_object(
        'requeued_by','osa_company.reconcile_external_effect_delegation',
        'requeued_at',now()
      ),
      updated_at=now()
  where t.plan_date=p_date
    and t.state='waiting'
    and osa_company.task_execution_contract(
      t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
    )='external_effect'
    and coalesce(t.evidence->>'payment_received','false')<>'true'
    and not (
      nullif(t.evidence->>'external_wait_until','') is not null
      and (t.evidence->>'external_wait_until')::timestamptz > now()
    )
    and not coalesce(
      jsonb_typeof(coalesce(t.evidence,'{}'::jsonb)->'waiting_on')='array'
      and jsonb_array_length(coalesce(t.evidence,'{}'::jsonb)->'waiting_on')>0,
      false
    );
  get diagnostics requeued=row_count;

  insert into osa_company.incidents(
    incident_key,source_type,source_ref,division_id,owner_agent_key,executor_vps_agent_id,
    severity,status,summary,details,sla_due_at,opened_at,last_progress_at,updated_at
  )
  select
    'task:'||t.id::text,
    'company_task',
    t.id::text,
    t.division_id,
    coalesce(t.reports_to,d.manager_agent_key,'ceo.omar-executive'),
    osa_company.pick_live_executor(t.division_id,t.title||' '||coalesce(t.objective,'')),
    case when t.priority>=99 then 'critical' else 'high' end,
    case when t.state='in_progress' then 'in_progress' else 'open' end,
    t.title,
    jsonb_build_object(
      'task_key',t.task_key,
      'task_state',t.state,
      'priority',t.priority,
      'objective',t.objective,
      'execution_contract','external_effect',
      'opened_by','osa_company.reconcile_external_effect_delegation',
      'opened_at',now()
    ),
    now()+interval '30 minutes',
    now(),
    now(),
    now()
  from osa_company.tasks t
  join osa_company.divisions d on d.division_id=t.division_id
  where t.plan_date=p_date
    and t.priority>=95
    and t.state in ('queued','in_progress','blocked')
    and osa_company.task_execution_contract(
      t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
    )='external_effect'
  on conflict(incident_key) do update set
    status=case
      when osa_company.incidents.status in ('resolved','deferred') then 'open'
      else osa_company.incidents.status
    end,
    owner_agent_key=excluded.owner_agent_key,
    executor_vps_agent_id=coalesce(osa_company.incidents.executor_vps_agent_id,excluded.executor_vps_agent_id),
    severity=excluded.severity,
    sla_due_at=least(coalesce(osa_company.incidents.sla_due_at,excluded.sla_due_at),excluded.sla_due_at),
    details=osa_company.incidents.details||excluded.details,
    resolved_at=null,
    updated_at=now();
  get diagnostics incidents_opened=row_count;

  return jsonb_build_object(
    'dead_delegations_cleaned',cleaned,
    'actionable_tasks_requeued',requeued,
    'external_effect_incidents_opened',incidents_opened,
    'executor','internal_agent_fabric'
  );
end
$function$;

-- reconcile_incident_dispatches
CREATE OR REPLACE FUNCTION osa_company.reconcile_incident_dispatches(p_date date DEFAULT ((now() AT TIME ZONE 'Africa/Cairo'::text))::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  ok_count integer:=0;
  technical_fail_count integer:=0;
  no_effect_count integer:=0;
  repaired_no_effect_count integer:=0;
  waiting_count integer:=0;
  rerouted integer:=0;
  rc integer:=0;
begin
  perform osa_company.reconcile_canonical_revenue_task(p_date);

  -- Verified logical progress.
  update osa_company.tasks t
  set state=case
      when osa_company.task_execution_contract(
        t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
      )='external_wait' then 'waiting'
      else t.state
    end,
    blocked_reason=osa_company.clean_dispatch_noise(t.blocked_reason),
    evidence=(coalesce(t.evidence,'{}'::jsonb)
      - 'dispatch_vps_task_id'
      - 'dispatch_last_error'
      - 'dispatch_business_blocker')
      || jsonb_build_object(
        'dispatch_last_vps_task_id',v.id,
        'dispatch_last_state','succeeded',
        'dispatch_last_completed_at',v.completed_at,
        'dispatch_last_stdout',left(coalesce(v.stdout,''),4000),
        'dispatch_failure_count',0
      ),
    updated_at=now()
  from public.osa_vps_tasks v
  where t.plan_date=p_date
    and t.state not in ('succeeded','cancelled')
    and t.evidence->>'dispatch_vps_task_id'=v.id::text
    and v.state='succeeded'
    and (
      coalesce(v.stdout,'') like '%OSA_DISPATCH_LOGICAL_OK=1%'
      or (
        coalesce(v.stdout,'') not like '%OSA_DISPATCH_LOGICAL_OK=%'
        and coalesce(v.stdout,'') ilike '%\"ok\": true%'
      )
    );
  get diagnostics rc=row_count; ok_count:=ok_count+rc;

  update osa_company.incidents i
  set status=case
        when i.status='resolved' then 'resolved'
        when osa_company.task_execution_contract(
          t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
        )='external_wait' then 'deferred'
        else 'in_progress'
      end,
      last_progress_at=now(),
      details=(details-'business_blocker')||jsonb_build_object(
        'last_dispatch_state','succeeded',
        'last_dispatch_completed_at',v.completed_at
      ),
      updated_at=now()
  from public.osa_vps_tasks v
  join osa_company.tasks t on t.evidence->>'dispatch_last_vps_task_id'=v.id::text
  where i.source_type='company_task'
    and i.source_ref=t.id::text
    and t.plan_date=p_date
    and t.state not in ('succeeded','cancelled')
    and v.state='succeeded'
    and (
      coalesce(v.stdout,'') like '%OSA_DISPATCH_LOGICAL_OK=1%'
      or (
        coalesce(v.stdout,'') not like '%OSA_DISPATCH_LOGICAL_OK=%'
        and coalesce(v.stdout,'') ilike '%\"ok\": true%'
      )
    );

  -- Business no-effect is not a technical failure.
  update osa_company.tasks t
  set state=case
      when osa_company.task_execution_contract(
        t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
      )='external_wait' then 'waiting'
      when osa_company.task_execution_contract(
        t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
      )='internal_control' then 'queued'
      when osa_company.task_execution_contract(
        t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
      )='canonical_verify' then 'waiting'
      else 'blocked'
    end,
    blocked_reason=case
      when osa_company.task_execution_contract(
        t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
      ) in ('external_wait','internal_control','canonical_verify')
        then osa_company.clean_dispatch_noise(t.blocked_reason)
      else osa_company.dispatch_business_blocker(v.stdout)
    end,
    evidence=(coalesce(t.evidence,'{}'::jsonb)
      - 'dispatch_vps_task_id'
      - 'dispatch_last_error')
      || jsonb_build_object(
        'dispatch_last_vps_task_id',v.id,
        'dispatch_last_state','no_external_effect',
        'dispatch_last_completed_at',coalesce(v.completed_at,now()),
        'dispatch_business_blocker',osa_company.dispatch_business_blocker(v.stdout),
        'dispatch_last_stdout',left(coalesce(v.stdout,''),5000),
        'dispatch_failure_count',coalesce((t.evidence->>'dispatch_failure_count')::int,0)
      ),
    updated_at=now()
  from public.osa_vps_tasks v
  where t.plan_date=p_date
    and t.state not in ('succeeded','cancelled')
    and t.evidence->>'dispatch_vps_task_id'=v.id::text
    and v.state='succeeded'
    and coalesce(v.stdout,'') like '%OSA_DISPATCH_LOGICAL_OK=0%';
  get diagnostics rc=row_count; no_effect_count:=no_effect_count+rc;

  update osa_company.incidents i
  set status=case
        when osa_company.task_execution_contract(
          t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
        ) in ('external_wait','canonical_verify') then 'deferred'
        when osa_company.task_execution_contract(
          t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
        )='internal_control' then 'in_progress'
        else 'open'
      end,
      last_progress_at=now(),
      details=(details-'last_dispatch_error')||jsonb_build_object(
        'last_dispatch_state','no_external_effect',
        'last_dispatch_completed_at',v.completed_at,
        'business_blocker',osa_company.dispatch_business_blocker(v.stdout)
      ),
      updated_at=now()
  from public.osa_vps_tasks v
  join osa_company.tasks t on t.evidence->>'dispatch_last_vps_task_id'=v.id::text
  where i.source_type='company_task'
    and i.source_ref=t.id::text
    and t.plan_date=p_date
    and t.state not in ('succeeded','cancelled')
    and v.state='succeeded'
    and coalesce(v.stdout,'') like '%OSA_DISPATCH_LOGICAL_OK=0%';

  -- True technical failures only.
  update osa_company.tasks t
  set state=case
      when osa_company.task_execution_contract(
        t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
      )='external_wait' then 'waiting'
      when osa_company.task_execution_contract(
        t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
      )='internal_control' then 'queued'
      when osa_company.task_execution_contract(
        t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
      )='canonical_verify' then 'waiting'
      else 'blocked'
    end,
    blocked_reason=case
      when osa_company.task_execution_contract(
        t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
      ) in ('external_wait','internal_control','canonical_verify')
        then osa_company.clean_dispatch_noise(t.blocked_reason)
      when coalesce(t.blocked_reason,'') ilike '%Execution dispatcher failed; incident remains open for retry/escalation.%'
        then t.blocked_reason
      else concat_ws(
        ' | ',
        osa_company.clean_dispatch_noise(t.blocked_reason),
        'Execution dispatcher failed; incident remains open for retry/escalation.'
      )
    end,
    evidence=(coalesce(t.evidence,'{}'::jsonb)-'dispatch_vps_task_id')
      || jsonb_build_object(
        'dispatch_last_vps_task_id',v.id,
        'dispatch_last_state','failed',
        'dispatch_last_completed_at',coalesce(v.completed_at,now()),
        'dispatch_last_error',coalesce(v.last_error,v.stderr),
        'dispatch_last_stdout',left(coalesce(v.stdout,''),3000),
        'dispatch_failure_count',coalesce((t.evidence->>'dispatch_failure_count')::int,0)+1
      ),
    updated_at=now()
  from public.osa_vps_tasks v
  where t.plan_date=p_date
    and t.state not in ('succeeded','cancelled')
    and t.evidence->>'dispatch_vps_task_id'=v.id::text
    and v.state='failed';
  get diagnostics rc=row_count; technical_fail_count:=technical_fail_count+rc;

  update osa_company.incidents i
  set status=case
        when osa_company.task_execution_contract(
          t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
        ) in ('external_wait','canonical_verify') then 'deferred'
        when osa_company.task_execution_contract(
          t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
        )='internal_control' then 'in_progress'
        else 'open'
      end,
      details=details||jsonb_build_object(
        'last_dispatch_state','failed',
        'last_dispatch_completed_at',v.completed_at,
        'last_dispatch_error',coalesce(v.last_error,v.stderr)
      ),
      updated_at=now()
  from public.osa_vps_tasks v
  join osa_company.tasks t on t.evidence->>'dispatch_last_vps_task_id'=v.id::text
  where i.source_type='company_task'
    and i.source_ref=t.id::text
    and t.plan_date=p_date
    and t.state not in ('succeeded','cancelled')
    and v.state='failed';

  -- Repair rows that the previous reconciler mislabeled as technical failures.
  update osa_company.tasks t
  set blocked_reason=case
        when osa_company.task_execution_contract(
          t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
        ) in ('external_wait','internal_control','canonical_verify')
          then osa_company.clean_dispatch_noise(t.blocked_reason)
        else osa_company.dispatch_business_blocker(v.stdout)
      end,
      evidence=(coalesce(t.evidence,'{}'::jsonb)
        - 'dispatch_last_error')
        || jsonb_build_object(
          'dispatch_last_state','no_external_effect',
          'dispatch_business_blocker',osa_company.dispatch_business_blocker(v.stdout),
          'dispatch_last_completed_at',coalesce(v.completed_at,now()),
          'dispatch_last_stdout',left(coalesce(v.stdout,''),5000),
          'dispatch_failure_count',greatest(coalesce((t.evidence->>'dispatch_failure_count')::int,0)-1,0),
          'dispatch_semantics_repaired_at',now()
        ),
      updated_at=now()
  from public.osa_vps_tasks v
  where t.plan_date=p_date
    and t.state not in ('succeeded','cancelled')
    and t.evidence->>'dispatch_last_vps_task_id'=v.id::text
    and t.evidence->>'dispatch_last_state'='failed'
    and v.state='succeeded'
    and coalesce(v.stdout,'') like '%OSA_DISPATCH_LOGICAL_OK=0%';
  get diagnostics rc=row_count; repaired_no_effect_count:=repaired_no_effect_count+rc;

  update osa_company.incidents i
  set status=case
        when osa_company.task_execution_contract(
          t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
        ) in ('external_wait','canonical_verify') then 'deferred'
        else 'open'
      end,
      last_progress_at=now(),
      details=(details-'last_dispatch_error')||jsonb_build_object(
        'last_dispatch_state','no_external_effect',
        'business_blocker',osa_company.dispatch_business_blocker(v.stdout),
        'dispatch_semantics_repaired_at',now()
      ),
      updated_at=now()
  from osa_company.tasks t
  join public.osa_vps_tasks v
    on t.evidence->>'dispatch_last_vps_task_id'=v.id::text
  where i.source_type='company_task'
    and i.source_ref=t.id::text
    and t.plan_date=p_date
    and t.evidence->>'dispatch_last_state'='no_external_effect'
    and v.state='succeeded'
    and coalesce(v.stdout,'') like '%OSA_DISPATCH_LOGICAL_OK=0%';

  select count(*) into waiting_count
  from osa_company.tasks t
  where t.plan_date=p_date
    and t.state='waiting'
    and osa_company.task_execution_contract(
      t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
    ) in ('external_wait','canonical_verify');

  with candidates as (
    select
      v.id as task_id,v.agent_id,
      (
        select a2.id
        from public.osa_vps_agents a2
        where a2.id<>v.agent_id
          and a2.status='online'
          and a2.last_seen>now()-interval '5 minutes'
          and coalesce(a2.metadata->'capabilities','[]'::jsonb) ? 'inspect'
          and coalesce((a2.metadata->>'execution_quarantined')::boolean,false)=false
          and not exists(
            select 1 from public.osa_vps_tasks q
            where q.agent_id=a2.id and q.state in ('queued','running')
          )
        order by case when a2.metadata->>'role'='build' then 1 else 2 end,a2.last_seen desc
        limit 1
      ) as alt_id
    from public.osa_vps_tasks v
    where v.state='queued'
      and v.requested_by='osa_company.execution_dispatcher'
      and v.requested_at<now()-interval '5 minutes'
      and coalesce((v.metadata->>'reroute_count')::int,0)<2
  )
  update public.osa_vps_tasks v
  set agent_id=c.alt_id,
      metadata=coalesce(v.metadata,'{}'::jsonb)||jsonb_build_object(
        'rerouted_from_agent_id',v.agent_id,
        'rerouted_at',now(),
        'reroute_count',coalesce((v.metadata->>'reroute_count')::int,0)+1
      )
  from candidates c
  where v.id=c.task_id and c.alt_id is not null;
  get diagnostics rc=row_count; rerouted:=rerouted+rc;

  return jsonb_build_object(
    'dispatch_succeeded_progress',ok_count,
    'dispatch_no_external_effect',no_effect_count,
    'dispatch_semantics_repaired',repaired_no_effect_count,
    'dispatch_technical_failed',technical_fail_count,
    'non_actionable_waits',waiting_count,
    'queued_rerouted',rerouted
  );
end
$function$;
