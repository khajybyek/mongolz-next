# Threat Model — MONGOLZ Security

> **Capstone 2026-01-CD-03-07 · 3B-26-1** · Last updated 2026-09-28

## 1 — Scope

This document applies STRIDE to MONGOLZ Security's three trust zones:

```
┌───────────────────┐      ┌──────────────────────┐      ┌──────────────────────┐
│ External callers  │─────▶│ Edge / Application   │─────▶│ Data + ML services   │
│ (browser, crawler,│      │ (Vercel Next.js,     │      │ (Supabase Postgres,  │
│  attacker)        │      │  middleware, RLS)    │      │  Railway ml-service) │
└───────────────────┘      └──────────────────────┘      └──────────────────────┘
        Z1                          Z2                              Z3
```

| Zone | Trust | Examples |
|---|---|---|
| **Z1** | Untrusted | unauthenticated browsers, search crawlers, scripts, MITM attackers |
| **Z2** | Conditionally trusted | authenticated viewers / auditors / admins / super-admin |
| **Z3** | Trusted | server-side service-role + ML service + DB triggers |

## 2 — Assets & sensitivity

| Asset | Sensitivity | Storage |
|---|---|---|
| Raw recording with un-masked faces | **PII / GDPR Art.9** | AES-256-GCM per-recording HKDF key, Supabase `recordings` bucket, deleted by retention sweep |
| Masked recording (Cubist mosaic applied) | Low | Supabase `recordings` bucket, signed URLs |
| Suspect face embedding (512-dim ArcFace) | **PII (biometric)** | Supabase `suspects.embedding`, RLS admin-only |
| Suspect photo | **PII** | Supabase `suspects` bucket, RLS admin-only |
| Reveal-job output video | **PII** | Supabase `revealed` bucket, signed URLs, retention sweep |
| Face crop (one detected face) | **PII / GDPR Art.9** | Sealed `<image_path>.enc` (ADR 0009) or a legacy plaintext crop in the `faces` bucket (gateway-only). Leaves the server only **pixelated** (8 cells on the long side) through `/api/faces/[id]/secure-crop` (since 2026-12-06) |
| Audit log | **Forensic** | Hash-chained, RLS auditor-readable, immutable trigger |
| TOTP secret | **Secret** | Supabase `profiles.totp_secret`, service-role only |
| Recovery codes | **Secret** | `profiles.totp_recovery_codes` SHA-256 hashed |
| WebAuthn credentials | **Public key only** | `webauthn_credentials` RLS-self-only |
| Service-role JWT, ML token, encryption keys | **Critical** | Vercel/Railway env vars (encrypted) |
| Session cookie + pin HMAC | High | HttpOnly + SameSite=Lax + Secure |
| Privacy schedule (`masking_schedules`, `cameras.privacy_default`) | **Integrity-critical**: decides whether faces are identified | Service-role writes only; readable by admins and by viewers granted the camera (default-deny since 20261207100000) under RLS plus the second-factor policy (ADR 0012) |
| Capture-time privacy spans (`recording_privacy_spans`) | **Integrity-critical**: records which footage can never be revealed | Written by the ML service (service role); readable only with the recording; not on `recordings`, where `authenticated` holds UPDATE |

## 3 — STRIDE matrix

### Spoofing

| Threat | Mitigation | Status |
|---|---|---|
| Stolen password reuse | Rate limit (5 fails/email/15min, 10/IP/15min) + TOTP 2FA + WebAuthn passkey + audit (`LOGIN_FAILED`) | ✓ |
| Stolen session cookie | Session pin (User-Agent fingerprint, HMAC-signed, 7-day TTL) — stops replay from a different browser only; network binding dropped 2026-09-23, see R7 | ⚠ partial |
| Admin mailbox takeover → e-mail-minted session (`/auth/v1/otp`, `/auth/v1/recover`, magic link) used straight against PostgREST | Session binding (ADR 0011, migration `20260928120000`): the app binds every session it mints after a verified TOTP code, recovery code or passkey (`private.mfa_sessions`, service-role-only `bind_mfa_session`); `private.mfa_ok()` refuses a TOTP profile's unbound `session_id`, so the mailbox session reads nothing through RLS or the gated RPCs; binding rows cascade away with the session. The Next tier refuses it too (no session pin), and so does the `claude-analysis` edge function, which gates on `rpc/mfa_status` (the data tier's own verdict) and caps model calls at 60 per admin per hour. Since 2026-12-07 a user token without a readable `session_id` (or `sub` / `amr`) claim is refused too — fail closed (GoTrue always issues them; migration `20261207110000`); kill switches `mfa_session_binding` / `mfa_required`, lock-out recovery in RUNBOOK §2.4. Residual: the session still works on GoTrue's own `/auth/v1/user` (e.g. a password change) — Send Email hook + mailbox 2FA (RUNBOOK §5a.2) | ✓ |
| Replay of TOTP code | `consume_totp_code` RPC tracks `(user_id, code_hash)` in `totp_used_codes` table, 90s TTL | ✓ |
| Username enumeration | `email_for_username` RPC service-role only (revoked from anon/authenticated), generic 400 on /login | ✓ |
| ML-service identity spoofing | `hmac.compare_digest` on `ML_SERVICE_TOKEN` bearer, dual-key rotation supported | ✓ |
| Webhook destination poisoning | DNS-rebinding defense (pre + post lookup, private-IP regex), HTTPS-only | ✓ |
| Spoofed Telegram bot | Edge function accepts only a gateway-verified service-role JWT (DB trigger) or the static `x-webhook-secret` (constant-time compare) | ✓ |

### Tampering

| Threat | Mitigation | Status |
|---|---|---|
| Modifying audit_log rows | BEFORE INSERT trigger writes `prev_hash` + `row_hash` (SHA-256 chain); `verify_audit_chain()` RPC detects any break; the chain head is anchored daily outside the database (RFC 3161 + GitHub issue, 20261205120000). Since 20261207120000 new rows use hash version 2 — length-prefixed fields covering every column (`id`, `ip` and `subject_id` included), so no value can move a field boundary and NULL ≠ `''`. Residual: version 1 rows (before 2026-12-07) do not cover `ip`/`id`, and a `\|` in `detail`/`user_email` can re-attribute such a row without changing its hash (ADR 0004 amendment) | ✓ (v2) / ⚠ v1 history |
| Forging a reveal ledger row so `claim_reveal_job()` runs a job (a `REVEAL_APPROVE` naming someone else's job) | The claim matches `action` + `subject_id = job id` + `user_id = approved_by / requested_by` (20261207120000), never the free-text detail. `anon` / `authenticated` hold no INSERT/UPDATE/DELETE/TRUNCATE on `audit_log` and RLS has no write policy, so only the service role (the web, after `requireAdmin` + step-up) and postgres-owned SECURITY DEFINER functions write rows — those insert literal, non-`REVEAL_*` actions and never name a subject (asserted by `supabase/tests/audit_hash_v2.test.sql`) | ✓ |
| Encrypted recording tampering | AES-256-GCM `authTagLength: 16` — decrypt fails on any byte modification | ✓ |
| RLS bypass via SECURITY DEFINER | Every SECURITY DEFINER function has `SET search_path TO 'public', 'pg_catalog'` (schema poisoning blocked) + REVOKEd from PUBLIC | ✓ |
| Stream segment path traversal | `_safe_hls_path()` regex `[A-Za-z0-9._-]+` + `realpath` boundary check inside `HLS_DIR` | ✓ |
| Open-redirect via /auth/callback | `sanitizeNextPath` blocks `//`, `://`, `\`; only single-slash internal paths pass | ✓ |
| Super-admin demotion | DB trigger `protect_super_admin` refuses anon/authenticated UPDATE/DELETE; only postgres + service_role can flip | ✓ |
| Recording chunk re-assembly tampering | Per-chunk SHA-256 not yet enforced (future work — chain of custody hash manifest) | ⚠ partial |
| Loosening a privacy schedule to switch identification back on (ADR 0012) | Loosening changes (a `standard` window, deleting a `private` window, default `private` → `standard`) need a fresh **TOTP** step-up (a password step-up is not accepted); a delete is classified from the stored row, never from the form; the other admins are notified (push + Telegram `security_event`); audit rows `PRIVACY_SCHEDULE_ADD` / `_DELETE` / `PRIVACY_DEFAULT_CHANGE`. `authenticated` and `anon` have no write grant on `masking_schedules`, so a stolen admin token cannot skip the step-up through PostgREST. Tightening stays one click. Adding a camera needs the same TOTP step-up and notifies the other admins (a second cameras row for a `private` feed would otherwise start `standard`). `authenticated` has no UPDATE on `recordings`, so a recording's `camera_id` / `started_at` — the anchors the reveal job and view renderers place the schedule with — cannot be moved through PostgREST | ✓ |
| Planting a decoy `recordings` row that names another recording's objects so retention deletes them (for example a legally held original) | `authenticated` has no INSERT on `recordings` and the unused admin-insert policy is dropped (migration `20260930100000`; kept when `20261001100000` withdrew the face-encrypted recording mode). Only the ML service and service-role scripts create recordings rows; UPDATE and DELETE were already revoked | ✓ |
| Erasing the record that footage was captured in `private` mode | `recording_privacy_spans` is its own table with service-role writes only (not columns on `recordings`); the reveal job also combines the current schedule | ✓ |

### Repudiation

| Threat | Mitigation | Status |
|---|---|---|
| Admin denies reveal action | `reveal_jobs` row with requested_by/email + reauth_at + approved_by/email + ip; hash-chained `REVEAL_REQUEST` (requester) and `REVEAL_APPROVE` (approver) rows naming the job in `audit_log.subject_id` (20261207120000; before, by a `job <id> ` detail prefix) are written **before** the job row is inserted and before it moves to `queued`, and `claim_reveal_job()` refuses a 4-eyes job without both (20261206120000) — an audit outage refuses the request or approval instead of letting it run unrecorded. For the super admin's own reveal (switch off by default since 20261206120000) the same holds for `REVEAL_SUPER_ADMIN_SELF_APPROVED` | ✓ |
| Operator denies suspect upload | `SUSPECT_ADD` audit row with user_id + ip | ✓ |
| User denies passkey enrollment | `PASSKEY_ENROLL` audit row with credential_id (truncated) + device_name | ✓ |
| User denies failed login | `LOGIN_FAILED`, `TOTP_LOGIN_FAILED`, `TOTP_LOGIN_REPLAY_BLOCKED`, `PASSKEY_LOGIN_FAILED` distinct actions | ✓ |
| Bulk modification denial | INSERT-only audit_log + UPDATE/DELETE trigger raises | ✓ |

### Information disclosure

| Threat | Mitigation | Status |
|---|---|---|
| Cross-org PII leak via RLS bug | 24 policies × 14 tables, all reviewed by Supabase advisor (zero WARN-level after this session); `private.is_admin()` + `private.is_super_admin()` accessors | ✓ |
| Service-role key in client bundle | `SUPABASE_SERVICE_ROLE_KEY` never prefixed with `NEXT_PUBLIC_`; proxy/middleware never exposes it | ✓ |
| Camera RTSP credentials leaked to viewer | `cameras.url` returned as `null` to viewer role via RLS-conditional select | ✓ |
| A viewer reading cameras nobody granted them (recordings, storage objects, privacy spans, schedule windows, `camera_health()`, live) | `private.user_can_see_camera()` is default-deny since 20261207100000: admin, or a `camera_permissions` row naming the caller (a row for someone else grants nothing; auditors never). Until then a camera with no rows was open to every operator, which in production (0 rows) meant every camera. The RLS policies on `cameras`, `recordings`, `recording_privacy_spans`, `masking_schedules`, the `recordings` bucket and `camera_health()` all use it; the HLS gateway also reads the caller's own row. Camera-less recordings (browser uploads, deleted cameras) are visible to admins and to the uploader named in `upload_jobs` only. Grants need a TOTP step-up (`/cameras/<id>/permissions`); revokes only narrow. Residual: a viewer granted a camera sees all of its recordings and their masked playback | ✓ |
| Error messages leaking schema | API returns `{ error: <generic> }`, raw Postgres errors logged server-side only | ✓ |
| Stack trace exposure | Next.js production build elides stack frames; Sentry beforeSend strips sensitive `/api/auth/*` cookies | ✓ |
| Unmasked face crops shown outside a reveal | Every gallery (`/faces`, `/search`, `/reid`, `/review`, alerts, incidents, playback timeline, reveal picker, `/reveal-approvals`, `/wall`) loads crops through `/api/faces/[id]/secure-crop`, which pixelates them server-side (`lib/face-crop-mask.ts`) before a byte is sent and answers 503 rather than the original if masking fails. The `faces`, `revealed` and (since 20261206110000) `alert-screenshots` buckets are fenced off from user tokens. The unmasked face of another person reaches a browser only through an approved reveal job's output. Not masked by design: suspect enrolment photos (images the admins supplied themselves) and an `upload`-method reveal reference (the requester's own upload) | ✓ |
| ML embedding leakage | Embeddings never leave the server unless an admin explicitly downloads via /api/gdpr/export; pgvector index is RLS-protected | ✓ |
| Referrer leak to 3rd parties | `Referrer-Policy: strict-origin-when-cross-origin` | ✓ |
| FastAPI `/docs` schema leak | Disabled in production unless `ALLOW_API_DOCS=1` | ✓ |
| CSP report leaking page URL | CSP report-uri → `/api/csp-report` → forwarded to Sentry with truncated document_uri | ✓ |
| Reveal of footage captured in `private` mode | Reveal job protects the union of the recording's privacy spans and the camera's current schedule over the recording's time range: those frames are not matched and stay masked; a recording protected end to end is refused before decryption; a failed read of spans or schedule fails the job closed. Residual: the encrypted original is still stored, so an ML-master-key or service-role holder can decrypt it outside the product (R1) | ✓ |
| Biometric identification in a window marked `private` | The recording pipeline and `/edge/detect` check the mode at capture time and skip the recognition step (ArcFace task, face rows, crops, matching for alerts, alerts). The pipeline judges each live frame over a capture-time bound (source clock re-anchored at open and rotation, to the wall clock), private if any instant is; `/edge/detect` also checks receipt time, the span between capture and receipt, and `cameras.privacy_loosened_at`. Every masking path (live masker, on-demand view, evidence exports, reveal) uses detector-only boxes with no suspect-tier lookup (VIP mask) for private frames and never falls back to the full pass. The ML schedule cache fails closed (`private`) after 10 min without a readable schedule; the web warns when the running ML build lacks the `privacy_schedules` capability. Residual: the live masker lags a boundary by up to 1 s (transient embedding, discarded), and edits usually take about 30 s to reach running cameras (R9) | ⚠ partial |

### Denial of service

| Threat | Mitigation | Status |
|---|---|---|
| Login brute force | Per-email + per-IP rate limit | ✓ |
| Reveal job spam | 1-hour cool-down per admin (20 max); 4-eyes approval enforces human-in-the-loop for every admin. The super admin's self-approval path (ADR 0003 amendment) exists but its switch is **off** by default since 20261206120000 (production was already off) | ✓ |
| Upload size flooding | 4MB chunk limit on `/api/recording/upload` + 4MB cap on `/api/ml/anti-spoof`; Vercel body limit 4.5MB on Hobby tier | ✓ |
| Compute exhaustion via /api/ml/bench | Iterations clamped [1, 100] | ✓ |
| Sentry quota DoS via `/api/sentry-test` | Admin-gated (`requireAdminApi`) — anon hits get 401 | ✓ |
| WebAuthn challenge spam | 5-min TTL on `webauthn_challenges` + single-use consume + same login rate-limit bucket | ✓ |
| RLS-bypass via cron | `process.env.VERCEL_ENV !== "production"` fail-closed for cron endpoints | ✓ |
| Recording write-amplification | Chunked uploads + ML async background processing prevents Vercel timeout | ✓ |
| Anonymous table read restarting the database: with the public anon key, a SELECT whose RLS policy calls a `private.*` function `anon` may not execute is a refused function call by a supautils hint role, which kills the backend (signal 11) on the Supabase Postgres image 17.6.1.111 | `audit_log`: `anon` has no SELECT since 20261207120000 (refused at the table privilege check, no crash). `recordings`: its read policy is `TO authenticated` since 20261207100000, so no policy reaches `anon`. Still anon-readable with such a policy — reproduced locally on 2026-12-07 for `alert_rules`, not tested on production: `alert_rules`, `alerts`, `camera_permissions`, `cameras`, `clusters`, `faces`, `retention_policies`, `webhooks` | ⚠ partial |
| Privacy schedule unreadable (DB outage, ML deployed before the migration) | Deliberately fail-closed: after 10 min without a readable schedule (or none read since start) every camera is `private`, so recognition and alerts stop while recording and masking continue. Visible as the "Recognition paused" badge (`privacy_source: "fail_closed"` on `/camera/active`), spans with `source = 'fail_closed'` and one ML log line per mode change; footage captured meanwhile stays unrevealable (the only release is a manual, unenforced service-role span deletion — `docs/RUNBOOK.md`); ML deployed before the migration also holds every recording in the spool until the migration lands (spans have no table; capture stops when the spool is full); deploy order in ADR 0012 | ⚠ accepted (R8) |

### Elevation of privilege

| Threat | Mitigation | Status |
|---|---|---|
| Viewer → admin via DB tampering | RLS + service_role-only role mutations + last-admin protection (`USER_DELETE` action) | ✓ |
| Privileged-RPC abuse | `restrict_rpc_functions_from_anon` migration locked `match_faces`, `match_suspects`, `verify_audit_chain` to admin only | ✓ |
| Auditor accesses non-audit routes | Middleware allow-list — auditor only `/audit*`, all others redirect | ✓ |
| Admin self-elevates to super-admin | DB trigger `protect_super_admin` rejects INSERT/UPDATE setting `is_super_admin = true` from non-service-role | ✓ |
| Single-person reveal (owner decision 2026-09-30, ADR 0003 amendment; **switched off by default since 20261206120000** — the super admin then takes the 4-eyes path like everyone else, and re-arming is a one-statement owner decision) | When armed, the super admin's reveal runs without a second admin: `reveal_jobs.approval_required = false`, approved by the requester. Only that one account can do it: trigger `guard_reveal_self_approval` refuses such a row for anyone else (every DB role, service role included) or with the kill switch `private.security_settings.super_admin_self_reveal` off, CHECK `reveal_jobs_four_eyes_chk` still refuses self-approval on every other row, and `claim_reveal_job()` re-checks super admin + switch when the worker picks the job up (a demotion stops it). Kept controls: TOTP-bound step-up (a password step-up is refused on this path), 10–1000-char reason, frozen scope, reveal level, privacy schedule, hash-chained `REVEAL_REQUEST` + `REVEAL_SUPER_ADMIN_SELF_APPROVED` written before the job row exists and required by `claim_reveal_job()` (a self-approved job without its ledger row never runs), real-time push + Telegram `security_event` to the other admins, "Self-approved (super admin)" label in `/reveal-approvals`, `/jobs` and playback history. Residual: whoever holds the super admin's session and second factor can reveal alone (R12) | ⚠ accepted (R12) |
| Edge function spoofing internal | Edge function bearer auth via `TELEGRAM_WEBHOOK_SECRET` + `service_role_key` in Supabase Vault | ✓ |
| Cross-tenant access (future) | Out-of-scope until multi-tenant `org_id` feature lands | ⚠ N/A |

## 4 — DREAD scoring (top 10)

| # | Threat | Damage | Reproducibility | Exploitability | Affected | Discoverability | Score |
|---|---|---|---|---|---|---|---|
| 1 | Stolen service-role key | 10 | 10 | 8 | 10 | 5 | **8.6** |
| 2 | DB tampering on audit_log | 10 | 5 | 4 | 10 | 6 | **7.0** |
| 3 | Stolen reveal output URL | 7 | 9 | 9 | 6 | 7 | **7.6** |
| 4 | TOTP secret leak | 8 | 5 | 6 | 8 | 5 | **6.4** |
| 5 | Webhook destination SSRF | 5 | 6 | 4 | 6 | 6 | **5.4** |
| 6 | Username enumeration | 4 | 9 | 9 | 5 | 8 | **7.0** |
| 7 | Privileged RPC abuse | 8 | 4 | 4 | 9 | 4 | **5.8** |
| 8 | Recording bucket signed URL replay | 6 | 7 | 8 | 5 | 6 | **6.4** |
| 9 | Cross-camera RLS bypass | 9 | 3 | 3 | 9 | 3 | **5.4** |
| 10 | XSS in user-supplied suspect name | 6 | 7 | 5 | 7 | 6 | **6.2** |

> All top-10 threats are mitigated by at least one control listed in §3. Highest residual: stolen service-role key, addressed by rotation procedure in `BREAK_GLASS.md` + Sentry alert on suspicious activity.

## 5 — Residual risks (accepted)

| # | Risk | Why accepted | Mitigation |
|---|---|---|---|
| R1 | Service-role key in Vercel env | Standard Vercel pattern; rotation procedure documented | manual procedure in CLAUDE.md "ML_SERVICE_TOKEN rotation" (Railway + Vercel), `BREAK_GLASS.md` §4 |
| R2 | No external annual pentest | Capstone budget; replaced by continuous SAST (Semgrep 681 rules) + secret scanning (trufflehog) + DAST (Nuclei + ZAP weekly) + multi-agent code review | `PENTEST_REPORT.pdf` 9-page consolidated |
| R3 | Supabase Pro "leaked password" check disabled | Free tier limitation | Strong-password policy (8+ chars, complexity) + rate limit + lockout alert |
| R4 | No multi-tenant org_id | Out of capstone scope | Tracked in `docs/FUTURE.md`; super-admin DB trigger pattern is the first step toward role isolation |
| R5 | Per-chunk SHA-256 manifest not enforced on recording uploads | Vercel free-tier compute budget | Server-side recording reassembly is single-author; tampering risk requires service-role compromise (R1) |
| R6 | Live suspect-match overlay shares Realtime channel with global RealtimeAlerts | Duplicate-subscription is wasteful but functionally correct (RLS still enforces) | Tracked in `docs/FUTURE.md` |
| R7 | Stolen session + pin cookies replay from any network | Fingerprint v3 (2026-09-23) hashes the User-Agent only: the v2 IPv4 /16 (IPv6 /48) bucket forced 35 re-logins in 16 days for two accounts on mobile carriers. The UA is not secret, so an attacker who took both cookies (infostealer, shared machine) and the UA passes the pin from anywhere | HttpOnly + Secure cookies, 7-day pin TTL, data-tier MFA (`mfa_ok()`), TOTP step-up for every privileged change, audit trail. Revisit with a soft network-change signal (alert / step-up, never a sign-out) |
| R8 | Privacy schedule fail-closed stops recognition | A database outage longer than 10 minutes, or an ML deploy that runs before its migration, turns identification off on every camera. The alternative, identifying people in a window someone marked private because the schedule could not be read, is worse | Surfaced on `/camera/active` (`privacy_mode`), in `recording_privacy_spans.source = 'fail_closed'` and the ML log; migration-first deploy order (ADR 0012) |
| R9 | Privacy schedule granularity and gaps | The live masker gets the mode on the once-per-second tick (up to 1 s of standard-mode masking after a boundary, embedding discarded); a live frame's capture instant is a bound, so recognition resumes a few seconds after a private window ends, and a source clock running fast by more than the 5 s margin within one segment — or a backlog the on_demand lag guard mistakes for drift — could still miss the END of a window; the ML cache refreshes every 30 s (keeps the last good schedule up to 10 min); a later `private` window does not delete faces already produced; deleting a camera leaves its recordings to their spans alone | Spans open at the previous tick (conservative); the anchor is re-taken at open and every rotation (from the rotation frame's arrival and the backlog measured before the old segment is finalized, for every live source) and the bound width is logged; reveal and view renderers combine the spans with the fresh schedule widened by 60 s; spans carry an idempotency key and travel with their segment (journal + spool manifest, written before the row is ready), so a span is lost only together with its footage |
| R10, R11 | Withdrawn 2026-10-01 together with the face-encrypted recording mode (ADR 0013); numbers not reused | — | — |
| R12 | The super admin reveals without a second admin (owner decision 2026-09-30, ADR 0003 amendment; dormant since 20261206120000: the switch defaults to off and was turned off) | The project owner decided the super admin account has full reveal rights; separation of duties (ISO 27001 A.5.18, NIST AC-5) therefore holds for every admin but that one | TOTP-bound step-up on this path, hash-chained `REVEAL_SUPER_ADMIN_SELF_APPROVED` audit row written before the job row exists and required by the claim, real-time push + Telegram to the other admins (also when the job's creation could not be confirmed), claim-time re-check of super admin + kill switch; kill switch `update private.security_settings set super_admin_self_reveal = false` sends the super admin back through 4-eyes without a deploy |

## 6 — How this gets re-evaluated

Threat model is re-reviewed:
- Before every release that touches an auth flow, RLS policy, or new attack surface
- After any incident postmortem
- Quarterly even with no changes (capstone scope: at the time of paper revision)

Last review: 2026-12-07 (camera visibility default-deny for non-admins — 20261207100000: new disclosure row, `masking_schedules` scoped to granted cameras, camera-less recordings limited to admins and their uploader; `private.mfa_ok()` fails closed for end-user tokens — unreadable claims, a `sub` with no profile, or a TOTP profile's token without a readable `amr` / `session_id` is refused (20261207110000; spoofing row for e-mail-minted sessions); audit rows hashed with version 2 — length-prefixed, covers `id`/`ip`/`subject_id`; reveal ledger matched by `subject_id`; browser roles lose audit_log writes and anon its read — 20261207120000). Previous: 2026-12-06 (face crops leave the server only pixelated — new asset and disclosure row; `alert-screenshots` fenced off from user tokens; the 4-eyes ledger rows `REVEAL_REQUEST` + `REVEAL_APPROVE` are written before the state change and required by `claim_reveal_job()`; super-admin self-reveal off by default — 20261206110000, 20261206120000). Previous: 2026-10-01 (the optional face-encrypted recording mode, ADR 0013, withdrawn by the owner before any camera used it: its asset, tampering / disclosure / DoS rows and R10, R11 removed; the decoy-row tampering row stays, since the `recordings` INSERT revoke stays). Previous: 2026-09-30 (super admin reveals without a second admin — owner decision, ADR 0003 amendment: elevation row, repudiation row, R12). Earlier the same day: 2026-09-30 (optional face-encrypted recording mode, ADR 0013: new assets, tampering / disclosure / DoS rows, R10, R11; same day after review: sample-based selection, header ↔ index check, whole-object damage, decoy-row retention, overload holds, envelope cap; then: a sample no longer vouches for frames across a missed detection). Previous: 2026-09-28 (privacy schedules enforced, ADR 0012: new assets, tampering / disclosure / DoS rows, R8, R9; same day: capture-time bound, spans delivered with the footage, camera-add step-up, no UPDATE on `recordings`, embedding-free view renderers; same day: MFA session binding — spoofing row for e-mail-minted sessions, ADR 0011 amendment). Previous: 2026-05-18 by primary author. Next: when WebAuthn discoverable-login lands (planned).
