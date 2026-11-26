# MRR Entity Configuration tools

Companion scripts for the canvas "MRR 2.b: Creating and hosting your Entity Configuration".

| Script | Purpose |
|---|---|
| build-entity-config.sh | Tool (a): build and check an unsigned Entity Configuration payload |
| sign-entity-config.sh | Tool (b): sign it as an entity-statement+jwt (PS256) and self-check |
| verify-federation-chain.sh | Verify the trust chain from an entity to the Trust Anchor |
| refresh-entity-config.sh | Example scheduled job: rebuild, re-sign and publish |
| lib/fed-common.sh | Shared helpers |
| mock/ | Worked example: metadata, payload, signed JWT, mock public key (no private key) |

Requires bash 3.2+, curl, jq, openssl, xxd and step. Run any script with -h for usage.
