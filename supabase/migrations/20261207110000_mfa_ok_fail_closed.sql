-- ============================================================================
-- private.mfa_ok() fails CLOSED for end-user requests (2026-12-07)
-- Amends ADR 0011 (docs/adr/0011-mfa-at-the-data-tier.md, "Fail closed").
-- ============================================================================
--
-- WHY
-- ---
-- private.mfa_ok() (20260908110000, session binding 20260928120000) answered
-- TRUE whenever it could not decide: settings unreadable, JWT claims missing
-- or malformed, no `sub`, `amr` missing / not an array / empty / unparseable,
-- no `session_id`, a lookup that raised. It guards RESTRICTIVE policies on 16
-- public tables plus storage.objects, the policies of 10 more (incidents and
-- their evidence tables, face_search_presets, edge_agents,
-- edge_ingest_events, upload_jobs) and 12 SECURITY DEFINER RPCs
-- (camera_health, camera_trail, camera_anomaly_scores, face_in_privacy_zone,
-- review_face and the seven incident RPCs), so "cannot decide" meant "allow
-- everything the role grants". A token whose claims the gate cannot read is
-- the token it should trust least.
--
-- WHO IS AN END USER
-- ------------------
-- The request runs as the `authenticated` database role, or its JWT claims
-- say role = authenticated. The database role is current_setting('role'):
-- PostgREST, Storage and Realtime (realtime.apply_rls) set it from the
-- verified token with set_config('role', ..., true) on every user request,
-- and SECURITY DEFINER leaves it alone (only current_user changes), so it
-- still says `authenticated` inside the gated RPCs. Every other caller keeps
-- the previous verdicts exactly (same branches, same answers):
--   * service_role: the Next server, the ML service, the edge functions'
--     service clients, Vercel crons (anomaly-sweep calls
--     camera_anomaly_scores() with the service key) -> role service_role,
--     claims role service_role -> true;
--   * postgres / supabase_admin / pg_cron (all four jobs run as postgres and
--     call no gated function) / migrations / SQL editor / GoTrue triggers
--     -> role 'none', no claims -> true;
--   * anon -> claims without `sub` -> true. anon holds EXECUTE on neither
--     mfa_ok() nor any function that calls it, and every policy that calls it
--     is TO authenticated, so anon never reaches it in practice.
-- A user token cannot reach the internal path: the API servers set the role
-- from the signed token and `authenticated` cannot SET ROLE to anything.
--
-- END-USER VERDICTS (previous answer in brackets)
-- ----------------------------------------------
--   mfa_required = false (kill switch)                       true   [true]
--   settings cannot be read (table / column gone, error)     secure defaults:
--     mfa_required = true, mfa_session_binding = true        [true]
--   claims absent, not JSON, not an object                   false  [true]
--   `sub` absent or not a uuid                               false  [true]
--   no profile row for `sub`                                 false  [true]
--   profile without TOTP (viewer, auditor, plain admin)      true   [true]  policy, not fail-open
--   TOTP, `amr` absent / not an array / empty                false  [true]
--   TOTP, an `amr` entry without a readable method           false  [true]
--   TOTP, every `amr` entry is `password`                    false  [false]
--   TOTP, mfa_session_binding = false (kill switch)          true   [true]
--   TOTP, `session_id` absent or not a uuid                  false  [true]
--   TOTP, session not bound in private.mfa_sessions          false  [false]
--   TOTP, otp / passkey / totp entry and a bound session     true   [true]
--   any other error                                          false  [true / error]
-- On this path the claims' `role` is not trusted any more: a request running
-- as `authenticated` whose claims say service_role is judged like any user
-- (PostgREST derives the database role FROM that claim, so the two never
-- disagree for a real token).
--
-- WHY NO LEGITIMATE FLOW IS REFUSED
-- ---------------------------------
-- Every user token this app uses is a GoTrue access token for a real session:
-- `sub`, `role`, `aal`, `amr` ([{method, timestamp}]) and `session_id`.
--   * TOTP / recovery-code login (app/login/actions.ts): the password step
--     signs its half-session out; the real session is minted with
--     admin.generateLink + verifyOtp (amr otp) and bound by
--     bindMintedSession (lib/auth/mfa-session.ts), which FAILS the login when
--     the token has no session_id — so every TOTP login since 20260928120000
--     has proven the claim.
--   * Passkey login (app/api/auth/passkey/login/finish): same mint + bind.
--   * Viewer / auditor / admin without TOTP: password grant, profile without
--     TOTP -> true whatever the amr says.
--   * Step-up (/api/auth/reauth: throwaway non-persisting client; TOTP
--     step-up: code checked server-side) never re-mints the browser session;
--     TOTP enrolment signs the old password session out.
--   * Token refresh keeps session_id and the session's AMR claims.
--   * Realtime and Storage pass the full JWT payload as request.jwt.claims.
--   * claude-analysis asks public.mfa_status() with the caller's own token;
--     its ledger / quota client is the service role. telegram-alerts does
--     not query the database. The ML service uses only the service role.
-- What IS newly refused: hand-built or third-party tokens signed with the
-- project secret that leave out `sub`, `amr` or `session_id`, and tokens of
-- users whose profile row is gone. Studio "view as user" impersonation of a
-- TOTP admin was refused before and still is (hand-built claims, never a
-- bound session). Viewers and auditors see no change.
--
-- KILL SWITCHES (unchanged; no deploy; run as postgres — SQL editor,
-- `supabase db query --linked`, psql — the gate never applies to that role)
-- ----------------------------------------------------------------------------
--   update private.security_settings
--      set mfa_required = false, updated_at = now(),
--          updated_by = 'incident <ref> — <who>';          -- everything
--   ... set mfa_session_binding = false ...                -- binding only
-- Only an explicit `false` disables. Re-arm with `= true`. The two columns
-- are read separately, so one of them disappearing never disarms the other.
-- A missing row enforces both (UPDATE 0: re-insert it with the switch off).
-- If the table itself is broken the switches cannot be read and the gate
-- enforces; break glass (as postgres), then repair the table and re-run
-- section 1 of this file:
--   create or replace function private.mfa_ok() returns boolean
--     language sql stable security definer
--     set search_path = private, public, pg_catalog as $$ select true $$;
-- Lock-out symptoms and recovery: docs/RUNBOOK.md §2.4 "Break-glass: TOTP
-- admins see an empty console".
--
-- ROLLBACK (restores the fail-open behaviour; paste as postgres)
-- --------------------------------------------------------------
-- Re-create private.mfa_ok() (section 5) and public.mfa_session_bound()
-- (section 4) from 20260928120000_mfa_session_binding.sql verbatim, with
-- their REVOKE / GRANT / COMMENT lines. CREATE OR REPLACE keeps owner and
-- grants. Nothing else changes in this file.
-- While THIS version is live, never drop private.mfa_sessions (a step of the
-- 20260928120000 rollback, which re-creates mfa_ok() first) before mfa_ok()
-- itself is replaced: with the table gone every TOTP end-user session is
-- refused, unless mfa_session_binding = false. Dropping only that column
-- leaves the binding enforced (secure default).
--
-- DEPLOY ORDER
-- ------------
-- Database only: no web, ML or edge-function change. Before `db push`, from a
-- real admin session, `rpc/mfa_status` must say amr_present true,
-- session_id_present true, mfa_ok true (ADR 0011 post-deploy check); repeat
-- it after, and open /grid as a viewer and /audit as the auditor. No
-- signature change, so no `gen:types`.
-- ============================================================================

-- ─── 1. The gate ────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION private.mfa_ok()
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = private, public, pg_catalog
AS $fn$
DECLARE
  -- The database role of the request ('none' = no SET ROLE: postgres, cron).
  -- SECURITY DEFINER changes current_user, not this setting.
  v_user_req   boolean := coalesce(current_setting('role', true), 'none') = 'authenticated';
  v_claims     jsonb;
  v_claims_ok  boolean := false;
  v_required   boolean;
  v_binding    boolean;
  v_uid        uuid;
  v_totp       boolean;
  v_amr        jsonb;
  v_entries    integer;
  v_unreadable integer;
  v_passwords  integer;
  v_sid        uuid;
BEGIN
  -- (0) Claims, through Supabase's own accessor (both GUC spellings). A value
  --     that is not JSON makes auth.jwt() raise: malformed, not absent.
  BEGIN
    v_claims := auth.jwt();
    v_claims_ok := v_claims IS NOT NULL AND jsonb_typeof(v_claims) = 'object';
  EXCEPTION WHEN OTHERS THEN
    v_claims := NULL;
    v_claims_ok := false;
  END;
  -- End user: runs as `authenticated`, or its claims say so.
  IF v_claims_ok AND coalesce(v_claims->>'role', '') = 'authenticated' THEN
    v_user_req := true;
  END IF;

  BEGIN
    -- (a) Global kill switch. Only an explicit false disables. A missing row
    --     enforces (as before). Unreadable: internal callers allow (as
    --     before); an end user gets the secure default.
    BEGIN
      SELECT s.mfa_required INTO v_required FROM private.security_settings s WHERE s.id;
    EXCEPTION WHEN OTHERS THEN
      IF NOT v_user_req THEN
        RETURN true;
      END IF;
      v_required := true;
    END;
    IF v_required IS FALSE THEN
      RETURN true;
    END IF;

    -- (b) Claims absent or malformed: an end user is refused; for internal
    --     callers (direct SQL, cron, postgres) this is the normal case.
    IF NOT v_claims_ok THEN
      RETURN NOT v_user_req;
    END IF;

    -- (c) Trusted server claims — internal callers only. A request running
    --     as `authenticated` is never trusted on its claims' word.
    IF NOT v_user_req
       AND coalesce(v_claims->>'role', '') IN ('service_role', 'supabase_admin') THEN
      RETURN true;
    END IF;

    -- (d) Subject.
    BEGIN
      v_uid := nullif(v_claims->>'sub', '')::uuid;
    EXCEPTION WHEN OTHERS THEN
      RETURN NOT v_user_req;
    END;
    IF v_uid IS NULL THEN
      RETURN NOT v_user_req;
    END IF;

    -- (e) Profile. No TOTP enrolled -> nothing to prove (policy). No profile
    --     row -> an end user cannot be judged and is refused.
    SELECT p.totp_enabled INTO v_totp FROM public.profiles p WHERE p.id = v_uid;
    IF NOT FOUND THEN
      RETURN NOT v_user_req;
    END IF;
    IF v_totp IS NOT TRUE THEN
      RETURN true;
    END IF;

    -- (f) amr. GoTrue writes [{"method": ..., "timestamp": ...}]; the RFC 8176
    --     string form is accepted too. An entry without a readable method is
    --     "unreadable".
    v_amr := v_claims->'amr';
    IF v_amr IS NULL OR jsonb_typeof(v_amr) <> 'array' THEN
      RETURN NOT v_user_req;
    END IF;

    SELECT count(*),
           count(*) FILTER (WHERE m.method IS NULL),
           count(*) FILTER (WHERE m.method = 'password')
      INTO v_entries, v_unreadable, v_passwords
      FROM jsonb_array_elements(v_amr) AS e(entry)
      CROSS JOIN LATERAL (
        SELECT nullif(CASE jsonb_typeof(e.entry)
                        WHEN 'object' THEN CASE WHEN jsonb_typeof(e.entry->'method') = 'string'
                                                THEN e.entry->>'method' END
                        WHEN 'string' THEN e.entry #>> '{}'
                      END, '') AS method
      ) AS m;

    -- Nothing but "password": refused on both paths (unchanged).
    IF v_entries > 0 AND v_passwords = v_entries THEN
      RETURN false;
    END IF;
    -- An end user's empty or partly unreadable amr proves nothing.
    IF v_user_req AND (v_entries = 0 OR v_unreadable > 0) THEN
      RETURN false;
    END IF;

    -- (g) Session binding (20260928120000). Independent kill switch, read on
    --     its own so a missing column never disarms mfa_required.
    BEGIN
      SELECT s.mfa_session_binding INTO v_binding FROM private.security_settings s WHERE s.id;
    EXCEPTION WHEN OTHERS THEN
      IF NOT v_user_req THEN
        RETURN true;
      END IF;
      v_binding := true;
    END;
    IF v_binding IS FALSE THEN
      RETURN true;
    END IF;

    BEGIN
      v_sid := nullif(v_claims->>'session_id', '')::uuid;
    EXCEPTION WHEN OTHERS THEN
      RETURN NOT v_user_req;
    END;
    IF v_sid IS NULL THEN
      RETURN NOT v_user_req;
    END IF;

    --     The binding row dies with its session (FK ON DELETE CASCADE), so a
    --     signed-out session's unexpired token is refused too.
    BEGIN
      RETURN EXISTS (
        SELECT 1 FROM private.mfa_sessions m
        WHERE m.session_id = v_sid AND m.user_id = v_uid
      );
    EXCEPTION WHEN OTHERS THEN
      RETURN NOT v_user_req;
    END;
  EXCEPTION WHEN OTHERS THEN
    -- Anything not foreseen above: an end user is refused; an internal
    -- caller gets the error, as before.
    IF v_user_req THEN
      RETURN false;
    END IF;
    RAISE;
  END;
END;
$fn$;

REVOKE ALL ON FUNCTION private.mfa_ok() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.mfa_ok() TO authenticated, service_role;

COMMENT ON FUNCTION private.mfa_ok() IS
  'Data-tier second factor (ADR 0011). For an end-user request (database role '
  'authenticated, or claims role authenticated) true only when the profile has '
  'no TOTP, or the token''s amr names a method other than password AND its '
  'session_id is bound in private.mfa_sessions; anything it cannot read or '
  'decide is false (fail closed, 20261207110000). Other callers (service_role, '
  'postgres, pg_cron, anon) keep the previous answers. Kill switches: update '
  'private.security_settings set mfa_required = false (everything) or '
  'mfa_session_binding = false (binding only); for an end user, settings that '
  'cannot be read count as on.';

-- ─── 2. "Would the data tier accept this session?" — same switch semantics ──
-- Body of 20260928120000 section 4, except that settings which cannot be read
-- now mean "both switches on", like mfa_ok() for an end user: the web then
-- sends an unbound TOTP session back to /login instead of rendering the empty
-- console the data tier would give it. Service-role only, as before.
CREATE OR REPLACE FUNCTION public.mfa_session_bound(p_session_id uuid)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = private, public, pg_catalog
AS $fn$
DECLARE
  v_required boolean;
  v_binding  boolean;
BEGIN
  -- Only an explicit false disables; each switch is read on its own.
  BEGIN
    SELECT s.mfa_required INTO v_required FROM private.security_settings s WHERE s.id;
  EXCEPTION WHEN OTHERS THEN
    v_required := NULL;
  END;
  BEGIN
    SELECT s.mfa_session_binding INTO v_binding FROM private.security_settings s WHERE s.id;
  EXCEPTION WHEN OTHERS THEN
    v_binding := NULL;
  END;
  IF v_required IS FALSE OR v_binding IS FALSE THEN
    RETURN true;
  END IF;

  -- No session id -> unknown (NULL). The web treats NULL as "do not sign out".
  IF p_session_id IS NULL THEN
    RETURN NULL;
  END IF;

  RETURN EXISTS (SELECT 1 FROM private.mfa_sessions m WHERE m.session_id = p_session_id);
END;
$fn$;

REVOKE ALL ON FUNCTION public.mfa_session_bound(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mfa_session_bound(uuid) TO service_role;

COMMENT ON FUNCTION public.mfa_session_bound(uuid) IS
  'Service-role only. True when the session is bound in private.mfa_sessions, '
  'or when binding is switched off (mfa_required or mfa_session_binding = false); '
  'settings that cannot be read count as on (20261207110000). NULL for a NULL '
  'session id. Used by the web to force a re-login of an unbound TOTP session '
  'instead of rendering an empty console.';
