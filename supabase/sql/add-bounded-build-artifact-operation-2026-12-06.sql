-- Add a bounded local artifact-build operation for build workers, 2026-12-06.

insert into public.osa_control_policies(
  operation,risk_level,requires_approval,require_rollback,max_timeout_sec,allowed_roles,enabled,notes
)
values(
  'build_artifact','medium',false,false,900,array['controller','build'],true,
  'Bounded local artifact/build execution. May use approved model/API calls and local filesystem. No payment broadcast or marketplace submission; external writes require a separate gated operation.'
)
on conflict(operation) do update set
  risk_level=excluded.risk_level,
  requires_approval=excluded.requires_approval,
  require_rollback=excluded.require_rollback,
  max_timeout_sec=excluded.max_timeout_sec,
  allowed_roles=excluded.allowed_roles,
  enabled=true,
  notes=excluded.notes,
  updated_at=now();

insert into osa_brain.lessons(
 lesson_key,summary,evidence_count,success_count,failure_count,score,confidence,
 metadata,first_event_at,last_event_at
) values(
 'engineering.build_workers_need_bounded_artifact_operation',
 'Do not overload controller-only shell for local build work. Use a bounded build_artifact operation allowed on controller/build workers, while marketplace submission and financial writes remain separately gated.',
 1,1,0,1,0.99,
 jsonb_build_object('fixed_at',now(),'operation','build_artifact','allowed_roles',jsonb_build_array('controller','build'),'psychiatry_excluded',true),
 now(),now()
)
on conflict(lesson_key) do update set
 summary=excluded.summary,evidence_count=osa_brain.lessons.evidence_count+1,
 success_count=osa_brain.lessons.success_count+1,score=1,
 confidence=greatest(osa_brain.lessons.confidence,0.99),
 metadata=osa_brain.lessons.metadata||excluded.metadata,last_event_at=now(),updated_at=now();
