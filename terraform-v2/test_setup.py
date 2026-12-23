"""Tests for the GCP authentication in setup.sh, with stubs for the external commands"""

import base64
import os
import subprocess
from pathlib import Path

import pytest

SETUP = Path(__file__).parent / 'setup.sh'

OIDC = {
    'GOOGLE_PROJECT_NUMBER': '123',
    'OIDC_WIP_ID': 'pool',
    'OIDC_WIP_PROVIDER_ID': 'provider',
    'OIDC_SERVICE_ACCOUNT_EMAIL': 'sa@example.com',
}

KEY = '{"type": "service_account"}'
KEY_FILE = Path('/tmp/google_creds')

STUBS = {
    'gcloud': 'echo "$*" >>"$HOME/gcloud.log"',
    'terraform': 'echo \'{"terraform_version": "1.11.4"}\'',
    'jq': 'cat >/dev/null; echo 1.11.4',
    'tfswitch': 'cat >/dev/null; echo Switched',
    'circleci': 'echo "$*" >>"$HOME/circleci.log"; [ -n "$STUB_TOKEN" ] && echo "$STUB_TOKEN"',
}


@pytest.fixture
def setup(tmp_path):
    bin_dir = tmp_path / 'bin'
    bin_dir.mkdir()
    for name, body in STUBS.items():
        stub = bin_dir / name
        stub.write_text(f'#!/bin/bash\n{body}\n')
        stub.chmod(0o755)

    existing_key = KEY_FILE.read_bytes() if KEY_FILE.exists() else None

    def run(env, then=''):
        script = SETUP.read_text().replace('<< parameters.path >>', str(tmp_path))
        script += '\nset +x\necho "ADC=$GOOGLE_APPLICATION_CREDENTIALS"\n' + then
        result = subprocess.run(
            ['bash', '-eo', 'pipefail', '-c', script],
            env={'PATH': f'{bin_dir}:{os.environ["PATH"]}', 'HOME': str(tmp_path), **env},
            capture_output=True, text=True, timeout=20,
        )
        log = tmp_path / 'gcloud.log'
        result.gcloud = log.read_text() if log.exists() else ''
        result.home = tmp_path
        return result

    yield run

    if existing_key is None:
        KEY_FILE.unlink(missing_ok=True)
    else:
        KEY_FILE.write_bytes(existing_key)


@pytest.mark.parametrize('key', [KEY, base64.b64encode(KEY.encode()).decode()])
@pytest.mark.parametrize('var', ['GCLOUD_SERVICE_KEY', 'GOOGLE_SERVICE_ACCOUNT'])
def test_key(setup, var, key):
    result = setup({var: key})
    assert result.returncode == 0, result.stderr
    assert 'ADC=/tmp/google_creds' in result.stdout
    assert KEY_FILE.read_text().strip() == KEY
    assert result.gcloud == 'auth activate-service-account --key-file /tmp/google_creds\n'
    assert not (result.home / 'circleci.log').exists()


def test_no_credentials(setup):
    result = setup({})
    assert result.returncode == 0, result.stderr
    assert 'ADC=\n' in result.stdout
    assert result.gcloud == ''


@pytest.mark.parametrize('extra', [{}, {'GCLOUD_SERVICE_KEY': KEY}])
def test_oidc(setup, extra):
    result = setup({**OIDC, **extra, 'STUB_TOKEN': 'new.oidc.token', 'CIRCLE_OIDC_TOKEN': 'old.oidc.token'})
    assert result.returncode == 0, result.stderr
    assert f'ADC={result.home}/gcp_cred_config.json' in result.stdout
    token_file = result.home / 'oidc_token'
    assert token_file.read_text() == 'new.oidc.token\n'
    assert token_file.stat().st_mode & 0o077 == 0
    assert 'projects/123/locations/global/workloadIdentityPools/pool/providers/provider --service-account=sa@example.com' in result.gcloud
    assert 'auth login --brief --cred-file=' in result.gcloud
    assert 'activate-service-account' not in result.gcloud
    assert 'oidc.token' not in result.stdout + result.stderr


@pytest.mark.parametrize('missing', OIDC)
def test_partial_oidc_uses_key(setup, missing):
    env = {k: v for k, v in OIDC.items() if k != missing}
    result = setup({**env, 'GCLOUD_SERVICE_KEY': KEY, 'STUB_TOKEN': 'new.oidc.token'})
    assert result.returncode == 0, result.stderr
    assert 'ADC=/tmp/google_creds' in result.stdout
    assert 'Not all of the OIDC variables are set' in result.stderr


def test_oidc_falls_back_to_job_token(setup):
    result = setup({**OIDC, 'CIRCLE_OIDC_TOKEN': 'old.oidc.token'})
    assert result.returncode == 0, result.stderr
    assert (result.home / 'oidc_token').read_text() == 'old.oidc.token\n'
    assert 'oidc.token' not in result.stdout + result.stderr


def test_oidc_without_token_fails(setup):
    result = setup({**OIDC, 'GCLOUD_SERVICE_KEY': KEY})
    assert result.returncode == 1
    assert 'no OIDC token is available' in result.stderr
    assert result.gcloud == ''


def test_exit_code_kept_and_refresh_stopped(setup):
    result = setup({**OIDC, 'STUB_TOKEN': 'new.oidc.token'}, then='echo "PID=$oidc_refresh_pid"; exit 7')
    assert result.returncode == 7
    pid = int(result.stdout.split('PID=')[1])
    with pytest.raises(ProcessLookupError):
        os.kill(pid, 0)
