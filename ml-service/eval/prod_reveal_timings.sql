-- Production reveal-job timings for the thesis latency evaluation (Table 6-5).
-- SELECT-only. Timestamps, numbers, booleans and the method/status enums only:
-- no ids, e-mails, reasons, file names or embeddings leave the database.
-- `rec_seq` is an ordinal of the recording (1 = earliest captured), so jobs that
-- revealed the same recording can be grouped without exporting its id.
--
-- Run from a linked checkout (Management API, read-only use):
--   npx supabase db query --linked -o json -f ml-service/eval/prod_reveal_timings.sql > reveal_jobs.json
-- then: python ml-service/eval/prod_reveal_timings.py reveal_jobs.json --out <dir>
SELECT
  j.created_at,
  j.reauth_at,
  j.approved_at,
  j.started_at,
  j.completed_at,
  j.output_duration_sec,
  j.approval_required,
  j.method::text                              AS method,
  j.status::text                              AS status,
  j.worker_attempts,
  j.target_start_sec,
  j.target_end_sec,
  j.reveal_level,
  cardinality(j.face_ids)                     AS n_target_faces,
  CASE WHEN jsonb_typeof(j.query_embeddings) = 'array'
       THEN jsonb_array_length(j.query_embeddings) END AS n_query_embeddings,
  dense_rank() OVER (ORDER BY r.started_at, r.size_bytes) AS rec_seq,
  r.duration_sec                              AS rec_duration_sec,
  r.size_bytes                                AS rec_size_bytes,
  (r.camera_id IS NOT NULL)                   AS rec_from_camera,
  r.is_chunk                                  AS rec_is_chunk,
  r.started_at                                AS rec_started_at,
  r.ended_at                                  AS rec_ended_at
FROM public.reveal_jobs j
LEFT JOIN public.recordings r ON r.id = j.recording_id
ORDER BY j.created_at;
