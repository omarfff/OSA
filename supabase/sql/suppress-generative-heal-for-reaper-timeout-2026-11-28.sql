-- Reaper-generated stuck-runner timeouts are operational/control-plane signals,
-- not evidence that application code is defective. Keep deterministic reroute
-- available, but do not launch the generative code self-healer from this signal alone.

create or replace function osa_company.is_generatively_self_healable_vps_task(p_vps_task_id uuid)
returns boolean
language plpgsql
stable
set search_path to ''
as $function$
declare
  v public.osa_vps_tasks%rowtype;
  t osa_company.tasks%rowtype;
  contract_type text;
  combined text;
begin
  select * into v from public.osa_vps_tasks where id=p_vps_task_id;
  if not found or v.state<>'failed' then return false; end if;

  if v.requested_by='osa_company.self_healer'
     or v.requested_by in ('chatgpt.investigation','chatgpt.control_probe','chatgpt.self_heal_verify','osa_revenue_closing_desk.inline')
     or coalesce(v.metadata->>'purpose','') ilike '%self-heal%'
     or coalesce(v.metadata->>'purpose','') ilike '%self healing%'
  then return false; end if;

  -- Ad-hoc SSH bridge shell commands without company ownership/purpose are
  -- diagnostics/control-plane probes, not evidence that repository code is bad.
  if v.requested_by='osa-ssh-bridge'
     and v.operation='shell'
     and nullif(v.metadata->>'purpose','') is null
     and nullif(v.metadata->>'company_task_id','') is null
     and nullif(v.metadata->>'task_key','') is null
  then
    return false;
  end if;

  if coalesce(v.metadata->>'reaped_by','')='public.osa_reap_stuck_vps_tasks'
     and coalesce(v.last_error,'') like 'RUNNER_STUCK_TIMEOUT:%'
  then
    return false;
  end if;

  combined := coalesce(v.stdout,'')||E'\n'||coalesce(v.stderr,'')||E'\n'||coalesce(v.last_error,'');

  if v.requested_by='osa_company.execution_dispatcher'
     and combined ~* '(NO_EXTERNAL_EFFECT|NO_SUCCESSFUL_AGENT|NO_BLACKBOX_VERIFIER|PLAN_FAILED|PLAN_PARSE_FAILED)'
  then return false; end if;

  if nullif(v.metadata->>'company_task_id','') is not null then
    select * into t
    from osa_company.tasks
    where id::text=v.metadata->>'company_task_id'
    limit 1;

    if t.id is not null then
      contract_type := osa_company.task_execution_contract(
        t.task_key,t.title,t.objective,t.state,t.evidence,t.blocked_reason
      );
      if contract_type in ('external_wait','canonical_verify','internal_control','external_effect') then
        return false;
      end if;
      if contract_type='analysis'
         and combined ~* '(NO_EXTERNAL_EFFECT|NO_SUCCESSFUL_AGENT|NO_BLACKBOX_VERIFIER|PLAN_FAILED|PLAN_PARSE_FAILED)'
      then
        return false;
      end if;
    end if;
  end if;

  if coalesce(v.failure_class,'') in ('PERMISSION_DENIED','COMMAND_NOT_FOUND','SYNTAX_ERROR','PATCH_FAILED','VERIFY_FAILED','TIMEOUT') then
    return true;
  end if;

  return combined ~* '(syntaxerror|referenceerror|typeerror|module not found|cannot find module|command not found|permission denied|traceback|exception)';
end
$function$;
