-- 2026-12-10
-- Prevent ad-hoc SSH bridge diagnostic shell failures from entering either
-- deterministic reroute or generative self-heal. Production bridge work must
-- carry purpose/company_task_id/task_key ownership.

create or replace function osa_company.enqueue_self_heal_for_vps_task(p_vps_task_id uuid)
returns uuid
language plpgsql
set search_path to ''
as $function$
declare
  v public.osa_vps_tasks%rowtype;
  t osa_company.tasks%rowtype;
  i osa_company.incidents%rowtype;
  p jsonb;
  deterministic_id uuid;
begin
  select * into v from public.osa_vps_tasks where id=p_vps_task_id;
  if not found or v.state<>'failed' then return null; end if;

  if coalesce(v.metadata->>'no_self_heal','false')='true'
     or v.requested_by='osa_company.self_healer'
     or coalesce(v.metadata->>'purpose','') ilike '%self-heal%'
     or coalesce(v.metadata->>'purpose','') ilike '%self healing%'
  then
    return null;
  end if;

  if v.requested_by='osa-ssh-bridge'
     and v.operation='shell'
     and nullif(v.metadata->>'purpose','') is null
     and nullif(v.metadata->>'company_task_id','') is null
     and nullif(v.metadata->>'task_key','') is null
  then
    return null;
  end if;

  deterministic_id:=osa_company.deterministic_reroute_failed_vps_task(v.id);
  if deterministic_id is not null then return deterministic_id; end if;

  if not osa_company.is_generatively_self_healable_vps_task(v.id) then
    return null;
  end if;

  if nullif(v.metadata->>'company_task_id','') is not null then
    select * into t from osa_company.tasks
    where id::text=v.metadata->>'company_task_id' limit 1;
  end if;

  select * into i
  from osa_company.incidents
  where (source_type='vps_task' and source_ref=v.id::text)
     or (t.id is not null and source_type='company_task' and source_ref=t.id::text)
  order by case severity when 'critical' then 1 when 'high' then 2 else 3 end,opened_at desc
  limit 1;

  p := jsonb_build_object(
    'failure_class',v.failure_class,'last_error',coalesce(v.last_error,''),
    'stderr',coalesce(v.stderr,''),'stdout',coalesce(v.stdout,''),
    'purpose',v.metadata->>'purpose','vps_task_id',v.id,
    'occurred_at',coalesce(v.completed_at,v.requested_at),
    'company_task_id',t.id,'task_key',t.task_key,'title',t.title,
    'blocked_reason',t.blocked_reason,'incident_key',i.incident_key,'summary',i.summary
  );
  return osa_company.enqueue_self_heal_payload('vps:'||v.id::text,p);
end
$function$;

create or replace function osa_company.trigger_self_heal_on_vps_failure()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
begin
  if new.state='failed'
     and old.state is distinct from new.state
     and new.requested_by<>'osa_company.self_healer'
     and coalesce(new.metadata->>'purpose','') not ilike '%self-heal%'
     and coalesce(new.metadata->>'no_self_heal','false') <> 'true'
     and not (
       new.requested_by='osa-ssh-bridge'
       and new.operation='shell'
       and nullif(new.metadata->>'purpose','') is null
       and nullif(new.metadata->>'company_task_id','') is null
       and nullif(new.metadata->>'task_key','') is null
     )
  then
    perform osa_company.enqueue_self_heal_for_vps_task(new.id);
  end if;
  return new;
exception when others then
  insert into osa_company.company_events(event_type,agent_key,division_id,outcome,payload)
  values(
    'self_heal_enqueue_error','mgr.engineering','engineering','suppressed',
    jsonb_build_object('vps_task_id',new.id,'sqlstate',sqlstate,'error',sqlerrm,'at',now())
  );
  return new;
end
$function$;

-- Regression target: the known ad-hoc diagnostic bridge failure must not enqueue.
select osa_company.enqueue_self_heal_for_vps_task(
  'd131150c-f12c-4588-99ff-fe71385df9f8'::uuid
) is null as diagnostic_bridge_is_suppressed;
