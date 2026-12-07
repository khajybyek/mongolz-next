-- Companion of prod_reveal_timings.sql (thesis latency evaluation, Table 6-5).
-- SELECT-only; timestamps, HTTP status codes and booleans. For every reveal job
-- that needed more than one worker claim (a lost lease is retried by the
-- reconciler), the 5-minute uptime probes (pg_cron -> /api/uptime) from 15 min
-- before the request to 5 min after completion: was the ML service reachable?
-- `job_seq` is the job's ordinal by created_at (1 = first job), not its id.
--
--   npx supabase db query --linked -o json -f ml-service/eval/prod_reveal_uptime.sql > reveal_uptime.json
WITH jobs AS (
  SELECT row_number() OVER (ORDER BY created_at) AS job_seq,
         created_at, started_at, completed_at, worker_attempts
  FROM public.reveal_jobs
)
SELECT j.job_seq, j.created_at, j.started_at, j.completed_at, j.worker_attempts,
       u.checked_at, u.http_status, u.ml_ok, u.db_ok, u.web_ok
FROM jobs j
JOIN public.uptime_checks u
  ON u.checked_at BETWEEN j.created_at - interval '15 minutes'
                      AND coalesce(j.completed_at, j.created_at) + interval '5 minutes'
WHERE j.worker_attempts > 1
ORDER BY j.job_seq, u.checked_at;
