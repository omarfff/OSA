-- Cancel obsolete queued auto-heal restarts once the target runner has
-- demonstrably recovered by completing newer successful work. This prevents
-- stale repair requests from starving newer revenue/deploy jobs.

create or replace function public.osa_reap_stuck_vps_tasks(p_grace_sec integer default 120)
returns integer
language plpgsql
set search_path to ''
as $function$
declare
  n_terminal integer:=0;
  n_timeout integer:=0;
  n_superseded integer:=0;
begin
  update public.osa_vps_tasks t
  set state='cancelled',
      completed_at=now(),
      last_error='superseded_target_runner_recovered',
      metadata=coalesce(t.metadata,'{}'::jsonb)||jsonb_build_object(
        'superseded_reconciled_at',now(),
        'superseded_reconciled_by','public.osa_reap_stuck_vps_tasks',
        'superseded_reason','target runner completed newer successful work'
      )
  from public.osa_vps_agents a
  where t.state='queued'
    and t.requested_by='osa-self-heal'
    and t.operation in ('restart','shell')
    and nullif(t.metadata->>'autoheal_agent_id','') is not null
    and a.id::text=t.metadata->>'autoheal_agent_id'
    and a.status='online'
    and a.last_seen>now()-interval '2 minutes'
    and exists(
      select 1
      from public.osa_vps_tasks newer
      where newer.agent_id=a.id
        and newer.state='succeeded'
        and newer.completed_at>t.requested_at
    );
  get diagnostics n_superseded=row_count;

  update public.osa_vps_tasks t
  set state='failed',
      completed_at=coalesce(t.completed_at,now()),
      failure_class=coalesce(t.failure_class,
        case
          when coalesce(t.last_error,'') ilike 'VERIFY_OR_COMMAND_FAILED%' then 'VERIFY_OR_COMMAND_FAILED'
          else 'RUNNER_TERMINAL_FAILURE'
        end),
      last_error=coalesce(nullif(t.last_error,''),'RUNNER_TERMINAL_FAILURE: terminal exit_code observed while row remained nonterminal'),
      metadata=coalesce(t.metadata,'{}'::jsonb)||jsonb_build_object(
        'terminal_reconciled_at',now(),
        'terminal_reconciled_by','public.osa_reap_stuck_vps_tasks',
        'terminal_exit_code',t.exit_code,
        'terminal_prior_state',t.state
      )
  where t.state in ('queued','running')
    and t.exit_code is not null
    and t.exit_code<>0
    and (
      t.last_error is not null
      or coalesce(t.stderr,'')<>''
      or coalesce(t.stdout,'') ~* '\[command\]\s+rc=[1-9]'
    );
  get diagnostics n_terminal=row_count;

  update public.osa_vps_tasks t
  set state='failed',
      completed_at=now(),
      exit_code=coalesce(t.exit_code,124),
      failure_class='RUNNER_STUCK_TIMEOUT',
      last_error='RUNNER_STUCK_TIMEOUT: running beyond timeout_sec + grace',
      stderr=concat_ws(
        E'\n',
        nullif(t.stderr,''),
        'RUNNER_STUCK_TIMEOUT: reconciled by public.osa_reap_stuck_vps_tasks'
      ),
      metadata=coalesce(t.metadata,'{}'::jsonb)||jsonb_build_object(
        'reaped_at',now(),
        'reaped_by','public.osa_reap_stuck_vps_tasks',
        'configured_timeout_sec',t.timeout_sec,
        'grace_sec',greatest(p_grace_sec,30)
      )
  where t.state='running'
    and t.started_at is not null
    and t.started_at < now() - make_interval(
      secs => t.timeout_sec + greatest(p_grace_sec,30)
    );
  get diagnostics n_timeout=row_count;

  return n_superseded+n_terminal+n_timeout;
end
$function$;
