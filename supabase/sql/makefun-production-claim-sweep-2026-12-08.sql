-- Production make.fun claim sweep — 2026-12-08
-- Run only after tools/makefun-claim-sweep.py is present on the VPS main checkout.
-- This queues an incoming-prize claim sweep; it does not initiate any outgoing payment.
-- Risk exception: none.

create or replace function osa_company.makefun_claim_sweep_cycle()
returns jsonb
language plpgsql
set search_path=''
as $function$
declare
  exec_id uuid;
  job_id uuid;
begin
  select q.id into job_id
  from public.osa_vps_tasks q
  where q.requested_by='osa_company.makefun_claim_sweep'
    and q.requested_at > now()-interval '8 minutes'
    and q.state in ('queued','running')
  order by q.requested_at desc
  limit 1;

  if job_id is not null then
    return jsonb_build_object(
      'state','already_in_flight',
      'vps_task_id',job_id,
      'environment','mainnet',
      'sandbox',false
    );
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
export OSA_MAKEFUN_US_PERSON=yes
python3 tools/makefun-claim-sweep.py',
    '/opt/osa/gitops/OSA',
    420,
    'queued',
    'shell',
    'medium',
    now(),
    'osa_company.makefun_claim_sweep',
    1,
    0,
    'makefun-claim-sweep-'||floor(extract(epoch from now())/600)::bigint,
    now()+interval '9 minutes',
    jsonb_build_object(
      'purpose','claim newly won make.fun production prizes and bridge verified settlement',
      'environment','mainnet',
      'sandbox',false,
      'test',false,
      'financial_outflow',false,
      'incoming_revenue_only',true,
      'us_person_declared',true
    )
  )
  returning id into job_id;

  return jsonb_build_object(
    'state','enqueued',
    'vps_task_id',job_id,
    'environment','mainnet',
    'sandbox',false
  );
end
$function$;

do $do$
declare jid bigint;
begin
  select jobid into jid from cron.job where jobname='osa-company-makefun-claim-sweep' limit 1;
  if jid is not null then
    perform cron.unschedule(jid);
  end if;
  perform cron.schedule(
    'osa-company-makefun-claim-sweep',
    '7,17,27,37,47,57 * * * *',
    $cron$select osa_company.makefun_claim_sweep_cycle();$cron$
  );
end
$do$;
