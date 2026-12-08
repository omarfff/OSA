-- First-cash TaskMarket loop.
-- Every two minutes: settle any free lapsed Claim review first, then look for one
-- zero-stake exclusive Claim on Base, then Tempo. Stops taking new work once
-- canonical external revenue is greater than zero.

create or replace function osa_company.taskmarket_first_cash_cycle()
returns jsonb
language plpgsql
set search_path=''
as $function$
declare
  exec_id uuid;
  job_id uuid;
  v_revenue numeric := 0;
begin
  select coalesce(nullif(metadata #>> '{canonical_revenue_bridge,verified_external_revenue_usd}','')::numeric,0)
    into v_revenue
  from osa_company.company_state
  where singleton=true;

  if v_revenue > 0 then
    return jsonb_build_object(
      'state','first_cash_reached',
      'verified_external_revenue_usd',v_revenue,
      'environment','mainnet','sandbox',false
    );
  end if;

  select q.id into job_id
  from public.osa_vps_tasks q
  where q.requested_by='osa_company.taskmarket_first_cash'
    and q.requested_at > now()-interval '8 minutes'
    and q.state in ('queued','running')
  order by q.requested_at desc
  limit 1;

  if job_id is not null then
    return jsonb_build_object('state','already_in_flight','vps_task_id',job_id);
  end if;

  select a.id into exec_id
  from public.osa_vps_agents a
  where a.status='online'
    and coalesce(a.metadata->>'role','')='controller'
    and a.last_seen > now()-interval '5 minutes'
  order by a.last_seen desc
  limit 1;

  if exec_id is null then
    return jsonb_build_object('state','no_live_controller');
  end if;

  insert into public.osa_vps_tasks(
    agent_id,command,cwd,timeout_sec,state,operation,risk_level,
    requested_at,requested_by,max_retries,attempt,idempotency_key,
    expires_at,metadata
  ) values(
    exec_id,
    'set -Eeuo pipefail
cd /opt/osa/gitops/OSA
export OSA_AGENT_ALLOW_WRITE=1
node tools/taskmarket-first-cash-worker.mjs',
    '/opt/osa/gitops/OSA',
    480,
    'queued',
    'shell',
    'medium',
    now(),
    'osa_company.taskmarket_first_cash',
    1,
    0,
    'taskmarket-first-cash-'||floor(extract(epoch from now())/120)::bigint,
    now()+interval '10 minutes',
    jsonb_build_object(
      'purpose','settle earned Claim cash first, otherwise acquire and deliver one safe zero-stake Claim',
      'environment','mainnet',
      'sandbox',false,
      'test',false,
      'financial_outflow',false,
      'incoming_revenue_only',true,
      'goal','first_verified_external_cash'
    )
  )
  returning id into job_id;

  return jsonb_build_object(
    'state','enqueued','vps_task_id',job_id,
    'environment','mainnet','sandbox',false
  );
end
$function$;

do $do$
declare jid bigint;
begin
  select jobid into jid from cron.job where jobname='osa-company-taskmarket-first-cash' limit 1;
  if jid is not null then perform cron.unschedule(jid); end if;
  perform cron.schedule(
    'osa-company-taskmarket-first-cash',
    '*/2 * * * *',
    $cron$select osa_company.taskmarket_first_cash_cycle();$cron$
  );
end
$do$;
