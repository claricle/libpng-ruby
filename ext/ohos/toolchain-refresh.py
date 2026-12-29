#!/usr/bin/env python3
"""Checks the openharmony-rs mirrors for newer OHOS toolchain releases.

The SHA-256 pins in ext/ohos/toolchain.lock are the source of truth for
OHOS builds (ext/ohos/setup-ndk.sh downloads exactly those assets). This
helper, run by the scheduled "ohos-toolchain" workflow, is the only place
that looks for updates:

  * reads toolchains.json from openharmony-rs/ohos-llvm-toolchains and
    compares its toolchain versions with the pinned LLVM_VERSION;
  * reads the latest release tag of openharmony-rs/ohos-sdk and compares
    it with the pinned SDK_RELEASE_TAG.

When a newer LLVM toolchain exists and its linux-x86_64 clang archive name
and SHA-256 can be derived (toolchains.json plus the release's SHA256SUMS
asset), the script rewrites ext/ohos/toolchain.lock and opens (or updates)
a PR. When a newer SDK release exists (its SDK_VERSION label is not
derivable from the release metadata), or the LLVM SHA-256 cannot be
determined, it opens (or updates) an issue describing the bump instead.

Subcommands:
  check     Compare the lock with the mirrors; open a PR/issue if needed.
"""
import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request

LOCK_PATH = "ext/ohos/toolchain.lock"
LLVM_REPO = "openharmony-rs/ohos-llvm-toolchains"
SDK_REPO = "openharmony-rs/ohos-sdk"
TOOLCHAINS_JSON_URL = (
    f"https://raw.githubusercontent.com/{LLVM_REPO}/main/toolchains.json"
)
API = "https://api.github.com"
ISSUE_TITLE_PREFIX = "ohos-toolchain: mirror update available"
DRY_RUN = os.environ.get("OHOS_TOOLCHAIN_DRY_RUN") == "1"


def token():
    return os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""


def log(message):
    print(f"ohos-toolchain: {message}")


def http_get(url, accept="application/vnd.github+json"):
    headers = {"User-Agent": "libpng-ruby-ohos-toolchain"}
    if accept:
        headers["Accept"] = accept
    if url.startswith(API) and token():
        headers["Authorization"] = f"Bearer {token()}"
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=60) as resp:
        return resp.read()


def http_json(url):
    return json.loads(http_get(url).decode("utf-8"))


def read_lock(path=LOCK_PATH):
    values = {}
    if not os.path.exists(path):
        return values
    with open(path, encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, _, value = line.partition("=")
            values[key.strip()] = value.strip()
    return values


def version_key(text):
    match = re.match(r"(\d+)\.(\d+)\.(\d+)", text or "")
    if not match:
        return (0, 0, 0)
    return tuple(int(group) for group in match.groups())


def sanitize(text):
    return re.sub(r"[^A-Za-z0-9_.-]", "-", text)[:120]


def run(cmd, check=True, **kwargs):
    log("+ " + " ".join(cmd))
    if DRY_RUN:
        return subprocess.CompletedProcess(cmd, 0, "", "")
    return subprocess.run(cmd, check=check, text=True, **kwargs)


def fetch_sha256sums(repo, tag):
    """Parse the <sha>  <file> lines of a release's SHA256SUMS asset."""
    url = f"https://github.com/{repo}/releases/download/{tag}/SHA256SUMS"
    try:
        text = http_get(url, accept="").decode("utf-8", "replace")
    except (urllib.error.HTTPError, urllib.error.URLError) as exc:
        log(f"could not fetch {url}: {exc}")
        return {}
    sums = {}
    for line in text.splitlines():
        match = re.match(r"^([0-9a-fA-F]{64})\s+\*?(\S+)\s*$", line.strip())
        if match:
            sums[match.group(2)] = match.group(1).lower()
    return sums


def check_llvm(lock):
    """Return the newest LLVM toolchain newer than the pin, or None.

    The returned dict always has version/tag/file; sha256 is None when it
    cannot be derived from toolchains.json or the release's SHA256SUMS.
    """
    pinned = lock.get("LLVM_VERSION", "")
    data = http_json(TOOLCHAINS_JSON_URL)
    toolchains = data.get("toolchains") or {}
    newer = [v for v in toolchains if version_key(v) > version_key(pinned)]
    if not newer:
        return None
    version = max(newer, key=version_key)
    info = toolchains[version]
    clang = ((info.get("hosts") or {}).get("linux-x86_64") or {}).get("clang") or {}
    tag = f"toolchain-{version}"
    file = clang.get("file")
    sha = (clang.get("sha256") or "").lower() or None

    if not file:
        log(f"newer LLVM toolchain {version} has no linux-x86_64 clang asset listed")
        return {"version": version, "tag": tag, "file": None, "sha256": None}

    if not sha:
        sha = fetch_sha256sums(LLVM_REPO, tag).get(file)
    if sha:
        # Confirm the mirror actually serves the asset in this release.
        try:
            release = http_json(f"{API}/repos/{LLVM_REPO}/releases/tags/{tag}")
            names = {asset.get("name") for asset in release.get("assets") or []}
            if file not in names:
                log(f"{LLVM_REPO}@{tag} does not publish asset {file}")
                sha = None
        except (urllib.error.HTTPError, urllib.error.URLError) as exc:
            log(f"could not inspect {LLVM_REPO}@{tag} release: {exc}")
            sha = None

    return {"version": version, "tag": tag, "file": file, "sha256": sha}


def check_sdk(lock):
    """Return the latest SDK release when it differs from the pin, or None."""
    pinned = lock.get("SDK_RELEASE_TAG", "")
    release = http_json(f"{API}/repos/{SDK_REPO}/releases/latest")
    tag = release.get("tag_name") or ""
    if not tag or tag == pinned:
        return None
    assets = release.get("assets") or []
    names = {asset.get("name") for asset in assets}
    prefix = None
    for asset in assets:
        name = asset.get("name") or ""
        if name.endswith(".aa"):
            prefix = name[: -len(".aa")]
            break
    sha = None
    if prefix and f"{prefix}.sha256" in names:
        try:
            text = http_get(
                f"https://github.com/{SDK_REPO}/releases/download/{tag}/{prefix}.sha256",
                accept="",
            ).decode("utf-8", "replace")
        except (urllib.error.HTTPError, urllib.error.URLError) as exc:
            log(f"could not fetch {prefix}.sha256: {exc}")
            text = ""
        match = re.search(r"\b[0-9a-fA-F]{64}\b", text)
        if match:
            sha = match.group(0).lower()
    return {"tag": tag, "prefix": prefix, "sha256": sha}


def rewrite_lock(lock, llvm):
    """Return toolchain.lock text with the LLVM pin fields replaced."""
    replacements = {
        "LLVM_RELEASE_TAG": llvm["tag"],
        "LLVM_ASSET": llvm["file"],
        "LLVM_SOURCE_SHA256": llvm["sha256"],
        "LLVM_VERSION": llvm["version"],
    }
    with open(LOCK_PATH, encoding="utf-8") as fh:
        lines = fh.readlines()
    out = []
    for line in lines:
        key, sep, _ = line.partition("=")
        if sep and key.strip() in replacements:
            out.append(f"{key.strip()}={replacements[key.strip()]}\n")
            continue
        match = re.match(r"^(#\s+LLVM:\s+).*$", line.rstrip("\n"))
        if match and "http" not in line:
            out.append(f"{match.group(1)}{llvm['version']}\n")
            continue
        out.append(line)
    return "".join(out)


def open_pr(llvm, lock):
    branch = "ohos-toolchain/" + sanitize(f"llvm-{llvm['version']}")
    title = f"ohos: bump pinned LLVM toolchain to {llvm['version']}"
    body = f"""Bump the pinned OHOS LLVM toolchain in `ext/ohos/toolchain.lock`.

- `LLVM_VERSION`: `{lock.get('LLVM_VERSION', '')}` -> `{llvm['version']}`
- `LLVM_RELEASE_TAG`: `{lock.get('LLVM_RELEASE_TAG', '')}` -> `{llvm['tag']}`
- `LLVM_ASSET`: `{llvm['file']}`
- `LLVM_SOURCE_SHA256`: `{llvm['sha256']}`

Derived from `toolchains.json` in [{LLVM_REPO}](https://github.com/{LLVM_REPO})
and the release's `SHA256SUMS` asset; the mirror assets are published for
[{LLVM_REPO}@{llvm['tag']}](https://github.com/{LLVM_REPO}/releases/tag/{llvm['tag']}).

`ext/ohos/toolchain.lock` is the source of truth for the build pins;
`build_ohos` will download and verify the new asset with
`ext/ohos/setup-ndk.sh`.

Generated by `.github/workflows/ohos-toolchain.yml` (run {os.environ.get('GITHUB_RUN_ID', '')}).
"""
    # If a previous run already pushed this branch, start from it so the
    # push stays a fast-forward and only the PR body is refreshed.
    base = None
    if not DRY_RUN:
        probe = subprocess.run(
            ["git", "fetch", "origin", branch], capture_output=True, text=True
        )
        if probe.returncode == 0:
            base = f"origin/{branch}"
    if base:
        run(["git", "checkout", "-B", branch, base])
    else:
        run(["git", "checkout", "-B", branch])

    # Compute the new lock contents before opening LOCK_PATH for writing.
    content = rewrite_lock(lock, llvm)
    with open(LOCK_PATH, "w", encoding="utf-8") as fh:
        fh.write(content)

    run(["git", "config", "user.name", "github-actions[bot]"])
    run(
        [
            "git",
            "config",
            "user.email",
            "41898282+github-actions[bot]@users.noreply.github.com",
        ]
    )
    run(["git", "add", LOCK_PATH])
    status = run(["git", "diff", "--cached", "--quiet"], check=False)
    if status.returncode != 0:
        run(["git", "commit", "-m", title])
        run(["git", "push", "origin", f"HEAD:{branch}"])
    else:
        log("branch already carries the lock bump; refreshing the PR body")

    with tempfile.NamedTemporaryFile(
        mode="w", suffix=".md", prefix="ohos-toolchain-pr-", delete=False
    ) as fh:
        fh.write(body)
        body_path = fh.name
    if DRY_RUN:
        log(f"would open PR on branch {branch} with body:\n{body}")
        os.unlink(body_path)
        return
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
        log(f"updated existing PR #{existing.stdout.strip()}")
    else:
        run(["gh", "pr", "create", "--title", title, "--body-file", body_path])
    os.unlink(body_path)


def open_issue(llvm, sdk, lock):
    """Open or update the single 'mirror update available' tracking issue."""
    sections = []
    if llvm and llvm.get("sha256") is None:
        sections.append(
            f"""## Newer LLVM toolchain available: `{llvm['version']}`

- Pinned: `{lock.get('LLVM_VERSION', '')}` ({lock.get('LLVM_RELEASE_TAG', '')})
- Available: `{llvm['version']}` ({llvm['tag']})
- Linux clang asset: `{llvm['file'] or '(not listed in toolchains.json)'}`
- SHA-256: could not be derived from `toolchains.json` /
  [{LLVM_REPO}](https://github.com/{LLVM_REPO})'s `SHA256SUMS`

Update `ext/ohos/toolchain.lock` (`LLVM_VERSION`, `LLVM_RELEASE_TAG`,
`LLVM_ASSET`, `LLVM_SOURCE_SHA256`) by hand or re-run this workflow once
the release metadata is complete."""
        )
    if sdk:
        sha_text = f"`{sdk['sha256']}`" if sdk.get("sha256") else "(could not fetch sidecar)"
        prefix_text = f"`{sdk['prefix']}`" if sdk.get("prefix") else "(not found)"
        sections.append(
            f"""## Newer OHOS SDK release available: `{sdk['tag']}`

- Pinned: `{lock.get('SDK_RELEASE_TAG', '')}` (SDK `{lock.get('SDK_VERSION', '')}`)
- Latest release: [{SDK_REPO}@{sdk['tag']}](https://github.com/{SDK_REPO}/releases/tag/{sdk['tag']})
- SDK asset prefix: {prefix_text}
- `SDK_SOURCE_SHA256`: {sha_text}

Update `ext/ohos/toolchain.lock` (`SDK_RELEASE_TAG`, `SDK_ASSET_PREFIX`,
`SDK_SOURCE_SHA256`, and `SDK_VERSION` -- the SDK version label is not
derivable from the release metadata) by hand."""
        )
    body = (
        "The scheduled `ohos-toolchain` check found newer toolchain releases on "
        "the openharmony-rs mirrors than the pins in `ext/ohos/toolchain.lock` "
        "(the source of truth for OHOS builds).\n\n"
        + "\n\n".join(sections)
        + "\n\nGenerated by `.github/workflows/ohos-toolchain.yml` (run "
        + f"{os.environ.get('GITHUB_RUN_ID', '')}).\n"
    )
    with tempfile.NamedTemporaryFile(
        mode="w", suffix=".md", prefix="ohos-toolchain-issue-", delete=False
    ) as fh:
        fh.write(body)
        body_path = fh.name

    if DRY_RUN:
        log(f"would open/update issue with body:\n{body}")
        os.unlink(body_path)
        return

    existing = subprocess.run(
        [
            "gh",
            "issue",
            "list",
            "--state",
            "open",
            "--limit",
            "50",
            "--search",
            f'"{ISSUE_TITLE_PREFIX}"',
            "--json",
            "number,title",
        ],
        capture_output=True,
        text=True,
    )
    number = None
    if existing.returncode == 0 and existing.stdout.strip():
        try:
            for issue in json.loads(existing.stdout):
                if issue.get("title", "").startswith(ISSUE_TITLE_PREFIX):
                    number = issue.get("number")
                    break
        except json.JSONDecodeError:
            pass
    if number:
        run(["gh", "issue", "edit", str(number), "--body-file", body_path])
        log(f"updated existing issue #{number}")
    else:
        run(["gh", "issue", "create", "--title", ISSUE_TITLE_PREFIX, "--body-file", body_path])
    os.unlink(body_path)


def check():
    lock = read_lock()
    if not lock:
        raise SystemExit(f"ohos-toolchain: cannot read {LOCK_PATH}")

    llvm = check_llvm(lock)
    sdk = check_sdk(lock)

    if not llvm and not sdk:
        log(
            f"toolchain.lock is current (LLVM {lock.get('LLVM_VERSION')}, "
            f"SDK {lock.get('SDK_RELEASE_TAG')})"
        )
        return

    if llvm:
        log(f"newer LLVM toolchain available: {llvm['version']}")
    if sdk:
        log(f"newer SDK release available: {sdk['tag']}")

    if llvm and llvm.get("file") and llvm.get("sha256"):
        open_pr(llvm, lock)
    if sdk or (llvm and llvm.get("sha256") is None):
        open_issue(llvm, sdk, lock)


if __name__ == "__main__":
    command = sys.argv[1] if len(sys.argv) > 1 else ""
    if command == "check":
        check()
    else:
        raise SystemExit(f"unknown command: {command}")
