#!/bin/sh
set -eu
umask 000

# Lightweight mock of the gcloud subcommands used by sync-cert.sh.
# Mounted at /mock-bin/gcloud during end-to-end tests so sync-cert.sh runs unmodified.

STATE_DIR="${MOCK_GCLOUD_STATE_DIR:-/mock-state}"
EAB_KID="${MOCK_EAB_KID:?MOCK_EAB_KID is required}"
EAB_HMAC="${MOCK_EAB_HMAC:?MOCK_EAB_HMAC is required}"

usage_err() {
  echo "mock-gcloud: unexpected arguments: $*" >&2
  exit 2
}

if [ "$#" -lt 3 ]; then
  usage_err "$@"
fi

case "$1 $2 $3" in
  "secrets versions access")
    shift 3
    if [ "${1:-}" != "latest" ]; then
      usage_err "secrets versions access $*"
    fi
    shift 1
    SECRET_ID=""
    PROJECT=""
    for arg in "$@"; do
      case "${arg}" in
        --secret=*) SECRET_ID="${arg#--secret=}" ;;
        --project=*) PROJECT="${arg#--project=}" ;;
        *) usage_err "secrets versions access latest $arg" ;;
      esac
    done
    [ -n "${SECRET_ID}" ] && [ -n "${PROJECT}" ] || usage_err "missing --secret or --project"

    SECRET_FILE="${STATE_DIR}/secrets/${SECRET_ID}/latest"
    if [ -f "${SECRET_FILE}" ]; then
      cat "${SECRET_FILE}"
      exit 0
    fi
    echo "ERROR: (gcloud.secrets.versions.access) NOT_FOUND: Secret [${SECRET_ID}] has no versions." >&2
    exit 1
    ;;

  "secrets versions add")
    shift 3
    SECRET_ID="${1:-}"
    [ -n "${SECRET_ID}" ] || usage_err "missing secret ID"
    shift 1
    PROJECT=""
    DATA_FILE=""
    for arg in "$@"; do
      case "${arg}" in
        --project=*) PROJECT="${arg#--project=}" ;;
        --data-file=*) DATA_FILE="${arg#--data-file=}" ;;
        *) usage_err "secrets versions add ${SECRET_ID} $arg" ;;
      esac
    done
    [ -n "${PROJECT}" ] && [ "${DATA_FILE}" = "-" ] || usage_err "missing --project or --data-file=-"

    SECRET_DIR="${STATE_DIR}/secrets/${SECRET_ID}"
    mkdir -p "${SECRET_DIR}"
    cat > "${SECRET_DIR}/latest"
    VER=0
    if [ -f "${SECRET_DIR}/version" ]; then
      VER=$(cat "${SECRET_DIR}/version")
    fi
    VER=$((VER + 1))
    printf '%s\n' "${VER}" > "${SECRET_DIR}/version"
    echo "Created version [${VER}] of the secret [${SECRET_ID}]."
    exit 0
    ;;

  "publicca external-account-keys create")
    shift 3
    PROJECT=""
    FORMAT=""
    for arg in "$@"; do
      case "${arg}" in
        --project=*) PROJECT="${arg#--project=}" ;;
        --format=*) FORMAT="${arg#--format=}" ;;
        *) usage_err "publicca external-account-keys create $arg" ;;
      esac
    done
    [ -n "${PROJECT}" ] && [ "${FORMAT}" = "json" ] || usage_err "missing --project or --format=json"

    CALLS=0
    if [ -f "${STATE_DIR}/eab_calls" ]; then
      CALLS=$(cat "${STATE_DIR}/eab_calls")
    fi
    CALLS=$((CALLS + 1))
    printf '%s\n' "${CALLS}" > "${STATE_DIR}/eab_calls"

    printf '{"keyId":"%s","b64MacKey":"%s"}\n' "${EAB_KID}" "${EAB_HMAC}"
    exit 0
    ;;

  *)
    usage_err "$@"
    ;;
esac
