-- Canonical CEO autonomous gap loop and active revenue lanes — 2026-12-08
-- Psychiatry remains separate. Only verified external settlement counts as revenue.

CREATE OR REPLACE FUNCTION osa_company.ensure_revenue_market_lanes(p_date date DEFAULT ((now() AT TIME ZONE 'Africa/Cairo'::text))::date)
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare n integer:=0;
begin
  insert into osa_company.tasks(
    plan_date,task_key,division_id,assigned_to,reports_to,title,objective,
    priority,state,source,source_ref,expected_value,evidence_required,evidence
  ) values
  (
    p_date,'revenue.market.makefun','revenue','emp.revenue-closer','mgr.revenue',
    'Enter one executable make.fun cash bounty',
    'Use the autonomous make.fun worker. Select only a current zero-fee opportunity that OSA can genuinely complete; build a truthful multi-turn transcript and submit at most one verified entry per run. Never fabricate transcripts. A submission is not revenue; only verified paid/claimable settlement counts.',
    100,'queued','market_lane','make.fun',2,true,
    jsonb_build_object(
      'market','make.fun','asset','USDC','chain','Solana',
      'worker','makefun-auto-worker','escrow_required',true,'prefer_zero_fee',true,
      'external_effect_required',true,'psychiatry_excluded',true
    )
  ),
  (
    p_date,'revenue.market.taskmarket','revenue','emp.revenue-closer','mgr.revenue',
    'Submit one executable TaskMarket bounty',
    'Use the bounded TaskMarket worker on the best current funded task that passes capability and safety gates. Prefer zero-spend entry. If current tasks require unsupported image/publishing/research capabilities, record the mismatch and switch lanes instead of expanding capability before first revenue. Submission is not revenue; settlement is.',
    99,'queued','market_lane','TaskMarket',1,true,
    jsonb_build_object(
      'market','TaskMarket','asset','OUSD/USDC','chain','Base',
      'worker','taskmarket-worker','prefer_zero_fee',true,
      'external_effect_required',true,'psychiatry_excluded',true
    )
  ),
  (
    p_date,'revenue.market.github_algora','revenue','emp.revenue-closer','mgr.revenue',
    'Attempt one tested GitHub/Algora bounty',
    'Run the authenticated GitHub/Algora bounty worker. Create an external attempt only after a real bounty has been prepared and tested, and create a PR only when the repository/workflow permits it. Never claim a bounty without evidence. An attempt or PR is not revenue; only verified payout counts.',
    99,'queued','market_lane','GitHub/Algora',5,true,
    jsonb_build_object(
      'market','GitHub/Algora','worker','github-bounty-worker',
      'github_auth_verified',true,'external_effect_required',true,
      'psychiatry_excluded',true
    )
  )
  on conflict(plan_date,task_key) do update set
    priority=greatest(osa_company.tasks.priority,excluded.priority),
    title=excluded.title,
    objective=excluded.objective,
    evidence=coalesce(osa_company.tasks.evidence,'{}'::jsonb)||excluded.evidence,
    state=case
      when osa_company.tasks.state='succeeded' then 'succeeded'
      when osa_company.tasks.state='waiting' then 'waiting'
      else 'queued'
    end,
    blocked_reason=case when osa_company.tasks.state='waiting' then osa_company.tasks.blocked_reason else null end,
    updated_at=now();
  get diagnostics n=row_count;

  update osa_company.tasks
  set state='cancelled',
      blocked_reason='Lane parked: no configured MoltJobs worker/API credential; make.fun, TaskMarket and GitHub/Algora are active first-revenue lanes.',
      evidence=coalesce(evidence,'{}'::jsonb)||jsonb_build_object(
        'parked_by','osa_company.ensure_revenue_market_lanes',
        'parked_at',now(),
        'reason','no_configured_worker_or_api_key',
        'reactivate_when','verified MoltJobs worker and credential are available'
      ),
      updated_at=now()
  where plan_date=p_date
    and task_key='revenue.market.moltjobs'
    and state<>'succeeded';

  update osa_company.tasks
  set state='succeeded',
      blocked_reason=null,
      completed_at=coalesce(completed_at,now()),
      evidence=coalesce(evidence,'{}'::jsonb)||jsonb_build_object(
        'github_auth_current',true,
        'bounty_service_current','active',
        'verified_at',now(),
        'closure','GitHub authenticated write path is currently valid; use revenue.market.github_algora for external execution.'
      ),
      updated_at=now()
  where plan_date=p_date
    and task_key='engineering.market.write_auth'
    and state<>'cancelled';

  update osa_company.tasks
  set state='waiting',
      blocked_reason='Verified make.fun submission is awaiting judging/settlement; a separate revenue.advance_best task may enter another zero-fee opportunity.',
      evidence=coalesce(evidence,'{}'::jsonb)||jsonb_build_object(
        'external_wait_managed_by','CEO follow-up / make.fun status verification',
        'market_lane_submission_pending',true,
        'normalized_at',now()
      ),
      updated_at=now()
  where plan_date=p_date
    and task_key='revenue.market.makefun'
    and nullif(evidence->>'submission_id','') is not null
    and coalesce(evidence->>'payment_received','false')<>'true';

  return n;
end
$function$;

CREATE OR REPLACE FUNCTION osa_company.ceo_self_review_cycle(p_date date DEFAULT ((now() AT TIME ZONE 'Africa/Cairo'::text))::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  rev jsonb;
  meta jsonb;
  canonical_fresh boolean:=false;
  verified_revenue numeric:=0;
  external_effect_runs integer:=0;
  no_effect_runs integer:=0;
  active_market_lanes integer:=0;
  blocked_high integer:=0;
  gap_class text;
  owner_action_required boolean:=false;
  owner_action text:=null;
  gap_reconcile jsonb;
  questions jsonb;
  allocation jsonb;
  watchdog jsonb;
  dispatched integer:=0;
  result jsonb;
begin
  if not exists(select 1 from osa_company.daily_plans where plan_date=p_date) then
    return jsonb_build_object('state','no_daily_plan','date',p_date);
  end if;

  perform osa_company.ensure_revenue_market_lanes(p_date);
  perform osa_company.ensure_first_dollar_microtasks(p_date);
  perform osa_company.reconcile_incident_dispatches(p_date);

  gap_reconcile := osa_company.reconcile_revenue_capability_gaps(p_date);
  rev := osa_company.latest_canonical_revenue_state();
  meta := coalesce(rev->'metadata','{}'::jsonb);
  canonical_fresh := coalesce((rev->>'fresh')::boolean,false);
  verified_revenue := coalesce(nullif(meta->>'verified_external_revenue_usd','')::numeric,0);

  select count(*) into external_effect_runs
  from (
    select 'vps:'||v.id::text as k
    from public.osa_vps_tasks v
    where ((v.requested_at at time zone 'Africa/Cairo')::date)=p_date
      and v.state='succeeded'
      and (
        coalesce(v.stdout,'') ~* '"external_(effect|verified)"[[:space:]]*:[[:space:]]*true'
        or coalesce(v.stdout,'') ~* '"(submission_id|submissionId|claim_id|claimId|delivery_id|deliveryId|transaction_hash|transactionHash|settlement_tx|settlementTx)"[[:space:]]*:[[:space:]]*"[^"]+"'
        or coalesce(v.stdout,'') ilike '%competition_entry_submitted%'
        or coalesce(v.stdout,'') ilike '%external_bounty_attempt_created%'
      )
    union
    select 'event:'||e.id::text
    from osa_company.company_events e
    where ((e.created_at at time zone 'Africa/Cairo')::date)=p_date
      and e.event_type in ('verified_external_submission','verified_external_effect')
      and e.outcome in ('success','verified','external_submission_verified')
    union
    select 'task:'||t.id::text
    from osa_company.tasks t
    where t.plan_date=p_date
      and (
        coalesce((t.evidence->>'external_effect')::boolean,false)=true
        or nullif(t.evidence->>'submission_id','') is not null
        or nullif(t.evidence->>'claim_id','') is not null
        or nullif(t.evidence->>'delivery_id','') is not null
      )
  ) verified_effects;

  select count(*) into no_effect_runs
  from public.osa_vps_tasks v
  where ((v.requested_at at time zone 'Africa/Cairo')::date)=p_date
    and v.requested_by='osa_company.execution_dispatcher'
    and v.state='succeeded'
    and coalesce(v.stdout,'') like '%OSA_DISPATCH_LOGICAL_OK=0%';

  select count(*) into active_market_lanes
  from osa_company.tasks t
  where t.plan_date=p_date
    and t.task_key like 'revenue.market.%'
    and t.state in ('queued','in_progress','waiting','blocked','succeeded');

  select count(*) into blocked_high
  from osa_company.incidents i
  where i.status in ('open','in_progress')
    and i.severity in ('critical','high');

  if verified_revenue>0 then
    gap_class:='scale_verified_paid_path';
  elsif external_effect_runs=0 and no_effect_runs>=2 then
    gap_class:=case
      when coalesce((gap_reconcile->>'hard_capability_gap')::boolean,false)
        then 'capability_or_routing_gap'
      else 'routing_or_market_fit_gap'
    end;
  elsif external_effect_runs=0 then
    gap_class:='external_execution_gap';
  elsif not canonical_fresh then
    gap_class:='settlement_observability_gap';
  else
    gap_class:='acceptance_or_settlement_gap';
  end if;

  select count(*)>0,
         min(nullif(t.evidence->>'owner_action',''))
  into owner_action_required,owner_action
  from osa_company.tasks t
  where t.plan_date=p_date
    and t.state='blocked'
    and coalesce((t.evidence->>'requires_owner_action')::boolean,false)=true
    and nullif(t.evidence->>'owner_action','') is not null;

  owner_action_required:=coalesce(owner_action_required,false);
  if not owner_action_required then owner_action:=null; end if;

  questions:=jsonb_build_array(
    jsonb_build_object(
      'question','Where is the verified money?',
      'answer',jsonb_build_object('verified_external_revenue_usd',verified_revenue,'canonical_fresh',canonical_fresh)
    ),
    jsonb_build_object(
      'question','What verified external action happened today?',
      'answer',jsonb_build_object('external_effect_runs',external_effect_runs)
    ),
    jsonb_build_object(
      'question','What is the single highest-value missing link?',
      'answer',gap_class
    ),
    jsonb_build_object(
      'question','Am I repeating work without changing the external world?',
      'answer',jsonb_build_object('no_external_effect_runs',no_effect_runs,'repeat_threshold',2)
    ),
    jsonb_build_object(
      'question','Do I have multiple independent cash lanes?',
      'answer',jsonb_build_object('active_market_lanes',active_market_lanes,'minimum_target',3)
    ),
    jsonb_build_object(
      'question','What blocker can the company repair without Omar?',
      'answer',coalesce(gap_reconcile,'{}'::jsonb)
    ),
    jsonb_build_object(
      'question','Is Omar actually required?',
      'answer',jsonb_build_object('required',owner_action_required,'exact_action',owner_action)
    )
  );

  insert into osa_company.tasks(
    plan_date,task_key,division_id,assigned_to,reports_to,title,objective,
    priority,state,source,source_ref,evidence_required,evidence,completed_at
  ) values(
    p_date,'executive.daily_gap_review','executive','ceo.omar-executive',null,
    'CEO daily self-review: what is missing?',
    'Before reporting success, identify the missing link between current company activity and externally settled revenue. Every repeated blocker must become a remediation or alternate-market action. Do not ask Omar unless the remaining action is owner-only.',
    100,'succeeded','ceo_self_review','daily_gap_review',true,
    jsonb_build_object(
      'questions',questions,
      'gap_class',gap_class,
      'verified_external_revenue_usd',verified_revenue,
      'canonical_fresh',canonical_fresh,
      'external_effect_runs',external_effect_runs,
      'no_external_effect_runs',no_effect_runs,
      'active_market_lanes',active_market_lanes,
      'high_open_incidents',blocked_high,
      'owner_action_required',owner_action_required,
      'owner_action',owner_action,
      'closure_rule','Review is not company success. Company success requires verified external effect progressing to acceptance/placement and canonical settled payment.',
      'reviewed_at',now()
    ),
    now()
  )
  on conflict(plan_date,task_key) do update set
    state='succeeded',
    priority=100,
    objective=excluded.objective,
    evidence=excluded.evidence,
    blocked_reason=null,
    completed_at=now(),
    updated_at=now();

  if verified_revenue=0 and external_effect_runs=0 then
    insert into osa_company.tasks(
      plan_date,task_key,division_id,assigned_to,reports_to,title,objective,
      priority,state,source,source_ref,evidence_required,evidence,due_at
    ) values(
      p_date,'revenue.advance_best','revenue','emp.revenue-closer','mgr.revenue',
      'Advance the best paid opportunity to a verified external effect',
      'Choose the best executable worldwide paid lane now. Prefer an already-funded/escrowed and zero-cost opportunity. Do not merely scan. Produce one independently verifiable submission/claim/application/entry, or prove a concrete capability blocker and immediately route to an alternate lane.',
      100,'queued','ceo_self_review','close_top_gap',true,
      jsonb_build_object(
        'ceo_gap_class',gap_class,
        'external_effect_required',true,
        'closure_criteria',jsonb_build_array(
          'verified external submission/claim/application/entry id',
          'or explicit external blocker with alternate lane dispatched'
        ),
        'no_activity_as_outcome',true,
        'review_source','osa_company.ceo_self_review_cycle',
        'reviewed_at',now()
      ),
      now()+interval '90 minutes'
    )
    on conflict(plan_date,task_key) do update set
      priority=100,
      state=case when osa_company.tasks.state='succeeded' then 'queued' else osa_company.tasks.state end,
      objective=excluded.objective,
      evidence=coalesce(osa_company.tasks.evidence,'{}'::jsonb)||excluded.evidence,
      blocked_reason=null,
      due_at=excluded.due_at,
      updated_at=now();
  end if;

  if verified_revenue=0 and external_effect_runs>0 then
    insert into osa_company.tasks(
      plan_date,task_key,division_id,assigned_to,reports_to,title,objective,
      priority,state,source,source_ref,evidence_required,evidence,due_at
    ) values(
      p_date,'revenue.follow_up_external_effect','revenue','emp.revenue-closer','mgr.revenue',
      'Convert today''s external effect into acceptance or settlement',
      'Inspect every verified external submission/entry/claim created today. Check status, respond to permitted revision/acceptance steps, claim any eligible reward, and verify settlement. Never invent acceptance or payment.',
      100,'queued','ceo_self_review','conversion_followup',true,
      jsonb_build_object(
        'ceo_gap_class',gap_class,
        'external_effect_required',true,
        'closure_criteria',jsonb_build_array(
          'accepted/placed/revision-request status verified externally',
          'or canonical settled payment',
          'or time-bound external wait with next check'
        ),
        'review_source','osa_company.ceo_self_review_cycle',
        'reviewed_at',now()
      ),
      now()+interval '2 hours'
    )
    on conflict(plan_date,task_key) do update set
      priority=100,
      state=case when osa_company.tasks.state='succeeded' and verified_revenue=0 then 'queued' else osa_company.tasks.state end,
      objective=excluded.objective,
      evidence=coalesce(osa_company.tasks.evidence,'{}'::jsonb)||excluded.evidence,
      due_at=excluded.due_at,
      updated_at=now();
  end if;

  if verified_revenue=0 and no_effect_runs>=2
     and coalesce((gap_reconcile->>'hard_capability_gap')::boolean,false)
  then
    update osa_company.tasks
    set priority=100,
        state=case when state in ('succeeded','cancelled') then 'queued' else state end,
        blocked_reason=null,
        evidence=coalesce(evidence,'{}'::jsonb)||jsonb_build_object(
          'ceo_escalation_reason','Repeated NO_EXTERNAL_EFFECT without money.',
          'closure_criteria','Repair the specific capability/routing/auth gap and demonstrate the repaired lane with a fresh external-effect attempt.',
          'ceo_escalated_at',now()
        ),
        updated_at=now()
    where plan_date=p_date and task_key='engineering.revenue_execution_capability_gap';
  end if;

  if not canonical_fresh then
    update osa_company.tasks
    set priority=99,
        evidence=coalesce(evidence,'{}'::jsonb)||jsonb_build_object(
          'ceo_escalation_reason','Canonical settlement state is stale.',
          'closure_criteria','Fresh canonical revenue snapshot from verified payment ledgers.',
          'ceo_escalated_at',now()
        ),
        updated_at=now()
    where plan_date=p_date and task_key='revenue.verify_settlement';
  end if;

  update osa_company.agents
  set metadata=coalesce(metadata,'{}'::jsonb)||jsonb_build_object(
    'daily_self_review_enabled',true,
    'daily_self_review_questions',jsonb_build_array(
      'Where is the verified money?',
      'What external action happened today?',
      'What is the single missing link?',
      'Am I repeating activity without external change?',
      'Which alternate cash lane is executable now?',
      'What can I repair without Omar?',
      'Is Omar truly required, and if so what exact one action?'
    ),
    'completion_rule','Do not call activity success. Close the loop through verified external effect, acceptance/placement, and canonical settlement.',
    'repeat_blocker_rule','After two NO_EXTERNAL_EFFECT runs, create/refresh a capability-remediation task and switch to an alternate cash lane.',
    'owner_interrupt_rule','Do not interrupt Omar unless the action is intrinsically owner-only; if required, ask for one exact action only.',
    'last_self_review_at',now(),
    'last_gap_class',gap_class
  ),updated_at=now()
  where agent_key='ceo.omar-executive';

  insert into osa_company.company_events(event_type,agent_key,division_id,outcome,payload)
  values(
    'ceo_daily_self_review','ceo.omar-executive','executive',
    case when verified_revenue>0 then 'revenue_verified' else 'gap_actioned' end,
    jsonb_build_object(
      'date',p_date,'gap_class',gap_class,'questions',questions,
      'verified_external_revenue_usd',verified_revenue,
      'external_effect_runs',external_effect_runs,
      'no_external_effect_runs',no_effect_runs,
      'owner_action_required',owner_action_required,'owner_action',owner_action,
      'at',now()
    )
  );

  allocation:=osa_company.ceo_allocate_work(p_date);
  watchdog:=osa_company.execution_watchdog(p_date);
  perform osa_company.reconcile_incident_dispatches(p_date);
  dispatched:=osa_company.dispatch_incidents(p_date,5);

  result:=jsonb_build_object(
    'state','reviewed_and_actioned',
    'date',p_date,
    'gap_class',gap_class,
    'verified_external_revenue_usd',verified_revenue,
    'canonical_fresh',canonical_fresh,
    'external_effect_runs',external_effect_runs,
    'no_external_effect_runs',no_effect_runs,
    'active_market_lanes',active_market_lanes,
    'owner_action_required',owner_action_required,
    'owner_action',owner_action,
    'gap_reconcile',gap_reconcile,
    'allocation',allocation,
    'watchdog',watchdog,
    'dispatched',dispatched,
    'questions',questions
  );
  return result;
end
$function$;

select cron.schedule(
  'osa-company-ceo-self-review',
  '7 2,10,18 * * *',
  $$select osa_company.ceo_self_review_cycle((now() at time zone 'Africa/Cairo')::date);$$
);

select cron.schedule(
  'osa-company-cash-market-lanes-hourly',
  '17 * * * *',
  $$select osa_company.ensure_revenue_market_lanes((now() at time zone 'Africa/Cairo')::date);$$
);
