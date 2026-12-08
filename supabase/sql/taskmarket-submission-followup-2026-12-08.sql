-- TaskMarket verified-submission follow-up — 2026-12-08
-- Prevent duplicate submissions and automatically verify acceptance/rejection.
-- Revenue remains zero until canonical settlement is independently verified.

CREATE OR REPLACE FUNCTION osa_company.task_execution_contract(p_task_key text, p_title text, p_objective text, p_state text, p_evidence jsonb, p_blocked_reason text)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select case
    when p_task_key in (
      'executive.daily_task_quality_review',
      'executive.ceo_learning_cycle',
      'executive.prioritize'
    ) then 'internal_control'

    when p_task_key='revenue.verify_settlement'
      then 'canonical_verify'

    when p_task_key like 'revenue.signal.%'
      or p_task_key like 'revenue.probe%'
      or lower(coalesce(p_title,'')||' '||coalesce(p_objective,'')) ~ '(qualify revenue signal|probe .*market)'
      then 'external_verify'

    -- Any verified external action that is not paid yet is a wait/follow-up
    -- contract, regardless of a stale task state. This prevents duplicates.
    when lower(coalesce(p_evidence->>'payment_received','false')) <> 'true'
      and (
        nullif(p_evidence->>'submission_id','') is not null
        or nullif(p_evidence->>'current_submission_id','') is not null
        or nullif(p_evidence->>'claim_id','') is not null
        or nullif(p_evidence->>'delivery_id','') is not null
        or lower(coalesce(p_evidence->>'external_effect','false'))='true'
        or (
          jsonb_typeof(coalesce(p_evidence,'{}'::jsonb)->'waiting_on')='array'
          and jsonb_array_length(coalesce(p_evidence,'{}'::jsonb)->'waiting_on')>0
        )
        or lower(coalesce(p_blocked_reason,'')) ~
          '(external buyer review pending|requester review|competition judging|final judging|awaiting canonical settlement|external decision|awaiting buyer|awaiting requester)'
      )
      then 'external_wait'

    when p_task_key in ('revenue.advance_best','revenue.first_dollar_microtasks')
      or lower(coalesce(p_title,'')||' '||coalesce(p_objective,'')) ~
        '(claim|deliver|submit|close one funded|first dollar)'
      then 'external_effect'

    else 'analysis'
  end
$function$;

CREATE OR REPLACE FUNCTION osa_company.taskmarket_submission_watch_cycle(p_date date DEFAULT ((now() AT TIME ZONE 'Africa/Cairo'::text))::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  t osa_company.tasks%rowtype;
  v public.osa_vps_tasks%rowtype;
  exec_id uuid;
  watch_id uuid;
  cmd text;
  task_id text;
  submission_id text;
  found boolean:=false;
  accepted boolean:=false;
  rejected boolean:=false;
begin
  select * into t
  from osa_company.tasks
  where plan_date=p_date and task_key='revenue.market.taskmarket'
  limit 1;

  if t.id is null then
    return jsonb_build_object('state','no_taskmarket_lane');
  end if;

  task_id := nullif(t.evidence->>'task_id','');
  submission_id := nullif(t.evidence->>'submission_id','');

  if submission_id is null or task_id is null then
    return jsonb_build_object('state','no_verified_submission');
  end if;

  if coalesce(t.evidence->>'payment_received','false')='true' then
    return jsonb_build_object('state','already_paid','submission_id',submission_id);
  end if;

  -- Reconcile a previous watcher if it finished.
  if nullif(t.evidence->>'submission_watch_vps_task_id','') is not null then
    select * into v
    from public.osa_vps_tasks
    where id::text=t.evidence->>'submission_watch_vps_task_id'
    limit 1;

    if v.id is not null and v.state in ('succeeded','failed','cancelled') then
      found := coalesce(v.stdout,'') ilike '%"submission_found":true%'
            or coalesce(v.stdout,'') ilike '%"submission_found": true%';
      accepted := coalesce(v.stdout,'') ilike '%"accepted":true%'
               or coalesce(v.stdout,'') ilike '%"accepted": true%';
      rejected := coalesce(v.stdout,'') ilike '%"rejected":true%'
               or coalesce(v.stdout,'') ilike '%"rejected": true%';

      update osa_company.tasks
      set state=case when rejected then 'blocked' else 'waiting' end,
          blocked_reason=case
            when accepted then 'TaskMarket submission accepted/awarded externally; awaiting canonical settlement verification.'
            when rejected then 'TaskMarket submission rejected externally; CEO must switch lane or submit a permitted revision.'
            when found then 'TaskMarket submission remains active; awaiting requester review/acceptance.'
            else 'TaskMarket submission watcher could not independently confirm the row; keep external wait and retry.'
          end,
          evidence=(coalesce(evidence,'{}'::jsonb)-'submission_watch_vps_task_id')
            || jsonb_build_object(
              'submission_watch_last_vps_task_id',v.id,
              'submission_watch_last_state',v.state,
              'submission_watch_checked_at',now(),
              'submission_found',found,
              'submission_accepted',accepted,
              'submission_rejected',rejected,
              'submission_watch_stdout',left(coalesce(v.stdout,''),5000),
              'external_wait_until',now()+interval '20 minutes'
            ),
          updated_at=now()
      where id=t.id;

      if accepted then
        insert into osa_company.company_events(event_type,agent_key,division_id,task_id,outcome,payload)
        values(
          'external_submission_accepted','emp.revenue-closer','revenue',t.id,'verified',
          jsonb_build_object(
            'platform','TaskMarket','task_id',task_id,'submission_id',submission_id,
            'revenue_counted',false,'payment_received',false,
            'next_state','await_canonical_settlement','at',now()
          )
        );
      elsif rejected then
        insert into osa_company.company_events(event_type,agent_key,division_id,task_id,outcome,payload)
        values(
          'external_submission_rejected','emp.revenue-closer','revenue',t.id,'verified',
          jsonb_build_object(
            'platform','TaskMarket','task_id',task_id,'submission_id',submission_id,
            'revenue_counted',false,'next_state','switch_lane_or_permitted_revision','at',now()
          )
        );
      end if;

      select * into t from osa_company.tasks where id=t.id;

      -- A completed verification establishes the status for this cycle.
      -- Never enqueue a second watcher in the same 20-minute window.
      if rejected then
        return jsonb_build_object(
          'state','rejected',
          'submission_id',submission_id,
          'owner_action_required',false,
          'next_action','CEO switch lane or permitted revision'
        );
      elsif accepted then
        return jsonb_build_object(
          'state','accepted_waiting_settlement',
          'submission_id',submission_id,
          'next_check_at',t.evidence->>'external_wait_until',
          'revenue_counted',false
        );
      else
        return jsonb_build_object(
          'state','pending_requester_review',
          'submission_id',submission_id,
          'submission_found',found,
          'next_check_at',t.evidence->>'external_wait_until',
          'revenue_counted',false
        );
      end if;
    end if;
  end if;

  if t.state='blocked' and coalesce((t.evidence->>'submission_rejected')::boolean,false) then
    return jsonb_build_object(
      'state','rejected',
      'submission_id',submission_id,
      'owner_action_required',false,
      'next_action','CEO switch lane or permitted revision'
    );
  end if;

  -- Respect the cooldown established by the last completed verification.
  -- This guard runs before any new watcher insert, so repeated CEO/manual calls
  -- cannot collide on the 20-minute idempotency bucket.
  if nullif(t.evidence->>'external_wait_until','') is not null
     and (t.evidence->>'external_wait_until')::timestamptz > now()
     and nullif(t.evidence->>'submission_watch_last_vps_task_id','') is not null then
    return jsonb_build_object(
      'state','waiting_for_next_check',
      'submission_id',submission_id,
      'submission_found',coalesce((t.evidence->>'submission_found')::boolean,false),
      'accepted',coalesce((t.evidence->>'submission_accepted')::boolean,false),
      'rejected',coalesce((t.evidence->>'submission_rejected')::boolean,false),
      'next_check_at',t.evidence->>'external_wait_until',
      'revenue_counted',false
    );
  end if;

  -- Reuse any watcher already created for this submission in the last 20m.
  select q.id into watch_id
  from public.osa_vps_tasks q
  where q.requested_by='osa_company.taskmarket_submission_watch'
    and q.metadata->>'submission_id'=submission_id
    and q.requested_at>now()-interval '20 minutes'
    and q.state in ('queued','running')
  order by q.requested_at desc
  limit 1;

  if watch_id is not null then
    update osa_company.tasks
    set state='waiting',
        evidence=coalesce(evidence,'{}'::jsonb)||jsonb_build_object(
          'submission_watch_vps_task_id',watch_id,
          'external_wait_until',now()+interval '20 minutes'
        ),
        updated_at=now()
    where id=t.id;
    return jsonb_build_object('state','watch_in_flight','watch_vps_task_id',watch_id,'submission_id',submission_id);
  end if;

  if task_id !~ '^0x[0-9A-Fa-f]{64}$'
     or submission_id !~ '^[0-9A-Fa-f-]{36}$' then
    return jsonb_build_object('state','invalid_identifiers');
  end if;

  exec_id := osa_company.pick_fabric_executor();
  if exec_id is null then
    return jsonb_build_object('state','no_live_executor');
  end if;

  cmd := format($cmd$
set -Eeuo pipefail
cd /opt/osa/gitops/OSA
python3 - %L %L <<'PY'
import json,subprocess,sys
task_id=sys.argv[1]
submission_id=sys.argv[2]

def call(args):
    cp=subprocess.run(args,text=True,capture_output=True,timeout=60)
    try:
        body=json.loads(cp.stdout or '{}')
    except Exception:
        body={}
    return cp.returncode,body,cp.stderr[-1200:]

rc_s,subs,err_s=call(['taskmarket','--network','base','task','submissions',task_id,'--ids',submission_id])
rc_t,task,err_t=call(['taskmarket','--network','base','task','get',task_id])
rows=subs.get('data') if isinstance(subs,dict) else []
if not isinstance(rows,list):
    rows=[]
row=next((x for x in rows if str(x.get('id') or '')==submission_id),None)
data=task.get('data') if isinstance(task,dict) else {}
if not isinstance(data,dict):
    data={}
winning=data.get('winningSubmission')
winning_id=''
if isinstance(winning,str):
    winning_id=winning
elif isinstance(winning,dict):
    winning_id=str(winning.get('id') or winning.get('submissionId') or '')
awards=data.get('awards') if isinstance(data.get('awards'),list) else []
award_match=any(str(a.get('submissionId') or '')==submission_id for a in awards if isinstance(a,dict))
accepted=(winning_id==submission_id) or award_match
rejected=bool(row and row.get('rejectedAt'))
out={
  'ok': rc_s==0,
  'platform':'TaskMarket',
  'task_id':task_id,
  'submission_id':submission_id,
  'submission_found':row is not None,
  'rejected':rejected,
  'accepted':accepted,
  'task_status':data.get('status'),
  'winning_submission_id':winning_id or None,
  'award_match':award_match,
  'revenue_counted':False,
  'payment_received':False,
  'errors':[x for x in [err_s if rc_s else '',err_t if rc_t else ''] if x]
}
print(json.dumps(out,separators=(',',':')))
raise SystemExit(0 if rc_s==0 else 1)
PY
$cmd$,task_id,submission_id);

  insert into public.osa_vps_tasks(
    agent_id,command,cwd,timeout_sec,state,operation,risk_level,
    requested_at,requested_by,max_retries,attempt,idempotency_key,metadata
  ) values(
    exec_id,cmd,'/opt/osa/gitops/OSA',90,'queued','inspect','low',
    now(),'osa_company.taskmarket_submission_watch',0,0,
    'taskmarket-watch-'||submission_id||'-'||floor(extract(epoch from now())/1200)::bigint,
    jsonb_build_object(
      'purpose','independently verify TaskMarket submission status',
      'company_task_id',t.id,
      'task_key',t.task_key,
      'taskmarket_task_id',task_id,
      'submission_id',submission_id,
      'no_external_write',true
    )
  )
  returning id into watch_id;

  update osa_company.tasks
  set state='waiting',
      evidence=coalesce(evidence,'{}'::jsonb)||jsonb_build_object(
        'submission_watch_vps_task_id',watch_id,
        'submission_watch_requested_at',now(),
        'external_wait_until',now()+interval '20 minutes'
      ),
      updated_at=now()
  where id=t.id;

  return jsonb_build_object(
    'state','watch_enqueued',
    'submission_id',submission_id,
    'watch_vps_task_id',watch_id
  );
end
$function$;

select cron.schedule(
  'osa-company-taskmarket-submission-watch',
  '3,23,43 * * * *',
  $$select osa_company.taskmarket_submission_watch_cycle((now() at time zone 'Africa/Cairo')::date);$$
);
