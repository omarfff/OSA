-- OSA Brain trust semantics + business self-heal repair — 2026-12-06
-- Canonical source for live migration repair_brain_trust_and_business_self_heal_20261206.
-- Psychiatry remains explicitly separate.

do $$
declare d text;
begin
  select pg_get_functiondef('osa_company.ceo_memory_brief(integer,integer)'::regprocedure) into d;
  d := replace(d,
    '=== APPROVED INTERNAL TOOLS ===',
    '=== PRODUCTION-APPROVED INTERNAL TOOLS ===');
  d := replace(d,
    'and t.trust_tier in (''approved'',''sandbox_verified'')',
    'and t.trust_tier in (''approved'',''production'',''promoted'',''trusted'')');
  execute d;

  select pg_get_functiondef('osa_company.reconcile_internal_governance_tasks(date)'::regprocedure) into d;
  d := replace(d,
    'trust_tier in (''sandbox_verified'',''production'',''promoted'',''trusted'')',
    'trust_tier in (''approved'',''production'',''promoted'',''trusted'')');
  d := replace(d, '''verified_tools'',tool_summary', '''approved_tools'',tool_summary');
  d := replace(d,
    '''policy'',''Prefer executable paid demand over tool accumulation; sandbox-verified tools stay on-demand unless buyer/delivery need justifies promotion.''',
    '''policy'',''Only approved/production/promoted/trusted tools are production-routable. sandbox_verified means test evidence only and is not approval.''');
  execute d;
end $$;

create or replace function osa_company.dispatch_business_blocker(p_stdout text)
returns text language sql immutable set search_path to ''
as $function$
  select case
    when coalesce(p_stdout,'') ilike '%no_safe_executable_candidate%'
     and coalesce(p_stdout,'') ilike '%no_safe_executable_superteam_candidate%'
      then 'No currently executable TaskMarket or Superteam task passed OSA capability/safety gates. Continue other worldwide paid-work lanes and remediate local capability gaps; do not treat this as market absence.'
    when coalesce(p_stdout,'') ilike '%superteam_agent_credential_missing%'
     and coalesce(p_stdout,'') ilike '%no_safe_executable_candidate%'
      then 'No safe executable TaskMarket candidate in the current live set; Superteam authenticated submission is unavailable.'
    when coalesce(p_stdout,'') ilike '%superteam_agent_credential_missing%'
      then 'Superteam authenticated submission is unavailable.'
    when coalesce(p_stdout,'') ilike '%no_safe_executable_superteam_candidate%'
      then 'No safe executable Superteam candidate in the current live set.'
    when coalesce(p_stdout,'') ilike '%no_safe_executable_candidate%'
      then 'No safe executable TaskMarket candidate in the current live set.'
    when coalesce(p_stdout,'') ilike '%all_market_sources_failed%'
      then 'All configured market discovery sources failed during this run.'
    else 'Execution completed without a verified external effect.'
  end
$function$;

create or replace function osa_company.reconcile_revenue_capability_gaps(
  p_date date default ((now() at time zone 'Africa/Cairo')::date)
)
returns jsonb language plpgsql set search_path to ''
as $function$
declare
  r record; touched integer := 0;
  taskmarket_gap boolean := false; superteam_gap boolean := false;
  github_auth_gap boolean := false; binary_gap boolean := false;
  external_write_gap boolean := false; research_gap boolean := false;
  gap_summary text;
begin
  for r in
    select t.id,t.task_key,t.title,t.priority,t.state,t.evidence,t.blocked_reason,
           v.id as vps_task_id,
           coalesce(v.stdout,'')||E'\n'||coalesce(v.stderr,'')||E'\n'||coalesce(v.last_error,'') as out
    from osa_company.tasks t
    left join public.osa_vps_tasks v
      on v.id::text=coalesce(t.evidence->>'dispatch_last_vps_task_id',t.evidence->>'dispatch_vps_task_id')
    where t.plan_date=p_date and t.division_id='revenue' and t.priority>=95
      and t.state in ('queued','in_progress','blocked','waiting')
  loop
    if r.out ilike '%no_safe_executable_candidate%' then taskmarket_gap:=true; end if;
    if r.out ilike '%no_safe_executable_superteam_candidate%' then superteam_gap:=true; end if;
    if r.out ilike '%github_authenticated%false%' or r.out ilike '%authenticated_write_available%false%' then github_auth_gap:=true; end if;
    if r.out ilike '%unsupported_binary_deliverable%' then binary_gap:=true; end if;
    if r.out ilike '%account_or_external_write_required%' then external_write_gap:=true; end if;
    if r.out ilike '%research_requires_explicit_public_urls%' then research_gap:=true; end if;

    if r.out ilike '%NO_EXTERNAL_EFFECT%'
       or r.out ilike '%no_safe_executable_candidate%'
       or r.out ilike '%no_safe_executable_superteam_candidate%'
    then
      update osa_company.tasks set
        evidence=coalesce(evidence,'{}'::jsonb)||jsonb_build_object(
          'business_self_heal_class','capability_or_market_fit_gap',
          'business_self_heal_at',now(),'market_absence_proven',false,
          'requires_alternate_paid_lane',true),
        updated_at=now()
      where id=r.id;
      touched:=touched+1;
    end if;
  end loop;

  gap_summary := concat_ws('; ',
    case when taskmarket_gap then 'TaskMarket live work exists but current candidates fail local execution/capability gates' end,
    case when superteam_gap then 'Superteam currently has no agent-executable candidate' end,
    case when binary_gap then 'binary/image/design deliverable capability missing from TaskMarket worker' end,
    case when external_write_gap then 'authorized external publishing/account-write capability missing for some tasks' end,
    case when research_gap then 'generic public-web research path is not available to TaskMarket worker when buyer gives no explicit URL' end,
    case when github_auth_gap then 'GitHub bounty authenticated write path unavailable' end
  );

  if touched>0 or github_auth_gap then
    insert into osa_company.tasks(
      plan_date,task_key,division_id,assigned_to,reports_to,title,objective,
      priority,state,source,source_ref,evidence_required,evidence
    ) values(
      p_date,'engineering.revenue_execution_capability_gap','engineering',
      'mgr.engineering','ceo.omar-executive','Self-heal revenue execution capability gaps',
      'Repair the internal execution gap that prevents already-visible paid work from reaching a verified submission. Do not weaken KYC, identity, secret, payment, or platform-term protections. Prefer adding a verified capability or switching to another executable global paid lane over repeatedly retrying an incompatible task.',
      100,'queued','business_self_heal','revenue_execution_gap',true,
      jsonb_build_object(
        'gap_summary',coalesce(nullif(gap_summary,''),'external-effect gap detected'),
        'taskmarket_gap',taskmarket_gap,'superteam_gap',superteam_gap,
        'github_auth_gap',github_auth_gap,'binary_capability_gap',binary_gap,
        'external_write_capability_gap',external_write_gap,'generic_research_gap',research_gap,
        'market_absence_proven',false,'created_by','osa_company.reconcile_revenue_capability_gaps',
        'created_at',now()
      )
    )
    on conflict(plan_date,task_key) do update set
      priority=100,
      state=case when osa_company.tasks.state='succeeded' then 'queued' else osa_company.tasks.state end,
      objective=excluded.objective,evidence=osa_company.tasks.evidence||excluded.evidence,
      blocked_reason=null,updated_at=now();

    insert into osa_company.company_events(event_type,agent_key,division_id,outcome,payload)
    values('business_self_heal_gap_detected','ceo.omar-executive','engineering','action_required',
      jsonb_build_object('plan_date',p_date,'gap_summary',gap_summary,'tasks_touched',touched,
        'taskmarket_gap',taskmarket_gap,'superteam_gap',superteam_gap,'github_auth_gap',github_auth_gap,
        'binary_gap',binary_gap,'external_write_gap',external_write_gap,'research_gap',research_gap,
        'market_absence_proven',false,'at',now()));
  end if;

  return jsonb_build_object(
    'tasks_touched',touched,'taskmarket_gap',taskmarket_gap,'superteam_gap',superteam_gap,
    'github_auth_gap',github_auth_gap,'binary_gap',binary_gap,'external_write_gap',external_write_gap,
    'research_gap',research_gap,'gap_summary',gap_summary);
end
$function$;

insert into osa_brain.policies(policy_key,description,policy,risk_level,requires_human,source,active)
values(
  'business_self_heal_v1',
  'Convert repeated external-effect failures into deterministic capability remediation and alternate-market routing instead of silently excluding them from self-heal.',
  jsonb_build_object(
    'technical_failure','existing code/runtime self-healer',
    'business_no_effect','capability-gap reconciliation + alternate global paid lane',
    'market_absence_rule','No market may be called empty merely because one worker cannot execute its current candidates.',
    'do_not_weaken',jsonb_build_array('KYC','identity','secret protection','payment authorization','platform terms'),
    'revenue_truth','Only settled external payment counts'),
  'medium',false,'root_cause_audit_2026_12_06',true
)
on conflict(policy_key) do update set description=excluded.description,policy=excluded.policy,
  risk_level=excluded.risk_level,requires_human=excluded.requires_human,source=excluded.source,
  active=true,updated_at=now();

insert into osa_brain.lessons(
  lesson_key,summary,evidence_count,success_count,failure_count,score,confidence,
  metadata,first_event_at,last_event_at
)
values(
 'revenue.worker_ineligibility_is_not_market_absence',
 'A live paid market can contain real work while the current OSA worker cannot execute it. Treat no-safe-candidate as a capability/fit signal, not proof that no paid work exists; switch lanes or repair a bounded capability.',
 1,1,0,1,0.99,jsonb_build_object('scope','company','audit_date','2026-12-06','psychiatry_excluded',true),now(),now()
)
on conflict(lesson_key) do update set summary=excluded.summary,
  evidence_count=osa_brain.lessons.evidence_count+1,success_count=osa_brain.lessons.success_count+1,
  score=1,confidence=greatest(osa_brain.lessons.confidence,0.99),
  metadata=osa_brain.lessons.metadata||excluded.metadata,last_event_at=now(),updated_at=now();

update osa_company.company_state set metadata=metadata||jsonb_build_object(
  'brain_trust_semantics',jsonb_build_object(
    'fixed_at',now(),'production_routable_tiers',jsonb_build_array('approved','production','promoted','trusted'),
    'sandbox_verified_means','test evidence only; not production approval'),
  'business_self_heal',jsonb_build_object(
    'enabled',true,'fixed_at',now(),
    'rule','NO_EXTERNAL_EFFECT becomes capability remediation/alternate-market routing, not an ignored code-heal case')
),updated_at=now() where singleton=true;

select osa_company.reconcile_revenue_capability_gaps((now() at time zone 'Africa/Cairo')::date);
select osa_company.reconcile_internal_governance_tasks((now() at time zone 'Africa/Cairo')::date);
