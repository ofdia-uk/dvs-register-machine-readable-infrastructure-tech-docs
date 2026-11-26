#!/usr/bin/env bash
# refresh-entity-config.sh: example scheduled job.
# Rebuilds, re-signs and publishes the Entity Configuration. Run it more often
# than the lifetime (every 30 minutes for the default 1 hour), e.g. from cron:
#   */30 * * * * /opt/mrr-ec-tools/refresh-entity-config.sh
# Edit the four settings below for your service.
set -euo pipefail
cd /opt/mrr-ec-tools

ENTITY="https://<your entity ID>"   # replace with your entity ID
AUTH_HOST=https://authority.sandbox.directory.access-dvs-register.service.gov.uk
AUTH=$AUTH_HOST/authority/43fb641e-268a-4026-afe2-e245391536ad
OUT=/var/www/federation/entity-config.jwt

./build-entity-config.sh -e "$ENTITY" -a "$AUTH" \
  -M metadata.json -D -o /tmp/ec.json
./sign-entity-config.sh -i /tmp/ec.json \
  -K /secure/dvs_signing.key -o "$OUT.new"
# Writing next to the live file and then renaming swaps it in one step,
# and a failed check above leaves the published file untouched.
mv "$OUT.new" "$OUT"
