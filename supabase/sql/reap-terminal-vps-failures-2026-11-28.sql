-- Reconcile terminal VPS failures immediately so dead runner slots do not block autonomous work.
create or replace function public.osa_reap_stuck_vps_tasks(p_grace_sec integer default 120)
returns integer
language plpgsql
set search_path to ''
as $function$
declare
  n_terminal integer:=0;
  n_timeout integer:=0;
begin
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
      or coalesce(t.stdout,'') ~* '\\[command\\]\\s+rc=[1-9]'
    );
  get diagnostics n_terminal=row_count;

  update public.osa_vps_tasks t
  set state='failed',
      completed_at=now(),
      exit_code=coalesce(t.exit_code,124),
      failure_class='RUNNER_STUCK_TIMEOUT',
      last_error='RUNNER_STUCK_TIMEOUT: running beyond timeout_sec + grace',
      stderr=concat_ws(
        E'\\n',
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

  return n_terminal+n_timeout;
end
$function$;

do $do$
declare j bigint;
begin
  select jobid into j from cron.job where jobname='osa-vps-task-reaper-2m' limit 1;
  if j is not null then perform cron.unschedule(j); end if;
  select jobid into j from cron.job where jobname='osa-vps-task-reaper-1m' limit 1;
  if j is not null then perform cron.unschedule(j); end if;
  perform cron.schedule(
    'osa-vps-task-reaper-1m',
    '* * * * *',
    'select public.osa_reap_stuck_vps_tasks();'
  );
end
$do$;
