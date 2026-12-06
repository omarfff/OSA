-- Fix control sweep retry-state contract, 2026-12-06.
-- A failed terminal task may be requeued only when its configured retry budget allows it.

do $$
declare d text;
begin
  select pg_get_functiondef('public.osa_control_sweep()'::regprocedure) into d;

  d := replace(
    d,
    '         state=''queued'',started_at=null,completed_at=null,exit_code=null,failure_class=null,',
    '         state=''queued'',started_at=null,completed_at=null,exit_code=null,failure_class=null,' || E'\n' ||
    '         attempt=coalesce(t.attempt,0)+1,'
  );

  d := replace(
    d,
    '     and coalesce((t.metadata->>''control_retry_count'')::int,0)<1',
    '     and coalesce((t.metadata->>''control_retry_count'')::int,0)<1' || E'\n' ||
    '     and coalesce(t.attempt,0)<coalesce(t.max_retries,0)'
  );

  execute d;
end $$;

insert into osa_brain.lessons(
  lesson_key,summary,evidence_count,success_count,failure_count,score,confidence,
  metadata,first_event_at,last_event_at
)
values(
 'engineering.control_sweep_retry_must_respect_terminal_guard',
 'Never mutate a terminal VPS task failed->queued unless its configured retry budget permits it. Control-sweep retry must require attempt < max_retries and increment attempt; otherwise one non-retriable failure can abort the entire control sweep.',
 1,1,0,1,0.99,
 jsonb_build_object('fixed_at',now(),'function','public.osa_control_sweep','psychiatry_excluded',true),
 now(),now()
)
on conflict(lesson_key) do update set
 summary=excluded.summary,
 evidence_count=osa_brain.lessons.evidence_count+1,
 success_count=osa_brain.lessons.success_count+1,
 score=1,confidence=greatest(osa_brain.lessons.confidence,0.99),
 metadata=osa_brain.lessons.metadata||excluded.metadata,
 last_event_at=now(),updated_at=now();
