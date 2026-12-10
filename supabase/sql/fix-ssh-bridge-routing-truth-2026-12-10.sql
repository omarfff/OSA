-- 2026-12-10
-- Keep SSH bridge routing metadata truthful. Bridge execution is intentionally
-- pinned to the proven controller consumer; it is not load balanced.
create or replace function public.osa_ssh_bridge_submit(p_action text, p_params jsonb default '{}'::jsonb)
returns uuid
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_controller uuid := '8538128c-9d00-4ceb-aed3-356bf3aa0ce3'::uuid;
  v_agent uuid := v_controller;
  v_cmd text;
  v_id uuid;
  v_limit int;
  v_service_action text;
  v_a text;
  v_b text;
begin
  case p_action
    when 'status' then
      v_cmd := '/usr/local/sbin/osa-ssh-bridge status';
    when 'exec' then
      if coalesce(p_params->>'command','') = '' then raise exception 'command_required'; end if;
      v_a := replace(encode(convert_to(p_params->>'command','UTF8'),'base64'), E'\n','');
      v_cmd := '/usr/local/sbin/osa-ssh-bridge exec-b64 ' || v_a;
    when 'read' then
      if coalesce(p_params->>'path','') = '' then raise exception 'path_required'; end if;
      v_limit := greatest(1, least(coalesce((p_params->>'limit')::int,200000),1000000));
      v_a := replace(encode(convert_to(p_params->>'path','UTF8'),'base64'), E'\n','');
      v_b := replace(encode(convert_to(v_limit::text,'UTF8'),'base64'), E'\n','');
      v_cmd := '/usr/local/sbin/osa-ssh-bridge read-b64 ' || v_a || ' ' || v_b;
    when 'fileinfo' then
      if coalesce(p_params->>'path','') = '' then raise exception 'path_required'; end if;
      v_a := replace(encode(convert_to(p_params->>'path','UTF8'),'base64'), E'\n','');
      v_cmd := '/usr/local/sbin/osa-ssh-bridge fileinfo-b64 ' || v_a;
    when 'fingerprint' then
      if coalesce(p_params->>'path','') = '' then raise exception 'path_required'; end if;
      v_a := replace(encode(convert_to(p_params->>'path','UTF8'),'base64'), E'\n','');
      v_cmd := '/usr/local/sbin/osa-ssh-bridge fingerprint-b64 ' || v_a;
    when 'ssh_cert_sign' then
      if coalesce(p_params->>'public_key','') = '' then raise exception 'public_key_required'; end if;
      v_limit := greatest(1, least(coalesce((p_params->>'valid_minutes')::int,10),30));
      v_a := replace(encode(convert_to(p_params->>'public_key','UTF8'),'base64'), E'\n','');
      v_b := replace(encode(convert_to(v_limit::text,'UTF8'),'base64'), E'\n','');
      v_cmd := '/usr/local/sbin/osa-ssh-bridge ssh-cert-sign-b64 ' || v_a || ' ' || v_b;
    when 'service' then
      v_service_action := p_params->>'action';
      if v_service_action not in ('status','restart','start','stop','is-active') then raise exception 'invalid_service_action'; end if;
      if coalesce(p_params->>'name','') = '' then raise exception 'service_name_required'; end if;
      v_a := replace(encode(convert_to(v_service_action,'UTF8'),'base64'), E'\n','');
      v_b := replace(encode(convert_to(p_params->>'name','UTF8'),'base64'), E'\n','');
      v_cmd := '/usr/local/sbin/osa-ssh-bridge service-b64 ' || v_a || ' ' || v_b;
    when 'logs' then
      if coalesce(p_params->>'name','') = '' then raise exception 'service_name_required'; end if;
      v_limit := greatest(1, least(coalesce((p_params->>'lines')::int,100),1000));
      v_a := replace(encode(convert_to(p_params->>'name','UTF8'),'base64'), E'\n','');
      v_b := replace(encode(convert_to(v_limit::text,'UTF8'),'base64'), E'\n','');
      v_cmd := '/usr/local/sbin/osa-ssh-bridge logs-b64 ' || v_a || ' ' || v_b;
    else
      raise exception 'unsupported_bridge_action:%', p_action;
  end case;

  -- Intentionally pinned to the proven controller consumer.
  v_agent := v_controller;

  insert into public.osa_vps_tasks(
    agent_id,operation,command,verify_command,cwd,timeout_sec,max_retries,requested_by,metadata
  )
  values(
    v_agent,'shell',v_cmd,null,'/root',900,
    case when p_action='ssh_cert_sign' then 0 else 1 end,
    'osa-ssh-bridge',
    jsonb_build_object(
      'bridge_action',p_action,
      'bridge_executor_selected',v_agent,
      'bridge_routing','pinned_controller',
      'bridge_load_balanced',false,
      'params_redacted',
      case
        when p_action='exec' then jsonb_build_object('command_length',length(p_params->>'command'))
        when p_action='ssh_cert_sign' then jsonb_build_object('public_key_fingerprint_pending',true,'valid_minutes',v_limit)
        else p_params
      end
    )
  )
  returning id into v_id;

  return v_id;
end;
$function$;
