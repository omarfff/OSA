-- Full autonomy supervisor — 2026-12-08
-- Live function verified in project jpnlmpqqtiwisxcsjwbm.
-- Psychiatry remains separate.

create or replace function osa_company.full_autonomy_cycle(
  p_date date default ((now() at time zone 'Africa/Cairo')::date)
)
returns jsonb
language plpgsql
set search_path to ''
as $function$
declare
  plan_created integer:=0;
  lanes integer:=0;
  first_dollar integer:=0;
  wake_count integer:=0;
  closure jsonb:='{}'::jsonb;
  tm_watch jsonb:='{}'::jsonb;
  mf_watch jsonb:='{}'::jsonb;
  canonical jsonb:='{}'::jsonb;
  canonical_reconcile jsonb:='{}'::jsonb;
  dispatch_reconcile jsonb:='{}'::jsonb;
  business_heal jsonb:='{}'::jsonb;
  technical_heal jsonb:='{}'::jsonb;
  ceo_review jsonb:='{}'::jsonb;
  watchdog jsonb:='{}'::jsonb;
  dispatched integer:=0;
  live_agents integer:=0;
  verified_revenue numeric:=0;
  canonical_fresh boolean:=false;
  external_effect_runs integer:=0;
  no_effect_runs integer:=0;
  owner_action_required boolean:=false;
  owner_action text:=null;
  recent_failure public.osa_vps_tasks%rowtype;
  heal_id uuid;
  heal_source text;
  health_score integer:=100;
  violations jsonb:='[]'::jsonb;
  result jsonb;
begin
  perform pg_catalog.pg_advisory_xact_lock(20261208,9001);

  if not exists(select 1 from osa_company.daily_plans where plan_date=p_date) then
    plan_created:=osa_company.generate_daily_plan(p_date);
  end if;

  begin lanes:=osa_company.ensure_revenue_market_lanes(p_date);
  exception when others then violations:=violations||jsonb_build_array(jsonb_build_object('stage','ensure_revenue_market_lanes','error',sqlerrm)); end;

  begin first_dollar:=osa_company.ensure_first_dollar_microtasks(p_date);
  exception when others then violations:=violations||jsonb_build_array(jsonb_build_object('stage','ensure_first_dollar_microtasks','error',sqlerrm)); end;

  begin wake_count:=osa_company.wake_due_external_waits(p_date);
  exception when others then violations:=violations||jsonb_build_array(jsonb_build_object('stage','wake_due_external_waits','error',sqlerrm)); end;

  begin closure:=osa_company.closure_reconcile(p_date);
  exception when others then closure:=jsonb_build_object('state','error','error',sqlerrm); violations:=violations||jsonb_build_array(jsonb_build_object('stage','closure_reconcile','error',sqlerrm)); end;

  begin tm_watch:=osa_company.taskmarket_submission_watch_cycle(p_date);
  exception when others then tm_watch:=jsonb_build_object('state','error','error',sqlerrm); violations:=violations||jsonb_build_array(jsonb_build_object('stage','taskmarket_submission_watch','error',sqlerrm)); end;

  begin mf_watch:=osa_company.makefun_claim_sweep_cycle();
  exception when others then mf_watch:=jsonb_build_object('state','error','error',sqlerrm); violations:=violations||jsonb_build_array(jsonb_build_object('stage','makefun_claim_sweep','error',sqlerrm)); end;

  begin canonical_reconcile:=osa_company.reconcile_canonical_revenue_task(p_date);
  exception when others then canonical_reconcile:=jsonb_build_object('state','error','error',sqlerrm); violations:=violations||jsonb_build_array(jsonb_build_object('stage','canonical_reconcile','error',sqlerrm)); end;

  begin dispatch_reconcile:=osa_company.reconcile_incident_dispatches(p_date);
  exception when others then dispatch_reconcile:=jsonb_build_object('state','error','error',sqlerrm); violations:=violations||jsonb_build_array(jsonb_build_object('stage','dispatch_reconcile','error',sqlerrm)); end;

  begin business_heal:=osa_company.business_self_heal_cycle(p_date);
  exception when others then business_heal:=jsonb_build_object('state','error','error',sqlerrm); violations:=violations||jsonb_build_array(jsonb_build_object('stage','business_self_heal','error',sqlerrm)); end;

  begin technical_heal:=osa_company.self_heal_cycle();
  exception when others then technical_heal:=jsonb_build_object('state','error','error',sqlerrm); violations:=violations||jsonb_build_array(jsonb_build_object('stage','technical_self_heal','error',sqlerrm)); end;

  begin ceo_review:=osa_company.ceo_self_review_cycle(p_date);
  exception when others then ceo_review:=jsonb_build_object('state','error','error',sqlerrm); violations:=violations||jsonb_build_array(jsonb_build_object('stage','ceo_self_review','error',sqlerrm)); end;

  begin watchdog:=osa_company.execution_watchdog(p_date);
  exception when others then watchdog:=jsonb_build_object('state','error','error',sqlerrm); violations:=violations||jsonb_build_array(jsonb_build_object('stage','execution_watchdog','error',sqlerrm)); end;

  begin perform osa_company.reconcile_incident_dispatches(p_date); dispatched:=osa_company.dispatch_incidents(p_date,3);
  exception when others then violations:=violations||jsonb_build_array(jsonb_build_object('stage','final_dispatch','error',sqlerrm)); end;

  canonical:=osa_company.latest_canonical_revenue_state();
  canonical_fresh:=coalesce((canonical->>'fresh')::boolean,false);
  verified_revenue:=coalesce(nullif(canonical->'metadata'->>'verified_external_revenue_usd','')::numeric,0);

  select count(*) into live_agents from public.osa_vps_agents a
  where a.status='online' and a.last_seen>now()-interval '5 minutes'
    and coalesce((a.metadata->>'execution_quarantined')::boolean,false)=false;

  select count(*) into external_effect_runs
  from public.osa_vps_tasks v
  where ((v.requested_at at time zone 'Africa/Cairo')::date)=p_date
    and v.state='succeeded'
    and (
      coalesce(v.stdout,'') ~* '"external_(effect|verified)"[[:space:]]*:[[:space:]]*true'
      or coalesce(v.stdout,'') ~* '"(submission_id|submissionId|claim_id|claimId|delivery_id|deliveryId|transaction_hash|transactionHash|settlement_tx|settlementTx)"[[:space:]]*:[[:space:]]*"[^"]+"'
      or coalesce(v.stdout,'') ilike '%competition_entry_submitted%'
      or coalesce(v.stdout,'') ilike '%external_bounty_attempt_created%'
    );

  select count(*) into no_effect_runs
  from public.osa_vps_tasks v
  where ((v.requested_at at time zone 'Africa/Cairo')::date)=p_date
    and v.requested_by='osa_company.execution_dispatcher'
    and v.state='succeeded'
    and coalesce(v.stdout,'') like '%OSA_DISPATCH_LOGICAL_OK=0%';

  select count(*)>0,min(nullif(t.evidence->>'owner_action',''))
  into owner_action_required,owner_action
  from osa_company.tasks t
  where t.plan_date=p_date and t.state='blocked'
    and coalesce((t.evidence->>'requires_owner_action')::boolean,false)=true
    and nullif(t.evidence->>'owner_action','') is not null;

  owner_action_required:=coalesce(owner_action_required,false);
  if not owner_action_required then owner_action:=null; end if;

  select * into recent_failure
  from public.osa_vps_tasks v
  where v.state='failed' and v.requested_at>now()-interval '45 minutes'
    and (
      coalesce(v.failure_class,'') in ('PLAN_FAILED','VERIFY_OR_COMMAND_FAILED','COMMAND_FAILED')
      or coalesce(v.last_error,'') ~* '(SyntaxError|MODULE_NOT_FOUND|unknown_agent|cannot find module|invalid or unexpected token)'
      or coalesce(v.stderr,'') ~* '(SyntaxError|MODULE_NOT_FOUND|unknown_agent|cannot find module|invalid or unexpected token)'
      or coalesce(v.stdout,'') ~* '(SyntaxError|MODULE_NOT_FOUND|unknown_agent|cannot find module|invalid or unexpected token)'
    )
  order by v.requested_at desc limit 1;

  if recent_failure.id is not null then
    heal_source:='autonomy:vps:'||recent_failure.id::text;
    if not exists(
      select 1 from public.osa_vps_tasks q
      where q.requested_by='osa_company.self_healer'
        and q.metadata->>'self_heal_source_key'=heal_source
        and q.requested_at>now()-interval '2 hours'
    ) then
      begin
        heal_id:=osa_company.enqueue_self_heal_payload(
          heal_source,
          jsonb_build_object(
            'failure_class',coalesce(recent_failure.failure_class,'AUTONOMY_RUNTIME_FAILURE'),
            'purpose','autonomy supervisor caught a fresh runtime/code failure',
            'vps_task_id',recent_failure.id,
            'requested_by',recent_failure.requested_by,
            'operation',recent_failure.operation,
            'summary',left(coalesce(recent_failure.last_error,recent_failure.stderr,'runtime failure'),2000),
            'occurred_at',coalesce(recent_failure.completed_at,recent_failure.requested_at),
            'psychiatry_excluded',true
          )
        );
        technical_heal:=technical_heal||jsonb_build_object(
          'supervisor_caught_vps_task_id',recent_failure.id,
          'supervisor_self_heal_vps_task_id',heal_id
        );
      exception when others then
        violations:=violations||jsonb_build_array(jsonb_build_object('stage','supervisor_runtime_heal','error',sqlerrm));
      end;
    end if;
  end if;

  if live_agents<3 then health_score:=health_score-30; violations:=violations||jsonb_build_array(jsonb_build_object('invariant','live_executor_quorum','value',live_agents,'required',3)); end if;
  if not canonical_fresh then health_score:=health_score-20; violations:=violations||jsonb_build_array(jsonb_build_object('invariant','canonical_revenue_freshness','value',false)); end if;
  if recent_failure.id is not null then health_score:=health_score-15; violations:=violations||jsonb_build_array(jsonb_build_object('invariant','unhandled_recent_runtime_failure','vps_task_id',recent_failure.id)); end if;
  if verified_revenue=0 and external_effect_runs=0 then health_score:=health_score-10; violations:=violations||jsonb_build_array(jsonb_build_object('invariant','external_effect_progress','value',0)); end if;
  if no_effect_runs>=2 and external_effect_runs=0 then health_score:=health_score-10; violations:=violations||jsonb_build_array(jsonb_build_object('invariant','repeat_no_external_effect','count',no_effect_runs,'limit',2)); end if;
  if owner_action_required then health_score:=health_score-5; violations:=violations||jsonb_build_array(jsonb_build_object('invariant','owner_only_blocker','action',owner_action)); end if;
  health_score:=greatest(0,health_score);

  if exists(
    select 1 from pg_catalog.jsonb_array_elements(violations) x
    where x ? 'error'
  ) then
    insert into osa_company.tasks(
      plan_date,task_key,division_id,assigned_to,reports_to,title,objective,
      priority,state,source,source_ref,evidence_required,evidence,due_at
    ) values(
      p_date,'engineering.autonomy_control_plane_repair','engineering',
      'eng.self-healer','mgr.engineering',
      'Repair autonomy control-plane stage failure',
      'Diagnose and repair the newest autonomy supervisor stage error. Preserve all safety, settlement-truth, KYC/2FA, and bounded-financial controls. The system must continue unaffected lanes while the failing stage is repaired and verified.',
      100,'queued','full_autonomy_supervisor','stage_error',true,
      jsonb_build_object(
        'violations',violations,
        'closure_criteria',jsonb_build_array(
          'failing stage runs without error',
          'regression check added or deterministic guard installed',
          'other autonomy lanes remained operational'
        ),
        'psychiatry_excluded',true,
        'created_at',now()
      ),
      now()+interval '60 minutes'
    )
    on conflict(plan_date,task_key) do update set
      priority=100,state=case when osa_company.tasks.state='succeeded' then 'queued' else osa_company.tasks.state end,
      objective=excluded.objective,evidence=excluded.evidence,blocked_reason=null,due_at=excluded.due_at,updated_at=now();
  end if;

  update osa_company.agents
  set metadata=coalesce(metadata,'{}'::jsonb)||jsonb_build_object(
    'full_autonomy_supervisor',true,
    'full_autonomy_policy','full_autonomy_supervisor_v1',
    'autonomy_cycle_minutes',10,
    'last_autonomy_cycle_at',now(),
    'last_autonomy_health_score',health_score,
    'last_autonomy_violations',violations,
    'owner_only_escalation',owner_action,
    'owner_action_required',owner_action_required,
    'autonomy_definition','Discover -> qualify -> execute -> verify external effect -> follow acceptance/revision -> claim -> canonical settlement; repair or reroute failures without owner unless intrinsically owner-only.'
  ),updated_at=now()
  where agent_key='ceo.omar-executive';

  insert into osa_company.company_events(event_type,agent_key,division_id,outcome,payload)
  values(
    'full_autonomy_supervisor_cycle','ceo.omar-executive','executive',
    case when health_score>=85 then 'healthy' when health_score>=65 then 'degraded_actioned' else 'critical_actioned' end,
    jsonb_build_object(
      'date',p_date,'health_score',health_score,'violations',violations,
      'live_agents',live_agents,'canonical_fresh',canonical_fresh,
      'verified_external_revenue_usd',verified_revenue,
      'external_effect_runs',external_effect_runs,'no_external_effect_runs',no_effect_runs,
      'owner_action_required',owner_action_required,'owner_action',owner_action,
      'plan_created',plan_created,'lanes_touched',lanes,'first_dollar_touched',first_dollar,
      'woken_waits',wake_count,'dispatched',dispatched,
      'technical_heal',technical_heal,'business_heal',business_heal,
      'ceo_review',ceo_review,'watchdog',watchdog,
      'taskmarket_watch',tm_watch,'makefun_watch',mf_watch,'at',now()
    )
  );

  result:=jsonb_build_object(
    'state','autonomy_cycle_complete','date',p_date,'health_score',health_score,'violations',violations,
    'live_agents',live_agents,'canonical_fresh',canonical_fresh,
    'verified_external_revenue_usd',verified_revenue,
    'external_effect_runs',external_effect_runs,'no_external_effect_runs',no_effect_runs,
    'owner_action_required',owner_action_required,'owner_action',owner_action,
    'plan_created',plan_created,'market_lanes_touched',lanes,'first_dollar_touched',first_dollar,
    'woken_waits',wake_count,'closure',closure,'taskmarket_watch',tm_watch,'makefun_watch',mf_watch,
    'canonical_reconcile',canonical_reconcile,'dispatch_reconcile',dispatch_reconcile,
    'business_heal',business_heal,'technical_heal',technical_heal,
    'ceo_review',ceo_review,'watchdog',watchdog,'dispatched',dispatched
  );
  return result;
end
$function$;

insert into osa_brain.policies(policy_key,description,policy,risk_level,requires_human,source,active)
values(
  'full_autonomy_supervisor_v1',
  'Unified OSA autonomy supervisor: detect missing links, repair or reroute failures, execute bounded paid-work lanes, follow external effects through acceptance/claim/settlement, and interrupt Omar only for intrinsically owner-only actions.',
  jsonb_build_object(
    'cycle_minutes',10,
    'completion_chain',jsonb_build_array('discover','qualify','execute','external_effect_verify','acceptance_or_revision','claim','canonical_settlement'),
    'invariants',jsonb_build_array(
      'live executor quorum','fresh canonical revenue truth','no repeated unchanged NO_EXTERNAL_EFFECT beyond two cycles',
      'fresh runtime/code failures receive self-heal','verified submissions receive status/claim watchers',
      'owner escalation only when intrinsically owner-only'
    ),
    'owner_only_examples',jsonb_build_array('KYC identity proof','2FA challenge','new binding legal terms','revoked credential that only owner can reauthorize'),
    'financial_boundary','No arbitrary transfer, debt, credit, or unbounded spending. Existing bounded marketplace policies remain authoritative.',
    'psychiatry_separate',true
  ),
  'medium',false,'full_autonomy_upgrade_2026_12_08',true
)
on conflict(policy_key) do update set
  description=excluded.description,policy=excluded.policy,risk_level=excluded.risk_level,
  requires_human=excluded.requires_human,source=excluded.source,active=true,updated_at=now();

do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname='osa-company-full-autonomy-supervisor';
exception when others then null;
end $$;

select cron.schedule(
  'osa-company-full-autonomy-supervisor',
  '6,16,26,36,46,56 * * * *',
  $cron$select osa_company.full_autonomy_cycle((now() at time zone 'Africa/Cairo')::date);$cron$
);
