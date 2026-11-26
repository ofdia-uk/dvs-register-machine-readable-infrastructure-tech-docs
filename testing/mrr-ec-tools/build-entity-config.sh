#!/usr/bin/env bash
# build-entity-config.sh: tool (a)
#
# Builds a well-formed, UNSIGNED Entity Configuration payload (JSON) for a
# self-managed DVS, logging each check as it passes. Sign the result with
# sign-entity-config.sh.
#
# Requires: bash 3.2+, jq, openssl, xxd (curl as well for -D)

set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/fed-common.sh
. "$HERE/lib/fed-common.sh"

usage() {
  cat <<'EOF'
Usage:
  build-entity-config.sh -e <entity ID> -a <authority entity ID> -M <metadata.json>
                         ( -D | -J <jwks.json> | -p <public.pem> -k <kid> )
                         [ -m <trust mark JWT> ... | -T <trust marks file> ]
                         [ -l <lifetime seconds> ] [ -o <output file> ]

  -e  The DVS's entity ID: the HTTPS URL it hosts its Entity Configuration under
  -a  Entity ID of the immediate superior (repeatable)
  -M  Metadata JSON: { "federation_entity": {...}, "openid_relying_party": {...} }
      openid_relying_party.client_id is set to the entity ID if absent;
      a different value is an error.

  Federation public key(s), choose one:
  -D  Take the jwks the Directory holds for you, from the authority's
      Subordinate Statement (needs the Self Managed setup and PEM upload done)
  -J  A JWKS file
  -p  The public PEM you uploaded, with -k the kid the Directory assigned to it

  Trust marks (optional for now):
  -m  A trust mark JWT (repeatable)
  -T  A file of trust mark JWTs, one per line

  -l  Lifetime in seconds (default 3600). Longer is allowed for testing, with a warning.
  -o  Output file (default: entity-config.payload.json)
EOF
  exit 2
}

ENTITY="" METADATA_FILE="" JWKS_FILE="" PEM="" KID="" FROM_DIRECTORY=0
LIFETIME=3600 OUT="entity-config.payload.json" TM_FILE=""
AUTHORITIES=() TMS=()

while getopts "e:a:M:DJ:p:k:m:T:l:o:h" opt; do
  case $opt in
    e) ENTITY=$OPTARG ;;
    a) AUTHORITIES+=("$OPTARG") ;;
    M) METADATA_FILE=$OPTARG ;;
    D) FROM_DIRECTORY=1 ;;
    J) JWKS_FILE=$OPTARG ;;
    p) PEM=$OPTARG ;;
    k) KID=$OPTARG ;;
    m) TMS+=("$OPTARG") ;;
    T) TM_FILE=$OPTARG ;;
    l) LIFETIME=$OPTARG ;;
    o) OUT=$OPTARG ;;
    *) usage ;;
  esac
done
[ -n "$ENTITY" ] && [ -n "$METADATA_FILE" ] && [ ${#AUTHORITIES[@]} -gt 0 ] || usage
sources=$(( FROM_DIRECTORY + $([ -n "$JWKS_FILE" ] && echo 1 || echo 0) + $([ -n "$PEM" ] && echo 1 || echo 0) ))
[ "$sources" -eq 1 ] || { echo "choose exactly one of -D, -J or -p" >&2; usage; }
need jq openssl xxd
if [ "$FROM_DIRECTORY" -eq 1 ]; then need curl; fi

# ---------- Entity ID ----------
section "Entity ID"
case $ENTITY in
  https://*) ok "Entity ID is an HTTPS URL: $ENTITY" ;;
  *) die "Entity ID must start with https:// (got $ENTITY)" ;;
esac
case $ENTITY in
  */) die "Entity ID ends with '/'; iss, sub and client_id must match it exactly, so drop the slash" ;;
esac
case $ENTITY in
  *\?*|*\#*) die "Entity ID must not contain a query or fragment" ;;
esac
info "It will be served at ${ENTITY}/.well-known/openid-federation"

# ---------- Authority hints ----------
section "Authority hints"
for a in "${AUTHORITIES[@]}"; do
  case $a in https://*) ok "authority_hints entry: $a" ;; *) die "authority entity ID must be https: $a" ;; esac
done
AUTH_JSON=$(printf '%s\n' "${AUTHORITIES[@]}" | jq -R . | jq -cs .)

# ---------- Federation public keys ----------
section "Federation public key(s)"
if [ -n "$PEM" ]; then
  [ -n "$KID" ] || die "-p needs -k: the kid the Directory assigned when you uploaded the PEM"
  bits=$(openssl rsa -pubin -in "$PEM" -noout -text 2>/dev/null | sed -n 's/.*Public-Key: (\([0-9]*\) bit).*/\1/p')
  [ -n "$bits" ] || die "$PEM is not an RSA public key in PEM format"
  [ "$bits" -ge 2048 ] || die "RSA key is $bits bits; 2048 or more is needed"
  ok "$PEM is a $bits-bit RSA public key"
  JWKS=$(pem_to_jwk "$PEM" "$KID" | jq -c '{keys: [.]}') || die "could not convert $PEM to a JWK"
  ok "Converted to a JWK with kid $KID, use sig, alg PS256"
  info "This kid must match the one the Directory shows for the uploaded key"
elif [ -n "$JWKS_FILE" ]; then
  JWKS=$(jq -c . "$JWKS_FILE") || die "$JWKS_FILE is not valid JSON"
  ok "Read JWKS from $JWKS_FILE"
else
  info "Fetching the authority's Entity Configuration to find its fetch endpoint"
  auth_ec=$(fetch "${AUTHORITIES[0]%/}/.well-known/openid-federation")
  fetch_ep=$(jwt_payload "$auth_ec" | jq -r '.metadata.federation_entity.federation_fetch_endpoint // empty')
  [ -n "$fetch_ep" ] || die "${AUTHORITIES[0]} advertises no federation_fetch_endpoint"
  ok "Authority fetch endpoint: $fetch_ep"
  ss=$(fetch -G "$fetch_ep" --data-urlencode "sub=$ENTITY")
  ss_p=$(jwt_payload "$ss")
  [ "$(jq -r .sub <<<"$ss_p")" = "$ENTITY" ] || die "Subordinate Statement sub is not $ENTITY; is the DVS set to Self Managed with this entity ID?"
  JWKS=$(jq -c '.jwks // empty' <<<"$ss_p")
  [ -n "$JWKS" ] || die "Subordinate Statement has no jwks; has the PEM been uploaded?"
  ok "Took the jwks the Directory holds for $ENTITY from its Subordinate Statement"
  info "Signature on that statement is not checked here; verify-federation-chain.sh does that"
fi

jq -e '.keys | type == "array" and length > 0' <<<"$JWKS" >/dev/null || die "jwks has no keys array"
n_keys=$(jq '.keys | length' <<<"$JWKS")
jq -e '[.keys[] | select(has("d") or has("p") or has("q") or has("dp") or has("dq") or has("qi"))] | length == 0' <<<"$JWKS" >/dev/null \
  || die "jwks contains PRIVATE key material; only public keys belong in the Entity Configuration"
ok "jwks holds $n_keys key(s), all public"
jq -e '[.keys[] | select((.kid // "") == "")] | length == 0' <<<"$JWKS" >/dev/null || die "every key in jwks needs a kid"
jq -e '[.keys[].kid] | length == (unique | length)' <<<"$JWKS" >/dev/null || die "duplicate kid values in jwks"
ok "Every key has a unique kid: $(jq -r '[.keys[].kid] | join(", ")' <<<"$JWKS")"

# ---------- Metadata ----------
section "Metadata"
META=$(jq -c . "$METADATA_FILE") || die "$METADATA_FILE is not valid JSON"
ok "Metadata read from $METADATA_FILE"
jq -e 'type == "object"' <<<"$META" >/dev/null || die "metadata must be a JSON object keyed by entity type"
ok "Metadata types: $(jq -r 'keys | join(", ")' <<<"$META")"
jq -e 'has("federation_entity")' <<<"$META" >/dev/null || warn "no federation_entity metadata (expected for V1)"
if jq -e 'has("openid_relying_party")' <<<"$META" >/dev/null; then
  cid=$(jq -r '.openid_relying_party.client_id // empty' <<<"$META")
  if [ -z "$cid" ]; then
    META=$(jq -c --arg e "$ENTITY" '.openid_relying_party.client_id = $e' <<<"$META")
    ok "openid_relying_party.client_id set to the entity ID"
  elif [ "$cid" = "$ENTITY" ]; then
    ok "openid_relying_party.client_id matches the entity ID"
  else
    die "openid_relying_party.client_id is '$cid' but must equal the entity ID '$ENTITY' (was it copied from another application's configuration?)"
  fi
else
  warn "no openid_relying_party metadata (expected for V1)"
fi
case $(jq -r '.openid_relying_party.jwks_uri // empty' <<<"$META") in
  "") ;;
  *) info "openid_relying_party.jwks_uri points to the application keys, which are separate from the federation keys above" ;;
esac

# ---------- Trust marks ----------
section "Trust marks"
if [ -n "$TM_FILE" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    line=$(printf '%s' "$line" | tr -d '[:space:]')
    [ -n "$line" ] && TMS+=("$line")
  done < "$TM_FILE"
fi
TM_JSON="[]"
# add_tm <jwt>: checks one trust mark and adds it
add_tm() {
  local tm=$1 typ p t s
  typ=$(jwt_header "$tm" 2>/dev/null | jq -r '.typ // empty' 2>/dev/null) || typ=""
  [ "$typ" = "trust-mark+jwt" ] || die "not a trust mark JWT (typ '$typ'): ${tm:0:40}..."
  p=$(jwt_payload "$tm")
  t=$(jq -r '.trust_mark_type // .id // empty' <<<"$p")
  s=$(jq -r '.sub // empty' <<<"$p")
  [ -n "$t" ] || die "trust mark has no trust_mark_type: ${tm:0:40}..."
  [ "$s" = "$ENTITY" ] || die "trust mark $t is for '$s', not $ENTITY; it would fail validation"
  if jq -e --arg tm "$tm" 'any(.[]; .trust_mark == $tm)' <<<"$TM_JSON" >/dev/null; then
    info "Duplicate of $t skipped"
    return 0
  fi
  TM_JSON=$(jq -c --arg t "$t" --arg tm "$tm" '. + [{trust_mark_type: $t, trust_mark: $tm}]' <<<"$TM_JSON")
  ok "Trust mark $t (sub matches; included unmodified)"
}
if [ ${#TMS[@]} -gt 0 ]; then
  for tm in "${TMS[@]}"; do add_tm "$tm"; done
fi
if [ "$(jq 'length' <<<"$TM_JSON")" -eq 0 ]; then
  warn "No trust marks included; the Entity Configuration will be built without trust_marks"
fi

# ---------- Times ----------
section "Validity"
case $LIFETIME in ''|*[!0-9]*) die "lifetime must be a whole number of seconds" ;; esac
[ "$LIFETIME" -gt 0 ] || die "lifetime must be positive"
IAT=$(date +%s)
EXP=$((IAT + LIFETIME))
if [ "$LIFETIME" -gt 3600 ]; then
  warn "Lifetime ${LIFETIME}s is longer than the usual 1 hour; fine for testing"
fi
ok "iat $IAT, exp $EXP (${LIFETIME}s)"
info "Re-sign and re-publish before exp; every $((LIFETIME / 2))s is a safe schedule"

# ---------- Assemble ----------
section "Payload"
jq -n \
  --arg e "$ENTITY" --argjson iat "$IAT" --argjson exp "$EXP" \
  --argjson jwks "$JWKS" --argjson ah "$AUTH_JSON" --argjson md "$META" --argjson tms "$TM_JSON" '
  {iss: $e, sub: $e, iat: $iat, exp: $exp, jwks: $jwks, authority_hints: $ah, metadata: $md}
  + (if ($tms | length) > 0 then {trust_marks: $tms} else {} end)' > "$OUT"

jq -e --arg e "$ENTITY" '.iss == $e and .sub == $e and (.authority_hints | length > 0) and (.exp > .iat)' "$OUT" >/dev/null \
  || die "assembled payload failed its final consistency check"
ok "Wrote $OUT: iss = sub = client_id, authority_hints set, exp after iat"
info "Next: sign-entity-config.sh -i $OUT -K <federation private key .pem>"
