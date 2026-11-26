#!/usr/bin/env bash
# verify-federation-chain.sh
#
# Walks an OpenID Federation trust chain from a leaf entity up to a Trust Anchor,
# then checks the leaf's trust marks. Logs each check as it passes and stops at
# the first failure.
#
# Requires: bash 3.2+ (macOS default is fine), curl, jq, step (smallstep CLI)
#
# What it does NOT do: apply metadata_policy, constraints, or resolve final metadata.

set -euo pipefail

usage() {
  cat <<'EOF'
Usage:
  verify-federation-chain.sh -l <leaf entity ID> -t <trust anchor entity ID> [-k <pinned TA JWKS file>] [-m <trust mark JWT>]

  -l  Entity ID of the leaf (e.g. the RP)
  -t  Entity ID of the Trust Anchor you expect the chain to end at
  -k  The Trust Anchor's public keys (a JWKS file) obtained OUT OF BAND.
      Without it the script uses the TA's self-published keys and says so:
      fine for exploring the sandbox, not a real trust decision.
  -m  A trust mark JWT to check. Default: every trust mark in the leaf's EC.
EOF
  exit 2
}

MAX_DEPTH=5
CLOCK_SKEW=60
LEAF="" TA="" TA_JWKS_FILE="" TRUST_MARK=""

while getopts "l:t:k:m:h" opt; do
  case $opt in
    l) LEAF=$OPTARG ;;
    t) TA=$OPTARG ;;
    k) TA_JWKS_FILE=$OPTARG ;;
    m) TRUST_MARK=$OPTARG ;;
    *) usage ;;
  esac
done
[ -n "$LEAF" ] && [ -n "$TA" ] || usage
for bin in curl jq step; do
  command -v "$bin" >/dev/null || { echo "missing dependency: $bin" >&2; exit 2; }
done

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# ---------- logging ----------
SEC=0
CHECK=0
section() { SEC=$((SEC+1)); printf '\n== %d. %s\n' "$SEC" "$*"; }
ok()      { CHECK=$((CHECK+1)); printf '  [%02d] ✔ %s\n' "$CHECK" "$*"; }
info()    { printf '       · %s\n' "$*"; }
warn()    { printf '       ⚠ %s\n' "$*"; }
die()     { printf '       ✘ %s\n' "$*" >&2; exit 1; }

# ---------- helpers ----------
b64url_decode() {
  local s=$1
  s=${s//-/+}
  s=${s//_//}
  case $(( ${#s} % 4 )) in
    2) s="$s==" ;;
    3) s="$s=" ;;
  esac
  printf '%s' "$s" | base64 --decode
}
jwt_header()  { b64url_decode "${1%%.*}"; }
jwt_payload() { local rest=${1#*.}; b64url_decode "${rest%%.*}"; }
slug()        { printf '%s' "$1" | tr -c 'A-Za-z0-9' '_'; }
fetch()       { curl -fsS "$@" || die "HTTP request failed: curl $*"; }

set_vouched() { printf '%s' "$2" > "$WORK/vouched_$(slug "$1").json"; }
get_vouched() { cat "$WORK/vouched_$(slug "$1").json" 2>/dev/null; }

# check_claims <payload json> <expected iss> <expected sub> <label> <required|optional (exp)>
check_claims() {
  local p=$1 want_iss=$2 want_sub=$3 label=$4 exp_rule=$5
  local now iss sub iat exp
  now=$(date +%s)
  iss=$(jq -r '.iss // empty' <<<"$p")
  sub=$(jq -r '.sub // empty' <<<"$p")
  iat=$(jq -r '.iat // empty' <<<"$p")
  exp=$(jq -r '.exp // empty' <<<"$p")
  [ "$iss" = "$want_iss" ] || die "$label: iss is '$iss', expected '$want_iss'"
  [ "$sub" = "$want_sub" ] || die "$label: sub is '$sub', expected '$want_sub'"
  [ -n "$iat" ] || die "$label: no iat"
  [ "${iat%.*}" -le $((now + CLOCK_SKEW)) ] || die "$label: iat $iat is in the future"
  if [ -n "$exp" ]; then
    [ "${exp%.*}" -gt $((now - CLOCK_SKEW)) ] || die "$label: expired (exp $exp)"
  elif [ "$exp_rule" = required ]; then
    die "$label: no exp"
  fi
  ok "$label: iss and sub correct, iat ok, exp ${exp:-absent}"
}

# verify_sig <jwt> <jwks json> <label> <where the keys came from>
# Picks the key by the JWS header kid and verifies the signature with step.
verify_sig() {
  local jwt=$1 jwks=$2 label=$3 src=$4
  local kid alg f
  kid=$(jwt_header "$jwt" | jq -r '.kid // empty')
  alg=$(jwt_header "$jwt" | jq -r '.alg // empty')
  [ -n "$kid" ] || die "$label: no kid in the JWS header"
  [ -n "$alg" ] || die "$label: no alg in the JWS header"
  jq -e --arg k "$kid" '.keys[] | select(.kid == $k)' <<<"$jwks" >/dev/null 2>&1 \
    || die "$label: kid $kid not found in $src"
  f="$WORK/jwks.$RANDOM.json"
  printf '%s' "$jwks" > "$f"
  printf '%s' "$jwt" | step crypto jws verify --jwks "$f" --kid "$kid" --alg "$alg" >/dev/null 2>"$WORK/step.err" \
    || die "$label: signature did NOT verify with kid $kid from $src: $(cat "$WORK/step.err")"
  ok "$label: $alg signature verified with kid $kid from $src"
}

# fetch_ec <entity id>  -> sets EC_JWT and EC_PAYLOAD
fetch_ec() {
  local id=$1 typ
  EC_JWT=$(fetch "${id%/}/.well-known/openid-federation")
  typ=$(jwt_header "$EC_JWT" | jq -r '.typ // empty')
  [ "$typ" = "entity-statement+jwt" ] || die "EC of $id: typ is '$typ', expected entity-statement+jwt"
  EC_PAYLOAD=$(jwt_payload "$EC_JWT")
  ok "Fetched Entity Configuration of $id (typ entity-statement+jwt)"
  check_claims "$EC_PAYLOAD" "$id" "$id" "EC of $id" required
  verify_sig "$EC_JWT" "$(jq -c '.jwks' <<<"$EC_PAYLOAD")" "EC of $id" \
    "its own jwks (self-signed: consistent, not yet trusted)"
  printf '%s' "$EC_PAYLOAD" > "$WORK/ecp_$(slug "$id").json"
}

# fetch_ss <superior id> <superior EC payload> <subject id>  -> sets SS_JWT and SS_PAYLOAD
fetch_ss() {
  local sup=$1 sup_p=$2 subj=$3 ep typ
  ep=$(jq -r '.metadata.federation_entity.federation_fetch_endpoint // empty' <<<"$sup_p")
  [ -n "$ep" ] || die "$sup advertises no federation_fetch_endpoint"
  ok "$sup advertises fetch endpoint $ep"
  SS_JWT=$(fetch -G "$ep" --data-urlencode "sub=$subj")
  typ=$(jwt_header "$SS_JWT" | jq -r '.typ // empty')
  [ "$typ" = "entity-statement+jwt" ] || die "Subordinate Statement: typ is '$typ', expected entity-statement+jwt"
  SS_PAYLOAD=$(jwt_payload "$SS_JWT")
  ok "Fetched Subordinate Statement: $sup about $subj"
  check_claims "$SS_PAYLOAD" "$sup" "$subj" "Subordinate Statement about $subj" required
}

# ---------- 1. Trust Anchor keys ----------
section "Trust Anchor keys"
if [ -n "$TA_JWKS_FILE" ]; then
  ANCHOR_JWKS=$(jq -c . "$TA_JWKS_FILE") || die "cannot read $TA_JWKS_FILE as JSON"
  jq -e '.keys | length > 0' <<<"$ANCHOR_JWKS" >/dev/null || die "no keys in $TA_JWKS_FILE"
  ANCHOR_SRC="the pinned TA JWKS ($TA_JWKS_FILE)"
  ok "Loaded $(jq '.keys | length' <<<"$ANCHOR_JWKS") pinned Trust Anchor key(s)"
else
  warn "No pinned TA JWKS given (-k). Using the TA's self-published keys."
  warn "That makes the top of the chain circular: fine for exploring, not a trust decision."
  ANCHOR_JWKS=$(jwt_payload "$(fetch "${TA%/}/.well-known/openid-federation")" | jq -c '.jwks')
  ANCHOR_SRC="the TA's self-published jwks (UNPINNED)"
fi
set_vouched "$TA" "$ANCHOR_JWKS"

# ---------- 2. Leaf ----------
[ "$LEAF" != "$TA" ] || die "leaf and Trust Anchor are the same entity; nothing to walk"
section "Leaf: $LEAF"
fetch_ec "$LEAF"
LEAF_PAYLOAD=$EC_PAYLOAD
info "Leaf metadata types: $(jq -r '.metadata // {} | keys | join(", ")' <<<"$LEAF_PAYLOAD")"

# ---------- 3+. Walk up ----------
SUBJ=$LEAF
SUBJ_JWT=$EC_JWT
SUBJ_PAYLOAD=$EC_PAYLOAD
PENDING_SS=""
CHAIN=$LEAF
depth=0

while :; do
  depth=$((depth + 1))
  [ "$depth" -le "$MAX_DEPTH" ] || die "chain longer than $MAX_DEPTH without reaching $TA"

  hints=$(jq -r '.authority_hints // [] | .[]' <<<"$SUBJ_PAYLOAD")
  [ -n "$hints" ] || die "$SUBJ has no authority_hints and is not the Trust Anchor"
  if grep -qxF "$TA" <<<"$hints"; then SUP=$TA; else SUP=$(head -n1 <<<"$hints"); fi

  section "Up from $SUBJ to $SUP"
  ok "$SUBJ lists $SUP in authority_hints ($(wc -l <<<"$hints" | tr -d ' ') hint(s) in total)"

  fetch_ec "$SUP"
  SUP_JWT=$EC_JWT
  SUP_PAYLOAD=$EC_PAYLOAD
  if [ "$SUP" = "$TA" ]; then
    if jq -e '(.authority_hints // []) | length > 0' <<<"$SUP_PAYLOAD" >/dev/null; then
      warn "The Trust Anchor's EC has authority_hints; a TA normally has none"
    else
      info "$SUP has no authority_hints: it is the Trust Anchor"
    fi
  else
    info "$SUP is an intermediate"
  fi

  fetch_ss "$SUP" "$SUP_PAYLOAD" "$SUBJ"
  SS_JWKS=$(jq -c '.jwks // empty' <<<"$SS_PAYLOAD")
  [ -n "$SS_JWKS" ] || die "Subordinate Statement about $SUBJ has no jwks"
  set_vouched "$SUBJ" "$SS_JWKS"

  # The subject's EC must verify with the keys its superior vouches for.
  verify_sig "$SUBJ_JWT" "$SS_JWKS" "EC of $SUBJ" "the jwks $SUP vouches for in its Subordinate Statement"

  # The statement the subject issued one level down must verify with those same vouched keys.
  if [ -n "$PENDING_SS" ]; then
    verify_sig "$PENDING_SS" "$SS_JWKS" "Subordinate Statement issued by $SUBJ" "the jwks $SUP vouches for"
  fi
  PENDING_SS=$SS_JWT
  CHAIN="$CHAIN -> $SUP"

  if [ "$SUP" = "$TA" ]; then
    section "Trust Anchor: $TA"
    verify_sig "$SS_JWT" "$ANCHOR_JWKS" "Subordinate Statement issued by the TA" "$ANCHOR_SRC"
    verify_sig "$SUP_JWT" "$ANCHOR_JWKS" "EC of the Trust Anchor" "$ANCHOR_SRC"
    TA_PAYLOAD=$SUP_PAYLOAD
    break
  fi

  SUBJ=$SUP
  SUBJ_JWT=$SUP_JWT
  SUBJ_PAYLOAD=$SUP_PAYLOAD
done
ok "Trust chain complete: $CHAIN"

# ---------- Trust marks ----------
check_trust_mark() {
  local tm=$1 typ p type iss tmi vk src iss_p ep resp status
  typ=$(jwt_header "$tm" | jq -r '.typ // empty')
  p=$(jwt_payload "$tm")
  type=$(jq -r '.trust_mark_type // .id // empty' <<<"$p")   # .id in older drafts
  iss=$(jq -r '.iss // empty' <<<"$p")
  info "Trust mark $type, issued by $iss"

  [ "$typ" = "trust-mark+jwt" ] || die "trust mark typ is '$typ', expected trust-mark+jwt"
  ok "Trust mark typ is trust-mark+jwt"
  check_claims "$p" "$iss" "$LEAF" "Trust mark" optional

  if [ -n "$TRUST_MARK" ]; then
    if jq -e --arg t "$tm" '[.trust_marks[]?.trust_mark] | index($t) != null' <<<"$LEAF_PAYLOAD" >/dev/null; then
      ok "Trust mark appears in the leaf EC's trust_marks"
    else
      warn "Trust mark given with -m does not appear in the leaf EC's trust_marks"
    fi
  fi

  # Is the issuer allowed to issue this type, according to the TA?
  tmi=$(jq -c --arg t "$type" '.trust_mark_issuers[$t] // empty' <<<"$TA_PAYLOAD")
  if [ -z "$tmi" ]; then
    warn "TA EC has no trust_mark_issuers entry for $type, so issuer authorisation can't be checked"
  elif jq -e 'length == 0' <<<"$tmi" >/dev/null; then
    warn "TA's trust_mark_issuers entry for $type is empty, meaning any issuer is accepted"
  else
    jq -e --arg i "$iss" 'index($i) != null' <<<"$tmi" >/dev/null \
      || die "$iss is not listed in the TA's trust_mark_issuers for $type"
    ok "TA lists $iss as an authorised issuer of $type"
  fi

  # Signature: prefer the issuer's keys as vouched for by the verified chain.
  vk=$(get_vouched "$iss" || true)
  if [ -n "$vk" ]; then
    src="the jwks the chain vouches for $iss"
  else
    warn "$iss is not on the verified chain; falling back to its self-published keys"
    vk=$(jwt_payload "$(fetch "${iss%/}/.well-known/openid-federation")" | jq -c '.jwks')
    src="$iss's self-published jwks (not chain-verified)"
  fi
  verify_sig "$tm" "$vk" "Trust mark" "$src"

  # Status
  iss_p=$(cat "$WORK/ecp_$(slug "$iss").json" 2>/dev/null || jwt_payload "$(fetch "${iss%/}/.well-known/openid-federation")")
  ep=$(jq -r '.metadata.federation_entity.federation_trust_mark_status_endpoint // empty' <<<"$iss_p")
  [ -n "$ep" ] || die "$iss advertises no federation_trust_mark_status_endpoint"
  resp=$(fetch "$ep" --data-urlencode "trust_mark=$tm")
  if jq -e 'type == "object"' <<<"$resp" >/dev/null 2>&1; then
    info "Status response is plain JSON (unsigned)"
    status=$(jq -r 'if has("status") then .status
                    elif has("active") then (if .active then "active" else "inactive" end)
                    else "unknown" end' <<<"$resp")
  else
    verify_sig "$resp" "$vk" "Trust mark status response" "$src"
    status=$(jwt_payload "$resp" | jq -r '.status // "unknown"')
  fi
  [ "$status" = "active" ] || die "Trust mark status is '$status'"
  ok "Trust mark status is active (from $ep)"
}

section "Trust marks"
if [ -n "$TRUST_MARK" ]; then
  TMS=$TRUST_MARK
  info "Checking the trust mark given with -m"
else
  TMS=$(jq -r '.trust_marks // [] | .[] | .trust_mark' <<<"$LEAF_PAYLOAD")
fi
if [ -z "$TMS" ]; then
  warn "No trust marks in the leaf EC and none given with -m"
else
  while IFS= read -r TM <&4; do
    [ -n "$TM" ] && check_trust_mark "$TM"
  done 4<<<"$TMS"
fi

section "Result"
ok "All checks passed for $LEAF"
