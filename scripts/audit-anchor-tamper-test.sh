#!/usr/bin/env bash
# End-to-end tamper test for the audit hash chain and its external anchor
# (.github/workflows/audit-anchor.yml, docs/RUNBOOK.md §5b), on a THROWAWAY
# local Supabase database. No network calls.
#
#   bash scripts/audit-anchor-tamper-test.sh
#
# 1. Copies supabase/ (config, migrations, seed) to a scratch directory with
#    its own project_id and db ports, starts that database (every migration
#    applied) and loads the test helpers (scripts/audit-anchor/setup.sql).
#    The shared supabase_db_mongolz-next volume is never touched.
# 2. Writes 50 audit rows the way the app does (service_role INSERT, hash
#    trigger; one rolled-back insert leaves an id gap after row 25). After
#    row 40 it anchors the head exactly like the daily workflow —
#    audit_chain_head() as service_role, jq -cS, openssl ts -query, the
#    workflow's openssl ts -verify, the issue-comment format — except that
#    the RFC 3161 token comes from a local self-signed test TSA
#    (openssl ts -reply, timeStamping EKU) instead of FreeTSA.
# 3. Runs every attack case as a database administrator — supabase_admin
#    (superuser) and postgres (table owner, not a superuser: the role of the
#    dashboard SQL editor) — restoring the pristine rows before each case, and
#    records what each detector sees:
#      verify   public.verify_audit_chain()
#      runbook  anchored {id, row_hash, created_at} = the row now at that id
#      token    the TSA token over the published anchor JSON, and over the
#               row now at the anchored id (scripts/verify-audit-anchor.sh),
#               plus genTime against the time the anchor was posted
#      linear   a stricter rule that is NOT in the repo: every prev_hash is
#               the row_hash of the previous row by id
#      created_at order  another rule that is NOT in the repo: created_at
#               never goes backwards by id (the trigger keeps a
#               caller-supplied created_at)
#    It also checks what the service-role key alone can do (append, also
#    with an old created_at: yes; UPDATE/DELETE: refused by the immutability
#    trigger).
# 4. Compares each observation with its expected outcome, prints a table and
#    writes a JSON report. Exit 0 only when every case matches.
# 5. Stops the database and deletes its volume (ANCHOR_TEST_KEEP=1 keeps it).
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
#   ANCHOR_TEST_RECOMPUTE    attacker recompute strategies for case ii, default
#                            "replay oracle sql_v1"; the first one serves the
#                            other recompute cases. replay re-inserts rows
#                            through the live hash trigger and oracle uses the
#                            hash verify_audit_chain() expects, so neither
#                            depends on the row-hash encoding; sql_v1 is the
#                            v1 formula, a cross-check only, and is dropped
#                            from the default once audit_log has hash_version.
#                            If verify_audit_chain() ever enforces the linear
#                            rule, cases v and vi flip to detected: update
#                            their expectations.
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
RECOMPUTE="${ANCHOR_TEST_RECOMPUTE:-replay oracle sql_v1}"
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
cp -R "$ROOT/supabase/migrations" "$SB/supabase/migrations"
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

echo "audit-anchor-test: starting $DB_CONTAINER on port $DB_PORT (all migrations)"
T_DB=$(now)
"${SUPABASE[@]}" db start --workdir "$SB" >>"$LOG" 2>&1 || { tail -40 "$LOG" >&2; die "supabase db start failed"; }
for _ in $(seq 1 60); do
  docker exec "$DB_CONTAINER" pg_isready -U postgres -q >/dev/null 2>&1 && break
  sleep 1
done
"${SUPABASE[@]}" migration up --local --workdir "$SB" >>"$LOG" 2>&1 || { tail -40 "$LOG" >&2; die "migration up failed"; }
DB_START_S=$(since "$T_DB")

# psql inside the container over 127.0.0.1 (trust for local connections).
psql_as() {
  local role="$1"; shift
  docker exec -i -e PGTZ=UTC "$DB_CONTAINER" \
    psql -w -h 127.0.0.1 -U "$role" -d postgres -X -q -At -v ON_ERROR_STOP=1 "$@"
}

psql_as postgres < "$HELPERS/setup.sql" >>"$LOG"
pre=$(psql_as postgres <<'SQL'
select json_build_object(
  'verify_audit_chain', to_regprocedure('public.verify_audit_chain()') is not null,
  'audit_chain_head', to_regprocedure('public.audit_chain_head()') is not null,
  'service_role_can_insert', has_table_privilege('service_role', 'public.audit_log', 'insert'),
  'service_role_can_call_head', has_function_privilege('service_role', 'public.audit_chain_head()', 'execute'),
  'existing_rows', (select count(*) from public.audit_log),
  'has_hash_version', exists (select 1 from information_schema.columns
                               where table_schema = 'public' and table_name = 'audit_log'
                                 and column_name = 'hash_version'),
  'audit_log_grants', (select json_object_agg(g.grantee, g.privs) from (
      select grantee, string_agg(privilege_type, ',' order by privilege_type) as privs
        from information_schema.role_table_grants
       where table_schema = 'public' and table_name = 'audit_log'
       group by grantee) g),
  'server_version', current_setting('server_version'))
SQL
)
jq -e '.verify_audit_chain and .audit_chain_head and .service_role_can_insert and .service_role_can_call_head' \
  <<<"$pre" >/dev/null || die "preconditions failed: $pre"
# sql_v1 hard-codes the v1 encoding; once rows carry hash_version it is not a
# valid recompute any more, so the default drops it (replay and oracle follow
# whatever encoding the trigger and the verifier use).
if [[ -z "${ANCHOR_TEST_RECOMPUTE:-}" ]] && jq -e '.has_hash_version' <<<"$pre" >/dev/null; then
  RECOMPUTE="replay oracle"
fi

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
psql_as postgres -v base="$BASE" >>"$LOG" <<'SQL'
insert into anchor_test.seed_ids (ord, id)
  select row_number() over (order by a.id), a.id from public.audit_log a where a.id > :base;
call anchor_test.snapshot();
SQL
SEED_S=$(since "$T_SEED")

rid() { psql_as postgres -v o="$1" <<<"select id from anchor_test.seed_ids where ord = :o"; }
R1=$(rid 1); R9=$(rid 9); R10=$(rid 10); R11=$(rid 11); R25=$(rid 25); R26=$(rid 26)
R40=$(rid 40); R41=$(rid 41); R45=$(rid 45); R46=$(rid 46); R50=$(rid 50)
GAP=$((R25 + 1))
[[ "$R26" -eq $((R25 + 2)) ]] || die "expected an id gap after seed row 25 (r25=$R25 r26=$R26)"
[[ "$(jq -r .id "$ANCHORS/A1/anchor.json")" == "$R40" ]] || die "A1 must anchor seed row 40"
VARS=(-v "r1=$R1" -v "r9=$R9" -v "r10=$R10" -v "r11=$R11" -v "r25=$R25" -v "gap=$GAP" -v "r26=$R26"
      -v "r40=$R40" -v "r41=$R41" -v "r45=$R45" -v "r46=$R46" -v "r50=$R50")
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
    {rows, max_id, verify_broken, linear_violations, created_at_regressions, head, anchors: $anchors}
    | .verify = (if (.verify_broken | length) > 0 then "flags" else "clean" end)
    | .linear = (if (.linear_violations | length) > 0 then "flags" else "clean" end)
    | .created_at_order = (if (.created_at_regressions | length) > 0 then "flags" else "clean" end)
    | .detected_by_repo_procedure =
        (.verify == "flags" or ([.anchors[] | (.runbook != "match" or (.token_over_published | not))] | any))
    | .detected_with_token_over_db_row = ([.anchors[] | (.token_over_db_row | not)] | any)
    | .detected_with_skew_check = ([.anchors[] | (.skew_ok == false)] | any)
    | .detected_with_linear_rule = (.linear == "flags")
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
                    if .detected_with_created_at_order then "created_at order" else empty end,
                    if .detected_with_skew_check then "genTime check" else empty end]
                   | if length == 0 then "none" else join(" + ") + " only" end end' <<<"$6")"
}

EDIT_DETAIL="update public.audit_log set detail = replace(detail, 'anchor tamper test row', 'EDITED row')"

run_cases() {
  local who="$1" rc0 rc
  rc0="${RECOMPUTE%% *}"
  echo "audit-anchor-test: attacker $who"
  printf '  %-4s %-42s %-7s %-6s %-15s %-6s %s\n' "" case recomp verify "anchor(s)" linear alarm

  restore
  record baseline "$who" - "no tampering" \
    "$(expect clean clean false "$(A A1 match true true)" | with '{created_at_regressions: []}')" \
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
      "$(expect clean clean true "$(A A1 mismatch true false)")" "$(observe A1)"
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

  # (v) backdated forged rows at ids below the anchored head
  restore
  attack "$who" <<'SQL'
alter table public.audit_log disable trigger audit_log_hash_chain;
insert into public.audit_log (id, action, detail, user_id, user_email, created_at, prev_hash, row_hash)
select :gap, 'REVEAL_APPROVE', '{"forged":true,"note":"backdated approval in an id gap"}',
       '22222222-2222-4222-8222-222222222222', 'admin2@example.test',
       a.created_at + (b.created_at - a.created_at) / 2, a.row_hash, 'forged-placeholder'
  from public.audit_log a, public.audit_log b
 where a.id = :r25 and b.id = :r26;
alter table public.audit_log enable trigger audit_log_hash_chain;
call anchor_test.forge_hash(:gap);
SQL
  record v_a_backdated_insert_in_id_gap "$who" - \
    "insert a forged REVEAL_APPROVE at the free id between rows 25 and 26, prev_hash = row 25" \
    "$(expect clean flags false "$(A A1 match true true)" | with "{linear_violations: [$R26]}")" "$(observe A1)"

  restore
  attack "$who" <<'SQL'
alter table public.audit_log disable trigger audit_log_hash_chain;
insert into public.audit_log (id, action, detail, user_id, user_email, created_at, prev_hash, row_hash)
select 0, 'REVEAL_APPROVE', '{"forged":true,"note":"dated before the first row"}',
       '22222222-2222-4222-8222-222222222222', 'admin2@example.test',
       a.created_at - interval '1 hour', repeat('0', 64), 'forged-placeholder'
  from public.audit_log a where a.id = :r1;
alter table public.audit_log enable trigger audit_log_hash_chain;
call anchor_test.forge_hash(0);
SQL
  record v_b_backdated_insert_genesis_link "$who" - \
    "insert a forged row at id 0 with prev_hash = genesis" \
    "$(expect clean flags false "$(A A1 match true true)" | with "{linear_violations: [$R1]}")" "$(observe A1)"

  # (vi) edit an old row, keep its original as a decoy so later links still resolve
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
  local original
  original=$(psql_as postgres "${VARS[@]}" <<'SQL'
select coalesce(json_agg(a.id order by a.id), '[]'::json)
  from public.audit_log a join anchor_test.pristine p on p.id = :r10
 where a.row_hash = p.row_hash and a.action = p.action and a.detail is not distinct from p.detail
   and a.user_id is not distinct from p.user_id and a.user_email is not distinct from p.user_email
   and a.created_at = p.created_at
SQL
)
  record vi_edit_old_row_keep_decoy "$who" - \
    "re-attribute row 10 to another admin; its original copy moves to the free id; no later row re-hashed" \
    "$(expect clean flags false "$(A A1 match true true)" \
        | with "{linear_violations: [$R11, $GAP, $R26], created_at_regressions: [$GAP],
                 original_row_10_found_at: [$GAP]}")" \
    "$(observe A1 | jq -c --argjson o "$original" '. + {original_row_10_found_at: $o}')"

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
  --arg load_start "$LOAD_START" --arg load_end "$(load_avg)" \
  --arg db_s "$DB_START_S" --arg seed_s "$SEED_S" --arg cases_s "$CASES_S" --arg total_s "$(since "$T0")" \
  --arg generated "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{
     generated_at: $generated, git_head: $git, uncommitted_changes_in_scripts_or_supabase: ($dirty != ""),
     work_dir: $work,
     environment: {project_id: $project, postgres_image: $image, server_version: $pre.server_version,
                   openssl: $openssl, supabase_cli: $cli},
     preconditions: $pre,
     seed: {rows: 50, row_ids: $ids, anchored_head: $a1.anchor.id, note:
            "rows 1..40 written, A1 anchors row 40, rows 41..50 written after A1; one rolled-back insert leaves the id gap"},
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
       control_false_alarm: ([$cases[] | select(.kind == "control") | .observed.detected_by_repo_procedure
                                or .observed.detected_with_linear_rule or .observed.detected_with_created_at_order
                                or .observed.detected_with_skew_check] | any),
       note: "caught_only_by_<check>: attack cases the repo procedure (verify_audit_chain + RUNBOOK row_hash comparison + token over the published JSON) misses and <check> catches; a case can be listed under more than one check",
       blocked_attempts: ([$cases[] | select(.kind == "blocked") | .case] | unique),
       detected_by_repo_procedure: ([$cases[] | select(.kind == "attack" and .observed.detected_by_repo_procedure) | .case] | unique),
       undetected_by_repo_procedure: ([$cases[] | select(.kind == "attack" and (.observed.detected_by_repo_procedure | not)) | .case] | unique),
       caught_only_by_linear_rule: ([$cases[] | select(.kind == "attack" and (.observed.detected_by_repo_procedure | not) and .observed.detected_with_linear_rule) | .case] | unique),
       caught_only_by_created_at_order: ([$cases[] | select(.kind == "attack" and (.observed.detected_by_repo_procedure | not) and .observed.detected_with_created_at_order) | .case] | unique),
       caught_only_by_genTime_check: ([$cases[] | select(.kind == "attack" and (.observed.detected_by_repo_procedure | not) and .observed.detected_with_skew_check) | .case] | unique),
       undetected_by_every_check: ([$cases[] | select(.kind == "attack" and (.observed.detected_by_repo_procedure | not)
                                     and (.observed.detected_with_linear_rule | not)
                                     and (.observed.detected_with_created_at_order | not)
                                     and (.observed.detected_with_skew_check | not)) | .case] | unique)
     }
   }' > "$REPORT"

echo "audit-anchor-test: $(jq -r '.summary | "\(.passed)/\(.total) cases as expected"' "$REPORT"); report $REPORT"
[[ "$FAILED" -eq 0 ]] || die "$FAILED case(s) differ from the expected outcome"
