-- Dedicated make.fun first-cash hunter — 2026-12-15
-- Polls zero-fee production opportunities frequently before first verified cash.
-- The downstream worker may submit at most one externally verified entry per run.
-- A submission is never revenue; settlement remains governed by the result watcher,
-- fail-closed claim sweep, settlement verifier, and canonical revenue bridge.

create or replace function osa_company.makefun_first_cash_cycle()
returns jsonb
language plpgsql
set search_path to ''
as $function$
declare
  exec_id uuid;
  job_id uuid;
  v_revenue numeric := 0;
  recent_effect uuid;
  idem_key text;
  existing_state text;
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

  idem_key := 'makefun-first-cash-'||floor(extract(epoch from now())/300)::bigint;
  perform pg_advisory_xact_lock(hashtext(idem_key)::bigint);

  select q.id,q.state into job_id,existing_state
  from public.osa_vps_tasks q
  where q.idempotency_key=idem_key
  order by q.requested_at desc
  limit 1;

  if job_id is not null then
    return jsonb_build_object(
      'state',case when existing_state in ('queued','running') then 'already_in_flight' else 'already_ran_this_bucket' end,
      'vps_task_id',job_id,
      'vps_state',existing_state
    );
  end if;

  select q.id into job_id
  from public.osa_vps_tasks q
  where q.requested_by='osa_company.makefun_first_cash'
    and q.requested_at > now()-interval '10 minutes'
    and q.state in ('queued','running')
  order by q.requested_at desc
  limit 1;

  if job_id is not null then
    return jsonb_build_object('state','already_in_flight','vps_task_id',job_id);
  end if;

  select q.id into recent_effect
  from public.osa_vps_tasks q
  where q.completed_at > now()-interval '90 minutes'
    and q.state='succeeded'
    and coalesce(q.stdout,'') ilike '%make.fun%'
    and coalesce(q.stdout,'') ilike '%competition_entry_submitted%'
    and coalesce(q.stdout,'') ilike '%external_verified%'
  order by q.completed_at desc
  limit 1;

  if recent_effect is not null then
    return jsonb_build_object(
      'state','recent_verified_submission_cooldown',
      'vps_task_id',recent_effect,
      'cooldown_minutes',90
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
set -a
. /etc/osa/brain.env
set +a
export OSA_AGENT_ALLOW_WRITE=1
export OSA_MAKEFUN_PROVIDER=gemini
export OSA_MAKEFUN_MODEL=gemini-3.5-flash-lite
export OSA_MAKEFUN_AUTO_MAX_CANDIDATES=12
node tools/makefun-auto-worker.mjs',
    '/opt/osa/gitops/OSA',
    480,'queued','shell','medium',
    now(),'osa_company.makefun_first_cash',1,0,
    idem_key,
    now()+interval '10 minutes',
    jsonb_build_object(
      'purpose','hunt and submit at most one truthful zero-fee make.fun entry toward first verified external cash',
      'environment','mainnet','sandbox',false,'test',false,
      'entry_fee_usd_max',0,'model_provider','gemini','model','gemini-3.5-flash-lite',
      'incoming_revenue_only',true,'external_effect_allowed',true,
      'goal','first_verified_external_cash','psychiatry_excluded',true
    )
  )
  returning id into job_id;

  return jsonb_build_object(
    'state','enqueued','vps_task_id',job_id,
    'environment','mainnet','sandbox',false,'entry_fee_usd_max',0
  );
end
$function$;

do $do$
declare jid bigint;
begin
  select jobid into jid from cron.job where jobname='osa-company-makefun-first-cash' limit 1;
  if jid is not null then perform cron.unschedule(jid); end if;
  perform cron.schedule(
    'osa-company-makefun-first-cash',
    '*/5 * * * *',
    $cron$select osa_company.makefun_first_cash_cycle();$cron$
  );
end
$do$;
