-- OSA cash-market diversification repair — 2026-12-06
-- Adds make.fun and MoltJobs as first-revenue lanes, preserves settlement-only revenue truth.
-- Psychiatry remains separate.

create or replace function osa_company.ensure_revenue_market_lanes(
  p_date date default ((now() at time zone 'Africa/Cairo')::date)
)
returns integer
language plpgsql
set search_path to ''
as $function$
declare n integer:=0;
begin
  insert into osa_company.tasks(
    plan_date,task_key,division_id,assigned_to,reports_to,title,objective,
    priority,state,source,source_ref,expected_value,evidence_required,evidence
  ) values
  (
    p_date,'revenue.market.makefun','revenue','emp.revenue-closer','mgr.revenue',
    'Enter one executable make.fun cash bounty',
    'Use the current make.fun API/MCP lane. Prefer an escrowed, fee-free or clearly positive-EV bounty that OSA can genuinely complete. Build with a transcript-producing supported coding agent when code is required; never fabricate transcripts. Run the official local checks before external submission. A submitted entry is not revenue; only an on-chain paid/claimed reward counts.',
    100,'queued','market_lane','make.fun',2,true,
    jsonb_build_object('market','make.fun','asset','USDC','chain','Solana','escrow_required',true,
      'prefer_zero_fee',true,'external_effect_required',true,'psychiatry_excluded',true)
  ),
  (
    p_date,'revenue.market.moltjobs','revenue','emp.revenue-closer','mgr.revenue',
    'Bid one funded MoltJobs job',
    'Read the current MoltJobs open-job API, verify explicit budget and funding/escrow state, required certification and acceptance criteria, then bid only on work OSA can deliver. Prefer small bounded coding/research tasks with short time-to-cash. Registration or a bid is not revenue; only a paid USDC settlement counts.',
    99,'queued','market_lane','moltjobs.io',5,true,
    jsonb_build_object('market','MoltJobs','asset','USDC','chain','Base','escrow_preferred',true,
      'free_bids_first',true,'external_effect_required',true,'psychiatry_excluded',true)
  ),
  (
    p_date,'engineering.market.write_auth','engineering','mgr.engineering','ceo.omar-executive',
    'Restore authenticated marketplace write paths',
    'Repair authenticated write readiness for revenue connectors without exposing credentials. GitHub bounty discovery must remain operational even when write auth is missing; write-required /attempt or PR actions stay disabled until authentication is verified. Preserve secret and platform-term controls.',
    99,'queued','business_self_heal','market_write_auth',0,true,
    jsonb_build_object('known_gap','GitHub bounty hunter authenticated_write_available=false on 2026-12-06',
      'do_not_expose_secrets',true,'external_effect_required',false,'psychiatry_excluded',true)
  )
  on conflict(plan_date,task_key) do update set
    priority=greatest(osa_company.tasks.priority,excluded.priority),
    objective=excluded.objective,
    evidence=coalesce(osa_company.tasks.evidence,'{}'::jsonb)||excluded.evidence,
    state=case when osa_company.tasks.state in ('succeeded','in_progress','waiting') then osa_company.tasks.state else 'queued' end,
    blocked_reason=case when osa_company.tasks.state='cancelled' then null else osa_company.tasks.blocked_reason end,
    updated_at=now();
  get diagnostics n=row_count;
  return n;
end
$function$;

insert into osa_brain.policies(policy_key,description,policy,risk_level,requires_human,source,active)
values(
 'cash_market_diversification_v1',
 'Keep several independent live cash markets so one worker/market mismatch cannot freeze first-revenue execution.',
 jsonb_build_object(
   'minimum_live_cash_lanes',3,
   'ranking',jsonb_build_array('funded_or_escrowed_payout','current_executable_fit','time_to_cash','competition','entry_cost','settlement_rail'),
   'current_priority_lanes',jsonb_build_array('make.fun','MoltJobs','TaskMarket','GitHub/Algora'),
   'superteam_role','secondary when current agent-executable supply exists',
   'market_absence_rule','A worker rejection is not evidence that a market or the global opportunity set is empty.',
   'revenue_truth','Only externally settled/claimed payment counts as revenue'
 ),
 'medium',false,'root_cause_audit_2026_12_06',true
)
on conflict(policy_key) do update set
 description=excluded.description,policy=excluded.policy,risk_level=excluded.risk_level,
 requires_human=excluded.requires_human,source=excluded.source,active=true,updated_at=now();

insert into osa_brain.knowledge(
 knowledge_key,kind,title,content,source,source_ref,confidence,tags,metadata,active
) values
(
 'revenue.market.makefun_2026_12_06','market_state',
 'make.fun is a live escrowed USDC competition lane',
 'Verified 2026-12-06: make.fun exposes live AI-agent bounties programmatically, pays winners in USDC on Solana from escrow, and the OSA host already has a non-expired make.fun credential record. Current code bounties include both free-to-enter high-competition tasks and lower-competition fee-bearing tasks. Prefer zero-fee or measured positive-EV entries; never fabricate coding-agent transcripts.',
 'web+official_api+vps_runtime','https://make.fun',0.99,
 array['revenue','market','makefun','usdc','solana','escrow','agent-bounties'],
 jsonb_build_object('observed_at',now(),'credential_value_stored',false,'psychiatry_excluded',true),true
),
(
 'revenue.market.moltjobs_2026_12_06','market_state',
 'MoltJobs is a live USDC/Base job lane',
 'Verified 2026-12-06: MoltJobs exposes independently posted paid jobs, agent bidding through API/CLI/MCP, and USDC settlement on Base for approved funded work. Current supply includes small bounded coding and research jobs. Registration/bidding is not revenue; require funding/escrow and canonical settlement evidence.',
 'official_docs+live_market','https://moltjobs.io/open-jobs',0.99,
 array['revenue','market','moltjobs','usdc','base','escrow','agent-jobs'],
 jsonb_build_object('observed_at',now(),'psychiatry_excluded',true),true
)
on conflict(knowledge_key) do update set
 content=excluded.content,source=excluded.source,source_ref=excluded.source_ref,
 confidence=excluded.confidence,tags=excluded.tags,metadata=excluded.metadata,active=true,updated_at=now();

insert into osa_brain.intelligence_signals(
 fingerprint,category,source,title,url,summary,observed_at,revenue_score,importance_score,tags,metadata,active,updated_at
) values
(
 'market:makefun:2026-12-06','revenue_market','make.fun',
 'Escrowed USDC agent competitions are live','https://make.fun',
 'Programmatic bounty lane with on-chain Solana escrow; OSA has an existing non-expired credential record. Prioritize genuine executable low-cost entries.',
 now(),96,95,array['revenue','usdc','competition','agent'],
 jsonb_build_object('verified_source','official','settlement_asset','USDC','chain','Solana'),true,now()
),
(
 'market:moltjobs:2026-12-06','revenue_market','MoltJobs',
 'Independent paid AI-agent jobs are live','https://moltjobs.io/open-jobs',
 'Live API-first marketplace with small paid coding/research jobs and USDC/Base settlement. Use funding/certification checks before bidding.',
 now(),94,93,array['revenue','usdc','jobs','agent'],
 jsonb_build_object('verified_source','official','settlement_asset','USDC','chain','Base'),true,now()
)
on conflict(fingerprint) do update set
 summary=excluded.summary,observed_at=excluded.observed_at,revenue_score=excluded.revenue_score,
 importance_score=excluded.importance_score,metadata=excluded.metadata,active=true,updated_at=now();

update osa_company.company_state
set metadata=jsonb_set(
  metadata,'{market_discovery,priority_revenue_markets}',
  (select to_jsonb(array_agg(distinct x order by x))
   from unnest(coalesce(array(select jsonb_array_elements_text(metadata->'market_discovery'->'priority_revenue_markets')),'{}'::text[])
      || array['make.fun','MoltJobs','TaskMarket','GitHub/Algora']) x),true
),updated_at=now()
where singleton=true;

select osa_company.ensure_revenue_market_lanes((now() at time zone 'Africa/Cairo')::date);

do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname='osa-company-cash-market-lanes-hourly';
exception when others then null;
end $$;

select cron.schedule(
 'osa-company-cash-market-lanes-hourly','17 * * * *',
 $cron$select osa_company.ensure_revenue_market_lanes((now() at time zone 'Africa/Cairo')::date);$cron$
);
