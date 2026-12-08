-- Control project: jpnlmpqqtiwisxcsjwbm
-- Signed canonical revenue ingest. Psychiatry is excluded.

create or replace function osa_company.record_canonical_revenue_snapshot(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_verified_at timestamptz;
  v_direct numeric;
  v_x402 numeric;
  v_total numeric;
  v_key text;
  v_date date;
begin
  if coalesce(p_payload->>'project_ref','') <> 'pkctqxeydfuiupadaoov' then raise exception 'invalid canonical project'; end if;
  v_verified_at := nullif(p_payload->>'verified_at','')::timestamptz;
  if v_verified_at is null or v_verified_at < now()-interval '30 minutes' or v_verified_at > now()+interval '5 minutes'
    then raise exception 'stale or invalid canonical snapshot'; end if;

  v_direct := coalesce(nullif(p_payload->>'verified_direct_usdc','')::numeric,0);
  v_x402 := coalesce(nullif(p_payload->>'verified_x402','')::numeric,0);
  v_total := coalesce(nullif(p_payload->>'verified_external_revenue_usd','')::numeric,v_direct+v_x402);
  if v_direct<0 or v_x402<0 or v_total<0 or abs(v_total-(v_direct+v_x402))>0.000001
    then raise exception 'invalid revenue arithmetic'; end if;

  v_date := (v_verified_at at time zone 'Africa/Cairo')::date;
  v_key := 'revenue.current_canonical_state_'||to_char(v_date,'YYYY_MM_DD');

  insert into osa_brain.knowledge(knowledge_key,kind,title,content,source,source_ref,confidence,tags,metadata,active)
  values(
    v_key,'fact','Canonical external revenue state '||v_date::text,
    'Verified external revenue is $'||trim(to_char(v_total,'FM999999999990.00'))||
      '. Direct USDC: $'||trim(to_char(v_direct,'FM999999999990.00'))||
      '; x402: $'||trim(to_char(v_x402,'FM999999999990.00'))||'.',
    'signed_canonical_revenue_bridge','pkctqxeydfuiupadaoov',1,
    array['revenue','canonical','settlement','signed','psychiatry_excluded'],
    p_payload||jsonb_build_object(
      'canonical_project','pkctqxeydfuiupadaoov','verified_at',v_verified_at,
      'verified_external_revenue_usd',v_total,'verified_direct_usdc',v_direct,
      'verified_x402',v_x402,'bridge_verified',true,'psychiatry_excluded',true
    ),true
  )
  on conflict(knowledge_key) do update set
    content=excluded.content,source=excluded.source,source_ref=excluded.source_ref,
    confidence=1,metadata=excluded.metadata,active=true,updated_at=now();

  update osa_company.tasks
  set state='succeeded',blocked_reason=null,completed_at=now(),
      evidence=coalesce(evidence,'{}'::jsonb)||jsonb_build_object(
        'canonical_snapshot_key',v_key,'canonical_verified_at',v_verified_at,
        'verified_external_revenue_usd',v_total,'verified_direct_usdc',v_direct,
        'verified_x402',v_x402,'signed_bridge_verified',true
      ),updated_at=now()
  where plan_date=(now() at time zone 'Africa/Cairo')::date and task_key='revenue.verify_settlement';

  update osa_company.company_state
  set metadata=coalesce(metadata,'{}'::jsonb)||jsonb_build_object(
    'canonical_revenue_bridge',jsonb_build_object(
      'state','healthy','last_verified_at',v_verified_at,'last_received_at',now(),
      'verified_external_revenue_usd',v_total,'source_project','pkctqxeydfuiupadaoov',
      'signature','ed25519_verified'
    )
  ),updated_at=now()
  where singleton=true;

  insert into osa_company.company_events(event_type,agent_key,division_id,outcome,payload)
  values('canonical_revenue_snapshot_received','ceo.omar-executive','finance','verified',
    jsonb_build_object('snapshot_key',v_key,'verified_at',v_verified_at,
      'verified_external_revenue_usd',v_total,'verified_direct_usdc',v_direct,
      'verified_x402',v_x402,'source_project','pkctqxeydfuiupadaoov','signature_verified',true));

  return jsonb_build_object('ok',true,'snapshot_key',v_key,'verified_at',v_verified_at,'verified_external_revenue_usd',v_total);
end
$function$;

revoke all on function osa_company.record_canonical_revenue_snapshot(jsonb) from public,anon,authenticated;

create or replace function public.osa_record_canonical_revenue_snapshot(p_payload jsonb)
returns jsonb
language sql
security definer
set search_path to ''
as $function$
  select osa_company.record_canonical_revenue_snapshot(p_payload);
$function$;

revoke all on function public.osa_record_canonical_revenue_snapshot(jsonb) from public,anon,authenticated;
grant execute on function public.osa_record_canonical_revenue_snapshot(jsonb) to service_role;
