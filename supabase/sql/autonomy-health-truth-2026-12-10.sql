-- 2026-12-10
-- Keep operational health distinct from commercial success.
-- When canonical verified external revenue is zero, a healthy supervisor cycle
-- must not be reported simply as "healthy".

create or replace function osa_company.normalize_full_autonomy_health_event()
returns trigger
language plpgsql
set search_path to ''
as $function$
begin
  if new.event_type='full_autonomy_supervisor_cycle'
     and new.outcome='healthy'
     and coalesce(nullif(new.payload->>'verified_external_revenue_usd','')::numeric,0)=0
  then
    new.outcome:='operationally_healthy_revenue_zero';
    new.payload:=coalesce(new.payload,'{}'::jsonb)||jsonb_build_object(
      'commercial_state','pre_revenue',
      'health_label_normalized',true,
      'health_label_rule','Operational health is not commercial success; verified external revenue remains zero.'
    );
  end if;
  return new;
end
$function$;

drop trigger if exists trg_normalize_full_autonomy_health_event
on osa_company.company_events;

create trigger trg_normalize_full_autonomy_health_event
before insert on osa_company.company_events
for each row
when (new.event_type='full_autonomy_supervisor_cycle')
execute function osa_company.normalize_full_autonomy_health_event();
