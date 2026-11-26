#!/usr/bin/env bash
# sign-entity-config.sh: tool (b)
#
# Signs an Entity Configuration payload with the DVS's federation private key,
# producing the compact JWT to publish at <entity ID>/.well-known/openid-federation.
# Checks the payload and the key before signing, and verifies the result after.
#
# Header: {"alg":"PS256","kid":"<kid>","typ":"entity-statement+jwt"}
#
# Requires: bash 3.2+, jq, openssl, xxd; step (smallstep CLI) for the default signer

set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/fed-common.sh
. "$HERE/lib/fed-common.sh"

usage() {
  cat <<'EOF'
Usage:
  sign-entity-config.sh -i <payload.json> -K <private key .pem> [-k <kid>] [-s step|openssl] [-o <out.jwt>]

  -i  Payload from build-entity-config.sh
  -K  The federation PRIVATE key (the .key from openssl genrsa). It never leaves this machine.
  -k  kid to sign with. Default: the only kid in the payload's jwks.
  -s  Signer: step (default when installed) or openssl
  -o  Output file (default: entity-config.jwt)
EOF
  exit 2
}

IN="" KEY="" KID="" SIGNER="" OUT="entity-config.jwt"
while getopts "i:K:k:s:o:h" opt; do
  case $opt in
    i) IN=$OPTARG ;;
    K) KEY=$OPTARG ;;
    k) KID=$OPTARG ;;
    s) SIGNER=$OPTARG ;;
    o) OUT=$OPTARG ;;
    *) usage ;;
  esac
done
[ -n "$IN" ] && [ -n "$KEY" ] || usage
need jq openssl xxd
if [ -z "$SIGNER" ]; then
  if command -v step >/dev/null; then SIGNER=step; else SIGNER=openssl; fi
fi
case $SIGNER in step) need step ;; openssl) ;; *) usage ;; esac

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
ALG=PS256
TYP=entity-statement+jwt

# ---------- Payload ----------
section "Payload checks"
P=$(jq -c . "$IN") || die "$IN is not valid JSON"
ENTITY=$(jq -r '.iss // empty' <<<"$P")
[ -n "$ENTITY" ] && [ "$(jq -r '.sub // empty' <<<"$P")" = "$ENTITY" ] || die "iss and sub must both be present and equal"
ok "iss = sub = $ENTITY"
now=$(date +%s)
exp=$(jq -r '.exp // empty' <<<"$P")
[ -n "$exp" ] || die "no exp"
[ "$exp" -gt "$now" ] || die "payload already expired (exp $exp); rebuild it with build-entity-config.sh"
ok "exp is $((exp - now))s from now"
[ $((exp - now)) -ge 300 ] || warn "less than 5 minutes left; consider rebuilding before publishing"
jq -e '(.authority_hints // []) | length > 0' <<<"$P" >/dev/null || die "authority_hints is missing or empty"
ok "authority_hints present"
jq -e '[.jwks.keys[]? | select(has("d"))] | length == 0' <<<"$P" >/dev/null || die "payload jwks contains private key material"

# ---------- kid ----------
section "Signing key"
if [ -z "$KID" ]; then
  [ "$(jq '.jwks.keys | length' <<<"$P")" -eq 1 ] || die "payload jwks has several keys; say which to sign with using -k"
  KID=$(jq -r '.jwks.keys[0].kid' <<<"$P")
  ok "Using the only kid in the payload jwks: $KID"
else
  ok "Using kid $KID"
fi
JWK=$(jq -c --arg k "$KID" '.jwks.keys[] | select(.kid == $k)' <<<"$P")
[ -n "$JWK" ] || die "kid $KID is not in the payload's jwks, so verifiers could not find the key"
ok "kid $KID is in the payload's jwks"

# ---------- Private key matches the published key ----------
openssl rsa -in "$KEY" -check -noout >/dev/null 2>&1 || die "$KEY is not a readable, unencrypted RSA private key"
bits=$(openssl rsa -in "$KEY" -noout -text 2>/dev/null | sed -n 's/.*Private-Key: (\([0-9]*\) bit.*/\1/p')
[ "${bits:-0}" -ge 2048 ] || die "RSA key is ${bits:-?} bits; 2048 or more is needed"
ok "$KEY is a $bits-bit RSA private key"
priv_n=$(rsa_modulus_hex "$KEY" priv)
jwk_n=$(jwk_n_hex "$(jq -r '.n' <<<"$JWK")")
[ "$priv_n" = "$jwk_n" ] || die "private key does NOT match the public key published under kid $KID"
ok "Private key matches the public key published under kid $KID"

# ---------- Sign ----------
section "Sign ($SIGNER)"
printf '%s' "$P" > "$WORK/payload.json"
if [ "$SIGNER" = step ]; then
  step crypto jws sign --key "$KEY" --alg "$ALG" --kid "$KID" --typ "$TYP" < "$WORK/payload.json" > "$WORK/out.jwt" 2>"$WORK/err" \
    || die "step failed: $(cat "$WORK/err") (if your step has no --typ flag, rerun with -s openssl)"
  JWT=$(tr -d '\n' < "$WORK/out.jwt")
else
  H=$(jq -cn --arg a "$ALG" --arg k "$KID" --arg t "$TYP" '{alg: $a, kid: $k, typ: $t}')
  input="$(printf '%s' "$H" | b64url_encode).$(printf '%s' "$P" | b64url_encode)"
  printf '%s' "$input" > "$WORK/input"
  openssl dgst -sha256 -sign "$KEY" -sigopt rsa_padding_mode:pss -sigopt rsa_pss_saltlen:32 \
    -out "$WORK/sig" "$WORK/input" 2>"$WORK/err" || die "openssl signing failed: $(cat "$WORK/err")"
  JWT="$input.$(b64url_encode < "$WORK/sig")"
fi
ok "Signed"

# ---------- Self-check ----------
section "Self-check of the signed JWT"
hdr=$(jwt_header "$JWT")
[ "$(jq -r .alg <<<"$hdr")" = "$ALG" ] || die "header alg is $(jq -r .alg <<<"$hdr"), expected $ALG"
[ "$(jq -r .kid <<<"$hdr")" = "$KID" ] || die "header kid is $(jq -r .kid <<<"$hdr"), expected $KID"
[ "$(jq -r '.typ // empty' <<<"$hdr")" = "$TYP" ] || die "header typ is '$(jq -r '.typ // empty' <<<"$hdr")', expected $TYP"
ok "Header: alg $ALG, kid $KID, typ $TYP"
[ "$(jwt_payload "$JWT" | jq -c .)" = "$P" ] || die "signed payload differs from $IN"
ok "Signed payload is identical to $IN"

# Verify with the PUBLIC key as published in the payload, the way a verifier would.
printf '%s' "${JWT%.*}" > "$WORK/vinput"
b64url_decode "${JWT##*.}" > "$WORK/vsig"
openssl rsa -in "$KEY" -pubout -out "$WORK/pub.pem" 2>/dev/null
openssl dgst -sha256 -verify "$WORK/pub.pem" -sigopt rsa_padding_mode:pss -sigopt rsa_pss_saltlen:32 \
  -signature "$WORK/vsig" "$WORK/vinput" >/dev/null 2>&1 || die "signature does not verify (openssl)"
ok "Signature verifies (openssl, PS256)"
if command -v step >/dev/null; then
  jq -c '.jwks' <<<"$P" > "$WORK/jwks.json"
  printf '%s' "$JWT" | step crypto jws verify --jwks "$WORK/jwks.json" --kid "$KID" --alg "$ALG" >/dev/null 2>"$WORK/err" \
    || die "signature does not verify with step against the payload's jwks: $(cat "$WORK/err")"
  ok "Signature verifies with step against the payload's own jwks (as verify-federation-chain.sh will)"
fi

printf '%s' "$JWT" > "$OUT"
ok "Wrote $OUT ($(wc -c < "$OUT" | tr -d ' ') bytes)"
info "Publish it as-is at ${ENTITY}/.well-known/openid-federation with Content-Type: application/entity-statement+jwt"
info "Then check: verify-federation-chain.sh -l $ENTITY -t <trust anchor entity ID>"
