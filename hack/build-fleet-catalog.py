#!/usr/bin/env python3
"""Build and validate the unified multi-arch File-Based Catalog (FBC) for
etcd-multicluster-operator, packaging BOTH etcd-multicluster-control-operator
and etcd-multicluster-member-operator under one CatalogSource.

Usage:
  # Discover the previous channel head CSV for one package from an existing catalog image:
  python3 hack/build-fleet-catalog.py \
    --prev-csv \
    --package etcd-multicluster-control-operator \
    --version 0.2.0 \
    --previous-catalog ghcr.io/openshift/etcd-multicluster-operator-catalog:latest \
    --container-tool podman

  # Build/update the unified FBC catalog directory + Containerfile and validate with opm:
  python3 hack/build-fleet-catalog.py \
    --version 0.1.0 \
    --control-bundle-ref ghcr.io/openshift/etcd-multicluster-control-operator-bundle@sha256:... \
    --member-bundle-ref ghcr.io/openshift/etcd-multicluster-member-operator-bundle@sha256:... \
    --out-dir dist/catalog \
    [--previous-catalog ghcr.io/openshift/etcd-multicluster-operator-catalog:latest] \
    [--opm /path/to/opm] \
    [--container-tool podman]

  # Local offline validation mode (passes local bundle directories directly to opm render):
  python3 hack/build-fleet-catalog.py \
    --version 0.1.0 \
    --control-bundle-ref control-operator/dist/bundle \
    --member-bundle-ref member-operator/dist/bundle \
    --allow-local-bundles \
    --out-dir dist/catalog \
    --opm /path/to/opm
"""
import argparse
import json
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
REPO_URL = "https://github.com/openshift/etcd-multicluster-operator"
CATALOG_NAME = "etcd-multicluster-operator-catalog"
CHANNEL = "alpha"
OPM_IMAGE = "quay.io/operator-framework/opm@sha256:b32d3891616662620da08d7f0ec42c2e69fa2de43427dc975d35b12f7a969a0f"

PACKAGES = {
    "etcd-multicluster-control-operator": {
        "icon": ROOT / "control-operator" / "config" / "assets" / "etcd-multicluster-control-operator-icon.png",
        "description": ROOT / "control-operator" / "README.md",
    },
    "etcd-multicluster-member-operator": {
        "icon": ROOT / "member-operator" / "config" / "assets" / "etcd-multicluster-member-operator-icon.png",
        "description": ROOT / "member-operator" / "README.md",
    },
}


def yq_json_docs(text: str):
    out = subprocess.check_output(["yq", "-o=json", "."], input=text, text=True)
    dec = json.JSONDecoder()
    docs = []
    idx = 0
    n = len(out)
    while idx < n:
        while idx < n and out[idx].isspace():
            idx += 1
        if idx >= n:
            break
        obj, end = dec.raw_decode(out, idx)
        docs.append(obj)
        idx = end
    return docs


def extract_previous_configs(catalog_ref: str, dest: pathlib.Path, tool: str) -> bool:
    if not catalog_ref:
        return False
    pull = subprocess.run([tool, "pull", catalog_ref], capture_output=True, text=True)
    if pull.returncode != 0:
        return False
    cid = subprocess.check_output([tool, "create", catalog_ref], text=True).strip()
    try:
        dest.mkdir(parents=True, exist_ok=True)
        subprocess.check_call([tool, "cp", f"{cid}:/configs/.", str(dest)])
    finally:
        subprocess.run([tool, "rm", cid], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return dest.exists()


def find_previous_csv(index_path: pathlib.Path, pkg: str, target_version: str) -> str:
    if not index_path.exists():
        return ""
    docs = yq_json_docs(index_path.read_text())
    target_csv = f"{pkg}.v{target_version}"
    for doc in docs:
        if doc.get("schema") == "olm.channel" and doc.get("name") == CHANNEL:
            entries = doc.get("entries") or []
            for entry in entries:
                if entry.get("name") == target_csv:
                    return entry.get("replaces", "")
            replaced = {e.get("replaces") for e in entries if e.get("replaces")}
            heads = [e["name"] for e in entries if e.get("name") and e["name"] not in replaced]
            if heads:
                return heads[-1]
            if entries:
                return entries[-1].get("name", "")
    return ""


def upsert_package_catalog(
    index_path: pathlib.Path, pkg: str, version: str, rendered_bundle_yaml: str, replaces: str
):
    docs = yq_json_docs(index_path.read_text())
    csv_name = f"{pkg}.v{version}"
    bundle_docs = yq_json_docs(rendered_bundle_yaml)
    if not bundle_docs:
        sys.exit(f"opm render produced no documents for {pkg}")

    filtered = [
        d for d in docs
        if not (d.get("schema") == "olm.bundle" and d.get("name") == csv_name)
    ]

    channel_doc = None
    for d in filtered:
        if d.get("schema") == "olm.channel" and d.get("name") == CHANNEL:
            channel_doc = d
            break

    entry = {"name": csv_name}
    if replaces:
        entry["replaces"] = replaces

    if channel_doc is None:
        channel_doc = {
            "schema": "olm.channel",
            "package": pkg,
            "name": CHANNEL,
            "entries": [entry],
        }
        filtered.append(channel_doc)
    else:
        entries = [e for e in (channel_doc.get("entries") or []) if e.get("name") != csv_name]
        entries.append(entry)
        channel_doc["entries"] = entries

    filtered.extend(bundle_docs)

    yaml_parts = []
    for d in filtered:
        part = subprocess.check_output(["yq", "-P", "-o=yaml", "."], input=json.dumps(d), text=True).strip()
        yaml_parts.append(part)
    index_path.write_text("---\n" + "\n---\n".join(yaml_parts) + "\n")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--version", required=True)
    p.add_argument("--control-version", default="", help="Override version for control-operator (defaults to --version)")
    p.add_argument("--member-version", default="", help="Override version for member-operator (defaults to --version)")
    p.add_argument("--control-bundle-ref", default="")
    p.add_argument("--member-bundle-ref", default="")
    p.add_argument("--out-dir", default=str(ROOT / "dist" / "catalog"))
    p.add_argument("--previous-catalog", default="")
    p.add_argument("--opm", default="opm")
    p.add_argument("--container-tool", default="podman")
    p.add_argument("--allow-local-bundles", action="store_true", help="Allow local bundle directories for offline validation")
    p.add_argument("--prev-csv", action="store_true", help="Print previous channel head CSV for --package and exit")
    p.add_argument("--package", choices=sorted(PACKAGES.keys()), default="etcd-multicluster-control-operator")
    args = p.parse_args()

    semver_re = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?")
    catalog_version = args.version.lstrip("v")
    ctrl_version = (args.control_version or catalog_version).lstrip("v")
    mem_version = (args.member_version or catalog_version).lstrip("v")
    for v in (catalog_version, ctrl_version, mem_version):
        if not semver_re.fullmatch(v):
            sys.exit(f"invalid semver version: {v}")

    if args.prev_csv:
        with tempfile.TemporaryDirectory() as td:
            cfg_dir = pathlib.Path(td) / "configs"
            if extract_previous_configs(args.previous_catalog, cfg_dir, args.container_tool):
                print(find_previous_csv(cfg_dir / args.package / "index.yaml", args.package, catalog_version))
            else:
                print("")
        return

    bundle_inputs = {
        "etcd-multicluster-control-operator": (ctrl_version, args.control_bundle_ref),
        "etcd-multicluster-member-operator": (mem_version, args.member_bundle_ref),
    }
    for pkg, (_, ref) in bundle_inputs.items():
        if not ref:
            sys.exit(f"missing bundle reference for {pkg}")
        if not args.allow_local_bundles and "@sha256:" not in ref:
            sys.exit(f"bundle ref for {pkg} must be digest-pinned: {ref}")

    out = pathlib.Path(args.out_dir)
    if out.exists():
        shutil.rmtree(out)
    configs_dir = out / "configs"
    configs_dir.mkdir(parents=True)

    extract_previous_configs(args.previous_catalog, configs_dir, args.container_tool)

    summary = []
    for pkg, meta in PACKAGES.items():
        ver, ref = bundle_inputs[pkg]
        pkg_dir = configs_dir / pkg
        pkg_dir.mkdir(parents=True, exist_ok=True)
        index_path = pkg_dir / "index.yaml"

        replaces = ""
        if index_path.exists():
            replaces = find_previous_csv(index_path, pkg, ver)
        else:
            for req in (meta["icon"], meta["description"]):
                if not req.exists():
                    sys.exit(f"missing required package asset for {pkg}: {req}")
            init_yaml = subprocess.check_output(
                [
                    args.opm, "init", pkg,
                    f"--default-channel={CHANNEL}",
                    f"--description={meta['description']}",
                    f"--icon={meta['icon']}",
                    "-o", "yaml",
                ],
                text=True,
            )
            index_path.write_text(init_yaml)

        rendered = subprocess.check_output([args.opm, "render", ref, "-o", "yaml"], text=True)
        upsert_package_catalog(index_path, pkg, ver, rendered, replaces)
        summary.append(f"{pkg}.v{ver} (replaces={replaces or 'none'})")

    subprocess.check_call([args.opm, "validate", str(configs_dir)])

    containerfile = f"""FROM {OPM_IMAGE}
ENTRYPOINT ["/bin/opm"]
CMD ["serve", "/configs", "--cache-dir=/tmp/cache"]
ADD configs /configs
RUN ["/bin/opm", "serve", "/configs", "--cache-dir=/tmp/cache", "--cache-only"]
LABEL operators.operatorframework.io.index.configs.v1=/configs \\
      org.opencontainers.image.source="{REPO_URL}" \\
      org.opencontainers.image.title="{CATALOG_NAME}" \\
      org.opencontainers.image.version="v{catalog_version}" \\
      org.opencontainers.image.description="Unified multi-arch File-Based Catalog (FBC) for etcd-multicluster control and member operators"
"""
    (out / "Containerfile").write_text(containerfile)
    print(f"Generated validated unified FBC catalog v{catalog_version} at {out}: {', '.join(summary)}")


if __name__ == "__main__":
    main()
