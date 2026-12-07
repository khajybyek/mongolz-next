-- Seed audit rows for scripts/audit-anchor-tamper-test.sh through the normal
-- path the app uses: an INSERT as service_role (lib/audit.ts), with id,
-- prev_hash, row_hash and created_at left to the column default and the
-- audit_log_hash_chain trigger. Each generated INSERT runs as its own
-- statement (autocommit), so every row gets its own created_at.
--
-- psql variables: from, to — seed ordinals (inclusive).
set role service_role;
select format(
  'insert into public.audit_log (action, detail, user_id, user_email, ip) values (%L, %L, %L::uuid, %L, %L::inet)',
  (array['LOGIN', 'RECORDING_VIEWED', 'FACE_CROP_VIEWED', 'STREAM_VIEWED',
         'REVEAL_REQUEST', 'REVEAL_APPROVE', 'ALERT_ACKNOWLEDGED', 'CAMERA_UPDATE'])[1 + (n % 8)],
  json_build_object('seq', n, 'recording_id', md5('recording-' || n)::uuid,
                    'note', 'anchor tamper test row ' || n)::text,
  (array['11111111-1111-4111-8111-111111111111',
         '22222222-2222-4222-8222-222222222222',
         '33333333-3333-4333-8333-333333333333'])[1 + (n % 3)],
  (array['admin1@example.test', 'admin2@example.test', 'viewer1@example.test'])[1 + (n % 3)],
  '10.0.0.' || (n % 250 + 1))
from generate_series(:from, :to) as n \gexec
reset role;
