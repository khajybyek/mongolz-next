-- Companion of prod_reveal_timings.sql (thesis latency evaluation, Table 6-5).
-- SELECT-only; timestamps and counts. Per completed reveal job: how much live
-- capture (camera recordings) and how many uploads overlapped (a) its final
-- processing window [started_at, completed_at] and (b) its queue window
-- [created_at, started_at] (for a retried job, that is where the lost first
-- attempt ran) on the ML service, which runs reveal, live masking and upload
-- processing on one CPU.
--
--   npx supabase db query --linked -o json -f ml-service/eval/prod_reveal_concurrency.sql > reveal_concurrency.json
WITH jobs AS (
  SELECT created_at, started_at, completed_at
  FROM public.reveal_jobs
  WHERE status::text = 'completed'
),
live AS (
  SELECT started_at AS s,
         coalesce(ended_at, started_at + make_interval(secs => coalesce(duration_sec, 0))) AS e
  FROM public.recordings
  WHERE camera_id IS NOT NULL
),
uploads AS (
  SELECT started_at AS s, coalesce(ended_at, started_at) AS e
  FROM public.recordings
  WHERE camera_id IS NULL
)
SELECT
  j.created_at,
  j.started_at,
  j.completed_at,
  (SELECT count(*) FROM live l WHERE l.s < j.completed_at AND l.e > j.started_at)
    AS live_segments_overlapping,
  (SELECT round(coalesce(sum(extract(epoch FROM least(j.completed_at, l.e) - greatest(j.started_at, l.s))), 0)::numeric, 1)
     FROM live l WHERE l.s < j.completed_at AND l.e > j.started_at)
    AS live_capture_overlap_sec,
  (SELECT count(*) FROM uploads u WHERE u.s < j.completed_at AND u.e > j.started_at)
    AS uploads_overlapping,
  (SELECT count(*) FROM live l WHERE l.s < j.started_at AND l.e > j.created_at)
    AS queue_live_segments_overlapping,
  (SELECT round(coalesce(sum(extract(epoch FROM least(j.started_at, l.e) - greatest(j.created_at, l.s))), 0)::numeric, 1)
     FROM live l WHERE l.s < j.started_at AND l.e > j.created_at)
    AS queue_live_capture_overlap_sec
FROM jobs j
ORDER BY j.created_at;
