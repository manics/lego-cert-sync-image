import base64
import io
import json
import os
import re
import shutil
import ssl
import subprocess
import tarfile
import time
import urllib.request
from pathlib import Path

import pytest

IMAGE = os.environ.get("TEST_IMAGE", "lego-cert-sync:test")
CONTAINER_CMD = os.environ.get("CONTAINER_CMD", "docker")
PEBBLE_IMAGE = os.environ.get("PEBBLE_IMAGE", "ghcr.io/letsencrypt/pebble:latest")
CHALL_IMAGE = os.environ.get(
    "CHALLTESTSRV_IMAGE", "ghcr.io/letsencrypt/pebble-challtestsrv:latest"
)

# Matches Pebble's built-in /test/config/pebble-config-external-account-bindings.json
EAB_KID = "kid-1"
EAB_HMAC = "zWNDZM6eQGHWpSRTPal5eIUYFTu7EajVIoguysqZ9wG44nMEtx3MUAsUDkMTQ12W"

DOMAIN = "k8tre.example.test"
TLS_SECRET_ID = "gateway-tls"
ACCOUNT_SECRET_ID = "gateway-tls-acme-account"


def run_cmd(*args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(args, text=True, capture_output=True, check=check)


def test_real_gcloud_cli_surface():
    """Verify real gcloud subcommands/flags used by sync-cert.sh (E2E mocks gcloud)."""
    res = run_cmd(
        CONTAINER_CMD,
        "run",
        "--rm",
        "--entrypoint",
        "sh",
        IMAGE,
        "-c",
        "set -eu; "
        "gcloud secrets versions access --help | grep -q -- --secret; "
        "gcloud secrets versions add --help | grep -q -- --data-file; "
        "gcloud publicca external-account-keys create --help | grep -q -- --format",
    )
    assert res.returncode == 0


@pytest.mark.parametrize("shortcode", ["googletrust-staging", "googletrust"])
def test_lego_gts_shortcodes(shortcode: str):
    """Verify lego recognizes GTS server shortcodes (E2E targets Pebble)."""
    help_text = run_cmd(
        CONTAINER_CMD, "run", "--rm", "--entrypoint", "lego", IMAGE, "run", "--help"
    ).stdout
    assert re.search(rf"(^|[\s,]){re.escape(shortcode)}([,)\s]|$)", help_text)


class PebbleEnv:
    def __init__(
        self,
        net: str,
        state_dir: Path,
        mock_bin: Path,
        pebble_ca: Path,
        chall_port: str,
    ):
        self.net = net
        self.state_dir = state_dir
        self.mock_bin = mock_bin
        self.pebble_ca = pebble_ca
        self.chall_port = chall_port

    def run_sync(
        self,
        extra_env: dict[str, str] | None = None,
        check: bool = True,
    ) -> subprocess.CompletedProcess[str]:
        env = {
            "PATH": (
                "/mock-bin:/usr/local/sbin:/usr/local/bin"
                ":/usr/sbin:/usr/bin:/sbin:/bin"
            ),
            "MOCK_GCLOUD_STATE_DIR": "/mock-state",
            "MOCK_EAB_KID": EAB_KID,
            "MOCK_EAB_HMAC": EAB_HMAC,
            "LEGO_CA_CERTIFICATES": "/tmp/pebble-ca.pem",
            "GCP_PROJECT": "test-gcp-project",
            "DOMAIN": DOMAIN,
            "ACME_EMAIL": "ci@example.test",
            "TLS_SECRET_ID": TLS_SECRET_ID,
            "ACCOUNT_SECRET_ID": ACCOUNT_SECRET_ID,
            "ACME_SERVER": "https://pebble:14000/dir",
            **(extra_env or {}),
        }
        cmd = [
            CONTAINER_CMD,
            "run",
            "--rm",
            "--network",
            self.net,
            "-v",
            f"{self.mock_bin}:/mock-bin:ro",
            "-v",
            f"{self.state_dir}:/mock-state:rw",
            "-v",
            f"{self.pebble_ca}:/tmp/pebble-ca.pem:ro",
        ]
        for key, value in env.items():
            cmd.extend(["-e", f"{key}={value}"])
        cmd.append(IMAGE)
        return run_cmd(*cmd, check=check)

    def set_txt(self, host: str, value: str) -> None:
        req = urllib.request.Request(
            f"http://127.0.0.1:{self.chall_port}/set-txt",
            data=json.dumps({"host": host, "value": value}).encode(),
            headers={"Content-Type": "application/json"},
        )
        with urllib.request.urlopen(req, timeout=5) as resp:
            assert resp.status == 200

    def secret_version(self, secret_id: str) -> int:
        p = self.state_dir / "secrets" / secret_id / "version"
        return int(p.read_text().strip()) if p.exists() else 0

    def secret_value(self, secret_id: str) -> str:
        return (self.state_dir / "secrets" / secret_id / "latest").read_text()

    def eab_calls(self) -> int:
        p = self.state_dir / "eab_calls"
        return int(p.read_text().strip()) if p.exists() else 0


@pytest.fixture(scope="module")
def pebble_env(tmp_path_factory: pytest.TempPathFactory):
    tmp = tmp_path_factory.mktemp("pebble")
    state_dir = tmp / "state"
    state_dir.mkdir(mode=0o777)
    state_dir.chmod(0o777)

    mock_bin = tmp / "mock-bin"
    mock_bin.mkdir()
    shutil.copy2(Path(__file__).parent / "mock-gcloud.sh", mock_bin / "gcloud")
    (mock_bin / "gcloud").chmod(0o755)

    run_id = f"lego-sync-test-{os.getpid()}"
    net = f"{run_id}-net"
    pebble = f"{run_id}-pebble"
    chall = f"{run_id}-challtestsrv"
    pebble_ca = tmp / "pebble.minica.pem"

    run_cmd(CONTAINER_CMD, "network", "create", net)
    try:
        run_cmd(
            CONTAINER_CMD,
            "run",
            "-d",
            "--name",
            chall,
            "--network",
            net,
            "--network-alias",
            "challtestsrv",
            "-p",
            "127.0.0.1::8055",
            CHALL_IMAGE,
            "-defaultIPv6",
            "",
            "-dnsserver",
            ":8053",
            "-doh",
            "",
            "-http01",
            "",
            "-https01",
            "",
            "-tlsalpn01",
            "",
        )
        chall_port = (
            run_cmd(CONTAINER_CMD, "port", chall, "8055/tcp")
            .stdout.splitlines()[0]
            .rsplit(":", 1)[-1]
        )

        run_cmd(
            CONTAINER_CMD,
            "run",
            "-d",
            "--name",
            pebble,
            "--network",
            net,
            "--network-alias",
            "pebble",
            "-p",
            "127.0.0.1::14000",
            "-e",
            "PEBBLE_VA_NOSLEEP=1",
            "-e",
            "PEBBLE_VA_ALWAYS_VALID=0",
            PEBBLE_IMAGE,
            "-config",
            "/test/config/pebble-config-external-account-bindings.json",
            "-dnsserver",
            "challtestsrv:8053",
            "-strict",
        )
        pebble_port = (
            run_cmd(CONTAINER_CMD, "port", pebble, "14000/tcp")
            .stdout.splitlines()[0]
            .rsplit(":", 1)[-1]
        )
        run_cmd(
            CONTAINER_CMD,
            "cp",
            f"{pebble}:/test/certs/pebble.minica.pem",
            str(pebble_ca),
        )
        pebble_ca.chmod(0o644)

        ssl_ctx = ssl.create_default_context(cafile=str(pebble_ca))
        for _ in range(30):
            try:
                with urllib.request.urlopen(
                    f"https://127.0.0.1:{pebble_port}/dir", context=ssl_ctx, timeout=2
                ) as resp:
                    if resp.status == 200:
                        break
            except OSError:
                time.sleep(1)
        else:
            logs = run_cmd(CONTAINER_CMD, "logs", pebble, check=False)
            pytest.fail(
                f"Pebble did not become ready in time:\n{logs.stdout}\n{logs.stderr}"
            )

        yield PebbleEnv(net, state_dir, mock_bin, pebble_ca, chall_port)
    finally:
        run_cmd(CONTAINER_CMD, "rm", "-f", pebble, chall, check=False)
        run_cmd(CONTAINER_CMD, "network", "rm", net, check=False)


def test_e2e_lifecycle(pebble_env: PebbleEnv, tmp_path: Path):
    """End-to-end bootstrap, dns-persist-01 issuance, skip, and forced renewal."""
    # A. First-run bootstrap: EAB registered, account persisted, fails without TXT
    res_a = pebble_env.run_sync(check=False)
    output_a = res_a.stdout + res_a.stderr
    assert res_a.returncode != 0, output_a
    assert pebble_env.eab_calls() == 1
    assert pebble_env.secret_version(ACCOUNT_SECRET_ID) == 1

    tar_bytes = base64.b64decode(pebble_env.secret_value(ACCOUNT_SECRET_ID))
    with tarfile.open(fileobj=io.BytesIO(tar_bytes), mode="r:gz") as tf:
        assert any(name.endswith("account.json") for name in tf.getnames())

    m_txt = re.search(r'IN TXT "([^"]*accounturi=[^"]*)"', output_a)
    m_uri = re.search(r'accounturi=([^;"\s]+)', output_a)
    assert m_uri, output_a
    txt_value = (
        m_txt.group(1)
        if m_txt
        else f"pebble.minica; accounturi={m_uri.group(1)}; policy=wildcard"
    )
    if "policy=wildcard" not in txt_value:
        txt_value += "; policy=wildcard"

    # B. Initial issuance after publishing _validation-persist.<DOMAIN> TXT record
    pebble_env.set_txt(f"_validation-persist.{DOMAIN}.", txt_value)
    pebble_env.run_sync()
    assert pebble_env.eab_calls() == 1
    assert pebble_env.secret_version(TLS_SECRET_ID) == 1

    secret = json.loads(pebble_env.secret_value(TLS_SECRET_ID))
    assert "BEGIN CERTIFICATE" in secret["ca.crt"]
    assert secret["acme.server"] == "https://pebble:14000/dir"
    crt_path = tmp_path / "tls.crt"
    key_path = tmp_path / "tls.key"
    crt_path.write_text(secret["tls.crt"])
    key_path.write_text(secret["tls.key"])

    subj = run_cmd("openssl", "x509", "-in", str(crt_path), "-noout", "-subject").stdout
    issuer = run_cmd(
        "openssl", "x509", "-in", str(crt_path), "-noout", "-issuer"
    ).stdout
    sans = run_cmd(
        "openssl", "x509", "-in", str(crt_path), "-noout", "-ext", "subjectAltName"
    ).stdout
    assert subj != issuer
    assert f"DNS:*.{DOMAIN}" in sans
    assert f"DNS:{DOMAIN}" in sans
    assert (
        run_cmd("openssl", "x509", "-in", str(crt_path), "-noout", "-pubkey").stdout
        == run_cmd("openssl", "pkey", "-in", str(key_path), "-pubout").stdout
    )

    # C. Idempotent skip when existing certificate is valid beyond RENEW_DAYS
    res_c = pebble_env.run_sync({"RENEW_DAYS": "30"})
    assert "skipping renewal" in res_c.stdout
    assert pebble_env.secret_version(TLS_SECRET_ID) == 1

    # D. Switching ACME_SERVER (e.g. staging -> prod) renews even when valid
    secret["acme.server"] = "googletrust-staging"
    (pebble_env.state_dir / "secrets" / TLS_SECRET_ID / "latest").write_text(
        json.dumps(secret)
    )
    res_d = pebble_env.run_sync({"RENEW_DAYS": "30"})
    assert "server/domain mismatch" in res_d.stdout
    assert pebble_env.secret_version(TLS_SECRET_ID) == 2
    assert (
        json.loads(pebble_env.secret_value(TLS_SECRET_ID))["acme.server"]
        == "https://pebble:14000/dir"
    )

    # E. Forced renewal bypasses expiry check and uploads a new secret version
    pebble_env.run_sync({"FORCE_RENEW": "true"})
    assert pebble_env.secret_version(TLS_SECRET_ID) == 3
    assert pebble_env.eab_calls() == 1


def test_aia_verification_rejects_forged_ca():
    """Verify OpenSSL rejects a forged root CA and accepts the genuine signer."""
    script = (
        "set -eu; "
        "openssl req -x509 -newkey rsa:2048 -nodes -keyout /tmp/ca.key "
        "  -out /tmp/ca.crt -days 1 -subj '/CN=RealCA' "
        "  -addext 'basicConstraints=critical,CA:TRUE' 2>/dev/null; "
        "openssl req -x509 -newkey rsa:2048 -nodes -keyout /tmp/evil.key "
        "  -out /tmp/evil.crt -days 1 -subj '/CN=EvilCA' "
        "  -addext 'basicConstraints=critical,CA:TRUE' 2>/dev/null; "
        "openssl req -newkey rsa:2048 -nodes -keyout /tmp/int.key "
        "  -out /tmp/int.csr -subj '/CN=Intermediate' 2>/dev/null; "
        "openssl x509 -req -in /tmp/int.csr -CA /tmp/ca.crt -CAkey /tmp/ca.key "
        "  -CAcreateserial -out /tmp/int.crt -days 1 2>/dev/null; "
        "openssl verify -no-CAfile -no-CApath -no-CAstore -partial_chain "
        "  -trusted /tmp/ca.crt /tmp/int.crt >/dev/null; "
        "! openssl verify -no-CAfile -no-CApath -no-CAstore -partial_chain "
        "  -trusted /tmp/evil.crt /tmp/int.crt >/dev/null 2>&1"
    )
    res = run_cmd(
        CONTAINER_CMD,
        "run",
        "--rm",
        "--entrypoint",
        "sh",
        IMAGE,
        "-c",
        script,
    )
    assert res.returncode == 0
