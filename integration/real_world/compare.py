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
for variant in ["unlimited", "auto", "protected", "by_repo"]:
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
    for layer in layers:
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
            archive.extractall(root, filter="data")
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
        "protected_groups": sum(g["protected_by"] is not None for g in report["groups"]),
        "matches": [{"operation": m["operation"], "count": len(m["groups"])} for m in report["matches"]],
        "duplicate_paths": duplicates, "empty_layers": empty_layers,
        "layer_sha256": [hashlib.file_digest(p.open("rb"), "sha256").hexdigest() for p in layers],
        "budgets": report["budgets"],
    }
(args.output / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
print(json.dumps({name: {key: value for key, value in data.items() if key not in ["layer_sha256", "duplicate_paths"]} for name, data in summary.items()}, indent=2))
