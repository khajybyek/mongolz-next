#!/usr/bin/env bash
# Offline check of one audit chain anchor, as posted by
# .github/workflows/audit-anchor.yml on the "Audit chain anchors" issue.
#
#   scripts/verify-audit-anchor.sh --comment comment.md --cafile cacert.pem \
#     [--untrusted tsa.crt] [--claimed-time 2026-12-06T08:23:51Z] \
#     [--max-skew 300] [--db-row row.json]
#
# comment.md   the comment body exactly as posted: a ```json fence with the
#              anchor line, then the base64 RFC 3161 token in a ``` fence
#              after the "RFC 3161 token ..." line. For production take it
#              with `gh api repos/<owner>/<repo>/issues/comments/<id> --jq .body`.
# --cafile     the TSA's root certificate (FreeTSA: cacert.pem from
#              https://freetsa.org/files/); --untrusted the TSA certificate.
# --claimed-time  when the anchor claims to have been taken (the comment's
#              createdAt). The token's genTime must lie within --max-skew
#              seconds of it: an anchor re-stamped later (a rewritten head
#              with a fresh token pasted into an old comment) fails here.
# --db-row     JSON of the CURRENT audit_log row at the anchored id,
#              {id, row_hash, created_at} (extra keys ignored), or `null`
#              when the row is gone. Checked two ways: byte-equal to the
#              anchored JSON (RUNBOOK §5b), and covered by the TSA token itself
#              (openssl ts -verify -data <row>), which trusts only the token.
#
# Prints one JSON object; exit 0 when every requested check passes, 1 when
# one fails, 2 on a usage error. Never connects to a database or the network.
set -euo pipefail

OPENSSL="${OPENSSL:-openssl}"
comment="" cafile="" untrusted="" claimed="" max_skew=300 db_row=""

usage() { awk 'NR > 1 && /^#/ { print; next } NR > 1 { exit }' "$0" >&2; exit 2; }
while (( $# )); do
  case "$1" in
    --comment) comment="$2"; shift 2 ;;
    --cafile) cafile="$2"; shift 2 ;;
    --untrusted) untrusted="$2"; shift 2 ;;
    --claimed-time) claimed="$2"; shift 2 ;;
    --max-skew) max_skew="$2"; shift 2 ;;
    --db-row) db_row="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) echo "verify-audit-anchor: unknown argument $1" >&2; usage ;;
  esac
done
[[ -n "$comment" && -f "$comment" && -n "$cafile" && -f "$cafile" ]] || usage
[[ -z "$untrusted" || -f "$untrusted" ]] || usage
[[ -z "$db_row" || -f "$db_row" ]] || usage
[[ "$max_skew" =~ ^[0-9]+$ ]] || usage
ossl_version=$("$OPENSSL" version 2>/dev/null || true)
[[ "$ossl_version" == "OpenSSL 3"* ]] || {
  echo "verify-audit-anchor: needs OpenSSL 3 (set OPENSSL=/path/to/openssl)" >&2; exit 2; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# The anchor line: first line inside the ```json fence. The workflow wrote it
# with `jq -cS ... > anchor.json`, i.e. that line plus one newline.
awk '{ sub(/\r$/, "") } /^```json[[:space:]]*$/ { f = 1; next } f { print; exit }' "$comment" > "$tmp/line"
if [[ ! -s "$tmp/line" ]] || ! jq -e 'type == "object"' "$tmp/line" >/dev/null 2>&1; then
  jq -n --arg c "$comment" '{comment: $c, ok: false, error: "no anchor JSON line in the comment"}'
  exit 1
fi
cp "$tmp/line" "$tmp/anchor.json"
anchor_sha=$("$OPENSSL" dgst -sha256 -r "$tmp/anchor.json" | cut -d' ' -f1)
canonical=false
if [[ "$(jq -cS '{id, row_hash, created_at}' "$tmp/anchor.json")" == "$(head -n1 "$tmp/anchor.json")" ]]; then
  canonical=true
fi

# The token: the ``` fence after the "RFC 3161 token" line.
awk '/^RFC 3161 token/ {t=1; next} t && /^```/ {if (in_f) exit; in_f=1; next} in_f {print}' \
  "$comment" | tr -d ' \r\n' > "$tmp/token.b64"
token_present=false token_ok=false token_err="" gen_time="" serial="" policy="" halg="" imprint="" tsa=""
if [[ -s "$tmp/token.b64" ]] && "$OPENSSL" base64 -d -A -in "$tmp/token.b64" -out "$tmp/resp.tsr" 2>/dev/null \
   && [[ -s "$tmp/resp.tsr" ]]; then
  token_present=true
  verify_args=(-CAfile "$cafile")
  [[ -n "$untrusted" ]] && verify_args+=(-untrusted "$untrusted")
  if out=$("$OPENSSL" ts -verify -data "$tmp/anchor.json" -in "$tmp/resp.tsr" "${verify_args[@]}" 2>&1) \
     && grep -q '^Verification: OK' <<<"$out"; then
    token_ok=true
  else
    token_err=$(grep -E 'error|Verify error' <<<"$out" | head -n1 | sed 's/^[0-9A-F]*:error:[0-9A-F]*://')
  fi
  # An empty config so the policy prints as a numeric OID, not a cnf alias.
  : > "$tmp/empty.cnf"
  text=$(OPENSSL_CONF="$tmp/empty.cnf" "$OPENSSL" ts -reply -in "$tmp/resp.tsr" -text 2>/dev/null || true)
  gen_time=$(sed -n 's/^Time stamp: //p' <<<"$text" | head -n1)
  serial=$(sed -n 's/^Serial number: //p' <<<"$text" | head -n1)
  policy=$(sed -n 's/^Policy OID: //p' <<<"$text" | head -n1)
  halg=$(sed -n 's/^Hash Algorithm: //p' <<<"$text" | head -n1)
  tsa=$(sed -n 's/^TSA: //p' <<<"$text" | head -n1)
  imprint=$(awk '/^Message data:/ {m=1; next} m && /^ +[0-9a-f][0-9a-f][0-9a-f][0-9a-f] - / {sub(/^ +[0-9a-f][0-9a-f][0-9a-f][0-9a-f] - /, ""); print substr($0, 1, 47); next} m {exit}' <<<"$text" \
            | tr -d ' -' | tr -d '\n')
fi
gen_iso=""
if [[ -n "$gen_time" ]]; then
  gen_iso=$(jq -rn --arg t "$gen_time" '$t | gsub(" +"; " ") | sub(" GMT$"; "") | strptime("%b %d %H:%M:%S %Y") | mktime | todateiso8601')
fi

skew="null" skew_ok="null"
if [[ -n "$claimed" && -n "$gen_iso" ]]; then
  skew=$(jq -rn --arg a "$gen_iso" --arg b "${claimed%%.*}" \
    '($b | if test("Z$") then . else . + "Z" end | fromdateiso8601) as $c | ($a | fromdateiso8601) - $c | fabs')
  if jq -en --argjson s "$skew" --argjson m "$max_skew" '$s <= $m' >/dev/null; then skew_ok=true; else skew_ok=false; fi
elif [[ -n "$claimed" ]]; then
  skew_ok=false
fi

db_json='{"provided": false}'
if [[ -n "$db_row" ]]; then
  if jq -e 'type == "object" and has("row_hash")' "$db_row" >/dev/null 2>&1; then
    jq -cS '{id, row_hash, created_at}' "$db_row" > "$tmp/db.json"
    if cmp -s "$tmp/db.json" "$tmp/anchor.json"; then state=match; else state=mismatch; fi
    covers=false
    if [[ "$token_present" == true ]]; then
      verify_args=(-CAfile "$cafile")
      [[ -n "$untrusted" ]] && verify_args+=(-untrusted "$untrusted")
      if out=$("$OPENSSL" ts -verify -data "$tmp/db.json" -in "$tmp/resp.tsr" "${verify_args[@]}" 2>&1) \
         && grep -q '^Verification: OK' <<<"$out"; then
        covers=true
      fi
    fi
    db_json=$(jq -c --arg s "$state" --argjson cv "$covers" \
      '{provided: true, state: $s, row_hash: .row_hash, token_covers_db_row: $cv}' "$db_row")
  else
    db_json='{"provided": true, "state": "missing", "row_hash": null, "token_covers_db_row": false}'
  fi
fi

jq -n \
  --arg comment "$comment" \
  --slurpfile anchor "$tmp/anchor.json" \
  --arg anchor_sha "$anchor_sha" \
  --argjson canonical "$canonical" \
  --argjson present "$token_present" \
  --argjson verified "$token_ok" \
  --arg err "$token_err" \
  --arg gen "$gen_iso" \
  --arg serial "$serial" \
  --arg policy "$policy" \
  --arg halg "$halg" \
  --arg imprint "$imprint" \
  --arg tsa "$tsa" \
  --arg claimed "$claimed" \
  --argjson skew "$skew" \
  --argjson skew_ok "$skew_ok" \
  --argjson db "$db_json" \
  '{
     comment: $comment,
     anchor: $anchor[0],
     anchor_line_canonical: $canonical,
     anchor_json_sha256: $anchor_sha,
     token: {
       present: $present,
       verified: $verified,
       verify_error: (if $err == "" then null else $err end),
       gen_time: (if $gen == "" then null else $gen end),
       serial: (if $serial == "" then null else $serial end),
       policy: (if $policy == "" then null else $policy end),
       hash_algorithm: (if $halg == "" then null else $halg end),
       imprint: (if $imprint == "" then null else $imprint end),
       imprint_matches_anchor_json: ($imprint != "" and $imprint == $anchor_sha),
       tsa: (if $tsa == "" then null else $tsa end)
     },
     claimed_time: (if $claimed == "" then null else $claimed end),
     skew_seconds: $skew,
     skew_ok: $skew_ok,
     db_row: $db
   }
   | .ok = (.token.verified
            and (.skew_ok != false)
            and ((.db_row.provided | not) or (.db_row.state == "match" and .db_row.token_covers_db_row)))'
jq -en --argjson present "$token_present" --argjson v "$token_ok" '$present and $v' >/dev/null || exit 1
[[ "$skew_ok" != false ]] || exit 1
if [[ -n "$db_row" ]]; then
  jq -en --argjson d "$db_json" '$d.state == "match" and $d.token_covers_db_row' >/dev/null || exit 1
fi
exit 0
