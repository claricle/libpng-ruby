#!/usr/bin/env python3
"""Helpers for the "ohos-toolchain" workflow (OHOS NDK toolchain refresh).

Subcommands:
  resolve     Decide what toolchain artifact to publish.
              MODE=refresh queries OpenHarmony's daily_build API for the
              latest downloadable ohos-sdk-public + LLVM-19 snapshots and
              compares them with ext/ohos/toolchain.lock. MODE=publish takes
              the sources from the workflow inputs instead.
              Emits key=value lines (suitable for $GITHUB_OUTPUT).
  write-lock  Write ext/ohos/toolchain.lock from the resolved + published
              values (env vars).
  open-pr     Commit the lock file to a branch and open a PR with gh.
"""
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request

API = "https://dcp.openharmony.cn/api/daily_build/build/list/component"
LOCK_PATH = "ext/ohos/toolchain.lock"
OCI_REPOSITORY = "ghcr.io/claricle/ohos-ndk"
TARGET = "aarch64-linux-ohos"


def out(key, value):
    line = f"{key}={value}"
    gh_out = os.environ.get("GITHUB_OUTPUT")
    if gh_out:
        with open(gh_out, "a", encoding="utf-8") as fh:
            fh.write(line + "\n")
    print(line)


def query_component(component):
    payload = {
        "projectName": "openharmony",
        "branch": "master",
        "pageNum": 1,
        "pageSize": 10,
        "deviceLevel": "",
        "component": component,
        "type": 1,
        "startTime": "20250801000000",
        "endTime": "20990101235959",
        "sortType": "",
        "sortField": "",
        "hardwareBoard": "",
        "buildStatus": "success",
        "buildFailReason": "",
        "withDomain": 1,
    }
    req = urllib.request.Request(
        API,
        data=json.dumps(payload).encode("utf-8"),
        headers={
            "Accept": "application/json, text/plain, */*",
            "Content-Type": "application/json",
        },
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=60) as resp:
        data = json.load(resp)
    rows = (data.get("data") or {}).get("list", {}).get("dataList") or []
    if not rows:
        raise RuntimeError(f"daily_build API returned no {component} snapshots")
    return rows[0]


def http_status(url, method="HEAD"):
    req = urllib.request.Request(url, method=method)
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            return resp.status
    except urllib.error.HTTPError as exc:
        return exc.code
    except urllib.error.URLError:
        return 0


def fetch_sha256(sidecar_url):
    try:
        with urllib.request.urlopen(sidecar_url, timeout=60) as resp:
            text = resp.read().decode("utf-8", "replace")
    except (urllib.error.HTTPError, urllib.error.URLError):
        return None
    match = re.search(r"\b[0-9a-fA-F]{64}\b", text)
    return match.group(0).lower() if match else None


def read_lock():
    values = {}
    if not os.path.exists(LOCK_PATH):
        return values
    with open(LOCK_PATH, encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, _, value = line.partition("=")
            values[key.strip()] = value.strip()
    return values


def sanitize_tag(text):
    tag = re.sub(r"[^A-Za-z0-9_.-]", "-", text)
    return tag[:120]


def resolve():
    mode = os.environ.get("MODE", "refresh")
    if mode == "publish":
        sdk_url = os.environ["INPUT_SDK_URL"]
        sdk_sha = os.environ["INPUT_SDK_SHA256"]
        sdk_version = os.environ["INPUT_SDK_VERSION"]
        llvm_url = os.environ["INPUT_LLVM_URL"]
        llvm_sha = os.environ["INPUT_LLVM_SHA256"]
        llvm_version = os.environ["INPUT_LLVM_VERSION"]
        sysroot_source = os.environ.get("INPUT_SYSROOT_SOURCE") or "sdk"
        tag = os.environ.get("INPUT_TAG") or sanitize_tag(
            f"ohos-ndk-{sdk_version}-{llvm_version}"
        )
        out("update", "true")
        out("toolchain_tag", tag)
        out("sdk_version", sdk_version)
        out("sdk_url", sdk_url)
        out("sdk_sha256", sdk_sha)
        out("llvm_version", llvm_version)
        out("llvm_url", llvm_url)
        out("llvm_sha256", llvm_sha)
        out("sysroot_source", sysroot_source)
        return

    # refresh: only the daily_build snapshots
    lock = read_lock()
    try:
        sdk = query_component("ohos-sdk-public")
    except Exception as exc:  # noqa: BLE001
        print(f"refresh: ohos-sdk-public lookup failed: {exc}")
        out("update", "false")
        return
    try:
        llvm = query_component("LLVM-19")
    except Exception as exc:  # noqa: BLE001
        print(f"refresh: LLVM-19 lookup failed: {exc}")
        out("update", "false")
        return

    sdk_url = sdk["obsPath"]
    llvm_url = llvm["obsPath"]
    sdk_status = http_status(sdk_url)
    llvm_status = http_status(llvm_url)
    print(
        f"refresh: latest ohos-sdk-public {sdk.get('versionName')} "
        f"({sdk.get('buildStartTime')}) -> HTTP {sdk_status}"
    )
    print(
        f"refresh: latest LLVM-19 ({llvm.get('buildStartTime')}) "
        f"-> HTTP {llvm_status}"
    )
    if sdk_status != 200 or llvm_status != 200:
        print(
            "refresh: daily_build snapshot not downloadable "
            f"(sdk={sdk_status}, llvm={llvm_status}); keeping pinned artifact"
        )
        out("update", "false")
        return

    sdk_sha = fetch_sha256(sdk.get("obsSha256Path") or sdk_url + ".sha256")
    llvm_sha = fetch_sha256(llvm.get("obsSha256Path") or llvm_url + ".sha256")
    if not sdk_sha or not llvm_sha:
        print("refresh: sha256 sidecar unavailable; keeping pinned artifact")
        out("update", "false")
        return

    if (
        lock.get("SDK_SOURCE_URL") == sdk_url
        and lock.get("SDK_SOURCE_SHA256") == sdk_sha
        and lock.get("LLVM_SOURCE_URL") == llvm_url
        and lock.get("LLVM_SOURCE_SHA256") == llvm_sha
    ):
        print("refresh: toolchain.lock already pins the latest snapshots")
        out("update", "false")
        return

    sdk_version = sdk.get("versionName") or sdk.get("buildStartTime")
    llvm_version = f"LLVM-19-{llvm.get('buildStartTime')}"
    tag = sanitize_tag(f"ohos-ndk-{sdk_version}-{llvm_version}")
    out("update", "true")
    out("toolchain_tag", tag)
    out("sdk_version", sdk_version)
    out("sdk_url", sdk_url)
    out("sdk_sha256", sdk_sha)
    out("llvm_version", llvm_version)
    out("llvm_url", llvm_url)
    out("llvm_sha256", llvm_sha)
    out("sysroot_source", "llvm")


def write_lock():
    env = os.environ
    content = f"""# Pinned OHOS NDK toolchain for {TARGET} builds.
#
# Managed by the "ohos-toolchain" workflow (.github/workflows/ohos-toolchain.yml):
# ext/ohos/setup-ndk.sh pulls the digest-locked OCI artifact below from
# {OCI_REPOSITORY} and verifies the layer SHA-256 before extracting.
# Builds never query OpenHarmony's daily_build API; only the scheduled
# ohos-toolchain workflow does, and it opens a PR bumping this file when a
# newer snapshot becomes downloadable.
#
# Artifact assembled from:
#   SDK:           {env['SDK_VERSION']}
#   LLVM:          {env['LLVM_VERSION']}
#   sysroot source: {env['SYSROOT_SOURCE']}

OCI_REPOSITORY={OCI_REPOSITORY}
OCI_TAG={env['TOOLCHAIN_TAG']}
OCI_DIGEST={env['OCI_DIGEST']}
ARTIFACT_SHA256={env['ARTIFACT_SHA256']}
ARTIFACT_SIZE={env['ARTIFACT_SIZE']}

SDK_VERSION={env['SDK_VERSION']}
SDK_SOURCE_URL={env['SDK_URL']}
SDK_SOURCE_SHA256={env['SDK_SHA256']}
LLVM_VERSION={env['LLVM_VERSION']}
LLVM_SOURCE_URL={env['LLVM_URL']}
LLVM_SOURCE_SHA256={env['LLVM_SHA256']}
SYSROOT_SOURCE={env['SYSROOT_SOURCE']}
"""
    os.makedirs(os.path.dirname(LOCK_PATH), exist_ok=True)
    with open(LOCK_PATH, "w", encoding="utf-8") as fh:
        fh.write(content)
    print(f"wrote {LOCK_PATH}")


def run(cmd, **kwargs):
    print("+", " ".join(cmd))
    return subprocess.run(cmd, check=True, text=True, **kwargs)


def open_pr():
    env = os.environ
    branch = os.environ.get("PR_BRANCH") or (
        "ohos-toolchain/" + re.sub(r"[^A-Za-z0-9_.-]", "-", env["TOOLCHAIN_TAG"])
    )
    reason = env.get("PR_REASON", "toolchain")
    title = f"ohos: pin {env['TOOLCHAIN_TAG']} toolchain"
    body = f"""Refresh the pinned OHOS NDK toolchain lock file.

- SDK: `{env['SDK_VERSION']}` ({env['SDK_URL']})
- LLVM: `{env['LLVM_VERSION']}` ({env['LLVM_URL']})
- sysroot source: `{env['SYSROOT_SOURCE']}`
- OCI artifact: `{OCI_REPOSITORY}@{env['OCI_DIGEST']}`
- artifact SHA-256: `{env['ARTIFACT_SHA256']}` ({env['ARTIFACT_SIZE']} bytes)

Trigger: {reason}.

Generated by `.github/workflows/ohos-toolchain.yml` from the
`ohos-toolchain` workflow run {env.get('GITHUB_RUN_ID', '')} ({env.get('GITHUB_SERVER_URL', 'https://github.com')}/{env.get('GITHUB_REPOSITORY', '')}/actions/runs/{env.get('GITHUB_RUN_ID', '')}).
"""
    body_path = "/tmp/ohos-toolchain-pr-body.md"
    with open(body_path, "w", encoding="utf-8") as fh:
        fh.write(body)

    run(["git", "config", "user.name", "github-actions[bot]"])
    run(
        [
            "git",
            "config",
            "user.email",
            "41898282+github-actions[bot]@users.noreply.github.com",
        ]
    )
    run(["git", "checkout", "-B", branch])
    run(["git", "add", LOCK_PATH])
    status = subprocess.run(
        ["git", "diff", "--cached", "--quiet"], text=True
    )
    if status.returncode == 0:
        print("open-pr: no lock file changes; nothing to open")
        return
    run(["git", "commit", "-m", title])
    run(["git", "push", "origin", f"HEAD:{branch}"])
    existing = subprocess.run(
        [
            "gh",
            "pr",
            "list",
            "--head",
            branch,
            "--json",
            "number",
            "--jq",
            ".[0].number",
        ],
        capture_output=True,
        text=True,
    )
    if existing.stdout.strip():
        run(["gh", "pr", "edit", existing.stdout.strip(), "--body-file", body_path])
        print("open-pr: updated existing PR", existing.stdout.strip())
    else:
        run(["gh", "pr", "create", "--title", title, "--body-file", body_path])


if __name__ == "__main__":
    command = sys.argv[1] if len(sys.argv) > 1 else ""
    if command == "resolve":
        resolve()
    elif command == "write-lock":
        write_lock()
    elif command == "open-pr":
        open_pr()
    else:
        raise SystemExit(f"unknown command: {command}")
