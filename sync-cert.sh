#!/bin/sh
set -eu

# Sync a wildcard TLS certificate from Google Trust Services (ACME DNS-PERSIST-01)
# into GCP Secret Manager for K8TRE's Gateway ExternalSecret.
#
# Required environment variables:
#   GCP_PROJECT        - GCP Project ID
#   DOMAIN             - Base domain (requests *.<DOMAIN> and <DOMAIN>)
#   ACME_EMAIL         - Contact email for ACME registration
#   TLS_SECRET_ID      - GCP Secret Manager secret ID for {"tls.crt","tls.key"}
#   ACCOUNT_SECRET_ID  - GCP Secret Manager secret ID for persisted .lego/accounts tarball
#
# Optional environment variables:
#   ACME_SERVER        - "googletrust-staging" (default) or "googletrust"
#   RENEW_DAYS         - Renew if fewer than N days remain (default: 30)
#   FORCE_RENEW        - Set to "true" to bypass expiry check

: "${GCP_PROJECT:?GCP_PROJECT is required}"
: "${DOMAIN:?DOMAIN is required}"
: "${ACME_EMAIL:?ACME_EMAIL is required}"
: "${TLS_SECRET_ID:?TLS_SECRET_ID is required}"
: "${ACCOUNT_SECRET_ID:?ACCOUNT_SECRET_ID is required}"

ACME_SERVER="${ACME_SERVER:-googletrust-staging}"
RENEW_DAYS="${RENEW_DAYS:-30}"
FORCE_RENEW="${FORCE_RENEW:-false}"
LEGO_PATH="/tmp/lego"
CERT_TMP="/tmp/existing.crt"

mkdir -p "${LEGO_PATH}"

######################################################################
# 1. Check whether existing certificate in Secret Manager is still valid
######################################################################
if [ "${FORCE_RENEW}" != "true" ]; then
  if EXISTING_JSON=$(gcloud secrets versions access latest \
      --secret="${TLS_SECRET_ID}" \
      --project="${GCP_PROJECT}" 2>/dev/null); then
    printf '%s' "${EXISTING_JSON}" | jq -r '.["tls.crt"] // empty' > "${CERT_TMP}"
    EXISTING_SERVER=$(printf '%s' "${EXISTING_JSON}" | jq -r '.["acme.server"] // empty')
    if [ -s "${CERT_TMP}" ]; then
      SUBJ=$(openssl x509 -in "${CERT_TMP}" -noout -subject 2>/dev/null || true)
      ISSUER=$(openssl x509 -in "${CERT_TMP}" -noout -issuer 2>/dev/null || true)
      HAS_WILDCARD=$(openssl x509 -in "${CERT_TMP}" -noout -ext subjectAltName 2>/dev/null | \
        tr ',' '\n' | sed 's/^[[:space:]]*//' | grep -Fx "DNS:*.${DOMAIN}" || true)
      if [ -n "${SUBJ}" ] && [ "${SUBJ}" != "${ISSUER}" ] && [ -n "${HAS_WILDCARD}" ] && \
         [ "${EXISTING_SERVER}" = "${ACME_SERVER}" ] && \
         openssl x509 -in "${CERT_TMP}" -noout -checkend "$((RENEW_DAYS * 86400))" >/dev/null 2>&1; then
        END_DATE=$(openssl x509 -in "${CERT_TMP}" -noout -enddate)
        echo "Existing CA-signed certificate for *.${DOMAIN} (${ACME_SERVER}) is still valid (${END_DATE}, threshold ${RENEW_DAYS}d); skipping renewal."
        exit 0
      fi
      echo "Existing certificate needs issuance/renewal (self-signed, server/domain mismatch, or <${RENEW_DAYS}d remaining)."
    fi
  else
    echo "No existing version found in secret ${TLS_SECRET_ID}; requesting initial certificate."
  fi
fi

######################################################################
# 2. Restore persisted ACME account or mint a one-time GTS EAB key
######################################################################
ACCOUNT_EXISTED=false
EAB_KID=""
EAB_HMAC=""

if ACCOUNT_B64=$(gcloud secrets versions access latest \
    --secret="${ACCOUNT_SECRET_ID}" \
    --project="${GCP_PROJECT}" 2>/dev/null); then
  echo "Restoring persisted ACME account from ${ACCOUNT_SECRET_ID}..."
  printf '%s' "${ACCOUNT_B64}" | base64 -d | tar -xz -C "${LEGO_PATH}"
  ACCOUNT_EXISTED=true
else
  echo "No persisted ACME account in ${ACCOUNT_SECRET_ID}; creating GTS EAB key (${ACME_SERVER})..."
  if [ "${ACME_SERVER}" = "googletrust-staging" ]; then
    export CLOUDSDK_API_ENDPOINT_OVERRIDES_PUBLICCA="https://preprod-publicca.googleapis.com/"
  fi
  EAB_JSON=$(gcloud publicca external-account-keys create \
    --project="${GCP_PROJECT}" \
    --format=json)
  EAB_KID=$(printf '%s' "${EAB_JSON}" | jq -r '.keyId')
  EAB_HMAC=$(printf '%s' "${EAB_JSON}" | jq -r '.b64MacKey')
  if [ -z "${EAB_KID}" ] || [ "${EAB_KID}" = "null" ] || [ -z "${EAB_HMAC}" ] || [ "${EAB_HMAC}" = "null" ]; then
    echo "ERROR: Failed to parse keyId/b64MacKey from gcloud publicca external-account-keys create" >&2
    exit 1
  fi
fi

######################################################################
# 3. Run lego with DNS-PERSIST-01 (non-interactive)
######################################################################

# Disable check for creation of record (dns-persist.propagation.wait=1s),
# since we might be running in a split DNS environment
set -- \
  --accept-tos \
  --path="${LEGO_PATH}" \
  --server="${ACME_SERVER}" \
  --email="${ACME_EMAIL}" \
  --dns-persist \
  --dns-persist.propagation.wait=1s \
  -d "*.${DOMAIN}" \
  -d "${DOMAIN}"

if [ -n "${EAB_KID}" ]; then
  set -- "$@" --eab --eab.kid="${EAB_KID}" --eab.hmac="${EAB_HMAC}"
fi

echo "Running lego (${ACME_SERVER}) for *.${DOMAIN} and ${DOMAIN}..."
set +e
yes '' | lego run "$@"
LEGO_RC=$?
set -e

######################################################################
# 4. Persist newly registered ACME account and print standing TXT record
######################################################################
ACCOUNT_JSON=$(find "${LEGO_PATH}/accounts" -name account.json 2>/dev/null | head -n 1 || true)
ACCOUNT_URI=""
if [ -n "${ACCOUNT_JSON}" ] && [ -f "${ACCOUNT_JSON}" ]; then
  ACCOUNT_URI=$(jq -r '.registration.uri // empty' "${ACCOUNT_JSON}")
fi

if [ "${ACCOUNT_EXISTED}" = "false" ] && [ -d "${LEGO_PATH}/accounts" ]; then
  echo "Saving newly registered ACME account to ${ACCOUNT_SECRET_ID}..."
  tar -cz -C "${LEGO_PATH}" accounts | base64 | tr -d '\n' | \
    gcloud secrets versions add "${ACCOUNT_SECRET_ID}" \
      --project="${GCP_PROJECT}" \
      --data-file=- >/dev/null
  echo "Saved ACME account to ${ACCOUNT_SECRET_ID}."
fi

if [ -n "${ACCOUNT_URI}" ]; then
  echo "------------------------------------------------------------------"
  echo "DNS-PERSIST-01 standing TXT record required in your external DNS:"
  echo "  Host:  _validation-persist.${DOMAIN}"
  echo "  Type:  TXT"
  echo "  Value: pki.goog; accounturi=${ACCOUNT_URI}; policy=wildcard"
  echo "------------------------------------------------------------------"
fi

if [ "${LEGO_RC}" -ne 0 ]; then
  echo "lego exited with status ${LEGO_RC}." >&2
  echo "If this was the first run, publish the _validation-persist.${DOMAIN} TXT record above and re-run this job." >&2
  exit "${LEGO_RC}"
fi

######################################################################
# 5. Resolve root CA via AIA (for trust-manager / staging CAs) and upload
######################################################################
CRT_FILE="${LEGO_PATH}/certificates/_.${DOMAIN}.crt"
KEY_FILE="${LEGO_PATH}/certificates/_.${DOMAIN}.key"
CA_FILE="/tmp/ca.crt"

if [ ! -s "${CRT_FILE}" ] || [ ! -s "${KEY_FILE}" ]; then
  echo "ERROR: Expected certificate files not found at ${CRT_FILE} / ${KEY_FILE}" >&2
  ls -la "${LEGO_PATH}/certificates" >&2 || true
  exit 1
fi

# Start from the last certificate in the issued chain and walk AIA CA Issuers URIs
# until reaching the self-signed root CA (falls back to the last cert if no AIA URI).
# Skip AIA fetching entirely when the issuer is already trusted by the system CA store
# (e.g. production GTS), and cryptographically verify every fetched issuer certificate
# against the current certificate to prevent plain-HTTP MITM root injection.
awk '/-----BEGIN CERTIFICATE-----/{buf=""} {buf=buf $0 "\n"} END{printf "%s", buf}' "${CRT_FILE}" > "${CA_FILE}"
if openssl verify "${CA_FILE}" >/dev/null 2>&1; then
  echo "Issuer certificate is already trusted by the system CA bundle; skipping AIA fetch."
else
  HOP=0
  while [ "${HOP}" -lt 5 ]; do
    HOP=$((HOP + 1))
    CA_SUBJ=$(openssl x509 -in "${CA_FILE}" -noout -subject 2>/dev/null || true)
    CA_ISSUER=$(openssl x509 -in "${CA_FILE}" -noout -issuer 2>/dev/null || true)
    if [ -n "${CA_SUBJ}" ] && [ "${CA_SUBJ}" = "${CA_ISSUER}" ]; then
      echo "Resolved root CA: ${CA_SUBJ}"
      break
    fi
    AIA_URI=$(openssl x509 -in "${CA_FILE}" -noout -ext authorityInfoAccess 2>/dev/null | \
      sed -n 's/.*CA Issuers - URI://p' | head -n 1 | tr -d '\r')
    if [ -z "${AIA_URI}" ]; then
      echo "No AIA CA Issuers URI found; using issuer certificate as ca.crt."
      break
    fi
    FETCHED=false
    case "${AIA_URI}" in
      http://*)
        HTTPS_URI="https://${AIA_URI#http://}"
        echo "Fetching issuer certificate from ${HTTPS_URI}..."
        if wget -qO /tmp/aia-next.raw "${HTTPS_URI}" 2>/dev/null; then
          FETCHED=true
        fi
        ;;
    esac
    if [ "${FETCHED}" = "false" ]; then
      echo "Fetching issuer certificate from ${AIA_URI}..."
      if ! wget -qO /tmp/aia-next.raw "${AIA_URI}"; then
        echo "WARNING: Failed to fetch ${AIA_URI}; keeping current issuer as ca.crt." >&2
        rm -f /tmp/aia-next.raw
        break
      fi
    fi
    if grep -q "BEGIN CERTIFICATE" /tmp/aia-next.raw; then
      mv /tmp/aia-next.raw /tmp/aia-next.pem
    elif openssl x509 -inform DER -in /tmp/aia-next.raw -outform PEM -out /tmp/aia-next.pem 2>/dev/null; then
      rm -f /tmp/aia-next.raw
    else
      echo "WARNING: Could not parse issuer certificate from ${AIA_URI}; keeping current issuer as ca.crt." >&2
      rm -f /tmp/aia-next.raw
      break
    fi
    if ! openssl verify -no-CAfile -no-CApath -no-CAstore -partial_chain -trusted /tmp/aia-next.pem "${CA_FILE}" >/dev/null 2>&1; then
      echo "WARNING: Fetched certificate from ${AIA_URI} did not sign current issuer; rejecting and keeping current issuer as ca.crt." >&2
      rm -f /tmp/aia-next.pem
      break
    fi
    mv /tmp/aia-next.pem "${CA_FILE}"
  done
fi

jq -n \
  --rawfile crt "${CRT_FILE}" \
  --rawfile key "${KEY_FILE}" \
  --rawfile ca "${CA_FILE}" \
  --arg server "${ACME_SERVER}" \
  '{"tls.crt": $crt, "tls.key": $key, "ca.crt": $ca, "acme.server": $server}' | \
  gcloud secrets versions add "${TLS_SECRET_ID}" \
    --project="${GCP_PROJECT}" \
    --data-file=- >/dev/null

echo "Successfully uploaded new certificate for *.${DOMAIN} to secret ${TLS_SECRET_ID}."
