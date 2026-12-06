#!/usr/bin/env python3
"""Publish a tagged build to the GitLab and GitHub Releases pages.

Invoked by the ``release`` CI job (tag pipelines only). The Linux AppImage and
Windows bundle are built by the package jobs and exposed as job artifacts. This
script packages the Windows bundle into a ``.zip``, uploads the artifacts to the
GitLab generic package registry, creates the GitLab Release from the annotated
tag message (``CI_COMMIT_TAG_MESSAGE``), and, when ``GH_TOKEN`` is set, also
creates a GitHub Release with the same artifacts.
"""

import json
import os
import shutil
import subprocess
import sys
import urllib.error
import urllib.request

PACKAGE_NAME = "ffmpeg2discord"
DEFAULT_GH_API = "https://api.github.com"


def _request(method, url, headers, data=None):
    """Perform an HTTP request, returning ``(status, body_bytes)``."""
    request = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(request) as response:  # nosec B310
            return response.status, response.read()
    except urllib.error.HTTPError as error:
        return error.code, error.read()


def _release_notes(tag):
    # Prefer the annotated tag message; fall back to a generic line if empty.
    notes = os.environ.get("CI_COMMIT_TAG_MESSAGE", "").strip()
    if not notes:
        notes = f"Automated release for {tag}. Downloads are attached below."
    return notes


def _asset_label(filename):
    # Map an artifact filename to its release-link label and link type.
    if filename.endswith(".AppImage"):
        return f"{filename} (Linux)", "other"
    return f"{filename} (Windows)", "package"


def _gitlab_payload(tag, base, assets):
    # Assemble the GitLab Releases API body: tag, title, notes, and asset links.
    links = []
    for name in assets:
        label, link_type = _asset_label(name)
        links.append({"name": label, "url": f"{base}/{name}", "link_type": link_type})
    return {
        "tag_name": tag,
        "name": f"FFmpeg2Discord {tag}",
        "description": _release_notes(tag),
        "assets": {"links": links},
    }


def create_7z(archive, source):
    # Compress the Windows bundle directory into a .zip (max Deflate).
    if os.path.exists(archive):
        os.remove(archive)
    # Debian's ``7zip`` package installs the binary as ``7zz``; the older
    # ``p7zip`` package installs it as ``7z``. Use whichever is available.
    seven_zip = shutil.which("7zz") or shutil.which("7z")
    if seven_zip is None:
        raise FileNotFoundError("Neither `7zz` nor `7z` was found on PATH.")
    subprocess.run(
        [seven_zip, "a", "-mx=9", "-mm=Deflate", archive, source],
        check=True,
    )
    print(f"Created {archive}.")


def create_gitlab_release(api_url, project_id, job_token, tag, base, assets):
    # Create the GitLab Release via the Releases API using the CI job token.
    url = f"{api_url}/projects/{project_id}/releases"
    data = json.dumps(_gitlab_payload(tag, base, assets)).encode("utf-8")
    print(f"Creating GitLab release {tag} at {url}")
    status, body = _request(
        "POST",
        url,
        {"JOB-TOKEN": job_token, "Content-Type": "application/json"},
        data,
    )
    if status not in (200, 201):
        print(
            f"GitLab release failed: {status}\n{body.decode('utf-8', 'replace')}",
            file=sys.stderr,
        )
        return False
    print("GitLab release created.")
    return True


def upload_to_registry(base, name, job_token):
    # Upload a local artifact to the GitLab generic package registry.
    url = f"{base}/{name}"
    with open(name, "rb") as handle:
        data = handle.read()
    print(f"Uploading {name} to the package registry.")
    status, body = _request("PUT", url, {"JOB-TOKEN": job_token}, data)
    if status not in (200, 201):
        print(
            f"Upload failed ({status}) for {name}: {body.decode('utf-8', 'replace')}",
            file=sys.stderr,
        )
        return False
    return True


def create_github_release(tag, assets, gh_token):
    # Create the GitHub Release (or reuse it) and upload each artifact to it.
    repo = os.environ.get("GH_REPO") or os.environ["CI_PROJECT_PATH"]
    api_url = os.environ.get("GH_API_URL", DEFAULT_GH_API).rstrip("/")
    gh_headers = {
        "Authorization": f"Bearer {gh_token}",
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
    }

    payload = {
        "tag_name": tag,
        "name": f"FFmpeg2Discord {tag}",
        "body": _release_notes(tag),
    }
    status, body = _request(
        "POST",
        f"{api_url}/repos/{repo}/releases",
        {**gh_headers, "Content-Type": "application/json"},
        json.dumps(payload).encode("utf-8"),
    )
    if status == 422:  # release already exists; reuse it
        status, body = _request(
            "GET", f"{api_url}/repos/{repo}/releases/tags/{tag}", gh_headers
        )
    if status not in (200, 201):
        print(
            f"GitHub release failed: {status}\n{body.decode('utf-8', 'replace')}",
            file=sys.stderr,
        )
        return False

    release = json.loads(body)
    # upload_url is a template ending in "{?name,label}"; strip the template.
    upload_url = release["upload_url"].split("{", 1)[0]
    print(f"GitHub release created; uploading {len(assets)} asset(s).")

    for name in assets:
        # Upload each locally-built artifact to the GitHub release.
        if not os.path.exists(name):
            print(f"Artifact {name} not found; skipping.")
            continue
        with open(name, "rb") as handle:
            data = handle.read()
        up_status, up_body = _request(
            "POST",
            f"{upload_url}?name={name}",
            {**gh_headers, "Content-Type": "application/octet-stream"},
            data,
        )
        if up_status not in (200, 201):
            print(
                f"Asset upload failed ({up_status}) for {name}: "
                f"{up_body.decode('utf-8', 'replace')}",
                file=sys.stderr,
            )
            return False
        print(f"Uploaded {name}.")
    return True


def main():
    # Tag pipelines only; nothing to release otherwise.
    tag = os.environ.get("CI_COMMIT_TAG", "")
    if not tag:
        print("CI_COMMIT_TAG is not set; skipping release.", file=sys.stderr)
        return 1

    api_url = os.environ["CI_API_V4_URL"].rstrip("/")
    project_id = os.environ["CI_PROJECT_ID"]
    job_token = os.environ["CI_JOB_TOKEN"]

    # Artifacts are built by the package jobs and exposed as job artifacts.
    base = f"{api_url}/projects/{project_id}/packages/generic/{PACKAGE_NAME}/{tag}"
    appimage = f"FFmpeg2Discord-x86_64-{tag}.AppImage"
    bundle_dir = f"FFmpeg2Discord-x86_64-{tag}"
    archive = f"{bundle_dir}.zip"

    # Package the Windows bundle into a .zip here in the release job.
    if os.path.isdir(bundle_dir):
        create_7z(archive, bundle_dir)
    else:
        print(f"Windows bundle {bundle_dir} not found; skipping zip.")

    # Only publish artifacts that actually exist.
    assets = [name for name in (appimage, archive) if os.path.exists(name)]
    if not assets:
        print("No artifacts found; nothing to release.", file=sys.stderr)
        return 1

    # Store the artifacts in the package registry (durable URLs for the links).
    for name in assets:
        if not upload_to_registry(base, name, job_token):
            return 1

    # GitLab Release (always).
    ok = create_gitlab_release(api_url, project_id, job_token, tag, base, assets)

    # GitHub Release (only when GH_TOKEN is set).
    gh_token = os.environ.get("GH_TOKEN", "")
    if gh_token:
        ok = create_github_release(tag, assets, gh_token) and ok
    else:
        print("GH_TOKEN not set; skipping GitHub release.")

    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
