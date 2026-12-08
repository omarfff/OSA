-- Persist the make.fun result watcher. Production project: pkctqxeydfuiupadaoov.
do $do$
declare jid bigint;
begin
  select jobid into jid from cron.job where jobname='osa-makefun-result-watch-5m' limit 1;
  if jid is not null then perform cron.unschedule(jid); end if;
  perform cron.schedule(
    'osa-makefun-result-watch-5m',
    '*/5 * * * *',
    $cron$
      select net.http_post(
        url:='https://pkctqxeydfuiupadaoov.supabase.co/functions/v1/osa-makefun-result-watch',
        headers:='{"content-type":"application/json"}'::jsonb,
        body:='{}'::jsonb,
        timeout_milliseconds:=60000
      );
    $cron$
  );
end
$do$;
