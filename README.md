# K8TRE `lego` `DNS-PERSIST-01` Certificate Sync Image

[![Build](https://github.com/manics/lego-cert-sync-image/actions/workflows/build.yml/badge.svg)](https://github.com/manics/lego-cert-sync-image/actions/workflows/build.yml)

Container image for syncing wildcard TLS certificates from [Google Trust Services](https://pki.goog/) using [`lego`](https://go-acme.github.io/lego/) into [Google Cloud Secret Manager](https://cloud.google.com/security/products/secret-manager).

[`DNS-PERSIST-01` validation](https://developers.google.com/public-key-infrastructure/updates/september2026-dns-persist-01) requires a one-off creation of a DNS TXT record that can be done manually, so there's no need to provide API credentials to your DSN server.
Lego is used because at present [cert-manager does not support this](https://github.com/cert-manager/cert-manager/issues/8373).

## Environment Variables

| Variable            | Required | Default               | Description                                                           |
| ------------------- | -------- | --------------------- | --------------------------------------------------------------------- |
| `GCP_PROJECT`       | Yes      | —                     | GCP Project ID                                                        |
| `DOMAIN`            | Yes      | —                     | Base domain (issues `*.<DOMAIN>` and `<DOMAIN>`)                      |
| `ACME_EMAIL`        | Yes      | —                     | Contact email for ACME account registration                           |
| `TLS_SECRET_ID`     | Yes      | —                     | GCP Secret Manager secret ID storing `{"tls.crt","tls.key","ca.crt"}` |
| `ACCOUNT_SECRET_ID` | Yes      | —                     | GCP Secret Manager secret ID storing persisted `.lego/accounts/`      |
| `ACME_SERVER`       | No       | `googletrust-staging` | `googletrust-staging` or `googletrust` (production)                   |
| `RENEW_DAYS`        | No       | `30`                  | Renew certificate if fewer than N days remain                         |
| `FORCE_RENEW`       | No       | `false`               | Set to `true` to bypass expiry check                                  |

## Usage

```bash
docker run --rm \
  -e GCP_PROJECT="my-gcp-project" \
  -e DOMAIN="k8tre.example.org" \
  -e ACME_EMAIL="admin@example.org" \
  -e TLS_SECRET_ID="gateway-tls" \
  -e ACCOUNT_SECRET_ID="gateway-tls-acme-account-googletrust-staging" \
  -e ACME_SERVER="googletrust-staging" \
  ghcr.io/manics/lego-cert-sync-image:main
```

Authenticate using Application Default Credentials (e.g. GKE Workload Identity Federation or `GOOGLE_APPLICATION_CREDENTIALS`) with:

- `roles/publicca.externalAccountKeyCreator` on the project
- `roles/secretmanager.secretAccessor` and `roles/secretmanager.secretVersionAdder` on `TLS_SECRET_ID` and `ACCOUNT_SECRET_ID`

### One-Time `DNS-PERSIST-01` Bootstrap

1. Run the container once before creating the DNS record. It mints a GTS EAB key, registers the ACME account, persists `.lego/accounts/` to `ACCOUNT_SECRET_ID`, and prints the required standing TXT record:
   ```text
   Host:  _validation-persist.<DOMAIN>
   Type:  TXT
   Value: pki.goog; accounturi=https://...; policy=wildcard
   ```
2. Publish that TXT record once in your external DNS zone.
3. Re-run the container - `lego` validates via `dns-persist-01` and uploads the wildcard certificate to `TLS_SECRET_ID`. Subsequent scheduled runs renew automatically when fewer than `RENEW_DAYS` remain.

## Local Build & Testing

```bash
docker build -t lego-cert-sync:test .
pytest -v
```
