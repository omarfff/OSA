-- OSA CEO autonomous missing-link loop — canonical production snapshot 2026-12-08
-- Psychiatry is explicitly excluded. Revenue means only verified external settlement.
-- Read back from the live database after production verification.

CREATE OR REPLACE FUNCTION osa_company.reconcile_revenue_capability_gaps(p_date date DEFAULT ((now() AT TIME ZONE 'Africa/Cairo'::text))::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  r record;
  touched integer := 0;
  taskmarket_gap boolean := false;
  superteam_gap boolean := false;
  github_auth_gap boolean := false;
  github_auth_current boolean := false;
  makefun_lane_ready boolean := false;
  alternate_lane_ready boolean := false;
  hard_capability_gap boolean := false;
  binary_gap boolean := false;
  external_write_gap boolean := false;
  research_gap boolean := false;
  gap_summary text;
begin
  select exists(
    select 1 from osa_company.tasks t
    where t.plan_date=p_date
      and t.task_key='engineering.market.write_auth'
      and t.state='succeeded'
      and coalesce((t.evidence->>'github_auth_verified')::boolean,false)=true
      and nullif(t.evidence->>'github_auth_verified_at','')::timestamptz > now()-interval '24 hours'
  ) into github_auth_current;

  select exists(
    select 1 from osa_company.tasks t
    where t.plan_date=p_date
      and t.task_key='revenue.market.makefun'
      and t.state in ('queued','in_progress','waiting','blocked','succeeded')
      and coalesce((t.evidence->>'prefer_zero_fee')::boolean,true)=true
  ) into makefun_lane_ready;

  alternate_lane_ready := github_auth_current or makefun_lane_ready;

  for r in
    select t.id,t.task_key,t.title,t.priority,t.state,t.evidence,t.blocked_reason,
           v.id as vps_task_id,
           coalesce(v.stdout,'')||E'
'||coalesce(v.stderr,'')||E'
'||coalesce(v.last_error,'') as out
    from osa_company.tasks t
    left join public.osa_vps_tasks v
      on v.id::text=coalesce(t.evidence->>'dispatch_last_vps_task_id',t.evidence->>'dispatch_vps_task_id')
    where t.plan_date=p_date
      and t.division_id='revenue'
      and t.priority>=95
      and t.state in ('queued','in_progress','blocked','waiting')
  loop
    if r.out ilike '%no_safe_executable_candidate%' then taskmarket_gap:=true; end if;
    if r.out ilike '%no_safe_executable_superteam_candidate%' then superteam_gap:=true; end if;
    if not github_auth_current and (
      r.out ilike '%github_authenticated%false%'
      or r.out ilike '%authenticated_write_available%false%'
    ) then github_auth_gap:=true; end if;
    if r.out ilike '%unsupported_binary_deliverable%' then binary_gap:=true; end if;
    if r.out ilike '%account_or_external_write_required%' then external_write_gap:=true; end if;
    if r.out ilike '%research_requires_explicit_public_urls%' then research_gap:=true; end if;

    if r.out ilike '%NO_EXTERNAL_EFFECT%'
       or r.out ilike '%no_safe_executable_candidate%'
       or r.out ilike '%no_safe_executable_superteam_candidate%'
    then
      update osa_company.tasks
      set evidence=coalesce(evidence,'{}'::jsonb)||jsonb_build_object(
            'business_self_heal_class',
              case when alternate_lane_ready then 'market_fit_gap_switch_lane' else 'capability_or_market_fit_gap' end,
            'business_self_heal_at',now(),
            'market_absence_proven',false,
            'requires_alternate_paid_lane',true,
            'alternate_lane_ready',alternate_lane_ready
          ),
          updated_at=now()
      where id=r.id;
      touched:=touched+1;
    end if;
  end loop;

  hard_capability_gap :=
    github_auth_gap
    or (
      not alternate_lane_ready
      and (binary_gap or external_write_gap or research_gap)
    );

  gap_summary := concat_ws('; ',
    case when taskmarket_gap then 'TaskMarket current candidates do not fit the bounded worker' end,
    case when superteam_gap then 'Superteam currently has no agent-executable candidate' end,
    case when binary_gap then 'TaskMarket binary/image/design deliverables exceed current worker capability' end,
    case when external_write_gap then 'some TaskMarket work requires external publishing/account writes' end,
    case when research_gap then 'some TaskMarket work requires open-ended public research' end,
    case when github_auth_gap then 'GitHub bounty authenticated write path unavailable' end,
    case when alternate_lane_ready and not hard_capability_gap then 'alternate paid lane is ready; switch lane instead of expanding capability before first revenue' end
  );

  if hard_capability_gap then
    insert into osa_company.tasks(
      plan_date,task_key,division_id,assigned_to,reports_to,title,objective,
      priority,state,source,source_ref,evidence_required,evidence
    ) values(
      p_date,'engineering.revenue_execution_capability_gap','engineering',
      'mgr.engineering','ceo.omar-executive',
      'Self-heal revenue execution capability gaps',
      'Repair the internal execution gap that blocks all currently viable paid lanes. Do not weaken KYC, identity, secret, payment, or platform-term protections. Verify the repaired lane with a fresh external-effect attempt.',
      100,'queued','business_self_heal','revenue_execution_gap',true,
      jsonb_build_object(
        'gap_summary',coalesce(nullif(gap_summary,''),'external-effect gap detected'),
        'taskmarket_gap',taskmarket_gap,'superteam_gap',superteam_gap,
        'github_auth_gap',github_auth_gap,'github_auth_current',github_auth_current,
        'makefun_lane_ready',makefun_lane_ready,'alternate_lane_ready',alternate_lane_ready,
        'hard_capability_gap',hard_capability_gap,
        'binary_capability_gap',binary_gap,
        'external_write_capability_gap',external_write_gap,
        'generic_research_gap',research_gap,
        'market_absence_proven',false,
        'created_by','osa_company.reconcile_revenue_capability_gaps',
        'created_at',now()
      )
    )
    on conflict(plan_date,task_key) do update set
      priority=100,
      state=case when osa_company.tasks.state='succeeded' then 'queued' else osa_company.tasks.state end,
      objective=excluded.objective,
      evidence=osa_company.tasks.evidence||excluded.evidence,
      blocked_reason=null,
      updated_at=now();
  elsif exists(
    select 1 from osa_company.tasks
    where plan_date=p_date and task_key='engineering.revenue_execution_capability_gap'
  ) then
    update osa_company.tasks
    set priority=60,
        state='waiting',
        blocked_reason='Deferred before first verified revenue: alternate paid lane is executable; switch lane instead of expanding capability.',
        evidence=coalesce(evidence,'{}'::jsonb)||jsonb_build_object(
          'hard_capability_gap',false,
          'alternate_lane_ready',alternate_lane_ready,
          'deferred_for_revenue_focus',true,
          'deferred_at',now()
        ),
        updated_at=now()
    where plan_date=p_date and task_key='engineering.revenue_execution_capability_gap'
      and state not in ('cancelled','succeeded');
  end if;

  insert into osa_company.company_events(event_type,agent_key,division_id,outcome,payload)
  values(
    'business_self_heal_gap_evaluated','ceo.omar-executive','engineering',
    case when hard_capability_gap then 'capability_repair' else 'switch_lane' end,
    jsonb_build_object(
      'plan_date',p_date,'gap_summary',gap_summary,'tasks_touched',touched,
      'taskmarket_gap',taskmarket_gap,'superteam_gap',superteam_gap,
      'github_auth_gap',github_auth_gap,'github_auth_current',github_auth_current,
      'makefun_lane_ready',makefun_lane_ready,'alternate_lane_ready',alternate_lane_ready,
      'hard_capability_gap',hard_capability_gap,
      'binary_gap',binary_gap,'external_write_gap',external_write_gap,'research_gap',research_gap,
      'market_absence_proven',false,'at',now()
    )
  );

  return jsonb_build_object(
    'tasks_touched',touched,
    'taskmarket_gap',taskmarket_gap,
    'superteam_gap',superteam_gap,
    'github_auth_gap',github_auth_gap,
    'github_auth_current',github_auth_current,
    'makefun_lane_ready',makefun_lane_ready,
    'alternate_lane_ready',alternate_lane_ready,
    'hard_capability_gap',hard_capability_gap,
    'binary_gap',binary_gap,
    'external_write_gap',external_write_gap,
    'research_gap',research_gap,
    'gap_summary',gap_summary
  );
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
  from public.osa_vps_tasks v
  where ((v.requested_at at time zone 'Africa/Cairo')::date)=p_date
    and v.state='succeeded'
    and (
      coalesce(v.stdout,'') ~* '"external_(effect|verified)"[[:space:]]*:[[:space:]]*true'
      or coalesce(v.stdout,'') ~* '"(submission_id|claim_id|delivery_id|transaction_hash|settlement_tx)"[[:space:]]*:[[:space:]]*"[^"]+"'
      or coalesce(v.stdout,'') ilike '%competition_entry_submitted%'
      or coalesce(v.stdout,'') ilike '%external_bounty_attempt_created%'
    );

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

insert into osa_brain.policies(policy_key,description,policy,risk_level,requires_human,source,active)
values(
 'ceo_daily_missing_link_loop_v1',
 'CEO must independently identify and close the highest-value missing link every day instead of waiting for Omar or counting internal activity as success.',
 jsonb_build_object(
   'questions',jsonb_build_array(
     'Where is the verified money?','What externally changed today?','What is missing between activity and payment?',
     'Am I repeating a failed pattern?','Which alternate paid lane is executable now?',
     'What can the company repair itself?','Is an owner-only action truly required?'
   ),
   'loop',jsonb_build_array('observe','diagnose','assign','repair_or_switch_lane','verify_external_effect','follow_up','verify_settlement','learn'),
   'repeat_threshold',2,
   'success_definition','canonical settled external revenue; intermediate submissions/placements remain pipeline evidence only',
   'owner_interrupt_policy','Only for intrinsically owner-only actions; request exactly one action.',
   'psychiatry_excluded',true
 ),
 'medium',false,'owner_directive_2026_12_08',true
)
on conflict(policy_key) do update set
 description=excluded.description,policy=excluded.policy,risk_level=excluded.risk_level,
 requires_human=excluded.requires_human,source=excluded.source,active=true,updated_at=now();

select cron.schedule(
 'osa-company-ceo-self-review',
 '7 2,10,18 * * *',
 $cron$select osa_company.ceo_self_review_cycle((now() at time zone 'Africa/Cairo')::date);$cron$
);
