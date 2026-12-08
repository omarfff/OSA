-- Serialize OSA control-plane writers to prevent cross-cron deadlocks — 2026-12-08
-- The same transaction-scoped advisory lock is re-entrant for nested OSA calls.
-- It serializes only the control-plane mutators listed below; market/payment truth remains unchanged.

do $patch$
declare
  sig text;
  fn text;
  pos integer;
  needle text := E'\nbegin\n';
  insertion text := E'\nbegin\n  perform pg_catalog.pg_advisory_xact_lock(20261208,4242);\n';
  sigs text[] := array[
    'osa_company.ceo_self_review_cycle(date)',
    'osa_company.business_self_heal_cycle(date)',
    'osa_company.execution_watchdog(date)',
    'osa_company.reconcile_incident_dispatches(date)',
    'osa_company.dispatch_incidents(date,integer)',
    'osa_company.self_heal_cycle()'
  ];
begin
  foreach sig in array sigs loop
    begin
      select pg_get_functiondef(sig::regprocedure) into fn;
    exception when undefined_function then
      continue;
    end;

    if position('pg_advisory_xact_lock(20261208,4242)' in fn)>0 then
      continue;
    end if;

    pos:=position(needle in fn);
    if pos=0 then
      raise exception 'cannot inject control-plane lock into %',sig;
    end if;

    fn:=overlay(fn placing insertion from pos for length(needle));
    execute fn;
  end loop;
end
$patch$;
