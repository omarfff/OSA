-- Build runners expose shell/deploy/patch capabilities but not a synthetic
-- "restart" operation. Keep self-healing service restarts executable by routing
-- them through the bounded shell capability with the existing verify command.

do $do$
declare
  def text;
  patched text;
begin
  select pg_get_functiondef('public.osa_control_sweep()'::regprocedure) into def;
  if position('values(v_executor,''restart'',' in def)=0 then
    if position('values(v_executor,''shell'',' in def)>0 then
      return;
    end if;
    raise exception 'control_sweep_restart_pattern_not_found';
  end if;
  patched:=replace(def,'values(v_executor,''restart'',','values(v_executor,''shell'',');
  execute patched;
end
$do$;
