# MONGOLZ Security

> Privacy-preserving CCTV face recognition with hierarchical reveal authority,
> a hash-chained audit trail, and server-side encrypted recordings
> (AES-256-GCM at rest, TLS in transit — **not** end-to-end: the ML service
> holds the key and decrypts server-side to render a view).
>
> Live at **[aicctv.dev](https://aicctv.dev)** · capstone project (3B-26-1).

Saved recordings store ONE encrypted MP4 of the original footage; every viewer
sees a derived, on-demand blurred render. Per-face crops are sealed with a
hash-chain key (ADR 0009) so a "Level N" operator can unblur faces ≥ N but
not below. Reveals require 4-eyes approval — except the super admin's own
reveals, which run without a second admin (owner decision 2026-09-30, ADR 0003
amendment). No plaintext face crop is uploaded
to Storage for any new detection — only the AES-256-GCM blob.

**What "encrypted" does and does not mean here.** Blobs are encrypted at rest
in Supabase Storage with per-recording HKDF-derived AES-256-GCM keys, and the
master key lives only in the ML service's environment. But that service holds
the key, decrypts on every playback render and every reveal, and keeps
transient plaintext on its own disk (`/tmp/mongolz-hls` for live segments,
`/tmp/mongolz-views` for the masked render cache). A compromise of the ML
service or its master key exposes the footage. Threat model:
**stolen storage blobs and stolen database rows, not a malicious server** — the
honest boundary is written out in `docs/adr/0009-*.md` §"Honest threat model".

**One more thing to know before the feature list.** Since commit `1ff609b`
(deployed 2026-09-20) every ML-captured live frame passes through the same
`FaceMasker` as playback before it reaches HLS, so `/live` (CCTV tab), `/grid`
and `/wall` show masked faces — admins included. Masking is detection-based
and best-effort: a face the detector misses is visible. If the masker throws,
the capture loop stops (the supervisor restarts it) rather than writing an
unmasked frame. Raw pixels exist only in the encrypted original, reachable
through the approved reveal (4-eyes, or the super admin's own), whose output is
a restored MP4 in the private `revealed` bucket until retention removes it. The
`/live` device and phone tabs are local browser previews that never pass
through the ML service and are **not** masked. The
per-camera grant and `STREAM_VIEWED` audit rows stay as defence in depth
against missed detections: an admin passes, any other role needs a
`camera_permissions` row, and that table is empty in production
(`docs/audits/2026-09-08-full-audit.mn.md`). The same grant decides who sees
a camera's recordings and health at all (default-deny, see below).

---

## Architecture

```
Browser ──► Vercel (Next.js 16 / sin1) ──► Supabase Cloud (ap-southeast-1)
                    │                            │ Postgres 17 + pgvector
                    ▼                            │ Auth / Storage / RLS
            Railway (Python ML)                  │ Edge Functions
            asia-southeast1 (Singapore)          ▼
       InsightFace + OpenCV + FFmpeg     Claude · Telegram (pg_net async)
```

| Layer | Tech | Region |
|---|---|---|
| Frontend | Next.js 16 · React 19 · TypeScript · Tailwind · hls.js · ONNX (WebGPU+WASM) | Vercel `sin1` (Singapore) — `vercel.json` |
| Auth + DB + Storage | Supabase (Postgres 17 · pgvector · 23 tables · 6 buckets · RLS on every table) | Supabase `ap-southeast-1` (Singapore) |
| ML service | Python 3.11 · FastAPI · InsightFace (buffalo_l) · OpenCV · FFmpeg | Railway `asia-southeast1` (Singapore) |
| AI insights | Claude (anomaly/summary/chat) via Supabase Edge | Cloudflare |
| Observability | Sentry (`@sentry/nextjs`) · OpenTelemetry SDK | — |

**The ML service is co-located with storage.** Recordings live in Singapore
and the service that decrypts them, detects faces and computes embeddings runs
in Singapore too (Railway zone `asia-southeast1-eqsg3a`, deployment
`d97c4507`, verified 2026-09-23 from `railway status --json` →
`multiRegionConfig`). History: until 2026-09-20 it ran in `us-west2` (United
States), so every frame crossed SG → US → SG — recorded in
`docs/COMPLIANCE.md` §2 + §4 and `docs/DPIA.md` §D.5. Singapore is still
outside the EU, so the Art. 44 basis for EU subjects is unchanged.

---

## Headline features

### Privacy-preserving recording (ADR 0010)
- One artifact per recording: `*_original.mp4.enc` (AES-256-GCM)
- The blurred playback view is **derived on demand** at `GET /recording/{id}/view`
  — ML decrypts, renders Cubist mosaic over each face, caches on disk
- Legacy `baked` recordings (stored blurred MP4) continue to play unchanged via a
  per-recording `blur_strategy ∈ {baked, on_demand}` discriminator
- Rollback: set Railway `BLUR_STRATEGY=baked` to revert without redeploy

### Hash-chain reveal authority (ADR 0009)
- Each face's pixel crop + ArcFace embedding are sealed with `K_index`, derived
  forward-only along a per-recording hash chain
- `profiles.reveal_level ∈ [0..99]`: an operator at level N can unseal faces
  with `chain_index ≥ N` and only those — a "director" (level 0) sees all
- `/users` admin UI sets `reveal_level` per profile; super-admin is pinned to 0
- Unified `/api/faces/[id]/secure-crop` proxies sealed crops through ML
  (authority-gated) or streams the pre-chain legacy plaintext crops. As of
  2026-09-08 the production table holds 42 face rows, of which 39 predate the
  chain (`chain_index is null`, unsealable) and 1 is sealed — the encrypt-only
  pipeline is live but most stored faces are historical

### 4-eyes reveal (Tier 1, enforced — super-admin exception since 2026-09-30)
- `/reveal/start` inserts `status='pending_approval'`; ML does NOT trigger
- Second admin approves at `/reveal-approvals` (approver ≠ requester)
- `reveal_job.run()` refuses any status outside {queued, approved, processing}
- Every reveal logs requester + approver + scope (time window + face ids) to
  the audit hash-chain; the `REVEAL_REQUEST` / `REVEAL_APPROVE` rows are
  written before the job is created / queued and `claim_reveal_job()` runs a
  job only while both exist, matched by `audit_log.subject_id` = the job id
  (20261206120000, 20261207120000)
- **Exception (owner decision, [ADR 0003 amendment](docs/adr/0003-four-eyes-reveal-approval.md#amendment--2026-09-30-the-super-admin-reveals-without-a-second-admin)):**
  the super admin's own reveal is inserted `queued`, `approval_required = false`,
  approved by the requester, and starts at once. It needs a TOTP step-up (not a
  password), writes `REVEAL_REQUEST` + `REVEAL_SUPER_ADMIN_SELF_APPROVED`
  before the job row exists, and pushes a real-time notice to the other admins.
  The database enforces who may do this (trigger `guard_reveal_self_approval`;
  `claim_reveal_job()` re-checks at run time and refuses a self-approved job
  without its audit row); kill switch without a deploy:
  `update private.security_settings set super_admin_self_reveal = false;`

### Encrypt-only face crops (Tier 2, T2.4)
- `recording_pipeline.py` no longer writes plaintext crops — every new face
  is sealed with `K_index` and uploaded ONLY as `<image_path>.enc`
- Seal failure ⇒ face is dropped (fail-closed, the chain index still
  advances)
- All gallery sites (`/faces`, `/review`, `/reid`, `/search`, `/wall`,
  `/playback`, reveal modal) consume crops through `<FaceThumb faceId>` →
  the unified endpoint

### Per-camera authorisation — default-deny, lists and live alike
- `private.user_can_see_camera()` (migration `20261207100000`) answers true for
  an admin, and for a viewer only when a `camera_permissions` row names them
  for that camera (`view` and `operate` grant the same). No rows means
  admin-only; a row for another user grants nothing; auditors never see a
  camera. Until that migration a camera with no rows was visible to every
  operator.
- The RLS policies on `cameras`, `recordings` (and the `recordings` bucket in
  `storage.objects`), `recording_privacy_spans` and `masking_schedules`, and
  the `camera_health()` RPC, all go through it. A recording without a camera
  (browser upload, deleted camera) is visible to admins and to the uploader
  recorded in `upload_jobs`. `faces` and `alerts` stay admin-only.
- The HLS playlist and every segment run the same check: the camera must be
  `enabled`, an admin passes, and every other role needs a row naming them in
  `camera_permissions` for that camera — read directly by the route as well
  as through `user_can_see_camera()`
- A refusal returns 403 with `code` = `camera_disabled` /
  `camera_not_authorized` / `permission_check_failed` and writes a
  `STREAM_DENIED` audit row (a camera the caller cannot see answers
  `camera_not_authorized`; the row is written only if the camera exists); a
  successful view writes `STREAM_VIEWED` (one row per operator per camera per
  5 minutes)
- **Granting access:** an admin opens `/cameras/<id>/permissions` (the
  "Live: …" badge on `/cameras` links there), picks a viewer and grants
  `View` — a TOTP step-up is asked for. Revoking needs no step-up (one
  confirmation) and only ever narrows access. A viewer
  with nothing shared sees "No camera has been shared with you" on
  `/playback`, `/grid`, `/wall`, `/live` and the dashboard
- Live frames are masked by the same detection-based `FaceMasker` as playback
  (since `1ff609b`); a face the detector misses is still visible, so this gate
  stays as defence in depth — `camera_permissions` is empty in production,
  which means no camera at all for non-admins rather than every camera for
  everyone

### Privacy schedules — tightening only (ADR 0012)
- Per-camera time windows at `/cameras/<id>/schedule` (Asia/Seoul, weekday
  bitmask, overnight windows belong to the day they start). Two modes:
  **`standard`** (default, the behaviour above) and **`private`**
- `private` keeps the video masked and turns the recognition step off. The
  ML service stores no embedding and makes no face row or sealed crop, no
  suspect match for alerts, no alert, and no inference on edge frames. Footage
  captured in `private` mode can **never** be revealed; the reveal job keeps it
  masked and does not match it
- The masker keeps running. For frames captured in `private` mode every
  masking path — live capture, the on-demand playback view, the evidence clip
  and frame, the reveal output — places masks with the face detector alone
  (no ArcFace embedding), skips the suspect-tier lookup and gives every face the
  strongest (VIP) mask; it never falls back to the full pass (ADR 0012)
- No setting un-masks video. The old `revealed` option was removed; un-masking
  is still only the audited reveal job
- Example: 09:00–18:00 `private` (staff and customers not put through recognition), after
  hours `standard` (recognition + alerts for intruders). This is GDPR
  Art. 5(1)(b)(c) and Art. 25 minimisation by time
- The mode is decided at capture time — as a bound (camera clock to wall clock,
  re-anchored every segment): a frame is `private` if any instant of the bound
  is. Intervals captured in `private` mode are stored per recording
  (`recording_privacy_spans`, delivered together with the footage), listed on
  `/playback/<id>`, and still protect that footage after a later schedule
  change. `/camera/active` reports `privacy_mode` and `privacy_source`, and
  `/grid`, `/live` and `/wall` show a lock badge ("Recognition paused" when the
  ML service failed closed)
- Loosening a schedule needs a fresh TOTP step-up, notifies the other admins and
  is audited; tightening is one click. Only the service role can write the
  schedule table; adding a camera needs the step-up too
- The schedule page and `/health` warn when the running ML build does not
  report `privacy_schedules` on `GET /` (older build: schedules ignored)
- Limits: the live masker picks up a switch on the once-per-second tick;
  recognition resumes a few seconds after a private window ends (conservative
  bound); reveal and the view renderers widen the schedule by 60 s; edits usually
  reach running cameras within about 30 s; after 10 minutes without a readable
  schedule the ML service fails closed and treats every camera as `private` —
  footage captured then can never be revealed (ADR 0012, Limits)

### Live + recording (3 modes)
- 💻 Device — `getUserMedia` (laptop / external webcam)
- 📱 Phone — IP Webcam app URL (MJPEG / snapshot)
- 📹 IP CCTV — RTSP → ML → HLS via hls.js

Recording uploads chunk into 3 MB segments (`session_id` + `chunk_index`)
to stay within Vercel's 4.5 MB body cap on Hobby.

### Other
- TOTP 2FA + SHA-256 hashed recovery codes (regenerate requires fresh TOTP)
- WebAuthn passkeys (counter-regression + UV enforced)
- Per-suspect alert rules: dedup window, burst smoothing, KST quiet hours
- All-faces DBSCAN clustering (`/clusters`)
- Face re-id trail (`/reid`) — cosine match across cameras over time
- ML benchmarks (`/benchmarks` — p50/p95/p99 + effective FPS)
- Active learning labels (`/active-learning`) → F1-optimal threshold suggester
- Webhooks (Slack / Discord / HMAC-signed) + test-fire UI
- GDPR Art.15 export + Art.17 erasure self-service (`/privacy`) — the export ZIP holds profile, audit rows, alert labels, reveal jobs (no biometric templates), camera grants, web vitals, passkeys and push subscriptions (no keys), face-search presets and uploads; its README.txt names any file cut at 10 000 rows
- Multi-camera wall (`/wall`) with auto-refresh (10s)
- WebRTC self-loopback latency demo (`/live-rtc`)
- Admin user CRUD + last-admin protection + super-admin (DB-locked)
- Audit log CSV export with hash-chain integrity check
- AI insights (Claude — anomaly / summary / chat)
- i18n: mn / en / kr (server-resolved cookie + client `useT()` hook)
- PWA manifest, skip-to-content link, `prefers-reduced-motion`, dark/light
- Live monitoring: `/grid` NVR-style multi-camera view (auto/1/2×2/3×3/4×4, Start all,
  focus, fullscreen) and `/wall` with a live-video mode; built-in `demo://lobby|gate|parking`
  camera sources (cam_type `demo`) stream a synthetic looping clip for demos
- Alert workflow: new → acknowledged → closed with notes, tabs on `/alerts`, acknowledge
  from the realtime popup; reveal requests notify the second admin (webhook, push, Telegram)
- Reliability: the ML service records running cameras in `camera_sessions` and resumes them
  after a redeploy (supervisor with backoff); pg_cron probes `/api/uptime` every 5 min and
  posts web app / database / ML down and recovered transitions to Telegram (a full
  Postgres outage needs an external probe — `docs/OBSERVABILITY.md`)
- App shell: sticky header (breadcrumbs, ⌘K palette with actions, live ML/DB status,
  theme + language, account menu), grouped sidebar, phone bottom tab bar, toast
  notifications — all driven by one navigation source (`lib/nav.ts`); Geist typography
- OpenGraph image (Satori-rendered)

---

## Security model

| Layer | Mechanism |
|---|---|
| 1. UI | role-aware navigation — sidebar, header, tab bar and ⌘K palette share `lib/nav.ts` (admin / viewer / auditor) |
| 2. Server gate | `requireAdmin()` / `requireUser()` redirect in every protected route |
| 3. Middleware | auditor allow-list (`/audit*` + own `/my-data`); unauthenticated `/api/*` → 401 JSON |
| 4. RLS | on all 23 `public` tables; 61 policies across 22 of them (45 permissive + 16 restrictive: the second-factor gates of row 16 plus the reveal-authority fence), `retention_deletion_queue` deliberately policy-less (service-role only); super-admin row protected by a BEFORE trigger. Counted live 2026-09-08. Since 2026-09-30 no user token can INSERT, UPDATE or DELETE `recordings` rows (only the ML service and service-role scripts write them) |
| 5. Step-up reauth | TOTP step-up, 15-min cookie TTL; a password step-up is accepted only to *request* a reveal (never replaces a live TOTP step-up) — `lib/auth/step-up.ts` |
| 6. Session pinning | UA fingerprint (network dropped 2026-09-23 — /16 changes forced daily re-logins), HMAC-signed cookie, 7-day TTL; replay signs out every device, expiry only this one |
| 7. 4-eyes reveal | approver ≠ requester, defended at 3 layers (web, CHECK, claim RPC); the one exception is the super admin's own reveal (ADR 0003 amendment) — DB trigger + claim-time re-check, TOTP step-up, audit row, real-time notice, kill switch |
| 8. Reveal authority | hash-chain `K_index` forward-only (ADR 0009) — settable from `/users`; an admin cannot change their own level nor grant a level below their own (closed in `f341c2f`). Every profile is still level 0 (checked 2026-09-23) |
| 9. Crops encrypt-only | new faces never upload a plaintext crop to Storage (Tier 2) |
| 10. Audit hash-chain | tamper-evident; `verify_audit_chain()` SQL helper; head anchored daily outside the DB (RFC 3161). Rows since 2026-12-07 use hash version 2 (length-prefixed fields covering every column — ADR 0004 amendment); older rows keep the `concat_ws('\|')` formula, which omits `ip`/`id`. Only the server writes rows (no browser write grant). Covers every privileged mutation, every auth/step-up event, and the personal-data read paths (sealed-crop decrypt, playback view, live-stream playlist, 1:N search, re-id trail, alert CSV export, reveal-output download — `lib/audit.ts`), collapsed to one row per user per object per 5 min. Does **not** cover page views, dashboard aggregates, HLS segments, the audit-log CSV export, or direct PostgREST reads — those reads are now gated by the data-tier second factor (row 16), but they are still not recorded |
| 11. Storage RLS | every data bucket private (`recordings`, `faces`, `suspects`, `revealed`, `alert-screenshots`); `branding` is public by design (logo + icons only); signed URLs ≤30min where needed |
| 12. CSP + nonce | strict; violations forwarded to Sentry via `/api/csp-report` |
| 13. FastAPI `/docs` | disabled in production (`ALLOW_API_DOCS=1` to re-enable) |
| 14. Dual-key crypto | `ML_ENCRYPTION_KEY_PREV` fallback during rotation |
| 15. Webhook HMAC | SHA-256 signing for generic destinations |
| 16. Second factor at the data tier | RLS restrictive policies AND `private.mfa_ok()` on the ten personal-data tables (`faces`, `alerts`, `recordings`, `cameras`, `suspects`, `clusters`, `reveal_jobs`, `audit_log`, `webhooks`, `camera_sessions`), the admin-writable configuration tables (`retention_policies`, `alert_rules`, `privacy_zones`, `masking_schedules`, `camera_permissions`), `storage.objects`, and inside the four SECURITY DEFINER RPCs, which RLS cannot reach. If a profile has TOTP enabled, its token must carry an `amr` method other than `password` — so an admin password plus the public anon key can no longer read or write through PostgREST — and, since 2026-09-28, its `session_id` must be bound in `private.mfa_sessions`, which only the login flows write (service-role `bind_mfa_session`) right after a verified TOTP code, recovery code or passkey — so a magic-link / recovery session from a hijacked admin mailbox reads nothing either; an unbound session is signed out by the web (`/login?error=session_rebind`). Fails closed for user requests whose claims cannot be read (since 2026-12-07, migration `20261207110000`; service role, cron and direct SQL unchanged); `profiles` and the auth-flow tables are deliberately not gated; kill switch `update private.security_settings set mfa_required = false` (ADR 0011, `docs/adr/0011-mfa-at-the-data-tier.md`) |
| 17. Privacy schedules | tightening only (ADR 0012): `private` windows turn off the recognition step at capture (no embeddings, face rows, crops or alerts; every masking path uses the detector alone for those frames) and block reveal of footage captured in them; no setting can un-mask video. Loosening needs a TOTP step-up + admin notification + audit row; `masking_schedules` is service-role-write only; capture-time facts live in `recording_privacy_spans` (not on `recordings`, which `authenticated` cannot UPDATE) and travel with each segment's delivery; the ML side fails closed after 10 min without a readable schedule |

---

## Project layout

```
mongolz-next/
├── app/
│   ├── (app)/                       # auth-gated
│   │   ├── dashboard/ alerts/ alerts-live/ analytics/ ai/
│   │   ├── audit/ active-learning/ alert-rules/
│   │   ├── backup/ benchmarks/ cameras/ clusters/ compare/   # cameras/[id]/{permissions,schedule}
│   │   ├── db-monitor/ edge-detect/ eval/ faces/ grid/
│   │   ├── health/ jobs/ live/ live-rtc/ playback/
│   │   ├── privacy/ reid/ retention/ reveal-approvals/
│   │   ├── review/ search/ settings/ suspects/
│   │   ├── thresholds/ users/ webhooks/ zk-reveal/
│   │   └── layout.tsx               # shell: sidebar + header + tab bar + toasts + i18n
│   ├── login/                       # email/username + TOTP
│   ├── wall/                        # kiosk grid — admin + viewer, view-only for viewers
│   ├── auth/ setup/
│   ├── api/
│   │   ├── auth/{reauth,totp/...,webauthn/...}/
│   │   ├── faces/[id]/secure-crop/  # unified crop endpoint (ADR 0009)
│   │   ├── recordings/[id]/view/    # on-demand blurred view proxy
│   │   ├── reveal/{start,my-level,[jobId]}/
│   │   ├── ml/{stream,bench}/  search/  reid/trail/
│   │   ├── admin/{backup,...}/  gdpr/{export,delete}/
│   │   ├── monitoring/error-rate/  csp-report/
│   │   └── uptime/                  # public health probe
│   └── opengraph-image.tsx          # Satori OG image
├── components/                      # FaceThumb, Dialog, Camera dialog, …
│   └── ui/                          # Button, Input, Card, Tabs, Skeleton…
├── lib/
│   ├── supabase/{client,server,middleware,auth}.ts
│   ├── auth/{step-up,session-pin,webauthn,totp-recovery,…}.ts
│   ├── i18n/{translations,server,client}.ts
│   ├── ml-client.ts                 # FastAPI proxy helpers
│   ├── camera-crypto.ts             # AES-GCM wrap/unwrap for RTSP URLs
│   ├── stream-ticket.ts             # HMAC-signed HLS access
│   ├── stream-ticket-renewal.ts     # players renew 5-min tickets before expiry
│   ├── hls-playback.ts              # live HLS player (hls.js / native) + renewal
│   ├── webhooks.ts                  # Slack / Discord / generic HMAC
│   └── database.types.ts
├── ml-service/                      # FastAPI + InsightFace + FFmpeg
│   ├── main.py
│   ├── recording_pipeline.py        # Tier 2: encrypt-only crops
│   ├── view_renderer.py             # ADR 0010: on-demand blurred view
│   ├── reveal_job.py
│   ├── privacy_schedule.py          # ADR 0012: schedule evaluation + cache
│   ├── hierarchical_keys.py         # ADR 0009: K_index chain + decrypt_face
│   ├── crypto_utils.py              # AES-256-GCM + dual-key rotation
│   ├── anti_spoof.py / embedding_fusion.py / dp_embeddings.py
│   ├── zk_reveal.py / telemetry.py / storage.py / camera_worker.py
│   ├── tests/                       # pytest suite (210 cases on 2026-09-08)
│   └── Dockerfile + railway.json
├── supabase/
│   ├── config.toml
│   ├── migrations/                  # 85 migrations — files mirror cloud history 1:1 (`supabase migration list --linked`)
│   └── functions/{claude-analysis,telegram-alerts}/
├── e2e/                             # Playwright (public probes, i18n)
└── scripts/                         # create-admin / demo-seed / rotate-keys / backup:restore / …
```

---

## Local dev

```bash
# 1. Supabase local (optional — production work uses cloud project)
brew install supabase/tap/supabase
cd mongolz-next
supabase start                       # ~5 min on first run

# 2. .env.local — every variable is documented in .env.example
# NEXT_PUBLIC_SUPABASE_URL=...
# NEXT_PUBLIC_SUPABASE_ANON_KEY=...
# SUPABASE_SERVICE_ROLE_KEY=...
# NEXT_PUBLIC_ML_SERVICE_URL=http://localhost:8000
# ML_SERVICE_TOKEN=...
# CAMERA_URL_KEY=... STREAM_TICKET_SECRET=... REAUTH_COOKIE_SECRET=... SESSION_PIN_SECRET=...

# 3. Frontend
npm install
npm run create-admin                 # set USER_PASSWORD env first
npm run dev                          # → http://localhost:3000

# 4. ML service
cd ml-service
python3 -m venv venv && source venv/bin/activate
pip install -r requirements.txt
cp .env.example .env                 # fill SUPABASE_*, ML_SERVICE_TOKEN, ML_ENCRYPTION_KEY
uvicorn main:app --reload --port 8000

# 5. Edge functions (AI insights + Telegram)
npx supabase functions deploy claude-analysis --project-ref <ref>
npx supabase functions deploy telegram-alerts --project-ref <ref>
```

---

## Production deploy

```bash
# Frontend + API (Vercel auto-deploys from main; manual override below)
npm run deploy:prod                  # vercel deploy --prod --yes
npm run deploy:staging               # preview build

# ML service (Railway)
cd ml-service && railway up --detach
# Attach a persistent Railway volume and set RECORDING_SPOOL_DIR=/data/recording-spool.
# The spool retains encrypted recordings until both Storage and the DB commit are acknowledged.

# Edge functions
npx supabase functions deploy claude-analysis --project-ref ulybenitqmqjfxtaregp
npx supabase functions deploy telegram-alerts --project-ref ulybenitqmqjfxtaregp
```

---

## Quality gates

```bash
npm run typecheck                    # tsc --noEmit
npm run lint                         # eslint .
npm test                             # jest (222 tests in 25 suites on 2026-09-08)
cd ml-service && venv/bin/pytest -q  # pytest (210 tests on 2026-09-08)
npm run lint:db                      # supabase db lint --linked
npm run lint:migrations              # migration filename + safety-waiver lint
npm run test:sql                     # supabase/tests/*.test.sql on the local Postgres (Docker; starts it + applies migrations)
bash scripts/audit-anchor-tamper-test.sh  # audit chain + external anchor vs tampering, throwaway local DB (Docker, no network)
npm run gen:types                    # regenerate lib/database.generated.ts after every migration
npx playwright test                  # e2e (override base URL via PLAYWRIGHT_BASE_URL)

# Operations
npm run backup:verify                # sample recordings → /reveal/verify-blob decrypt smoke test
npm run rotate:keys -- --key=<NAME>  # ML_ENCRYPTION_KEY · CAMERA_URL_KEY · STREAM_TICKET_SECRET · REAUTH_COOKIE_SECRET · SESSION_PIN_SECRET
npm run demo:seed / npm run demo:wipe
```

### Audit anchor tamper test

`bash scripts/audit-anchor-tamper-test.sh` copies `supabase/` to a scratch
directory with its own project id and port (55822) and starts that database
with the migrations before `20261207120000` (hash version 2). It writes 12
audit rows through the version 1 trigger, applies the remaining migrations —
so those rows are real `hash_version = 1` history, as in production — then
writes 50 rows the way the app does now (service-role INSERT, version 2) and
anchors the head after row 40 the way `.github/workflows/audit-anchor.yml`
does, except that the RFC 3161 token comes from a local self-signed test TSA,
not FreeTSA, so nothing leaves the machine. It then tampers with the ledger as
`supabase_admin` (superuser) and as `postgres` (table owner, not a superuser)
and records what `verify_audit_chain()`, the RUNBOOK §5b `row_hash` comparison
and the TSA token (`scripts/verify-audit-anchor.sh`, which also checks a
published anchor offline) report. Forged rows carry a valid `row_hash` (the
attacker replays the trigger, asks the verifier, or calls
`private.audit_row_hash_v2()`; the three agree). The database and its volume
are deleted afterwards. Needs Docker, the Supabase CLI, `jq` and OpenSSL 3
(`OPENSSL=/opt/homebrew/opt/openssl@3/bin/openssl` on macOS). Run on
2026-12-07 against the migrations at `cc510e2`: 60/60 case runs matched the
expected outcome (27 attack cases: 14 caught, 13 not);
`ANCHOR_TEST_LEGACY_ROWS=0` runs the same on a chain with no version 1 rows.

| Tampering by a database administrator | `verify_audit_chain()` | Anchor check | Caught |
|---|---|---|---|
| Edit an old row, leave the hashes (version 2: `ip` and `subject_id` included) | flags the row | match | yes |
| Edit, delete or insert a row before the anchor, then re-hash every later row (as version 2, or relabelled version 1) | clean | `row_hash` differs; the token does not cover the row now at that id | yes |
| Delete the anchored row and everything after it, or `TRUNCATE` | clean | row missing | yes |
| Delete one row without re-hashing | flags the next row | match | yes |
| Insert a forged row — stamped version 2 or version 1 — at a free id between two version 2 rows | flags the row after it | match | yes |
| Re-attribute a version 2 row and keep its original copy at a free id | flags the next row and the copy | match | yes |
| Replace the anchored JSON in the comment, keep the token | clean | token fails | yes |
| Rewrite or delete rows written after the newest anchor; append forged rows, stamped either version (the service-role key alone can append, always as version 2) | clean | match | no — the next anchor freezes whatever is there |
| Append a forged row with an old `created_at` (the service-role key alone can: the trigger keeps a caller-supplied `created_at`) | clean | match | no — only a `created_at`-order check (not in the repo) flags it |
| Insert a forged row — either stamp — at a free id inside the version 1 history, or below the first row | clean | match | no |
| Re-attribute a version 1 row and keep its original copy at a free id | clean | match | no (the original survives, out of place) |
| Change `ip` or `subject_id` of a version 1 row | clean | match | no — version 1 hashes neither |
| Re-stamp a rewritten head with a fresh token, paste it into the old comment | clean | match, token valid | only if the token's genTime is compared with the comment time (`--claimed-time`) |

Since `20261207120000` a version 2 row must chain to the row before it by id,
so a forged, moved or replaced row is reported whenever the row after it is
version 2. The rows written before that migration keep the older rule — a
recorded `prev_hash` may name any existing row, or genesis — and an anchor
pins one `row_hash`, not the set of rows before it. So the version 1 part of
the ledger (every id below the first version 2 row) still accepts a newly
forged row at a free id and a rewritten row with a kept original, and nothing
ties its `ip` or `subject_id` to the hash. Stamping a new row version 1 does
not help outside that range: between version 2 rows it breaks the next row,
and relabelling later rows changes the anchored `row_hash`. The test also
reports rules that are not in the migrations: the version 2 chaining rule
applied to every row, which catches all the free-id cases (production would
need an allow-list for the rows the migrations document as exceptions:
backfilled early rows, the 2026-09-23 race); "no version 1 row above a version
2 row", which catches a version 1 stamp used after the migration but not one
inside the version 1 history; and `created_at` never going backwards by id,
which catches the backdated append and the kept original (in production that
check needs a small tolerance, because `created_at` is the transaction start
while ids follow the order the chain lock is taken). Service-role `UPDATE` and
`DELETE` are refused by the immutability trigger, and the hash trigger
overrides a `hash_version`, `prev_hash` or `row_hash` the inserter supplies.

---

## Hardening pass — 2026-09-06

Full start-to-finish audit (DB → auth → API → UI → ML). Highlights:

- Migration history mirrors the cloud project 1:1 (85 files as of 2026-09-08). `npm run gen:types`
  regenerates `lib/database.generated.ts`; every Supabase client is typed.
- Self-signup is blocked at the DB (`handle_new_user` requires a confirmed
  identity and always assigns `viewer`); the super-admin guard reads JWT
  claims; `profiles` columns are least-privilege; the audit hash chain is
  serialised with an advisory lock in UTC.
- HMAC cookies are purpose-bound (`:v2`), session pinning is enforced for
  TOTP-enabled users, passkeys require user verification, recovery codes work
  at the TOTP login step, and redirect targets are sanitised centrally.
- 4-eyes reveal approvals use compare-and-swap + step-up auth (the super admin's own reveals skip the second admin — ADR 0003 amendment); backups use
  per-table column allow-lists; CSV exports neutralise spreadsheet formulas;
  the retention sweep deletes storage objects and honours the audit-log hold.
- ML: one `FaceMasker` (Haar + periodic InsightFace) serves the recording
  pipeline, the on-demand view and reveal; recordings finalise crash-safe;
  chunked uploads are assembled server-side with abandoned-session sweeps;
  reveal jobs are claimed by CAS under a global render slot.

---

## ADR index

- **0009 — Hash-chain reveal authority** (`docs/adr/0009-*.md` if added,
  otherwise see CLAUDE.md "Tier 1" + "Tier 2" sections): per-face
  `K_index` derived by HKDF forward chain; forward-only access; sealed
  embedding + sealed crop pixels share the same `K_index`.
- **0010 — One encrypted source per recording**: `*_original.mp4.enc` is the
  sole artifact; the blurred view is derived at request time. Legacy `baked`
  recordings continue via the strategy discriminator. Rollback via
  `BLUR_STRATEGY=baked`.
- **0011 — Second factor at the data tier** (`docs/adr/0011-mfa-at-the-data-tier.md`):
  restrictive RLS policies require `private.mfa_ok()`, so a TOTP account's
  password-only token reaches no personal data; amended 2026-09-28 with session
  binding, so neither does an e-mail-minted (magic-link / recovery) session;
  amended 2026-12-07 to fail closed for user tokens it cannot read.
- **0012 — Privacy schedules can only tighten protection**
  (`docs/adr/0012-privacy-schedules-tightening-only.md`): `standard` / `private`
  modes evaluated at capture time; `private` turns the recognition step off and
  makes that footage unrevealable; loosening needs TOTP step-up.
- **0013 — Optional face-encrypted recording mode — withdrawn 2026-10-01**
  (`docs/adr/0013-face-encrypted-recording-mode.md`): owner decision; no camera
  ever used it, and the code and schema were removed
  (migration `20261001100000`).

---

## Test users

Created via `npm run create-{admin,viewer,auditor}` — passwords are read from
`USER_PASSWORD` at creation. Production credentials are NOT shipped with the
repo; rotate immediately after first login. Admin accounts require TOTP 2FA on
every sign-in. Username-only login resolves via the `email_for_username()`
RPC, so `khajybyek` and `khajybyek@gmail.com` both work.

| Role | Scope |
|---|---|
| `admin` | full CRUD; reveal_level set per profile (0 = director) |
| `viewer` | recordings + live; view-only NVR grid/wall (no start/stop); aggregate camera health only — no face crops or ids; no reveal. Only cameras with a `camera_permissions` grant for that viewer — lists, health, playback and live alike (default-deny since migration `20261207100000`), plus their own browser uploads; with no grant the pages say "ask an administrator" |
| `auditor` | only `/audit*`; middleware blocks every other path |
| `super_admin` | DB-locked flag; cannot be demoted/deleted via app or SQL by anyone except postgres / service_role / supabase_admin |

---

## Stack at a glance

Next.js 16 · React 19 · TypeScript 5 · Tailwind · Recharts · hls.js · ONNX
Runtime Web (WebGPU + WASM) · Supabase (Postgres 17 · pgvector · Auth ·
Storage · Edge Functions) · Python 3.11 · FastAPI · InsightFace ArcFace
(buffalo_l, 512-dim) · OpenCV · FFmpeg · AES-256-GCM · pg_net · Claude
(anomaly/summary/chat) · Sentry · Playwright · Jest 30 · pytest.

Suite sizes move every week, so take them from the runners rather than from
this line: on 2026-09-08 it was **222 Jest** (25 suites, `npx jest`) +
**210 pytest** (`pytest --collect-only -q`) + **98 Playwright** cases
(6 spec files × 2 browser projects), all green. Note what that number does not
cover: there is no component test and no server-action test, so the login,
passkey and recovery-code paths are exercised only end-to-end.

## License

The code in this repository is released under the [MIT License](LICENSE).
It does not cover material owned by others that the repository contains or
uses:

- `ml-service/samples/` — AI-generated sample faces used for demo cameras
  and tests.
- `public/models/face_detect.onnx` — the browser face detector keeps its
  upstream license.
- InsightFace's pretrained models (`buffalo_l`), which the ML service
  downloads at runtime, are not part of the repository and come with their
  own non-commercial terms.
