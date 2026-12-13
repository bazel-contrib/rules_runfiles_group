#!/usr/bin/env python3
"""Extract packaged outputs and compare file content, links, and executable modes.

Pass the checkout and package containing the rgi_* targets. Build those targets
with --output_groups=+runfiles_groups first. Extractions remain in the given
output directory so the real program can then be run from app/run.
"""

import argparse
import gzip
import hashlib
import json
import os
from pathlib import Path
import tarfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("checkout", type=Path)
parser.add_argument("package")
parser.add_argument("output", type=Path)
args = parser.parse_args()
bin_dir = args.checkout.resolve() / "bazel-bin" / args.package
args.output.mkdir(parents=True, exist_ok=True)
summary = {}
baseline = None
# The excluded variant uses the ML or Maven bucket from the protected build
# as a base. Track files shared with other groups separately (notably Java).
excluded = json.loads((bin_dir / "rgi_excluded.runfiles_groups.json").read_text())["excluded"]
base_buckets = {op["bucket"] for op in excluded}
base_layers = []
base_members = set()
base_paths = set()
other_paths = set()
for variant in ["unlimited", "auto", "protected", "by_repo", "excluded"]:
    root = args.output / variant
    if root.exists():
        raise SystemExit(f"Refusing to overwrite an existing extraction: {root}")
    root.mkdir()
    report = json.loads((bin_dir / f"rgi_{variant}.runfiles_groups.json").read_text())
    # These fixtures put the executable in a group. Use the current report
    # because bazel-bin can retain trailing layers from an older, larger build.
    if not any(group["executable"] for group in report["groups"]):
        raise SystemExit(f"{variant}: expected an executable group")
    layers = [bin_dir / f"rgi_{variant}_{i}.tgz" for i in range(len(report["groups"]))]
    paths = {}
    duplicates = []
    empty_layers = []
    if variant == "excluded":
        # Restore the separately supplied dependency layers for the runtime
        # check. Shared runfiles also need a launcher link per omitted repo.
        for layer in base_layers:
            with gzip.open(layer) as stream:
                if not stream.read(1):
                    continue
            with tarfile.open(layer) as archive:
                archive.extractall(root, filter="data")
    for index, layer in enumerate(layers):
        group = report["groups"][index]
        is_base = variant == "protected" and group["bucket"] in base_buckets
        if is_base:
            base_layers.append(layer)
            base_members.update(m["name"] for m in group["members"])
        # The image tool represents an empty producer group as an empty gzip
        # payload. Go's tar reader accepts EOF here; Python requires a header.
        with gzip.open(layer, "rb") as stream:
            if not stream.read(1):
                empty_layers.append(layer.name)
                continue
        with tarfile.open(layer) as archive:
            for member in archive.getmembers():
                if not member.isdir():
                    if member.name in paths:
                        duplicates.append(member.name)
                    paths[member.name] = True
                    if variant == "protected":
                        (base_paths if is_base else other_paths).add(member.name)
            archive.extractall(root, filter="data")
    if variant == "excluded":
        removed = {m["name"] for op in report["excluded"] for m in op["members"]}
        retained = {m["name"] for g in report["groups"] for m in g["members"]}
        if not base_members or removed != base_members or removed & retained:
            raise SystemExit("Excluded membership differs from the protected dependency bucket")
        leaked = (base_paths - other_paths).intersection(paths)
        if leaked:
            raise SystemExit(f"Excluded files reappeared in package: {sorted(leaked)[:10]}")

        repos = {Path(path).parts[1] for path in base_paths if path.startswith(".shared_runfiles/")}
        for repo in repos:
            link = Path("app/run.runfiles") / repo
            if str(link) not in paths:
                (root / link).symlink_to(os.readlink(args.output / "protected" / link))
    contents = {}
    for directory, dirs, files in os.walk(root, followlinks=False):
        for name in dirs + files:
            path = Path(directory) / name
            key = str(path.relative_to(root))
            if path.is_symlink():
                contents[key] = ("symlink", os.readlink(path))
            elif path.is_file():
                contents[key] = ("file", path.stat().st_mode & 0o777, hashlib.file_digest(path.open("rb"), "sha256").hexdigest())
    if baseline is None:
        baseline = contents
    elif contents != baseline:
        differences = [name for name in sorted(set(contents) | set(baseline)) if contents.get(name) != baseline.get(name)]
        raise SystemExit(f"{variant}: content differs from unlimited at {differences[:30]}")
    summary[variant] = {
        "layers": len(layers), "files_and_links": len(contents),
        "excluded_members": sum(len(op["members"]) for op in report["excluded"]),
        "protected_groups": sum(g["protected_by"] is not None for g in report["groups"]),
        "matches": [{"operation": m["operation"], "count": len(m["groups"])} for m in report["matches"]],
        "duplicate_paths": duplicates, "empty_layers": empty_layers,
        "layer_sha256": [hashlib.file_digest(p.open("rb"), "sha256").hexdigest() for p in layers],
        "budgets": report["budgets"],
    }
(args.output / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
print(json.dumps({name: {key: value for key, value in data.items() if key not in ["layer_sha256", "duplicate_paths"]} for name, data in summary.items()}, indent=2))
