-- 2026-12-10
-- Fix autonomous self-healing false-success semantics and stop routing generic
-- NO_EXTERNAL_EFFECT business gaps into the coding self-healer.
-- Live Supabase was patched first, then this file persisted the canonical change.

create or replace function osa_company.reconcile_self_heal_runs()
returns jsonb
language plpgsql
set search_path to ''
as $function$
declare
  r record;
  n_ok integer:=0;
  n_fail integer:=0;
  is_ok boolean;
  result_excerpt text;
begin
  for r in
    select *
    from public.osa_vps_tasks
    where requested_by='osa_company.self_healer'
      and state in ('succeeded','failed','cancelled')
      and coalesce(metadata->>'self_heal_reconciled','false')<>'true'
      and coalesce(metadata->>'self_heal_obsolete','false')<>'true'
    order by completed_at nulls last,requested_at
    limit 30
  loop
    result_excerpt := left(coalesce(r.stdout,'')||E'\n'||coalesce(r.stderr,''),7000);

    is_ok := coalesce(
      r.state='succeeded'
      and (
        r.metadata->>'repair_mode'='deterministic_reroute'
        or (
          result_excerpt like '%SELF_HEAL_RESULT=%'
          and (result_excerpt like '%"ok":true%' or result_excerpt like '%\"ok\":true%')
        )
      ),
      false
    );

    if is_ok then
      update osa_company.incidents
      set status='resolved',resolved_at=coalesce(resolved_at,now()),
          details=details||jsonb_build_object(
            'resolution',case when r.metadata->>'repair_mode'='deterministic_reroute'
              then 'Autonomous deterministic reroute succeeded on an allowed worker.'
              else 'Autonomous Self-Healing Engineer returned verified success.' end,
            'self_heal_vps_task_id',r.id,
            'self_heal_result_excerpt',left(result_excerpt,3500),
            'resolved_by','osa_company.reconcile_self_heal_runs','resolved_at',now()
          ),updated_at=now()
      where status in ('open','in_progress','deferred')
        and (
          incident_key=r.metadata->>'source_incident_key'
          or (source_type='vps_task' and source_ref=r.metadata->>'source_vps_task_id')
          or (source_type='company_task' and source_ref=r.metadata->>'source_company_task_id')
        );
      n_ok:=n_ok+1;
    else
      update osa_company.incidents
      set details=details||jsonb_build_object(
            'self_heal_last_attempt_vps_task_id',r.id,
            'self_heal_last_attempt_state',r.state,
            'self_heal_last_result_excerpt',left(result_excerpt,3500),
            'self_heal_last_attempt_at',coalesce(r.completed_at,now())
          ),updated_at=now()
      where status in ('open','in_progress')
        and (
          incident_key=r.metadata->>'source_incident_key'
          or (source_type='vps_task' and source_ref=r.metadata->>'source_vps_task_id')
          or (source_type='company_task' and source_ref=r.metadata->>'source_company_task_id')
        );
      n_fail:=n_fail+1;
    end if;

    insert into osa_company.company_events(event_type,agent_key,division_id,outcome,payload)
    values(
      'self_heal_completed','eng.self-healer','engineering',
      case when is_ok then 'success' else 'failure' end,
      jsonb_build_object(
        'self_heal_vps_task_id',r.id,'source_key',r.metadata->>'self_heal_source_key',
        'repair_mode',r.metadata->>'repair_mode',
        'source_vps_task_id',r.metadata->>'source_vps_task_id',
        'source_incident_key',r.metadata->>'source_incident_key',
        'model',r.metadata->>'model','state',r.state,'verified_success',is_ok,
        'result_excerpt',left(result_excerpt,5000),'at',now()
      )
    );

    insert into osa_brain.events(event_type,domain,subject,payload,outcome,reward,evidence_ref)
    values(
      'verified_outcome','engineering','self_heal_cycle',
      jsonb_build_object(
        'source_key',r.metadata->>'self_heal_source_key',
        'self_heal_vps_task_id',r.id,'repair_mode',r.metadata->>'repair_mode',
        'model',r.metadata->>'model','verified_success',is_ok,
        'result_excerpt',left(result_excerpt,5000)
      ),
      case when is_ok then 'self_heal_verified' else 'self_heal_not_verified' end,
      case when is_ok then 1 else -1 end,'vps_task:'||r.id::text
    );

    insert into osa_brain.lessons(
      lesson_key,summary,evidence_count,success_count,failure_count,score,confidence,
      metadata,first_event_at,last_event_at
    )
    values(
      'engineering.autonomous_self_heal_loop',
      'Use deterministic playbooks first (reroute/reaper/reconcile), then tool-grounded coding repair only when needed. Any code patch must pass isolated worktree, git apply check, deterministic tests, origin lease and rollback/no-push on failure.',
      1,case when is_ok then 1 else 0 end,case when is_ok then 0 else 1 end,
      case when is_ok then 1 else -1 end,0.92,
      jsonb_build_object('latest_vps_task_id',r.id,'latest_verified_success',is_ok,'repair_mode',r.metadata->>'repair_mode','model',r.metadata->>'model'),
      now(),now()
    )
    on conflict(lesson_key) do update set
      summary=excluded.summary,
      evidence_count=osa_brain.lessons.evidence_count+1,
      success_count=osa_brain.lessons.success_count+case when is_ok then 1 else 0 end,
      failure_count=osa_brain.lessons.failure_count+case when is_ok then 0 else 1 end,
      score=case when is_ok then least(1,osa_brain.lessons.score+0.1) else greatest(-1,osa_brain.lessons.score-0.15) end,
      confidence=least(0.99,osa_brain.lessons.confidence+0.01),
      metadata=osa_brain.lessons.metadata||excluded.metadata,
      last_event_at=now(),updated_at=now();

    update public.osa_vps_tasks
    set metadata=coalesce(metadata,'{}'::jsonb)||jsonb_build_object(
      'self_heal_reconciled',true,'self_heal_verified_success',is_ok,'self_heal_reconciled_at',now()
    )
    where id=r.id;
  end loop;
  return jsonb_build_object('verified_successes',n_ok,'not_verified',n_fail);
end
$function$;

update public.osa_vps_tasks
set metadata = coalesce(metadata,'{}'::jsonb) || jsonb_build_object(
  'self_heal_verified_success', false,
  'self_heal_backfilled_at', now(),
  'self_heal_backfill_reason', 'legacy reconciled attempt had NULL verification; NULL is not success'
)
where requested_by='osa_company.self_healer'
  and coalesce(metadata->>'self_heal_reconciled','false')='true'
  and metadata->>'self_heal_verified_success' is null;

create or replace function osa_company.business_self_heal_cycle(
  p_date date default ((now() at time zone 'Africa/Cairo')::date)
)
returns jsonb
language plpgsql
set search_path to ''
as $function$
declare
  gap jsonb;
  t osa_company.tasks%rowtype;
  source_key text;
  heal_id uuid;
  rerouted_lanes integer:=0;
  first_dollar_touched integer:=0;
begin
  perform pg_catalog.pg_advisory_xact_lock(20261208,4242);
  gap := osa_company.reconcile_revenue_capability_gaps(p_date);

  select * into t
  from osa_company.tasks
  where plan_date=p_date
    and task_key='engineering.revenue_execution_capability_gap'
  limit 1;

  if t.id is null then
    return jsonb_build_object('state','no_capability_gap','gap',gap);
  end if;

  insert into osa_company.incidents(
    incident_key,source_type,source_ref,division_id,owner_agent_key,
    severity,status,summary,details,sla_due_at,last_progress_at
  )
  values(
    'task:'||t.id::text,
    'company_task',t.id::text,'engineering','mgr.engineering',
    'high','open',
    'Revenue execution capability gap is preventing visible paid work from reaching a verified external effect.',
    jsonb_build_object(
      'task_key',t.task_key,
      'gap_summary',t.evidence->>'gap_summary',
      'market_absence_proven',false,
      'business_self_heal',true,
      'opened_by','osa_company.business_self_heal_cycle',
      'opened_at',now()
    ),
    now()+interval '2 hours',now()
  )
  on conflict(incident_key) do update set
    status=case when osa_company.incidents.status='resolved' then 'open' else osa_company.incidents.status end,
    severity='high',
    summary=excluded.summary,
    details=osa_company.incidents.details||excluded.details,
    updated_at=now();

  source_key := 'business:revenue_execution_capability_gap:'||p_date::text;

  -- Generic NO_EXTERNAL_EFFECT is a business/capability gap, not automatically a code bug.
  -- The incident resolver only invokes the coding self-healer if it can map the incident
  -- to a concrete failed VPS task that is classified as generatively self-healable.
  heal_id := osa_company.enqueue_self_heal_for_incident('task:'||t.id::text);

  if heal_id is null then
    rerouted_lanes := osa_company.ensure_revenue_market_lanes(p_date);
    first_dollar_touched := osa_company.ensure_first_dollar_microtasks(p_date);

    update osa_company.tasks
    set state='in_progress',
        evidence=coalesce(evidence,'{}'::jsonb)||jsonb_build_object(
          'business_self_heal_mode','reroute_not_code',
          'business_self_heal_source_key',source_key,
          'business_self_heal_dispatched_at',now(),
          'business_self_heal_vps_task_id',null,
          'business_self_heal_reason','No concrete failed generatively-self-healable VPS task is attached; generic NO_EXTERNAL_EFFECT is a business/capability gap, so the company rerouted to independent revenue lanes.',
          'rerouted_lanes',rerouted_lanes,
          'first_dollar_touched',first_dollar_touched
        ),
        updated_at=now()
    where id=t.id;

    update osa_company.incidents
    set details=coalesce(details,'{}'::jsonb)||jsonb_build_object(
          'self_heal_mode','reroute_not_code',
          'self_heal_reason','No concrete code/runtime failure qualified for generative repair.',
          'rerouted_lanes',rerouted_lanes,
          'first_dollar_touched',first_dollar_touched,
          'rerouted_at',now()
        ),
        last_progress_at=now(),
        updated_at=now()
    where incident_key='task:'||t.id::text;

    return jsonb_build_object(
      'state','rerouted_no_code_bug',
      'gap',gap,
      'company_task_id',t.id,
      'source_key',source_key,
      'rerouted_lanes',rerouted_lanes,
      'first_dollar_touched',first_dollar_touched
    );
  end if;

  update osa_company.tasks
  set state='in_progress',
      evidence=coalesce(evidence,'{}'::jsonb)||jsonb_build_object(
        'business_self_heal_mode','concrete_runtime_repair',
        'business_self_heal_vps_task_id',heal_id,
        'business_self_heal_source_key',source_key,
        'business_self_heal_dispatched_at',now()
      ),
      updated_at=now()
  where id=t.id;

  return jsonb_build_object(
    'state','concrete_self_heal_dispatched',
    'gap',gap,
    'company_task_id',t.id,
    'self_heal_vps_task_id',heal_id,
    'source_key',source_key
  );
end
$function$;
