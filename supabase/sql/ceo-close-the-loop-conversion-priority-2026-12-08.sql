-- CEO close-the-loop conversion priority — 2026-12-08
-- Applied live as migration ceo_close_the_loop_conversion_priority_20261208.
-- Psychiatry remains separate.

do $$
declare
  d text;
  old_block text := $old$
  allocation:=osa_company.ceo_allocate_work(p_date);
  watchdog:=osa_company.execution_watchdog(p_date);
  perform osa_company.reconcile_incident_dispatches(p_date);
  dispatched:=osa_company.dispatch_incidents(p_date,5);
$old$;
  new_block text := $new$
  allocation:=osa_company.ceo_allocate_work(p_date);

  if verified_revenue=0 and external_effect_runs>0 then
    update osa_company.tasks
    set priority=100,
        evidence=coalesce(evidence,'{}'::jsonb)||jsonb_build_object(
          'ceo_conversion_priority',true,
          'ceo_conversion_priority_at',now(),
          'completion_chain',jsonb_build_array(
            'external effect verified',
            'external status checked',
            'revision/acceptance handled if permitted',
            'claim attempted when eligible',
            'canonical settlement verified'
          )
        ),
        updated_at=now()
    where plan_date=p_date
      and task_key='revenue.follow_up_external_effect';

    update osa_company.tasks
    set priority=least(priority,75),
        evidence=coalesce(evidence,'{}'::jsonb)||jsonb_build_object(
          'ceo_temporarily_deprioritized_for_conversion',true,
          'reason','A real external effect already exists today; convert it toward acceptance/settlement before repeating generic scans.',
          'deprioritized_at',now()
        ),
        updated_at=now()
    where plan_date=p_date
      and task_key in ('revenue.advance_best','revenue.daily_pipeline_accountability')
      and state in ('queued','blocked','in_progress');

    update osa_company.agents
    set metadata=coalesce(metadata,'{}'::jsonb)||jsonb_build_object(
      'post_external_effect_rule','Prioritize acceptance/revision/claim/settlement over generic market scanning until settlement or a time-bound external wait is verified.',
      'post_external_effect_rule_updated_at',now()
    ),updated_at=now()
    where agent_key='ceo.omar-executive';
  end if;

  watchdog:=osa_company.execution_watchdog(p_date);
  perform osa_company.reconcile_incident_dispatches(p_date);
  dispatched:=osa_company.dispatch_incidents(p_date,5);
$new$;
begin
  select pg_get_functiondef('osa_company.ceo_self_review_cycle(date)'::regprocedure) into d;
  if position(old_block in d)=0 then
    raise exception 'ceo_self_review_cycle patch point not found';
  end if;
  d:=replace(d,old_block,new_block);
  execute d;
end $$;

insert into osa_brain.policies(policy_key,description,policy,risk_level,requires_human,source,active)
values(
  'ceo_close_the_loop_v1',
  'CEO must ask what is missing, repair or reroute repeated blockers, and close real external effects through acceptance/claim/settlement before rewarding more generic scanning.',
  jsonb_build_object(
    'daily_question','What is the single missing link between current activity and verified money?',
    'repeat_limit',2,
    'after_repeat',jsonb_build_array('repair capability','switch independent cash lane','raise one exact owner-only action'),
    'post_external_effect_priority',jsonb_build_array('status','revision_or_acceptance','claim','canonical_settlement'),
    'activity_is_not_success',true,
    'owner_interrupt_rule','Only one exact owner-only action may be requested; otherwise CEO must continue autonomously.',
    'revenue_truth','Only canonical settled external payment counts'
  ),
  'medium',false,'ceo_autonomous_gap_loop_2026_12_08',true
)
on conflict(policy_key) do update set
  description=excluded.description,policy=excluded.policy,risk_level=excluded.risk_level,
  requires_human=excluded.requires_human,source=excluded.source,active=true,updated_at=now();

update osa_company.agents
set metadata=coalesce(metadata,'{}'::jsonb)||jsonb_build_object(
  'close_the_loop_policy','ceo_close_the_loop_v1',
  'ask_what_is_missing_daily',true,
  'repeat_blocker_limit',2,
  'must_continue_without_owner_if_not_owner_only',true,
  'must_finish_to_settlement_when_possible',true,
  'updated_at',now()
),updated_at=now()
where agent_key='ceo.omar-executive';
