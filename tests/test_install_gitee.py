import os
import subprocess
import sys
from pathlib import Path

import pytest


@pytest.mark.skipif(sys.platform == "win32", reason="install.sh runs on Unix")
def test_rate_limited_gitee_uses_only_a_cli_release_redirect(tmp_path: Path):
    installer = Path(__file__).resolve().parents[1] / "scripts" / "install.sh"
    releases = "https://gitee.com/Credhat/schemaui/releases"
    curl = tmp_path / "curl"
    curl.write_text(
        """#!/bin/sh
for arg in "$@"; do
  case "$arg" in
    https://gitee.com/api/v5/*) echo api >> calls; exit 22 ;;
    https://gitee.com/Credhat/schemaui/releases/latest) echo latest >> calls; exec cat redirect ;;
  esac
done
exit 1
""",
        encoding="utf-8",
    )
    curl.chmod(0o755)

    def dry_run(redirect: str):
        (tmp_path / "calls").write_text("", encoding="utf-8")
        (tmp_path / "redirect").write_text(redirect, encoding="utf-8")
        result = subprocess.run(
            ["bash", str(installer), "--dry-run", "--source", "gitee"],
            cwd=tmp_path,
            env={**os.environ, "PATH": f"{tmp_path}:/usr/bin:/bin"},
            capture_output=True,
            text=True,
            timeout=10,
        )
        assert (tmp_path / "calls").read_text().splitlines() == ["api", "latest"]
        return result

    tag = "schemaui-cli-v12.34.56"
    valid = dry_run(f"{releases}/tag/{tag}")
    assert valid.returncode == 0, valid.stderr
    assert f"{releases}/download/{tag}/schemaui-" in valid.stdout

    for location in (
        "",
        f"{releases}/tag/schemaui-wasm-v1.2.3",
        f"{releases}/tag/{tag}-rc.1",
        f"https://example.org/Credhat/schemaui/releases/tag/{tag}",
    ):
        invalid = dry_run(location)
        assert invalid.returncode != 0
        assert "could not resolve a download URL" in invalid.stderr
