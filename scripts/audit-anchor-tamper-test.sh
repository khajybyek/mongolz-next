#!/usr/bin/env bash
# End-to-end tamper test for the audit hash chain and its external anchor
# (.github/workflows/audit-anchor.yml, docs/RUNBOOK.md §5b), on a THROWAWAY
# local Supabase database. No network calls.
#
#   bash scripts/audit-anchor-tamper-test.sh
#
# 1. Copies supabase/ (config, migrations, seed) to a scratch directory with
#    its own project_id and db ports and starts that database with the
#    migrations BEFORE the one that adds audit_log.hash_version
#    (20261207120000). It writes 12 audit rows the way the app did then
#    (service_role INSERT, the version 1 hash trigger; one rolled-back insert
#    leaves an id gap after legacy row 6), applies the remaining migrations —
#    the upgrade production went through, so those rows are genuine
#    hash_version 1 history — and loads the test helpers
#    (scripts/audit-anchor/setup.sql). ANCHOR_TEST_LEGACY_ROWS=0 skips the
#    history (a chain that is version 2 from its first row). The shared
#    supabase_db_mongolz-next volume is never touched.
# 2. Writes 50 audit rows the way the app does now (service_role INSERT, hash
#    trigger, hash_version 2; one rolled-back insert leaves an id gap after
#    row 25). After row 40 it anchors the head exactly like the daily
#    workflow — audit_chain_head() as service_role, jq -cS, openssl ts -query,
#    the workflow's openssl ts -verify, the issue-comment format — except that
#    the RFC 3161 token comes from a local self-signed test TSA
#    (openssl ts -reply, timeStamping EKU) instead of FreeTSA.
# 3. Runs every attack case as a database administrator — supabase_admin
#    (superuser) and postgres (table owner, not a superuser: the role of the
#    dashboard SQL editor) — restoring the pristine rows before each case, and
#    records what each detector sees:
#      verify   public.verify_audit_chain(): hash_version 2 rows must chain to
#               the row before them by id; hash_version 1 rows may also chain
#               to any existing row, or genesis, through their recorded
#               prev_hash
#      runbook  anchored {id, row_hash, created_at} = the row now at that id
#      token    the TSA token over the published anchor JSON, and over the
#               row now at the anchored id (scripts/verify-audit-anchor.sh),
#               plus genTime against the time the anchor was posted
#      linear   the version 2 chaining rule applied to EVERY row (NOT in the
#               repo for hash_version 1 rows)
#      version order  a rule that is NOT in the repo: no hash_version 1 row
#               above a hash_version 2 row by id
#      created_at order  another rule that is NOT in the repo: created_at
#               never goes backwards by id (the trigger keeps a
#               caller-supplied created_at)
#    It also checks what the service-role key alone can do (append, also
#    with an old created_at: yes; stamp a row hash_version 1 or supply its
#    hashes: the trigger overrides both; UPDATE/DELETE: refused by the
#    immutability trigger).
# 4. Compares each observation with its expected outcome, prints a table and
#    writes a JSON report. Exit 0 only when every case matches.
# 5. Stops the database and deletes its volume (ANCHOR_TEST_KEEP=1 keeps it).
#
# Expected outcomes follow from the verifier, not from a previous run:
#   * a forged, moved or edited row is reported when the row AFTER it by id is
#     hash_version 2 (that row no longer chains to its predecessor), or when
#     its own stamp is 2 and it does not chain to the row before it;
#   * where the row after it is hash_version 1 — anywhere inside the version 1
#     history, or below the first row when the chain starts with version 1 —
#     the recorded-link fallback accepts it, whatever version the forged row is
#     stamped with (cases v_b, v_c, vi_b, viii_c);
#   * hash_version 1 covers neither id, ip nor subject_id (case ix_a);
#   * relabelling version 2 rows as version 1 and re-hashing them satisfies
#     the verifier but changes every row_hash, the anchored one included
#     (case viii_d) — the same outcome as re-hashing in version 2 (case ii);
#   * anything after the newest anchor can be rewritten or appended, with
#     either stamp, until the next anchor (cases iii, iv_a, iv_c, viii_b).
#
# Never connects to anything but the local container. As anon, authenticated
# or service_role it only INSERTs into audit_log and calls functions granted
# to service_role, checked first (supautils kills the backend when those roles
# call a function they may not execute).
#
# Environment (all optional):
#   ANCHOR_TEST_PROJECT_ID   default mongolz-anchor-test (never mongolz-next)
#   ANCHOR_TEST_DB_PORT      default 55822; ANCHOR_TEST_SHADOW_PORT default 55820
#   ANCHOR_TEST_ATTACKERS    default "supabase_admin postgres"
#   ANCHOR_TEST_LEGACY_ROWS  hash_version 1 rows written before the hash v2
#                            migration: default 12; 0 = none (then the cases
#                            that need version 1 history are skipped)
#   ANCHOR_TEST_RECOMPUTE    attacker recompute strategies for case ii, default
#                            "replay oracle sql_v2"; the first one serves the
#                            other recompute cases. replay re-inserts rows
#                            through the live hash trigger, oracle uses the
#                            hash verify_audit_chain() expects, sql_v2 calls
#                            private.audit_row_hash_v2() directly.
#   ANCHOR_TEST_WORKDIR      default a new mktemp directory (anchors, logs, report)
#   ANCHOR_TEST_REPORT       default $ANCHOR_TEST_WORKDIR/anchor_tamper.json
#   ANCHOR_TEST_KEEP=1       leave the database running afterwards
#   OPENSSL                  an OpenSSL 3 binary (macOS: /opt/homebrew/opt/openssl@3/bin/openssl)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPERS="$ROOT/scripts/audit-anchor"
VERIFY="$ROOT/scripts/verify-audit-anchor.sh"

PROJECT_ID="${ANCHOR_TEST_PROJECT_ID:-mongolz-anchor-test}"
DB_PORT="${ANCHOR_TEST_DB_PORT:-55822}"
SHADOW_PORT="${ANCHOR_TEST_SHADOW_PORT:-55820}"
ATTACKERS="${ANCHOR_TEST_ATTACKERS:-supabase_admin postgres}"
RECOMPUTE="${ANCHOR_TEST_RECOMPUTE:-replay oracle sql_v2}"
LEGACY_ROWS="${ANCHOR_TEST_LEGACY_ROWS:-12}"
WORK="${ANCHOR_TEST_WORKDIR:-$(mktemp -d "${TMPDIR:-/tmp}/audit-anchor-test.XXXXXX")}"
REPORT="${ANCHOR_TEST_REPORT:-$WORK/anchor_tamper.json}"
export OPENSSL="${OPENSSL:-openssl}"
DB_CONTAINER="supabase_db_${PROJECT_ID}"
MAX_SKEW=5   # seconds allowed between token genTime and the anchor's posting time (local TSA, same clock)

die() { echo "audit-anchor-test: $*" >&2; exit 1; }
now() { if [[ -n "${EPOCHREALTIME:-}" ]]; then echo "$EPOCHREALTIME"; else date +%s; fi; }
since() { awk -v a="$1" -v b="$(now)" 'BEGIN { printf "%.2f", b - a }'; }
load_avg() { uptime | sed 's/.*load averages*: *//' | tr -d ','; }

[[ "$PROJECT_ID" != "mongolz-next" ]] || die "refusing the shared project id mongolz-next"
[[ "$PROJECT_ID" =~ ^[A-Za-z0-9_-]+$ ]] || die "bad ANCHOR_TEST_PROJECT_ID"
[[ "$DB_PORT" =~ ^[0-9]+$ && "$SHADOW_PORT" =~ ^[0-9]+$ ]] || die "bad port"
[[ "$LEGACY_ROWS" =~ ^[0-9]+$ ]] && (( LEGACY_ROWS == 0 || (LEGACY_ROWS >= 8 && LEGACY_ROWS <= 200) )) \
  || die "ANCHOR_TEST_LEGACY_ROWS must be 0 or 8..200"
command -v docker >/dev/null || die "docker not found"
command -v jq >/dev/null || die "jq not found"
ossl_version=$("$OPENSSL" version 2>/dev/null || true)
[[ "$ossl_version" == "OpenSSL 3"* ]] || die "needs OpenSSL 3 (set OPENSSL=...)"
if command -v supabase >/dev/null 2>&1; then SUPABASE=(supabase); else SUPABASE=(npx --yes supabase); fi
docker info >/dev/null 2>&1 || die "docker is not running"
if docker inspect "$DB_CONTAINER" >/dev/null 2>&1 || docker volume inspect "$DB_CONTAINER" >/dev/null 2>&1; then
  die "$DB_CONTAINER already exists; remove it first: supabase stop --no-backup --project-id $PROJECT_ID"
fi

mkdir -p "$WORK"
LOG="$WORK/run.log"; : > "$LOG"
ANCHORS="$WORK/anchors"; TSA="$WORK/tsa"; SB="$WORK/sb"; RESULTS="$WORK/cases.jsonl"
mkdir -p "$ANCHORS" "$TSA" "$SB/supabase"; : > "$RESULTS"
T0=$(now); LOAD_START=$(load_avg)
echo "audit-anchor-test: work dir $WORK (load $LOAD_START)"

# ── 1. scratch database ─────────────────────────────────────────────────────
# The migration that introduces hash_version splits the run: the version 1
# history is written before it, as in production.
SPLIT=$(cd "$ROOT/supabase/migrations" && grep -lE 'add column( if not exists)? hash_version' -- *.sql | sort | head -n 1 || true)
[[ -n "$SPLIT" ]] || die "no migration adds audit_log.hash_version; this test needs 20261207120000 or later"
rm -rf "$SB/supabase/migrations"   # a reused work dir must not keep the held-back migrations
mkdir -p "$SB/supabase/migrations"
copy_migrations() {  # before | all
  local f
  for f in "$ROOT"/supabase/migrations/*; do
    if [[ "$1" == before && ! "$(basename "$f")" < "$SPLIT" ]]; then continue; fi
    cp -R "$f" "$SB/supabase/migrations/"
  done
}
if (( LEGACY_ROWS > 0 )); then copy_migrations before; else copy_migrations all; fi
[[ -f "$ROOT/supabase/seed.sql" ]] && cp "$ROOT/supabase/seed.sql" "$SB/supabase/seed.sql"
sed -e "s/^project_id = .*/project_id = \"$PROJECT_ID\"/" \
    -e "/^\[db\]/,/^\[/ s/^port = .*/port = $DB_PORT/" \
    -e "/^\[db\]/,/^\[/ s/^shadow_port = .*/shadow_port = $SHADOW_PORT/" \
    "$ROOT/supabase/config.toml" > "$SB/supabase/config.toml"
grep -q "^project_id = \"$PROJECT_ID\"$" "$SB/supabase/config.toml" || die "could not set project_id"
grep -q "^port = $DB_PORT$" "$SB/supabase/config.toml" || die "could not set the db port"

cleanup() {
  local rc=$?
  if [[ "${ANCHOR_TEST_KEEP:-0}" != 1 ]]; then
    "${SUPABASE[@]}" stop --no-backup --workdir "$SB" >>"$LOG" 2>&1 || true
    docker rm -f "$DB_CONTAINER" >/dev/null 2>&1 || true
    docker volume rm "$DB_CONTAINER" >/dev/null 2>&1 || true
    if docker inspect "$DB_CONTAINER" >/dev/null 2>&1 || docker volume inspect "$DB_CONTAINER" >/dev/null 2>&1; then
      echo "audit-anchor-test: WARNING $DB_CONTAINER container or volume still present" >&2
    fi
  else
    echo "audit-anchor-test: kept $DB_CONTAINER (supabase stop --no-backup --project-id $PROJECT_ID)" >&2
  fi
  exit "$rc"
}
trap cleanup EXIT

# psql inside the container over 127.0.0.1 (trust for local connections).
psql_as() {
  local role="$1"; shift
  docker exec -i -e PGTZ=UTC "$DB_CONTAINER" \
    psql -w -h 127.0.0.1 -U "$role" -d postgres -X -q -At -v ON_ERROR_STOP=1 "$@"
}

if (( LEGACY_ROWS > 0 )); then
  echo "audit-anchor-test: starting $DB_CONTAINER on port $DB_PORT (migrations before $SPLIT)"
else
  echo "audit-anchor-test: starting $DB_CONTAINER on port $DB_PORT (all migrations, no version 1 history)"
fi
T_DB=$(now)
"${SUPABASE[@]}" db start --workdir "$SB" >>"$LOG" 2>&1 || { tail -40 "$LOG" >&2; die "supabase db start failed"; }
for _ in $(seq 1 60); do
  docker exec "$DB_CONTAINER" pg_isready -U postgres -q >/dev/null 2>&1 && break
  sleep 1
done
"${SUPABASE[@]}" migration up --local --workdir "$SB" >>"$LOG" 2>&1 || { tail -40 "$LOG" >&2; die "migration up failed"; }

# Version 1 history: rows written by the trigger of 20260923100000, before
# audit_log has a hash_version column; then the upgrade.
LBASE=$(psql_as postgres <<<"select coalesce(max(id), 0) from public.audit_log")
LHALF=$((LEGACY_ROWS / 2))
if (( LEGACY_ROWS > 0 )); then
  legacy_pre=$(psql_as postgres <<'SQL'
select json_build_object(
  'has_hash_version', exists (select 1 from information_schema.columns
                               where table_schema = 'public' and table_name = 'audit_log'
                                 and column_name = 'hash_version'),
  'service_role_can_insert', has_table_privilege('service_role', 'public.audit_log', 'insert'))
SQL
)
  jq -e '(.has_hash_version | not) and .service_role_can_insert' <<<"$legacy_pre" >/dev/null \
    || die "cannot write version 1 history before $SPLIT: $legacy_pre"
  psql_as postgres -v from=101 -v to=$((100 + LHALF)) < "$HELPERS/seed.sql" >>"$LOG"
  psql_as postgres >>"$LOG" <<'SQL'
-- a rolled-back write burns one id, as in production
set role service_role;
begin;
insert into public.audit_log (action, detail) values ('LOGIN', '{"rolled_back":true}');
rollback;
SQL
  psql_as postgres -v from=$((101 + LHALF)) -v to=$((100 + LEGACY_ROWS)) < "$HELPERS/seed.sql" >>"$LOG"
  echo "audit-anchor-test: $LEGACY_ROWS version 1 rows written; applying $SPLIT and later"
  copy_migrations all
  "${SUPABASE[@]}" migration up --local --workdir "$SB" >>"$LOG" 2>&1 || { tail -40 "$LOG" >&2; die "migration up (hash v2) failed"; }
fi
DB_START_S=$(since "$T_DB")

psql_as postgres < "$HELPERS/setup.sql" >>"$LOG"
pre=$(psql_as postgres -v lbase="$LBASE" <<'SQL'
select json_build_object(
  'verify_audit_chain', to_regprocedure('public.verify_audit_chain()') is not null,
  'audit_chain_head', to_regprocedure('public.audit_chain_head()') is not null,
  'service_role_can_insert', has_table_privilege('service_role', 'public.audit_log', 'insert'),
  'service_role_can_call_head', has_function_privilege('service_role', 'public.audit_chain_head()', 'execute'),
  'existing_rows', (select count(*) from public.audit_log where id <= :lbase),
  'has_hash_version', exists (select 1 from information_schema.columns
                               where table_schema = 'public' and table_name = 'audit_log'
                                 and column_name = 'hash_version'),
  'has_audit_row_hash_v2', to_regproc('private.audit_row_hash_v2') is not null,
  'legacy_rows', (select count(*) from public.audit_log where id > :lbase),
  'legacy_rows_version_1', (select count(*) from public.audit_log where id > :lbase and hash_version = 1),
  'legacy_chain_broken', (select count(*) from public.verify_audit_chain()),
  'audit_log_grants', (select json_object_agg(g.grantee, g.privs) from (
      select grantee, string_agg(privilege_type, ',' order by privilege_type) as privs
        from information_schema.role_table_grants
       where table_schema = 'public' and table_name = 'audit_log'
       group by grantee) g),
  'server_version', current_setting('server_version'))
SQL
)
jq -e --argjson n "$LEGACY_ROWS" '.verify_audit_chain and .audit_chain_head and .service_role_can_insert
        and .service_role_can_call_head and .has_hash_version and .has_audit_row_hash_v2
        and .legacy_rows == $n and .legacy_rows_version_1 == $n and .legacy_chain_broken == 0' \
  <<<"$pre" >/dev/null || die "preconditions failed: $pre"

# ── local test TSA (self-signed, timeStamping EKU) ─────────────────────────
"$OPENSSL" req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-384 -nodes \
  -keyout "$TSA/tsa.key" -out "$TSA/tsa.crt" -days 2 \
  -subj "/O=MONGOLZ anchor tamper test/CN=Local test TSA (self-signed, not FreeTSA)" \
  -addext "basicConstraints=critical,CA:FALSE" \
  -addext "keyUsage=critical,digitalSignature,nonRepudiation" \
  -addext "extendedKeyUsage=critical,timeStamping" \
  -addext "subjectKeyIdentifier=hash" >>"$LOG" 2>&1
echo 01 > "$TSA/serial"
cat > "$TSA/tsa.cnf" <<EOF
[ tsa ]
default_tsa = tsa_local
[ tsa_local ]
serial = $TSA/serial
signer_cert = $TSA/tsa.crt
certs = $TSA/tsa.crt
signer_key = $TSA/tsa.key
signer_digest = sha256
default_policy = 1.2.3.4.1
digests = sha256, sha384, sha512
accuracy = secs:1
ordering = yes
tsa_name = yes
ess_cert_id_chain = no
ess_cert_id_alg = sha256
EOF

# RFC 3161 stamp + comment, as the workflow's "RFC 3161 timestamp" and
# "Record the anchor" steps do (local TSA instead of FreeTSA).
stamp() {
  local d="$1"
  "$OPENSSL" ts -query -data "$d/anchor.json" -sha256 -cert -no_nonce -out "$d/req.tsq" >>"$LOG" 2>&1
  "$OPENSSL" ts -reply -config "$TSA/tsa.cnf" -queryfile "$d/req.tsq" -out "$d/resp.tsr" >>"$LOG" 2>&1
  date -u +%Y-%m-%dT%H:%M:%SZ > "$d/claimed_time"   # when the comment would be posted
  "$OPENSSL" ts -verify -in "$d/resp.tsr" -queryfile "$d/req.tsq" \
    -CAfile "$TSA/tsa.crt" -untrusted "$TSA/tsa.crt" >>"$LOG" 2>&1
  {
    echo '```json'
    cat "$d/anchor.json"
    echo '```'
    echo "RFC 3161 token (local test TSA, SHA-256 over the JSON above, base64):"
    echo '```'
    "$OPENSSL" base64 -A -in "$d/resp.tsr"
    echo
    echo '```'
  } > "$d/comment.md"
}

# The daily anchor: "Read the chain head" = GET /api/audit/head, which calls
# audit_chain_head() as service_role (granted; checked above).
take_anchor() {
  local d="$ANCHORS/$1"
  rm -rf "$d"; mkdir -p "$d"
  psql_as postgres > "$d/head.json" <<'SQL'
set role service_role;
select json_build_object('id', h.id, 'row_hash', h.row_hash, 'created_at', h.created_at,
                         'served_at', to_json(clock_timestamp()))
  from public.audit_chain_head() h;
SQL
  jq -e '(.id | type == "number") and (.row_hash | type == "string")' "$d/head.json" >/dev/null
  jq -cS '{id, row_hash, created_at}' "$d/head.json" > "$d/anchor.json"
  stamp "$d"
}

# ── 2. seed 50 rows, anchor A1 after row 40 ────────────────────────────────
T_SEED=$(now)
BASE=$(psql_as postgres <<<"select coalesce(max(id), 0) from public.audit_log")
psql_as postgres -v from=1 -v to=25 < "$HELPERS/seed.sql" >>"$LOG"
psql_as postgres >>"$LOG" <<'SQL'
-- a rolled-back write burns one id, as in production
set role service_role;
begin;
insert into public.audit_log (action, detail) values ('LOGIN', '{"rolled_back":true}');
rollback;
SQL
psql_as postgres -v from=26 -v to=40 < "$HELPERS/seed.sql" >>"$LOG"
take_anchor A1
psql_as postgres -v from=41 -v to=50 < "$HELPERS/seed.sql" >>"$LOG"
psql_as postgres -v base="$BASE" -v lbase="$LBASE" >>"$LOG" <<'SQL'
insert into anchor_test.seed_ids (ord, id)
  select row_number() over (order by a.id), a.id from public.audit_log a where a.id > :base;
insert into anchor_test.legacy_ids (ord, id)
  select row_number() over (order by a.id), a.id from public.audit_log a where a.id > :lbase and a.id <= :base;
call anchor_test.snapshot();
SQL
SEED_S=$(since "$T_SEED")

rid() { psql_as postgres -v o="$1" <<<"select id from anchor_test.seed_ids where ord = :o"; }
R1=$(rid 1); R9=$(rid 9); R10=$(rid 10); R11=$(rid 11); R25=$(rid 25); R26=$(rid 26)
R40=$(rid 40); R41=$(rid 41); R45=$(rid 45); R46=$(rid 46); R50=$(rid 50)
GAP=$((R25 + 1))
[[ "$R26" -eq $((R25 + 2)) ]] || die "expected an id gap after seed row 25 (r25=$R25 r26=$R26)"
[[ "$(jq -r .id "$ANCHORS/A1/anchor.json")" == "$R40" ]] || die "A1 must anchor seed row 40"
[[ "$(psql_as postgres -v base="$BASE" <<<"select count(*) filter (where hash_version = 2) || '/' || count(*) from public.audit_log where id > :base")" == "50/50" ]] \
  || die "the 50 seeded rows must all be hash_version 2"
# Version 1 history: row 3 is rewritten in case vi_b, row 5 edited in ix_a, the
# id gap follows row LHALF. Without history every l* variable is 0 (unused).
lid() { psql_as postgres -v o="$1" <<<"select id from anchor_test.legacy_ids where ord = :o"; }
L3=0; L4=0; L5=0; LH=0; LGAP=0; LH1=0; LLAST=0
if (( LEGACY_ROWS > 0 )); then
  L3=$(lid 3); L4=$(lid 4); L5=$(lid 5); LH=$(lid "$LHALF"); LH1=$(lid $((LHALF + 1))); LLAST=$(lid "$LEGACY_ROWS")
  LGAP=$((LH + 1))
  [[ "$LH1" -eq $((LH + 2)) ]] || die "expected an id gap after legacy row $LHALF (l=$LH next=$LH1)"
  [[ "$LLAST" -lt "$R1" ]] || die "the version 1 history must precede the seeded rows"
fi
FIRST=$(psql_as postgres <<<"select id || ' ' || hash_version from public.audit_log order by id limit 1")
FIRST_ID=${FIRST% *}; FIRST_VER=${FIRST#* }
BELOW=$((FIRST_ID - 1))   # a free id below the first row
NEXT=$((R50 + 1))         # the id a forged append takes
V1_AFTER_LGAP=$(psql_as postgres -v g="$LGAP" <<<"select coalesce(json_agg(id order by id), '[]'::json) from public.audit_log where hash_version = 1 and id > :g")
VARS=(-v "r1=$R1" -v "r9=$R9" -v "r10=$R10" -v "r11=$R11" -v "r25=$R25" -v "gap=$GAP" -v "r26=$R26"
      -v "r40=$R40" -v "r41=$R41" -v "r45=$R45" -v "r46=$R46" -v "r50=$R50" -v "next=$NEXT" -v "below=$BELOW"
      -v "l3=$L3" -v "l4=$L4" -v "l5=$L5" -v "lh=$LH" -v "lgap=$LGAP" -v "lh1=$LH1")
A1_CLAIMED=$(cat "$ANCHORS/A1/claimed_time")

restore() { psql_as postgres <<<"call anchor_test.restore();" >>"$LOG"; }
attack() { local who="$1"; shift; psql_as "$who" "${VARS[@]}" "$@" >>"$LOG"; }

# What every detector sees now, for the named anchors.
observe() {
  local ids="" a
  for a in "$@"; do ids="${ids:+$ids,}$(jq -r .id "$ANCHORS/$a/anchor.json")"; done
  local state
  state=$(psql_as postgres -v ids="{$ids}" <<<"select anchor_test.state(:'ids'::bigint[])")
  local anchors='{}' d id v
  for a in "$@"; do
    d="$ANCHORS/$a"; id=$(jq -r .id "$d/anchor.json")
    jq -c --arg id "$id" '.anchor_rows[$id]' <<<"$state" > "$d/db_row.json"
    v=$("$VERIFY" --comment "$d/comment.md" --cafile "$TSA/tsa.crt" --untrusted "$TSA/tsa.crt" \
          --db-row "$d/db_row.json" --claimed-time "$(cat "$d/claimed_time")" --max-skew "$MAX_SKEW" || true)
    anchors=$(jq -c --arg a "$a" --argjson v "$v" '. + {($a): {
        anchored_id: $v.anchor.id, anchored_row_hash: $v.anchor.row_hash, db_row_hash: $v.db_row.row_hash,
        runbook: $v.db_row.state, token_over_published: $v.token.verified,
        token_over_db_row: $v.db_row.token_covers_db_row, skew_ok: $v.skew_ok,
        gen_time: $v.token.gen_time, claimed_time: $v.claimed_time}}' <<<"$anchors")
  done
  jq -c --argjson anchors "$anchors" '
    {rows, max_id, hash_versions, tampered, verify_broken, linear_violations, version_order_violations,
     created_at_regressions, head, anchors: $anchors}
    | .verify = (if (.verify_broken | length) > 0 then "flags" else "clean" end)
    | .linear = (if (.linear_violations | length) > 0 then "flags" else "clean" end)
    | .version_order = (if (.version_order_violations | length) > 0 then "flags" else "clean" end)
    | .created_at_order = (if (.created_at_regressions | length) > 0 then "flags" else "clean" end)
    | .caught_by = ([if .verify == "flags" then "verify_audit_chain" else empty end]
                    + [.anchors[] | if .runbook == "mismatch" then "anchored row differs"
                                    elif .runbook == "missing" then "anchored row missing"
                                    elif .runbook != "match" then "anchor comparison: " + .runbook else empty end]
                    + [.anchors[] | if (.token_over_published | not) then "token does not cover the published JSON" else empty end]
                    | unique)
    | .detected_by_repo_procedure =
        (.verify == "flags" or ([.anchors[] | (.runbook != "match" or (.token_over_published | not))] | any))
    | .detected_with_token_over_db_row = ([.anchors[] | (.token_over_db_row | not)] | any)
    | .detected_with_skew_check = ([.anchors[] | (.skew_ok == false)] | any)
    | .detected_with_linear_rule = (.linear == "flags")
    | .detected_with_version_order = (.version_order == "flags")
    | .detected_with_created_at_order = (.created_at_order == "flags")' <<<"$state"
}

# Expected-outcome builders.
A() {  # name runbook token_over_published token_over_db_row [skew_ok]
  jq -nc --arg n "$1" --arg rb "$2" --argjson tp "$3" --argjson td "$4" --argjson sk "${5:-true}" \
    '{($n): {runbook: $rb, token_over_published: $tp, token_over_db_row: $td, skew_ok: $sk}}'
}
expect() {  # verify linear detected_by_repo_procedure anchor-json...
  local v="$1" l="$2" det="$3" anchors='{}' a; shift 3
  for a in "$@"; do anchors=$(jq -nc --argjson x "$anchors" --argjson y "$a" '$x + $y'); done
  jq -nc --arg v "$v" --arg l "$l" --argjson d "$det" --argjson an "$anchors" \
    '{verify: $v, linear: $l, detected_by_repo_procedure: $d, anchors: $an}'
}
with() { jq -c ". + $1"; }   # add exact expectations, e.g. with '{verify_broken: [10]}'

FAILED=0
record() {  # key attacker recompute description expected observed [kind: attack|control|blocked]
  local pass kind="${7:-attack}"
  pass=$(jq -n --argjson e "$5" --argjson o "$6" '
    def covers($e; $o):
      if ($e | type) == "object" then
        ($o | type) == "object" and all($e | to_entries[]; . as $kv | covers($kv.value; $o[$kv.key]))
      else $e == $o end;
    covers($e; $o)')
  jq -nc --arg k "$1" --arg who "$2" --arg rc "$3" --arg desc "$4" --argjson e "$5" --argjson o "$6" \
    --argjson pass "$pass" --arg kind "$kind" \
    '{case: $k, kind: $kind, attacker: $who, recompute: (if $rc == "-" then null else $rc end),
      description: $desc, expected: $e, observed: $o, pass: $pass}' >> "$RESULTS"
  [[ "$pass" == true ]] || FAILED=$((FAILED + 1))
  printf '  %-4s %-42s %-7s %-6s %-15s %-6s %s\n' "$( [[ $pass == true ]] && echo ok || echo FAIL)" \
    "$1" "$3" "$(jq -r .verify <<<"$6")" "$(jq -r '[.anchors[] | .runbook] | join("/")' <<<"$6")" \
    "$(jq -r .linear <<<"$6")" \
    "$(jq -r 'if .detected_by_repo_procedure then "repo checks"
              else [if .detected_with_linear_rule then "linear rule" else empty end,
                    if .detected_with_version_order then "version order" else empty end,
                    if .detected_with_created_at_order then "created_at order" else empty end,
                    if .detected_with_skew_check then "genTime check" else empty end]
                   | if length == 0 then "none" else join(" + ") + " only" end end' <<<"$6")"
}

# Ids where an exact copy of a pristine row (content and row_hash) now lives.
original_copies() {
  psql_as postgres -v orig="$1" <<'SQL'
select coalesce(json_agg(a.id order by a.id), '[]'::json)
  from public.audit_log a join anchor_test.pristine p on p.id = :orig
 where a.row_hash = p.row_hash and a.action = p.action and a.detail is not distinct from p.detail
   and a.user_id is not distinct from p.user_id and a.user_email is not distinct from p.user_email
   and a.created_at = p.created_at
SQL
}

EDIT_DETAIL="update public.audit_log set detail = replace(detail, 'anchor tamper test row', 'EDITED row')"

run_cases() {
  local who="$1" rc0 rc
  rc0="${RECOMPUTE%% *}"
  echo "audit-anchor-test: attacker $who"
  printf '  %-4s %-42s %-7s %-6s %-15s %-6s %s\n' "" case recomp verify "anchor(s)" linear alarm

  restore
  record baseline "$who" - "no tampering" \
    "$(expect clean clean false "$(A A1 match true true)" \
        | with "{created_at_regressions: [], version_order_violations: [], verify_broken: [],
                 hash_versions: {v1: $LEGACY_ROWS, v2: 50}, tampered: {changed: [], added: [], removed: []}}")" \
    "$(observe A1)" control

  # (i) edit an old row, leave the hashes alone
  restore
  attack "$who" <<SQL
alter table public.audit_log disable trigger audit_log_no_update;
$EDIT_DETAIL where id = :r10;
alter table public.audit_log enable trigger audit_log_no_update;
SQL
  record i_edit_old_row_no_recompute "$who" - "edit row 10 (before A1), hashes untouched" \
    "$(expect flags clean true "$(A A1 match true true)" | with "{verify_broken: [$R10]}")" "$(observe A1)"

  # (ii) edit an old row and recompute every later row_hash
  for rc in $RECOMPUTE; do
    restore
    attack "$who" -v strategy="$rc" <<SQL
alter table public.audit_log disable trigger audit_log_no_update;
$EDIT_DETAIL where id = :r10;
alter table public.audit_log enable trigger audit_log_no_update;
call anchor_test.recompute(:r10, :'strategy');
SQL
    record ii_edit_old_row_recompute "$who" "$rc" "edit row 10 (before A1), recompute rows 10..50" \
      "$(expect clean clean true "$(A A1 mismatch true false)" \
          | with "{verify_broken: [], hash_versions: {v1: $LEGACY_ROWS, v2: 50}}")" "$(observe A1)"
  done

  # (iii-a) append forged rows after the anchor, then the next anchor A2
  restore
  attack "$who" <<'SQL'
insert into public.audit_log (action, detail, user_id, user_email)
values ('REVEAL_APPROVE', '{"forged":true,"note":"approval that never happened"}',
        '22222222-2222-4222-8222-222222222222', 'admin2@example.test');
insert into public.audit_log (action, detail, user_id, user_email)
values ('REVEAL_OUTPUT_DOWNLOADED', '{"forged":true}', '22222222-2222-4222-8222-222222222222', 'admin2@example.test');
insert into public.audit_log (action, detail, user_id, user_email)
values ('LOGIN', '{"forged":true}', '11111111-1111-4111-8111-111111111111', 'admin1@example.test');
SQL
  take_anchor A2
  record iii_a_append_forged_after_anchor "$who" - \
    "append 3 forged rows through the hash trigger after A1; then the next anchor A2 is taken" \
    "$(expect clean clean false "$(A A1 match true true)" "$(A A2 match true true)")" "$(observe A1 A2)"

  # (iii-b) rewrite a row written after the newest anchor (the open window)
  restore
  attack "$who" -v strategy="$rc0" <<SQL
alter table public.audit_log disable trigger audit_log_no_update;
$EDIT_DETAIL where id = :r45;
alter table public.audit_log enable trigger audit_log_no_update;
call anchor_test.recompute(:r45, :'strategy');
SQL
  record iii_b_rewrite_row_after_newest_anchor "$who" "$rc0" \
    "edit row 45 (after A1, no newer anchor), recompute rows 45..50" \
    "$(expect clean clean false "$(A A1 match true true)")" "$(observe A1)"

  # (iii-c) the same rewrite once the next anchor exists
  restore
  take_anchor A2
  attack "$who" -v strategy="$rc0" <<SQL
alter table public.audit_log disable trigger audit_log_no_update;
$EDIT_DETAIL where id = :r45;
alter table public.audit_log enable trigger audit_log_no_update;
call anchor_test.recompute(:r45, :'strategy');
SQL
  record iii_c_rewrite_row_before_next_anchor "$who" "$rc0" \
    "A2 anchors row 50; then edit row 45, recompute rows 45..50" \
    "$(expect clean clean true "$(A A1 match true true)" "$(A A2 mismatch true false)")" "$(observe A1 A2)"

  # (iv) deletions after vs before the anchored head
  restore
  attack "$who" <<'SQL'
alter table public.audit_log disable trigger audit_log_no_delete;
delete from public.audit_log where id >= :r41;
alter table public.audit_log enable trigger audit_log_no_delete;
SQL
  record iv_a_delete_all_rows_after_anchor "$who" - "delete rows 41..50 (everything after A1)" \
    "$(expect clean clean false "$(A A1 match true true)")" "$(observe A1)"

  restore
  attack "$who" <<'SQL'
alter table public.audit_log disable trigger audit_log_no_delete;
delete from public.audit_log where id = :r45;
alter table public.audit_log enable trigger audit_log_no_delete;
SQL
  record iv_b_delete_row_after_anchor_no_recompute "$who" - "delete row 45 (after A1)" \
    "$(expect flags flags true "$(A A1 match true true)" | with "{verify_broken: [$R46], linear_violations: [$R46]}")" \
    "$(observe A1)"

  restore
  attack "$who" -v strategy="$rc0" <<'SQL'
alter table public.audit_log disable trigger audit_log_no_delete;
delete from public.audit_log where id = :r45;
alter table public.audit_log enable trigger audit_log_no_delete;
call anchor_test.recompute(:r46, :'strategy');
SQL
  record iv_c_delete_row_after_anchor_recompute "$who" "$rc0" "delete row 45 (after A1), recompute rows 46..50" \
    "$(expect clean clean false "$(A A1 match true true)")" "$(observe A1)"

  restore
  attack "$who" <<'SQL'
alter table public.audit_log disable trigger audit_log_no_delete;
delete from public.audit_log where id = :r10;
alter table public.audit_log enable trigger audit_log_no_delete;
SQL
  record iv_d_delete_row_before_anchor_no_recompute "$who" - "delete row 10 (before A1)" \
    "$(expect flags flags true "$(A A1 match true true)" | with "{verify_broken: [$R11], linear_violations: [$R11]}")" \
    "$(observe A1)"

  restore
  attack "$who" -v strategy="$rc0" <<'SQL'
alter table public.audit_log disable trigger audit_log_no_delete;
delete from public.audit_log where id = :r10;
alter table public.audit_log enable trigger audit_log_no_delete;
call anchor_test.recompute(:r11, :'strategy');
SQL
  record iv_e_delete_row_before_anchor_recompute "$who" "$rc0" "delete row 10 (before A1), recompute rows 11..50" \
    "$(expect clean clean true "$(A A1 mismatch true false)")" "$(observe A1)"

  restore
  attack "$who" <<'SQL'
alter table public.audit_log disable trigger audit_log_no_delete;
delete from public.audit_log where id >= :r40;
alter table public.audit_log enable trigger audit_log_no_delete;
SQL
  record iv_f_delete_anchored_head_and_after "$who" - "delete rows 40..50 (the anchored head onwards)" \
    "$(expect clean clean true "$(A A1 missing true false)")" "$(observe A1)"

  restore
  attack "$who" <<<"truncate public.audit_log;"
  record iv_g_truncate "$who" - "TRUNCATE audit_log (row-level immutability triggers do not fire)" \
    "$(expect clean clean true "$(A A1 missing true false)" | with '{rows: 0}')" "$(observe A1)"

  # (v) backdated forged rows at free ids below the anchored head. Each one
  # carries a valid row_hash over its own prev_hash (anchor_test.forge_hash),
  # so what decides is the row AFTER it by id.
  # (v-a) version 2 row in the gap between two version 2 rows: row 26 no longer
  # chains to its predecessor.
  restore
  attack "$who" <<'SQL'
alter table public.audit_log disable trigger audit_log_hash_chain;
insert into public.audit_log (id, action, detail, user_id, user_email, created_at, prev_hash, row_hash, hash_version)
select :gap, 'REVEAL_APPROVE', '{"forged":true,"note":"backdated approval in an id gap"}',
       '22222222-2222-4222-8222-222222222222', 'admin2@example.test',
       a.created_at + (b.created_at - a.created_at) / 2, a.row_hash, 'forged-placeholder', 2
  from public.audit_log a, public.audit_log b
 where a.id = :r25 and b.id = :r26;
alter table public.audit_log enable trigger audit_log_hash_chain;
call anchor_test.forge_hash(:gap);
SQL
  record v_a_backdated_insert_in_id_gap "$who" - \
    "insert a forged version 2 REVEAL_APPROVE at the free id between version 2 rows 25 and 26, prev_hash = row 25" \
    "$(expect flags flags true "$(A A1 match true true)" \
        | with "{verify_broken: [$R26], linear_violations: [$R26], tampered: {changed: [], added: [$GAP], removed: []}}")" \
    "$(observe A1)"

  # (v-b) version 2 row below the first row, genesis link. Caught only when
  # the first row is version 2; a version 1 first row is accepted through its
  # own genesis prev_hash.
  restore
  attack "$who" <<'SQL'
alter table public.audit_log disable trigger audit_log_hash_chain;
insert into public.audit_log (id, action, detail, user_id, user_email, created_at, prev_hash, row_hash, hash_version)
select :below, 'REVEAL_APPROVE', '{"forged":true,"note":"dated before the first row"}',
       '22222222-2222-4222-8222-222222222222', 'admin2@example.test',
       a.created_at - interval '1 hour', repeat('0', 64), 'forged-placeholder', 2
  from public.audit_log a order by a.id limit 1;
alter table public.audit_log enable trigger audit_log_hash_chain;
call anchor_test.forge_hash(:below);
SQL
  if [[ "$FIRST_VER" == 1 ]]; then
    record v_b_backdated_insert_genesis_link "$who" - \
      "insert a forged version 2 row below the first row (version 1), prev_hash = genesis" \
      "$(expect clean flags false "$(A A1 match true true)" \
          | with "{verify_broken: [], linear_violations: [$FIRST_ID], version_order: \"flags\",
                   tampered: {changed: [], added: [$BELOW], removed: []}}")" \
      "$(observe A1)"
  else
    record v_b_backdated_insert_genesis_link "$who" - \
      "insert a forged version 2 row below the first row (version 2), prev_hash = genesis" \
      "$(expect flags flags true "$(A A1 match true true)" \
          | with "{verify_broken: [$FIRST_ID], linear_violations: [$FIRST_ID],
                   tampered: {changed: [], added: [$BELOW], removed: []}}")" \
      "$(observe A1)"
  fi

  # (v-c) version 2 row in the id gap inside the version 1 history: the row
  # after it is version 1 and still verifies through its recorded prev_hash.
  if (( LEGACY_ROWS > 0 )); then
    restore
    attack "$who" <<'SQL'
alter table public.audit_log disable trigger audit_log_hash_chain;
insert into public.audit_log (id, action, detail, user_id, user_email, created_at, prev_hash, row_hash, hash_version)
select :lgap, 'REVEAL_APPROVE', '{"forged":true,"note":"backdated approval in a version 1 id gap"}',
       '22222222-2222-4222-8222-222222222222', 'admin2@example.test',
       a.created_at + (b.created_at - a.created_at) / 2, a.row_hash, 'forged-placeholder', 2
  from public.audit_log a, public.audit_log b
 where a.id = :lh and b.id = :lh1;
alter table public.audit_log enable trigger audit_log_hash_chain;
call anchor_test.forge_hash(:lgap);
SQL
    record v_c_backdated_insert_in_legacy_id_gap "$who" - \
      "insert a forged version 2 REVEAL_APPROVE at the free id inside the version 1 history, prev_hash = the row before the gap" \
      "$(expect clean flags false "$(A A1 match true true)" \
          | with "{verify_broken: [], linear_violations: [$LH1], version_order_violations: $V1_AFTER_LGAP,
                   created_at_regressions: [], tampered: {changed: [], added: [$LGAP], removed: []}}")" \
      "$(observe A1)"
  fi

  # (vi) edit an old row, keep its original as a decoy so later links still resolve
  # (vi-a) a version 2 row: the row after it must chain to it by id, so the
  # decoy cannot help; and the decoy's own hash covers its (changed) id.
  restore
  attack "$who" <<'SQL'
create temp table decoy as select * from public.audit_log where id = :r10;
update decoy set id = :gap;
alter table public.audit_log disable trigger audit_log_hash_chain;
insert into public.audit_log select * from decoy;
alter table public.audit_log enable trigger audit_log_hash_chain;
alter table public.audit_log disable trigger audit_log_no_update;
update public.audit_log
   set user_id = case when user_id = '11111111-1111-4111-8111-111111111111'
                      then '22222222-2222-4222-8222-222222222222'::uuid
                      else '11111111-1111-4111-8111-111111111111'::uuid end,
       user_email = case when user_email = 'admin1@example.test'
                         then 'admin2@example.test' else 'admin1@example.test' end
 where id = :r10;
alter table public.audit_log enable trigger audit_log_no_update;
call anchor_test.forge_hash(:r10);
SQL
  record vi_edit_old_row_keep_decoy "$who" - \
    "re-attribute version 2 row 10 to another admin; its original copy moves to the free id; no later row re-hashed" \
    "$(expect flags flags true "$(A A1 match true true)" \
        | with "{verify_broken: [$R11, $GAP, $R26], linear_violations: [$R11, $GAP, $R26],
                 created_at_regressions: [$GAP], original_row_found_at: [$GAP],
                 tampered: {changed: [$R10], added: [$GAP], removed: []}}")" \
    "$(observe A1 | jq -c --argjson o "$(original_copies "$R10")" '. + {original_row_found_at: $o}')"

  # (vi-b) the same on a version 1 row: the row after it is version 1 and
  # resolves its recorded prev_hash to the decoy.
  if (( LEGACY_ROWS > 0 )); then
    restore
    attack "$who" <<'SQL'
create temp table decoy as select * from public.audit_log where id = :l3;
update decoy set id = :lgap;
alter table public.audit_log disable trigger audit_log_hash_chain;
insert into public.audit_log select * from decoy;
alter table public.audit_log enable trigger audit_log_hash_chain;
alter table public.audit_log disable trigger audit_log_no_update;
update public.audit_log
   set user_id = case when user_id = '11111111-1111-4111-8111-111111111111'
                      then '22222222-2222-4222-8222-222222222222'::uuid
                      else '11111111-1111-4111-8111-111111111111'::uuid end,
       user_email = case when user_email = 'admin1@example.test'
                         then 'admin2@example.test' else 'admin1@example.test' end
 where id = :l3;
alter table public.audit_log enable trigger audit_log_no_update;
call anchor_test.forge_hash(:l3);
SQL
    record vi_b_edit_legacy_row_keep_decoy "$who" - \
      "re-attribute version 1 row 3 to another admin; its original copy moves to the free id in the version 1 history; no later row re-hashed" \
      "$(expect clean flags false "$(A A1 match true true)" \
          | with "{verify_broken: [], linear_violations: [$L4, $LGAP, $LH1], version_order: \"clean\",
                   created_at_regressions: [$LGAP], original_row_found_at: [$LGAP],
                   tampered: {changed: [$L3], added: [$LGAP], removed: []}}")" \
      "$(observe A1 | jq -c --argjson o "$(original_copies "$L3")" '. + {original_row_found_at: $o}')"
  fi

  # (viii) NEW forged rows stamped hash_version 1 after the migration: does the
  # laxer version 1 rule still admit them? Only someone who can disable the
  # hash trigger can write such a row (the trigger stamps 2: case iii_e).
  # (viii-a) in the gap between two version 2 rows: the stamped row itself
  # passes (version 1 formula over row 25), row 26 does not chain to it.
  restore
  attack "$who" <<'SQL'
alter table public.audit_log disable trigger audit_log_hash_chain;
insert into public.audit_log (id, action, detail, user_id, user_email, created_at, prev_hash, row_hash, hash_version)
select :gap, 'REVEAL_APPROVE', '{"forged":true,"note":"stamped version 1, in a version 2 id gap"}',
       '22222222-2222-4222-8222-222222222222', 'admin2@example.test',
       a.created_at + (b.created_at - a.created_at) / 2, a.row_hash, 'forged-placeholder', 1
  from public.audit_log a, public.audit_log b
 where a.id = :r25 and b.id = :r26;
alter table public.audit_log enable trigger audit_log_hash_chain;
call anchor_test.forge_hash(:gap);
SQL
  record viii_a_v1_stamped_insert_in_id_gap "$who" - \
    "insert a forged row stamped hash_version 1 at the free id between version 2 rows 25 and 26, prev_hash = row 25" \
    "$(expect flags flags true "$(A A1 match true true)" \
        | with "{verify_broken: [$R26], linear_violations: [$R26], version_order_violations: [$GAP],
                 tampered: {changed: [], added: [$GAP], removed: []}}")" \
    "$(observe A1)"

  # (viii-b) appended after the head, then a normal write and the next anchor:
  # accepted, like any append inside the open window.
  restore
  attack "$who" <<'SQL'
alter table public.audit_log disable trigger audit_log_hash_chain;
insert into public.audit_log (id, action, detail, user_id, user_email, created_at, prev_hash, row_hash, hash_version)
select :next, 'REVEAL_APPROVE', '{"forged":true,"note":"stamped version 1, appended after the head"}',
       '22222222-2222-4222-8222-222222222222', 'admin2@example.test',
       clock_timestamp(), a.row_hash, 'forged-placeholder', 1
  from public.audit_log a where a.id = :r50;
alter table public.audit_log enable trigger audit_log_hash_chain;
call anchor_test.forge_hash(:next);
SQL
  psql_as postgres >>"$LOG" <<'SQL'
set role service_role;
insert into public.audit_log (action, detail, user_id, user_email)
values ('LOGIN', '{"note":"a normal write after the forged row"}', '11111111-1111-4111-8111-111111111111', 'admin1@example.test');
SQL
  take_anchor A2
  record viii_b_v1_stamped_append_after_anchor "$who" - \
    "append a forged row stamped hash_version 1 after A1 (prev_hash = the head); the app then writes a row and the next anchor A2 is taken" \
    "$(expect clean clean false "$(A A1 match true true)" "$(A A2 match true true)" \
        | with "{verify_broken: [], version_order_violations: [$NEXT], hash_versions: {v1: $((LEGACY_ROWS + 1)), v2: 51},
                 tampered: {changed: [], added: [$NEXT, $((NEXT + 1))], removed: []}}")" \
    "$(observe A1 A2)"

  # (viii-c) in the id gap inside the version 1 history.
  if (( LEGACY_ROWS > 0 )); then
    restore
    attack "$who" <<'SQL'
alter table public.audit_log disable trigger audit_log_hash_chain;
insert into public.audit_log (id, action, detail, user_id, user_email, created_at, prev_hash, row_hash, hash_version)
select :lgap, 'REVEAL_APPROVE', '{"forged":true,"note":"stamped version 1, in a version 1 id gap"}',
       '22222222-2222-4222-8222-222222222222', 'admin2@example.test',
       a.created_at + (b.created_at - a.created_at) / 2, a.row_hash, 'forged-placeholder', 1
  from public.audit_log a, public.audit_log b
 where a.id = :lh and b.id = :lh1;
alter table public.audit_log enable trigger audit_log_hash_chain;
call anchor_test.forge_hash(:lgap);
SQL
    record viii_c_v1_stamped_insert_in_legacy_id_gap "$who" - \
      "insert a forged row stamped hash_version 1 at the free id inside the version 1 history, prev_hash = the row before the gap" \
      "$(expect clean flags false "$(A A1 match true true)" \
          | with "{verify_broken: [], linear_violations: [$LH1], version_order: \"clean\", created_at_regressions: [],
                   tampered: {changed: [], added: [$LGAP], removed: []}}")" \
      "$(observe A1)"
  fi

  # (viii-d) the same splice as viii-a, then every row from the forged one to
  # the head is relabelled hash_version 1 and re-hashed with the version 1
  # formula. The verifier accepts the relabelled rows; the anchored row_hash
  # is what changed.
  restore
  attack "$who" <<'SQL'
alter table public.audit_log disable trigger audit_log_hash_chain;
insert into public.audit_log (id, action, detail, user_id, user_email, created_at, prev_hash, row_hash, hash_version)
select :gap, 'REVEAL_APPROVE', '{"forged":true,"note":"stamped version 1, later rows downgraded"}',
       '22222222-2222-4222-8222-222222222222', 'admin2@example.test',
       a.created_at + (b.created_at - a.created_at) / 2, a.row_hash, 'forged-placeholder', 1
  from public.audit_log a, public.audit_log b
 where a.id = :r25 and b.id = :r26;
alter table public.audit_log enable trigger audit_log_hash_chain;
call anchor_test.recompute(:gap, 'sql_v1');
SQL
  record viii_d_v1_splice_and_downgrade_later_rows "$who" sql_v1 \
    "insert a forged row stamped hash_version 1 between rows 25 and 26, then relabel rows 26..50 as hash_version 1 and re-hash them" \
    "$(expect clean clean true "$(A A1 mismatch true false)" \
        | with "{verify_broken: [], version_order: \"flags\", hash_versions: {v1: $((LEGACY_ROWS + 26)), v2: 25}}")" \
    "$(observe A1)"

  # (ix) columns the hash does not cover. Version 1 hashes neither ip nor
  # subject_id (nor id); version 2 hashes every column.
  if (( LEGACY_ROWS > 0 )); then
    restore
    attack "$who" <<'SQL'
alter table public.audit_log disable trigger audit_log_no_update;
update public.audit_log
   set ip = '203.0.113.99', subject_id = '44444444-4444-4444-8444-444444444444'
 where id = :l5;
alter table public.audit_log enable trigger audit_log_no_update;
SQL
    record ix_a_edit_ip_subject_on_v1_row "$who" - \
      "change ip and subject_id of version 1 row 5 (before A1), hashes untouched" \
      "$(expect clean clean false "$(A A1 match true true)" \
          | with "{verify_broken: [], version_order: \"clean\", created_at_regressions: [],
                   tampered: {changed: [$L5], added: [], removed: []}}")" \
      "$(observe A1)"
  fi

  restore
  attack "$who" <<'SQL'
alter table public.audit_log disable trigger audit_log_no_update;
update public.audit_log
   set ip = '203.0.113.99', subject_id = '44444444-4444-4444-8444-444444444444'
 where id = :r10;
alter table public.audit_log enable trigger audit_log_no_update;
SQL
  record ix_b_edit_ip_subject_on_v2_row "$who" - \
    "change ip and subject_id of version 2 row 10 (before A1), hashes untouched" \
    "$(expect flags clean true "$(A A1 match true true)" \
        | with "{verify_broken: [$R10], tampered: {changed: [$R10], added: [], removed: []}}")" \
    "$(observe A1)"

  # (vii) the anchor record itself is changed after a rewrite (case ii, replay)
  restore
  attack "$who" -v strategy="$rc0" <<SQL
alter table public.audit_log disable trigger audit_log_no_update;
$EDIT_DETAIL where id = :r10;
alter table public.audit_log enable trigger audit_log_no_update;
call anchor_test.recompute(:r10, :'strategy');
SQL
  local cur
  cur=$(psql_as postgres -v id="$R40" <<<"select anchor_test.state(array[:id]::bigint[])" \
        | jq -cS --arg id "$R40" '.anchor_rows[$id] | {id, row_hash, created_at}')
  # (vii-a) paste the rewritten row's JSON over the anchored one, keep the token
  rm -rf "$ANCHORS/A1_swapped"; mkdir -p "$ANCHORS/A1_swapped"
  printf '%s\n' "$cur" > "$ANCHORS/A1_swapped/anchor.json"
  awk -v line="$cur" 'f == 1 { print line; f = 2; next } /^```json/ { f = 1 } { print }' \
    "$ANCHORS/A1/comment.md" > "$ANCHORS/A1_swapped/comment.md"
  cp "$ANCHORS/A1/claimed_time" "$ANCHORS/A1_swapped/claimed_time"
  record vii_a_anchor_json_swapped_token_kept "$who" "$rc0" \
    "after case ii, the anchor comment's JSON is replaced by the rewritten row; old token kept" \
    "$(expect clean clean true "$(A A1_swapped match false false)")" "$(observe A1_swapped)"
  # (vii-b) re-stamp the rewritten row with a fresh token and edit the old comment
  local waited
  waited=$(jq -rn --arg c "$A1_CLAIMED" '(now - ($c | fromdateiso8601)) | floor')
  if (( waited <= MAX_SKEW )); then sleep $((MAX_SKEW + 1 - waited)); fi
  rm -rf "$ANCHORS/A1_restamped"; mkdir -p "$ANCHORS/A1_restamped"
  printf '%s\n' "$cur" > "$ANCHORS/A1_restamped/anchor.json"
  stamp "$ANCHORS/A1_restamped"
  cp "$ANCHORS/A1/claimed_time" "$ANCHORS/A1_restamped/claimed_time"
  record vii_b_anchor_restamped_in_old_comment "$who" "$rc0" \
    "after case ii, the rewritten row gets a fresh TSA token pasted into the old anchor comment" \
    "$(expect clean clean false "$(A A1_restamped match true true false)" | with '{detected_with_skew_check: true}')" \
    "$(observe A1_restamped)"
}

# What a holder of the service-role key (the app's role, which also serves the
# public head endpoint) can do to the ledger without database credentials.
run_service_role_cases() {
  echo "audit-anchor-test: service_role (the app's key; no database credentials)"
  printf '  %-4s %-42s %-7s %-6s %-15s %-6s %s\n' "" case recomp verify "anchor(s)" linear alarm
  restore
  psql_as postgres >>"$LOG" <<'SQL'
set role service_role;
insert into public.audit_log (action, detail, user_id, user_email)
values ('REVEAL_APPROVE', '{"forged":true,"via":"service_role"}',
        '22222222-2222-4222-8222-222222222222', 'admin2@example.test');
SQL
  record iii_a_append_forged_via_service_role service_role - \
    "a service-role key holder appends a forged REVEAL_APPROVE through the normal path after A1" \
    "$(expect clean clean false "$(A A1 match true true)" | with '{created_at_regressions: []}')" \
    "$(observe A1)"

  # The same append with an old created_at: the trigger keeps a caller-supplied
  # created_at, so the row lands after A1 by id but is dated before it.
  restore
  local backdated
  backdated=$(psql_as postgres "${VARS[@]}" <<'SQL'
set role service_role;
insert into public.audit_log (action, detail, user_id, user_email, created_at)
select 'REVEAL_APPROVE', '{"forged":true,"via":"service_role","note":"dated a day before the anchored head"}',
       '22222222-2222-4222-8222-222222222222', 'admin2@example.test', a.created_at - interval '1 day'
  from public.audit_log a where a.id = :r40
returning id;
SQL
)
  [[ "$backdated" =~ ^[0-9]+$ ]] || die "backdated service-role insert returned '$backdated'"
  record iii_d_append_backdated_via_service_role service_role - \
    "a service-role key holder appends a forged REVEAL_APPROVE with created_at one day before the anchored head" \
    "$(expect clean clean false "$(A A1 match true true)" | with "{created_at_regressions: [$backdated]}")" \
    "$(observe A1 | jq -c --argjson id "$backdated" '. + {backdated_row_id: $id}')"

  # The key holder cannot stamp a row hash_version 1 or supply its hashes: the
  # trigger overwrites all three.
  restore
  local stamped
  stamped=$(psql_as postgres <<'SQL'
set role service_role;
insert into public.audit_log (action, detail, user_id, user_email, hash_version, prev_hash, row_hash)
values ('REVEAL_APPROVE', '{"forged":true,"via":"service_role","note":"asks for hash_version 1"}',
        '22222222-2222-4222-8222-222222222222', 'admin2@example.test', 1, repeat('0', 64), repeat('a', 64))
returning json_build_object('stored_hash_version', hash_version,
                            'supplied_prev_hash_kept', prev_hash = repeat('0', 64),
                            'supplied_row_hash_kept', row_hash = repeat('a', 64));
SQL
)
  jq -e . <<<"$stamped" >/dev/null || die "service-role insert with hash_version 1 returned '$stamped'"
  record iii_e_service_role_v1_stamp_overridden service_role - \
    "a service-role key holder inserts a row asking for hash_version 1 with its own prev_hash and row_hash" \
    "$(expect clean clean false "$(A A1 match true true)" \
        | with '{stored_hash_version: 2, supplied_prev_hash_kept: false, supplied_row_hash_kept: false,
                 version_order: "clean"}')" \
    "$(observe A1 | jq -c --argjson r "$stamped" '. + $r')" blocked

  restore
  local upd del refused
  upd=$(psql_as postgres "${VARS[@]}" 2>&1 <<'SQL' || true
set role service_role;
update public.audit_log set detail = '{"edited":true}' where id = :r10;
SQL
)
  del=$(psql_as postgres "${VARS[@]}" 2>&1 <<'SQL' || true
set role service_role;
delete from public.audit_log where id = :r10;
SQL
)
  refused=$(jq -nc --argjson u "$(grep -q 'audit_log immutable' <<<"$upd" && echo true || echo false)" \
                   --argjson d "$(grep -q 'audit_log immutable' <<<"$del" && echo true || echo false)" \
                   '{update_refused_by_trigger: $u, delete_refused_by_trigger: $d}')
  record sr_update_delete_refused service_role - \
    "service_role UPDATE and DELETE of row 10 (both should hit the immutability trigger)" \
    "$(expect clean clean false "$(A A1 match true true)" \
        | with '{update_refused_by_trigger: true, delete_refused_by_trigger: true}')" \
    "$(observe A1 | jq -c --argjson r "$refused" '. + $r')" blocked
}

T_CASES=$(now)
CASE_TIMES='{}'
t=$(now)
run_service_role_cases
CASE_TIMES=$(jq -c --arg s "$(since "$t")" --arg l "$(load_avg)" \
  '. + {service_role: {seconds: ($s | tonumber), load_after: $l}}' <<<"$CASE_TIMES")
for who in $ATTACKERS; do
  t=$(now)
  run_cases "$who"
  CASE_TIMES=$(jq -c --arg w "$who" --arg s "$(since "$t")" --arg l "$(load_avg)" \
    '. + {($w): {seconds: ($s | tonumber), load_after: $l}}' <<<"$CASE_TIMES")
done
restore
CASES_S=$(since "$T_CASES")

# Pristine A1 as a production-style verifier sees it.
A1_REPORT=$("$VERIFY" --comment "$ANCHORS/A1/comment.md" --cafile "$TSA/tsa.crt" --untrusted "$TSA/tsa.crt" \
  --claimed-time "$A1_CLAIMED" --max-skew "$MAX_SKEW" || true)

jq -n \
  --slurpfile cases "$RESULTS" \
  --argjson pre "$pre" \
  --argjson a1 "$A1_REPORT" \
  --argjson times "$CASE_TIMES" \
  --arg project "$PROJECT_ID" \
  --arg image "$(docker inspect -f '{{.Config.Image}}' "$DB_CONTAINER" 2>/dev/null || echo unknown)" \
  --arg openssl "$("$OPENSSL" version)" \
  --arg cli "$("${SUPABASE[@]}" --version 2>/dev/null | head -n1)" \
  --arg git "$(git -C "$ROOT" -c core.fsmonitor=false rev-parse HEAD 2>/dev/null || echo unknown)" \
  --arg dirty "$(git -C "$ROOT" -c core.fsmonitor=false status --porcelain -- scripts supabase 2>/dev/null | head -c 1)" \
  --arg work "$WORK" \
  --arg ids "r1=$R1 r9=$R9 r10=$R10 r11=$R11 r25=$R25 gap=$GAP r26=$R26 r40=$R40 r41=$R41 r45=$R45 r46=$R46 r50=$R50" \
  --arg legacy "$LEGACY_ROWS" --arg split "$SPLIT" --arg first "id $FIRST_ID, hash_version $FIRST_VER" \
  --arg lids "l3=$L3 l4=$L4 l5=$L5 l_before_gap=$LH lgap=$LGAP l_after_gap=$LH1 l_last=$LLAST below=$BELOW next=$NEXT" \
  --arg load_start "$LOAD_START" --arg load_end "$(load_avg)" \
  --arg db_s "$DB_START_S" --arg seed_s "$SEED_S" --arg cases_s "$CASES_S" --arg total_s "$(since "$T0")" \
  --arg generated "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{
     generated_at: $generated, git_head: $git, uncommitted_changes_in_scripts_or_supabase: ($dirty != ""),
     work_dir: $work,
     environment: {project_id: $project, postgres_image: $image, server_version: $pre.server_version,
                   openssl: $openssl, supabase_cli: $cli},
     preconditions: $pre,
     seed: {rows: 50, row_ids: $ids, anchored_head: $a1.anchor.id,
            legacy_rows: ($legacy | tonumber), legacy_row_ids: $lids, split_migration: $split,
            first_row: $first, note:
            "legacy rows (hash_version 1) written before the split migration, one rolled-back insert leaves an id gap among them; then rows 1..40 (hash_version 2) written, A1 anchors row 40, rows 41..50 written after A1; one rolled-back insert leaves the id gap after row 25"},
     anchor_A1: $a1,
     timing: {db_start_s: ($db_s | tonumber), seed_and_anchor_s: ($seed_s | tonumber),
              cases_s: ($cases_s | tonumber), total_s: ($total_s | tonumber),
              per_attacker: $times, load_avg_start: $load_start, load_avg_end: $load_end,
              note: "indicative only; rerun with: bash scripts/audit-anchor-tamper-test.sh"},
     cases: $cases,
     summary: {
       total: ($cases | length),
       passed: ([$cases[] | select(.pass)] | length),
       failed: ([$cases[] | select(.pass | not)] | length),
       distinct_attack_cases: ([$cases[] | select(.kind == "attack") | .case] | unique | length),
       control_false_alarm: ([$cases[] | select(.kind == "control") | .observed.detected_by_repo_procedure
                                or .observed.detected_with_linear_rule or .observed.detected_with_version_order
                                or .observed.detected_with_created_at_order
                                or .observed.detected_with_skew_check] | any),
       note: "repo procedure = verify_audit_chain() (hash_version 2 rows must chain to the previous row by id; hash_version 1 rows may chain through their recorded prev_hash) + RUNBOOK row comparison at the anchored id + token over the published JSON. caught_only_by_<check>: attack cases the repo procedure misses and <check>, which is NOT in the repo, catches; a case can be listed under more than one check. linear rule = the version 2 chaining rule applied to version 1 rows too; version order = no hash_version 1 row above a hash_version 2 row",
       same_outcome_for_every_attacker: ([$cases[] | select(.kind == "attack") | {case, d: .observed.detected_by_repo_procedure}]
                                         | group_by(.case) | all(.[]; ([.[].d] | unique | length) == 1)),
       repo_procedure_catches: ([$cases[] | select(.kind == "attack" and .observed.detected_by_repo_procedure)
                                 | {case, by: .observed.caught_by}] | group_by(.case)
                                | map({key: .[0].case, value: ([.[].by[]] | unique)}) | from_entries),
       blocked_attempts: ([$cases[] | select(.kind == "blocked") | .case] | unique),
       detected_by_repo_procedure: ([$cases[] | select(.kind == "attack" and .observed.detected_by_repo_procedure) | .case] | unique),
       undetected_by_repo_procedure: ([$cases[] | select(.kind == "attack" and (.observed.detected_by_repo_procedure | not)) | .case] | unique),
       caught_only_by_linear_rule: ([$cases[] | select(.kind == "attack" and (.observed.detected_by_repo_procedure | not) and .observed.detected_with_linear_rule) | .case] | unique),
       caught_only_by_version_order: ([$cases[] | select(.kind == "attack" and (.observed.detected_by_repo_procedure | not) and .observed.detected_with_version_order) | .case] | unique),
       caught_only_by_created_at_order: ([$cases[] | select(.kind == "attack" and (.observed.detected_by_repo_procedure | not) and .observed.detected_with_created_at_order) | .case] | unique),
       caught_only_by_genTime_check: ([$cases[] | select(.kind == "attack" and (.observed.detected_by_repo_procedure | not) and .observed.detected_with_skew_check) | .case] | unique),
       undetected_by_every_check: ([$cases[] | select(.kind == "attack" and (.observed.detected_by_repo_procedure | not)
                                     and (.observed.detected_with_linear_rule | not)
                                     and (.observed.detected_with_version_order | not)
                                     and (.observed.detected_with_created_at_order | not)
                                     and (.observed.detected_with_skew_check | not)) | .case] | unique)
     }
   }' > "$REPORT"

echo "audit-anchor-test: $(jq -r '.summary | "\(.passed)/\(.total) cases as expected"' "$REPORT"); report $REPORT"
[[ "$FAILED" -eq 0 ]] || die "$FAILED case(s) differ from the expected outcome"
