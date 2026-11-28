-- Autonomous TaskMarket execution lane.
-- Purpose: remove ChatGPT/automation dependency for the bounded first-dollar lane
-- while keeping unsupported external-effect work delegated to the existing closing desk.

CREATE OR REPLACE FUNCTION osa_company.reconcile_external_effect_delegation(
  p_date date DEFAULT ((now() AT TIME ZONE 'Africa/Cairo')::date)
)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path TO ''
AS $function$
declare
  delegated integer:=0;
  incidents_deferred integer:=0;
  internalized integer:=0;
begin
  -- The first-dollar TaskMarket lane now has its own bounded VPS worker.
  -- Remove stale external-delegation markers but preserve genuine requester waits.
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
        'internal_marketplace_worker','taskmarket-worker',
        'internal_external_execution_enabled',true,
        'internal_external_execution_enabled_at',now()
      ),
      updated_at=now()
  where t.plan_date=p_date
    and t.task_key='revenue.first_dollar_microtasks';
  get diagnostics internalized=row_count;

  update osa_company.tasks t
  set state='waiting',
      blocked_reason=null,
      evidence=(
        coalesce(t.evidence,'{}'::jsonb)
        - 'dispatch_vps_task_id'
        - 'dispatch_last_error'
      ) || jsonb_build_object(
        'external_execution_mode','automation_closing_desk',
        'external_executor','OSA Revenue Closing Desk',
        'external_executor_automation_id','6a8209bc1abc81918a1e62b1fcb19c29',
        'external_executor_scope','worldwide paid-demand execution + canonical settlement refresh',
        'external_executor_frequency','hourly',
        'external_executor_last_policy_update','2026-11-28T00:22:12Z',
        'generic_vps_dispatch_suppressed',true,
        'delegated_at',now()
      ),
      updated_at=now()
  where t.plan_date=p_date
    and t.state in ('queued','in_progress','blocked')
    and t.task_key<>'revenue.first_dollar_microtasks'
    and osa_company.task_execution_contract(
      t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
    )='external_effect';
  get diagnostics delegated=row_count;

  update osa_company.incidents i
  set status='deferred',
      details=i.details||jsonb_build_object(
        'deferred_reason','External-effect work delegated to the active OSA Revenue Closing Desk because no bounded internal marketplace writer is registered for this task.',
        'external_executor_automation_id','6a8209bc1abc81918a1e62b1fcb19c29',
        'deferred_by','osa_company.reconcile_external_effect_delegation',
        'deferred_at',now()
      ),
      updated_at=now()
  from osa_company.tasks t
  where i.source_type='company_task'
    and i.source_ref=t.id::text
    and i.status in ('open','in_progress')
    and t.plan_date=p_date
    and t.task_key<>'revenue.first_dollar_microtasks'
    and t.evidence->>'external_execution_mode'='automation_closing_desk';
  get diagnostics incidents_deferred=row_count;

  return jsonb_build_object(
    'tasks_internalized',internalized,
    'tasks_delegated',delegated,
    'incidents_deferred',incidents_deferred,
    'executor_automation_id','6a8209bc1abc81918a1e62b1fcb19c29'
  );
end
$function$;


CREATE OR REPLACE FUNCTION osa_company.reconcile_taskmarket_autonomous_runs(
  p_date date DEFAULT ((now() AT TIME ZONE 'Africa/Cairo')::date)
)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path TO ''
AS $function$
declare
  r record;
  n_effect integer:=0;
  n_noop integer:=0;
  n_failed integer:=0;
  has_effect boolean;
begin
  for r in
    select
      v.id,v.state,v.completed_at,v.stdout,v.stderr,v.last_error,v.metadata,
      t.id as company_task_id
    from public.osa_vps_tasks v
    join osa_company.tasks t
      on t.id::text=v.metadata->>'company_task_id'
    where v.requested_by='osa_company.taskmarket_worker'
      and t.plan_date=p_date
      and v.state in ('succeeded','failed','cancelled')
      and coalesce((v.metadata->>'taskmarket_autonomous_reconciled')::boolean,false)=false
    order by v.requested_at
  loop
    has_effect := (
      r.state='succeeded'
      and coalesce(r.stdout,'') ~* 'external_effect.{0,40}true'
      and coalesce(r.stdout,'') ~* 'submission_id'
    );

    if has_effect then
      update osa_company.tasks
      set state='waiting',
          blocked_reason='Autonomous TaskMarket submission verified; awaiting external requester decision. No payment is counted until canonical settlement is verified.',
          evidence=(
            coalesce(evidence,'{}'::jsonb)
            - 'external_execution_mode'
            - 'external_executor'
            - 'external_executor_automation_id'
            - 'generic_vps_dispatch_suppressed'
          ) || jsonb_build_object(
            'internal_marketplace_worker','taskmarket-worker',
            'taskmarket_autonomous_submission_pending',true,
            'taskmarket_autonomous_last_vps_task_id',r.id,
            'taskmarket_autonomous_last_state','submitted_verified',
            'taskmarket_autonomous_last_completed_at',r.completed_at,
            'taskmarket_autonomous_last_stdout',left(coalesce(r.stdout,''),6000)
          ),
          updated_at=now()
      where id=r.company_task_id;

      insert into osa_company.company_events(
        event_type,agent_key,division_id,task_id,outcome,payload
      ) values(
        'external_submission_verified','emp.revenue-closer','revenue',r.company_task_id,'success',
        jsonb_build_object(
          'platform','TaskMarket',
          'executor','taskmarket-worker',
          'vps_task_id',r.id,
          'payment_received',false,
          'canonical_revenue_increment',0,
          'evidence_excerpt',left(coalesce(r.stdout,''),5000),
          'at',now()
        )
      );

      insert into osa_brain.events(
        event_type,domain,subject,payload,outcome,reward,evidence_ref
      ) values(
        'verified_outcome','revenue','taskmarket_autonomous_submission',
        jsonb_build_object(
          'platform','TaskMarket',
          'executor','taskmarket-worker',
          'vps_task_id',r.id,
          'external_effect_verified',true,
          'payment_received',false
        ),
        'external_submission_verified',0,'vps_task:'||r.id::text
      );

      insert into osa_brain.lessons(
        lesson_key,summary,evidence_count,success_count,failure_count,score,confidence,
        metadata,first_event_at,last_event_at
      ) values(
        'revenue.taskmarket_autonomous_zero_spend_worker',
        'Use the bounded TaskMarket worker for self-contained zero-spend Base bounties: static safety gate -> live task refresh -> local AI artifact -> TaskMarket dry-run -> authoritative zero-payment refresh -> one submission -> external verification. Submission is progress, never revenue until settlement.',
        1,1,0,0.5,0.95,
        jsonb_build_object('latest_vps_task_id',r.id,'latest_effect',true),
        now(),now()
      )
      on conflict(lesson_key) do update set
        evidence_count=osa_brain.lessons.evidence_count+1,
        success_count=osa_brain.lessons.success_count+1,
        score=least(1,osa_brain.lessons.score+0.08),
        confidence=least(0.99,osa_brain.lessons.confidence+0.01),
        metadata=osa_brain.lessons.metadata||excluded.metadata,
        last_event_at=now(),updated_at=now();

      n_effect:=n_effect+1;
    elsif r.state='succeeded' then
      update osa_company.tasks
      set state=case when state='waiting' then state else 'in_progress' end,
          evidence=coalesce(evidence,'{}'::jsonb)||jsonb_build_object(
            'internal_marketplace_worker','taskmarket-worker',
            'taskmarket_autonomous_last_vps_task_id',r.id,
            'taskmarket_autonomous_last_state','no_external_effect',
            'taskmarket_autonomous_last_completed_at',r.completed_at,
            'taskmarket_autonomous_last_stdout',left(coalesce(r.stdout,''),5000)
          ),
          updated_at=now()
      where id=r.company_task_id;
      n_noop:=n_noop+1;
    else
      update osa_company.tasks
      set evidence=coalesce(evidence,'{}'::jsonb)||jsonb_build_object(
            'internal_marketplace_worker','taskmarket-worker',
            'taskmarket_autonomous_last_vps_task_id',r.id,
            'taskmarket_autonomous_last_state','technical_failure',
            'taskmarket_autonomous_last_completed_at',coalesce(r.completed_at,now()),
            'taskmarket_autonomous_last_error',left(coalesce(r.last_error,r.stderr,''),2500)
          ),
          updated_at=now()
      where id=r.company_task_id;
      n_failed:=n_failed+1;
    end if;

    update public.osa_vps_tasks
    set metadata=coalesce(metadata,'{}'::jsonb)||jsonb_build_object(
      'taskmarket_autonomous_reconciled',true,
      'taskmarket_autonomous_effect',has_effect,
      'taskmarket_autonomous_reconciled_at',now()
    )
    where id=r.id;
  end loop;

  return jsonb_build_object(
    'verified_external_submissions',n_effect,
    'no_effect_business_cycles',n_noop,
    'technical_failures',n_failed
  );
end
$function$;


CREATE OR REPLACE FUNCTION osa_company.taskmarket_autonomous_cycle(
  p_date date DEFAULT ((now() AT TIME ZONE 'Africa/Cairo')::date)
)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path TO ''
AS $function$
declare
  task_id uuid;
  exec_id uuid;
  bridge_task_id uuid;
  last_run_at timestamptz;
  reconciled jsonb;
  cmd text;
begin
  reconciled:=osa_company.reconcile_taskmarket_autonomous_runs(p_date);
  perform osa_company.reconcile_external_effect_delegation(p_date);

  select t.id into task_id
  from osa_company.tasks t
  where t.plan_date=p_date
    and t.task_key='revenue.first_dollar_microtasks'
    and t.state not in ('succeeded','cancelled')
  order by t.updated_at desc
  limit 1;

  if task_id is null then
    return jsonb_build_object('state','no_first_dollar_task','reconciled',reconciled);
  end if;

  if exists(
    select 1 from osa_company.tasks t
    where t.id=task_id
      and coalesce((t.evidence->>'taskmarket_autonomous_submission_pending')::boolean,false)=true
  ) then
    return jsonb_build_object(
      'state','waiting_existing_autonomous_submission',
      'company_task_id',task_id,
      'reconciled',reconciled
    );
  end if;

  if exists(
    select 1
    from public.osa_vps_tasks v
    where v.requested_by='osa_company.taskmarket_worker'
      and v.metadata->>'company_task_id'=task_id::text
      and v.state in ('queued','running')
  ) then
    return jsonb_build_object(
      'state','worker_active',
      'company_task_id',task_id,
      'reconciled',reconciled
    );
  end if;

  select max(v.completed_at) into last_run_at
  from public.osa_vps_tasks v
  where v.requested_by='osa_company.taskmarket_worker'
    and v.metadata->>'company_task_id'=task_id::text;

  if last_run_at is not null and last_run_at>now()-interval '30 minutes' then
    return jsonb_build_object(
      'state','cooldown',
      'company_task_id',task_id,
      'last_run_at',last_run_at,
      'reconciled',reconciled
    );
  end if;

  -- osa_ssh_bridge_submit currently targets the canonical controller.
  select a.id into exec_id
  from public.osa_vps_agents a
  where a.id='8538128c-9d00-4ceb-aed3-356bf3aa0ce3'::uuid
    and a.status='online'
    and a.last_seen>now()-interval '5 minutes'
    and coalesce((a.metadata->>'execution_quarantined')::boolean,false)=false;

  if exec_id is null then
    return jsonb_build_object(
      'state','canonical_controller_offline',
      'company_task_id',task_id,
      'reconciled',reconciled
    );
  end if;

  cmd:='cd /opt/osa/gitops/OSA && OSA_AGENT_ALLOW_WRITE=1 node tools/agent-fabric.mjs run taskmarket-worker';

  bridge_task_id:=public.osa_ssh_bridge_submit(
    'exec',
    jsonb_build_object('command',cmd)
  );

  update public.osa_vps_tasks
  set requested_by='osa_company.taskmarket_worker',
      metadata=coalesce(metadata,'{}'::jsonb)||jsonb_build_object(
        'company_task_id',task_id,
        'platform','TaskMarket',
        'worker','taskmarket-worker',
        'zero_spend_only',true,
        'external_effect_possible',true,
        'scheduled_by','osa_company.taskmarket_autonomous_cycle'
      )
  where id=bridge_task_id;

  update osa_company.tasks
  set state='in_progress',
      blocked_reason=case
        when coalesce(blocked_reason,'') ilike '%requester review%'
          then blocked_reason
        else 'Autonomous TaskMarket zero-spend acquisition lane active.'
      end,
      evidence=(
        coalesce(evidence,'{}'::jsonb)
        - 'external_execution_mode'
        - 'external_executor'
        - 'external_executor_automation_id'
        - 'generic_vps_dispatch_suppressed'
      )||jsonb_build_object(
        'internal_marketplace_worker','taskmarket-worker',
        'taskmarket_autonomous_vps_task_id',bridge_task_id,
        'taskmarket_autonomous_started_at',now(),
        'taskmarket_autonomous_zero_spend_only',true
      ),
      updated_at=now()
  where id=task_id;

  insert into osa_company.company_events(
    event_type,agent_key,division_id,task_id,outcome,payload
  ) values(
    'taskmarket_autonomous_cycle_started','emp.revenue-closer','revenue',task_id,'started',
    jsonb_build_object(
      'vps_task_id',bridge_task_id,
      'executor_vps_agent_id',exec_id,
      'worker','taskmarket-worker',
      'zero_spend_only',true,
      'at',now()
    )
  );

  return jsonb_build_object(
    'state','worker_enqueued',
    'company_task_id',task_id,
    'vps_task_id',bridge_task_id,
    'executor_vps_agent_id',exec_id,
    'reconciled',reconciled
  );
end
$function$;

-- Schedule after code deployment. Idempotent replacement by job name.
DO $do$
DECLARE existing_job bigint;
BEGIN
  SELECT jobid INTO existing_job FROM cron.job WHERE jobname='osa-company-taskmarket-autonomous-30m' LIMIT 1;
  IF existing_job IS NOT NULL THEN
    PERFORM cron.unschedule(existing_job);
  END IF;
  PERFORM cron.schedule(
    'osa-company-taskmarket-autonomous-30m',
    '7,37 * * * *',
    'select osa_company.taskmarket_autonomous_cycle((now() at time zone ''Africa/Cairo'')::date);'
  );
END
$do$;
