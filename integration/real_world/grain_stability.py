#!/usr/bin/env python3
"""Check that a first-party change preserves Grain's protected ML layer digests."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("checkout", type=Path)
parser.add_argument("result", type=Path)
parser.add_argument("bazel_args", nargs=argparse.REMAINDER, help="Additional Bazel build options for both snapshots")
args = parser.parse_args()
root = args.checkout.resolve()
package = "grain/_src/python/dataset/transformations"
bin_dir = root / "bazel-bin" / package

def snapshot(bucket):
    report = json.loads((bin_dir / "rgi_protected.runfiles_groups.json").read_text())
    return {
        group["identity"]["name"]: hashlib.file_digest((bin_dir / f"rgi_protected_{index}.tgz").open("rb"), "sha256").hexdigest()
        for index, group in enumerate(report["groups"])
        if (group["protected_by"] or "").endswith(f"rgi_policy_{bucket})")
    }

def build():
    subprocess.run([
        "bazel", "--bazelrc=rgi_validation/validation.bazelrc", "build",
        f"//{package}:rgi_protected",
        "--@rules_python//python/config_settings:python_version=3.11",
        "--@com_google_protobuf//bazel/toolchains:prefer_prebuilt_protoc=true",
        "--output_groups=+runfiles_groups",
        *args.bazel_args,
    ], cwd=root, env=dict(os.environ, USE_BAZEL_VERSION="9.3.3"), check=True)

build()
before_ml = snapshot("ml")
before_app = snapshot("application")
if len(before_ml) != 2 or not before_app:
    raise SystemExit("Expected two protected ML layers and an application layer in the baseline report")
source = root / "grain/_src/python/options.py"
original = source.read_bytes()
try:
    source.write_bytes(original + b"\n# Runfiles policy stability probe.\n")
    build()
    after_ml = snapshot("ml")
    after_app = snapshot("application")
    if after_ml != before_ml:
        raise SystemExit("Protected ML layer digests changed")
    if after_app == before_app:
        raise SystemExit("The application change did not reach its layer")
    args.result.write_text(json.dumps({
        "ml_before": before_ml, "ml_after": after_ml,
        "application_before": before_app, "application_after": after_app,
    }, indent=2) + "\n")
    print("Both protected ML layer digests stayed identical; the application layer changed.")
finally:
    source.write_bytes(original)
