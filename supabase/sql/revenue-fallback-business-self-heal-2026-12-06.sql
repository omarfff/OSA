-- Revenue fallback + business self-heal repair, applied live 2026-12-06.
-- Keeps Psychiatry isolated; no financial broadcast is enabled.

do $$
declare d text;
begin
  select pg_get_functiondef('osa_company.dispatch_incidents(date,integer)'::regprocedure) into d;
  d := replace(d, 'if attempted>=2:', 'if attempted>=5:');

  d := replace(
    d,
    '    results.append({"agent":aid,"returncode":p.returncode,"result":out,"stderr":p.stderr[-2000:]})' || E'\n\n' ||
    'if (not external_contract)',
    '    results.append({"agent":aid,"returncode":p.returncode,"result":out,"stderr":p.stderr[-2000:]})' || E'\n' ||
    '    if external_contract:' || E'\n' ||
    '        encoded=json.dumps(out,ensure_ascii=False)' || E'\n' ||
    '        if re.search(r''"external_(?:effect|verified)"\s*:\s*true|"(?:claim_id|claimed_task|delivery_id|submission_id|accepted_at|settlement_tx|payment_tx|transaction_hash)"\s*:\s*"[^"]+"'',encoded,re.I):' || E'\n' ||
    '            break' || E'\n\n' ||
    'if (not external_contract)'
  );

  d := replace(
    d,
    '    elif isinstance(obj, list):' || E'\n' ||
    '        return any(has_effect(v) for v in obj)' || E'\n' ||
    '    return False',
    '    elif isinstance(obj, list):' || E'\n' ||
    '        return any(has_effect(v) for v in obj)' || E'\n' ||
    '    elif isinstance(obj, str):' || E'\n' ||
    '        try:' || E'\n' ||
    '            return has_effect(json.loads(obj))' || E'\n' ||
    '        except Exception:' || E'\n' ||
    '            return bool(re.search(r''"external_(?:effect|verified)"\s*:\s*true|"(?:claim_id|claimed_task|delivery_id|submission_id|accepted_at|settlement_tx|payment_tx|transaction_hash)"\s*:\s*"[^"]+"'',obj,re.I))' || E'\n' ||
    '    return False'
  );
  execute d;
end $$;

create or replace function osa_company.business_self_heal_cycle(
  p_date date default ((now() at time zone 'Africa/Cairo')::date)
)
returns jsonb
language plpgsql
set search_path to ''
as $function$
declare
  gap jsonb;
  t osa_company.tasks%rowtype;
  source_key text;
  heal_id uuid;
  recent_id uuid;
begin
  gap := osa_company.reconcile_revenue_capability_gaps(p_date);

  select * into t
  from osa_company.tasks
  where plan_date=p_date
    and task_key='engineering.revenue_execution_capability_gap'
  limit 1;

  if t.id is null then
    return jsonb_build_object('state','no_capability_gap','gap',gap);
  end if;

  insert into osa_company.incidents(
    incident_key,source_type,source_ref,division_id,owner_agent_key,
    severity,status,summary,details,sla_due_at,last_progress_at
  )
  values(
    'task:'||t.id::text,
    'company_task',t.id::text,'engineering','mgr.engineering',
    'high','open',
    'Revenue execution capability gap is preventing visible paid work from reaching a verified external effect.',
    jsonb_build_object(
      'task_key',t.task_key,
      'gap_summary',t.evidence->>'gap_summary',
      'market_absence_proven',false,
      'business_self_heal',true,
      'opened_by','osa_company.business_self_heal_cycle',
      'opened_at',now()
    ),
    now()+interval '2 hours',now()
  )
  on conflict(incident_key) do update set
    status=case when osa_company.incidents.status='resolved' then 'open' else osa_company.incidents.status end,
    severity='high',
    summary=excluded.summary,
    details=osa_company.incidents.details||excluded.details,
    updated_at=now();

  source_key := 'business:revenue_execution_capability_gap:'||p_date::text;

  select id into recent_id
  from public.osa_vps_tasks
  where requested_by='osa_company.self_healer'
    and metadata->>'self_heal_source_key'=source_key
    and requested_at>now()-interval '2 hours'
  order by requested_at desc
  limit 1;

  if recent_id is null then
    heal_id := osa_company.enqueue_self_heal_payload(
      source_key,
      jsonb_build_object(
        'failure_class','NO_EXTERNAL_EFFECT',
        'purpose','business self-heal for repeated revenue execution capability gap',
        'company_task_id',t.id,
        'task_key','revenue.advance_best',
        'title','Repair repeated revenue dispatcher capability gap',
        'summary',coalesce(t.evidence->>'gap_summary','Repeated paid-work execution produced no verified external effect.'),
        'blocked_reason',coalesce(t.blocked_reason,t.evidence->>'gap_summary',''),
        'incident_key','task:'||t.id::text,
        'occurred_at',now()
      )
    );
  else
    heal_id := recent_id;
  end if;

  update osa_company.tasks
  set state=case when heal_id is null then state else 'in_progress' end,
      evidence=coalesce(evidence,'{}'::jsonb)||jsonb_build_object(
        'business_self_heal_vps_task_id',heal_id,
        'business_self_heal_source_key',source_key,
        'business_self_heal_dispatched_at',now()
      ),
      updated_at=now()
  where id=t.id;

  return jsonb_build_object(
    'state',case when heal_id is null then 'gap_recorded_no_executor' else 'self_heal_dispatched' end,
    'gap',gap,
    'company_task_id',t.id,
    'self_heal_vps_task_id',heal_id,
    'source_key',source_key
  );
end
$function$;

do $$
begin
  if exists(select 1 from cron.job where jobname='osa-company-business-self-heal-15m') then
    perform cron.unschedule('osa-company-business-self-heal-15m');
  end if;
  perform cron.schedule(
    'osa-company-business-self-heal-15m',
    '4,19,34,49 * * * *',
    'select osa_company.business_self_heal_cycle((now() at time zone ''Africa/Cairo'')::date);'
  );
end $$;

insert into osa_brain.lessons(
  lesson_key,summary,evidence_count,success_count,failure_count,score,confidence,
  metadata,first_event_at,last_event_at
)
values(
  'engineering.logical_external_failure_must_self_heal',
  'A VPS process can exit 0 while the business contract fails with NO_EXTERNAL_EFFECT. Business failures must be detected from structured output, escalated through revenue capability self-heal, and never depend only on process exit status.',
  1,1,0,1,0.99,
  jsonb_build_object(
    'fixed_at',now(),'dispatcher_fallback_limit',5,
    'nested_json_effect_detection',true,
    'business_self_heal_cron','osa-company-business-self-heal-15m',
    'psychiatry_excluded',true
  ),
  now(),now()
)
on conflict(lesson_key) do update set
  summary=excluded.summary,
  evidence_count=osa_brain.lessons.evidence_count+1,
  success_count=osa_brain.lessons.success_count+1,
  score=1,confidence=greatest(osa_brain.lessons.confidence,0.99),
  metadata=osa_brain.lessons.metadata||excluded.metadata,
  last_event_at=now(),updated_at=now();
