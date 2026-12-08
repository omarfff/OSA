-- Product/payment project: pkctqxeydfuiupadaoov
-- Schedules the signed Edge Function push. The endpoint returns no revenue data and is rate-limited internally.
select cron.schedule(
  'osa-canonical-revenue-push',
  '*/10 * * * *',
  $cron$
  select net.http_post(
    url:='https://pkctqxeydfuiupadaoov.supabase.co/functions/v1/osa-canonical-revenue-push',
    body:='{}'::jsonb,
    headers:='{"Content-Type":"application/json"}'::jsonb,
    timeout_milliseconds:=15000
  );
  $cron$
);
