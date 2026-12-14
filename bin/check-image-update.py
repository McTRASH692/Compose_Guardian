#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
import os, sys, re, json, subprocess, urllib.request, urllib.error

img = sys.argv.pop()
stack_dir = sys.argv.pop() if len(sys.argv) > 1 else ""

def parse_image_ref(ref):
    ref = ref.split("@").pop(0)
    parts = ref.split("/")
    first = parts.pop(0)
    if not parts:
        reg, repo = "registry-1.docker.io", f"library/{first}"
    elif "." in first or ":" in first or first == "localhost":
        reg, repo = first, "/".join(parts)
    else:
        reg, repo = "registry-1.docker.io", f"{first}/" + "/".join(parts)
    if reg == "docker.io":
        reg = "registry-1.docker.io"
    if ":" in repo.split("/")[-1]:
        repo, tag = repo.rsplit(":", 1)
    else:
        tag = "latest"
    return reg, repo, tag

def fetch_remote_digest(ref):
    reg, repo, tag = parse_image_ref(ref)
    accept = ", ".join([
        "application/vnd.oci.image.index.v1+json",
        "application/vnd.docker.distribution.manifest.list.v2+json",
        "application/vnd.oci.image.manifest.v1+json",
        "application/vnd.docker.distribution.manifest.v2+json",
    ])
    url = f"https://{reg}/v2/{repo}/manifests/{tag}"
    headers = {"Accept": accept}
    try:
        req = urllib.request.Request(url, method="HEAD", headers=headers)
        with urllib.request.urlopen(req, timeout=8) as r:
            return r.headers.get("Docker-Content-Digest", "")
    except urllib.error.HTTPError as e:
        if e.code == 401 and "www-authenticate" in e.headers:
            auth = e.headers["www-authenticate"]
            m_realm = re.search(r'realm="([^"]+)"', auth)
            m_svc = re.search(r'service="([^"]+)"', auth)
            if m_realm:
                t_url = f"{m_realm.group(1)}?scope=repository:{repo}:pull"
                if m_svc:
                    t_url += f"&service={m_svc.group(1)}"
                tok_data = json.loads(urllib.request.urlopen(t_url, timeout=8).read())
                tok = tok_data.get("token") or tok_data.get("access_token", "")
                headers["Authorization"] = f"Bearer {tok}"
                req2 = urllib.request.Request(url, method="HEAD", headers=headers)
                with urllib.request.urlopen(req2, timeout=8) as r2:
                    return r2.headers.get("Docker-Content-Digest", "")
    except Exception:
        pass
    return ""

def remote_matches_local(target_img):
    res = subprocess.run(["docker", "inspect", "--format", "{{json .RepoDigests}}", target_img], capture_output=True, text=True)
    if res.returncode != 0:
        return False
    digests = json.loads(res.stdout.strip() or "[]")
    if not digests:
        return None
    local_shas = {d.split("@")[-1] for d in digests if "@" in d}
    remote_sha = fetch_remote_digest(target_img)
    if remote_sha:
        return remote_sha in local_shas
    return True

status = remote_matches_local(img)
if status is True:
    sys.exit(1)
elif status is False:
    sys.exit(0)

if stack_dir:
    for root, _, files in os.walk(stack_dir):
        for fn in files:
            if fn.lower().startswith("dockerfile"):
                for line in open(os.path.join(root, fn), errors="ignore"):
                    m = re.match(r"^\s*FROM\s+(?:--platform=\S+\s+)?([^\s]+)", line, re.I)
                    if m:
                        base_img = m.group(1)
                        if base_img.lower() == "scratch" or "$" in base_img:
                            continue
                        if remote_matches_local(base_img) is False:
                            sys.exit(2)

sys.exit(1)
