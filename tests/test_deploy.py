"""service/deploy.sh setup, run for real against a pretend gcloud that keeps the project's access list."""

import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
PROJECT = "pixelreel-515501"
ACCOUNT = f"serviceAccount:civspeak-answers@{PROJECT}.iam.gserviceaccount.com"
ROLE = "roles/datastore.user"
WIDE = {"role": ROLE, "member": ACCOUNT, "condition": None}
OWN_DATABASE = {
    "role": ROLE,
    "member": ACCOUNT,
    "condition": f'expression=resource.name=="projects/{PROJECT}/databases/(default)",title=civspeak-database-only',
}
SOMEBODY_ELSE = {"role": ROLE, "member": "serviceAccount:other@example.com", "condition": None}

# Only what setup uses, and Python starts only for the access list. Like the real one, adding a rule
# leaves the account's other rules alone, and removing a rule that is not there fails.
GCLOUD = '''#!/usr/bin/env bash
[[ "$*" == *iam-policy* ]] || exit 0
exec "{python}" -S - "$@" <<'END'
import json, sys
from pathlib import Path

access = Path({access!r})
rules = json.loads(access.read_text())
words = [w for w in sys.argv[1:] if not w.startswith("--")]
flags = dict(w[2:].split("=", 1) for w in sys.argv[1:] if w.startswith("--") and "=" in w)
if "get-iam-policy" in words:
    wide = [r for r in rules if r["condition"] is None]
    assert "NOT bindings.condition:*" in flags["filter"], flags
    print("\\r\\n".join(r["role"] for r in wide if r["role"] in flags["filter"] and r["member"] in flags["filter"]))
elif words[1:3] == ["projects", "add-iam-policy-binding"] or words[1:3] == ["projects", "remove-iam-policy-binding"]:
    condition = None if flags["condition"] == "None" else flags["condition"]
    rule = {{"role": flags["role"], "member": flags["member"], "condition": condition}}
    if words[2].startswith("remove"):
        if rule not in rules:
            sys.exit("ERROR: Policy binding with the specified principal, role, and condition not found!")
        rules.remove(rule)
    elif rule not in rules:
        rules.append(rule)
    access.write_text(json.dumps(rules))
END
'''


@pytest.mark.skipif(os.name == "nt" or not shutil.which("bash"), reason="deploy.sh is a bash script")
@pytest.mark.parametrize("before", [[], [WIDE], [OWN_DATABASE], [WIDE, OWN_DATABASE]])
def test_setup_opens_only_the_services_own_database_however_often_it_runs(before, tmp_path):
    access = tmp_path / "access.json"
    access.write_text(json.dumps([SOMEBODY_ELSE, *before]))
    gcloud = tmp_path / "gcloud"
    gcloud.write_text(GCLOUD.format(python=sys.executable, access=str(access)))
    gcloud.chmod(0o755)
    env = {**os.environ, "PATH": f"{tmp_path}{os.pathsep}{os.environ['PATH']}"}
    for _ in range(2):
        run = subprocess.run(["bash", "service/deploy.sh", "setup"], cwd=ROOT, env=env, capture_output=True, text=True)
        assert run.returncode == 0, run.stderr
        assert json.loads(access.read_text()) == [SOMEBODY_ELSE, OWN_DATABASE]
