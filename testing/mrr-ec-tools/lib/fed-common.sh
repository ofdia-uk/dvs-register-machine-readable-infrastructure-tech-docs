# lib/fed-common.sh: shared helpers for the MRR Entity Configuration tools.
# Source it; don't run it. Works with bash 3.2+ (macOS default).

# ---------- logging ----------
SEC=0
CHECK=0
section() { SEC=$((SEC+1)); printf '\n== %d. %s\n' "$SEC" "$*"; }
ok()      { CHECK=$((CHECK+1)); printf '  [%02d] ✔ %s\n' "$CHECK" "$*"; }
info()    { printf '       · %s\n' "$*"; }
warn()    { printf '       ⚠ %s\n' "$*"; }
die()     { printf '       ✘ %s\n' "$*" >&2; exit 1; }

need() {
  local bin
  for bin in "$@"; do
    command -v "$bin" >/dev/null || { echo "missing dependency: $bin" >&2; exit 2; }
  done
}

# ---------- base64url ----------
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
# reads bytes on stdin, writes base64url without padding or newlines
b64url_encode() { base64 | tr -d '\n=' | tr '+/' '-_'; }

# ---------- JWT ----------
jwt_header()  { b64url_decode "${1%%.*}"; }
jwt_payload() { local rest=${1#*.}; b64url_decode "${rest%%.*}"; }

fetch() { curl -fsS "$@" || die "HTTP request failed: curl $*"; }

# ---------- RSA / JWK ----------
# hex (any case) on stdin -> bytes on stdout
hex_to_bytes() { tr -d ' \n' | xxd -r -p; }
# bytes on stdin -> lowercase hex on stdout
bytes_to_hex() { xxd -p | tr -d '\n'; }

# rsa_modulus_hex <pem file> <pub|priv>  -> lowercase hex, no leading zeros
rsa_modulus_hex() {
  local f=$1 kind=$2 m
  if [ "$kind" = pub ]; then
    m=$(openssl rsa -pubin -in "$f" -noout -modulus 2>/dev/null) || return 1
  else
    m=$(openssl rsa -in "$f" -noout -modulus 2>/dev/null) || return 1
  fi
  m=${m#Modulus=}
  printf '%s' "$m" | tr 'A-F' 'a-f' | sed 's/^0*//'
}

# rsa_exponent_dec <public pem file>
rsa_exponent_dec() {
  openssl rsa -pubin -in "$1" -noout -text 2>/dev/null | sed -n 's/^Exponent: \([0-9]*\).*/\1/p'
}

# jwk_n_hex <base64url n>  -> lowercase hex, no leading zeros
jwk_n_hex() { b64url_decode "$1" | bytes_to_hex | sed 's/^0*//'; }

# pem_to_jwk <public pem file> <kid>  -> compact JSON JWK on stdout
pem_to_jwk() {
  local pem=$1 kid=$2 mhex e ehex n ebytes
  mhex=$(rsa_modulus_hex "$pem" pub) || return 1
  e=$(rsa_exponent_dec "$pem")
  [ -n "$e" ] || return 1
  [ $(( ${#mhex} % 2 )) -eq 0 ] || mhex="0$mhex"
  ehex=$(printf '%x' "$e")
  [ $(( ${#ehex} % 2 )) -eq 0 ] || ehex="0$ehex"
  n=$(printf '%s' "$mhex" | hex_to_bytes | b64url_encode)
  ebytes=$(printf '%s' "$ehex" | hex_to_bytes | b64url_encode)
  printf '{"kty":"RSA","kid":"%s","use":"sig","alg":"PS256","n":"%s","e":"%s"}' "$kid" "$n" "$ebytes"
}
