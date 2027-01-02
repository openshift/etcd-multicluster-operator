#!/usr/bin/env python3
"""Generate structured GitHub Release notes for etcd-multicluster-operator.

Usage:
  python3 hack/generate-release-notes.py \
    --tag v0.1.0 \
    [--control-manager-ref ghcr.io/...] \
    [--control-bundle-ref ghcr.io/...] \
    [--member-manager-ref ghcr.io/...] \
    [--member-bundle-ref ghcr.io/...] \
    [--catalog-ref ghcr.io/...] \
    --out dist/release-notes.md
"""
import argparse
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent


def run_git(*args: str, check: bool = True) -> str:
    p = subprocess.run(["git", "-C", str(ROOT), *args], text=True, capture_output=True)
    if check and p.returncode != 0:
        sys.exit(f"git {' '.join(args)} failed: {p.stderr.strip()}")
    return p.stdout.strip()


def find_previous_tag(current_tag: str) -> str:
    tags = [t for t in run_git("tag", "--sort=-v:refname", check=False).splitlines() if t.startswith("v")]
    for t in tags:
        if t != current_tag:
            return t
    return ""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tag", required=True)
    ap.add_argument("--prev-tag", default="")
    ap.add_argument("--repo", default="openshift/etcd-multicluster-operator")
    ap.add_argument("--control-manager-ref", default="")
    ap.add_argument("--control-bundle-ref", default="")
    ap.add_argument("--member-manager-ref", default="")
    ap.add_argument("--member-bundle-ref", default="")
    ap.add_argument("--catalog-ref", default="")
    ap.add_argument("--out", required=True)
    args = ap.parse_args()

    tag = args.tag if args.tag.startswith("v") else f"v{args.tag}"
    prev_tag = args.prev_tag or find_previous_tag(tag)

    if prev_tag:
        raw_log = run_git("log", f"{prev_tag}..HEAD", "--no-merges", "--format=- %s (`%h`)", check=False)
    else:
        raw_log = run_git("log", "-n", "25", "--no-merges", "--format=- %s (`%h`)", check=False)
    commits = [line for line in raw_log.splitlines() if line]

    lines = [f"## etcd-multicluster-operator {tag}", ""]

    refs = [
        ("Control Manager (`amd64`/`arm64`, FIPS 140-3)", args.control_manager_ref),
        ("Control OLM Bundle (`registry+v1`)", args.control_bundle_ref),
        ("Member Manager (`amd64`/`arm64`, FIPS 140-3)", args.member_manager_ref),
        ("Member OLM Bundle (`registry+v1`)", args.member_bundle_ref),
        ("Unified File-Based Catalog (`amd64`/`arm64`)", args.catalog_ref),
    ]
    if any(r for _, r in refs):
        lines.append("### Digest-Pinned GHCR Images")
        for label, ref in refs:
            if ref:
                lines.append(f"- **{label}:** `{ref}`")
        lines.append("")

    lines.append("### Changes")
    if prev_tag:
        lines.append(f"_Changes since `{prev_tag}`:_")
    lines.extend(commits or ["- Initial packaged release."])
    lines.append("")

    lines.append("### Install on ROSA HCP (OLM)")
    lines.append("```bash")
    lines.append("# Data-plane cluster:")
    lines.append(f"oc apply -f https://github.com/{args.repo}/releases/download/{tag}/rosa-member-olm-install.yaml")
    lines.append("")
    lines.append("# Management cluster (edit STS/NLB env vars before applying):")
    lines.append(f"curl -LO https://github.com/{args.repo}/releases/download/{tag}/rosa-control-olm-install.yaml")
    lines.append("oc apply -f rosa-control-olm-install.yaml")
    lines.append("```")
    lines.append("")

    out_path = pathlib.Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text("\n".join(lines))
    print(f"Wrote release notes for {tag} to {out_path}")


if __name__ == "__main__":
    main()
