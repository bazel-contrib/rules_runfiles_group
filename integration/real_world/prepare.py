#!/usr/bin/env python3
"""Add policy validation targets to disposable upstream project checkouts."""

import argparse
from pathlib import Path
import re
import shutil
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("project", choices=["grain", "closure-compiler"])
parser.add_argument("checkout", type=Path)
parser.add_argument("--rules-img", type=Path, required=True)
parser.add_argument("--img-tool", type=Path, required=True)
args = parser.parse_args()
root = args.checkout.resolve()
rgi = Path(__file__).resolve().parents[2]
module = root / "MODULE.bazel"
source = module.read_text()
if "# RGI validation overlay" in source:
    raise SystemExit("This checkout already has the validation overlay")

language = "rules_python" if args.project == "grain" else "rules_java"
version = "99.0.0-dev.20261022.1.a87d772" if args.project == "grain" else "99.0.0-dev.20261016.1.3a1aeaa"
source = re.sub(r'(bazel_dep\(name = "' + language + r'", version = ")[^"]+', lambda m: m[1] + version, source)
if args.project == "grain":
    # Validation-only upgrade: protobuf 28.3 uses removed native ProtoInfo in Bazel 8.
    source = source.replace('version = "28.3"', 'version = "36.2"')
if args.project == "closure-compiler":
    source += '\nbazel_dep(name = "rules_shell", version = "0.6.1")\nbazel_dep(name = "platforms", version = "1.0.0")\n'
    build = root / "BUILD.bazel"
    build.write_text('load("@rules_shell//shell:sh_test.bzl", "sh_test")\nload("@rules_java//java:defs.bzl", "java_binary", "java_library")\n' + build.read_text())
    source += '''
single_version_override(
    module_name = "bazel_jar_jar",
    version = "0.1.5",
    patches = ["//rgi_validation:jar_jar_bazel9.patch"],
    patch_strip = 1,
)
'''

source += '''
# RGI validation overlay
bazel_dep(name = "rules_runfiles_group", version = "0.1.0")
bazel_dep(name = "rules_img", version = "0.3.27")
register_toolchains("//rgi_validation:toolchain")
'''
module.write_text(source)

# Grain's Bazel 7 BUILD files use native Python rules. Load the candidate
# rules_python implementations explicitly so their describers are exercised.
if args.project == "grain":
    tracked = subprocess.check_output(["git", "ls-files"], cwd=root, text=True).splitlines()
    for filename in tracked:
        path = root / filename
        if path.name not in ["BUILD", "BUILD.bazel"]:
            continue
        content = path.read_text()
        symbols = sorted(set(re.findall(r"\b(py_binary|py_library|py_test)\(", content)))
        loads = [f'load("@rules_python//python:{symbol}.bzl", "{symbol}")' for symbol in symbols if f'"{symbol}"' not in content]
        if loads:
            path.write_text("\n".join(loads) + "\n" + content)

    proto = root / "grain/proto/BUILD"
    proto.write_text('''load("@com_google_protobuf//bazel:proto_library.bzl", "proto_library")
load("@com_google_protobuf//bazel:py_proto_library.bzl", "py_proto_library")
package(default_visibility = ["//grain:__subpackages__"])
proto_library(name = "execution_summary_proto", srcs = ["execution_summary.proto"])
py_proto_library(name = "execution_summary_py_pb2", deps = [":execution_summary_proto"])
''')

support = root / "rgi_validation"
support.mkdir(exist_ok=True)
if args.img_tool.resolve() != (support / "img").resolve():
    if (support / "img").exists():
        (support / "img").unlink()
    shutil.copy2(args.img_tool, support / "img")
(support / "BUILD.bazel").write_text('''load("@rules_img//img:image_toolchain.bzl", "TOOLCHAIN_TYPE", "image_toolchain")
package(default_visibility = ["//visibility:public"])
exports_files(["img"])
image_toolchain(name = "tool", tool_exe = ":img", exec_os = "linux")
toolchain(
    name = "toolchain",
    toolchain = ":tool",
    toolchain_type = TOOLCHAIN_TYPE,
    exec_compatible_with = ["@platforms//os:linux", "@platforms//cpu:x86_64"],
)
''')
if args.project == "closure-compiler":
    (support / "jar_jar_bazel9.patch").write_text('''--- a/internal/jar_jar.bzl
+++ b/internal/jar_jar.bzl
@@ -1,1 +1,3 @@
+load("@rules_java//java/common:java_info.bzl", "JavaInfo")
+load("@rules_java//java/common:java_common.bzl", "java_common")
 load("@bazel_tools//tools/jdk:toolchain_utils.bzl", "find_java_toolchain")
''')
if args.project == "grain":
    package = "grain/_src/python/dataset/transformations"
    build = root / package / "BUILD"
    binary = ":batch_test"
    buckets = '''grouping.bucket(
            name = "ml",
            matches = [
                'named("rules_python#pypi/jax")',
                'named("rules_python#pypi/jaxlib")',
                'named("rules_python#pypi/numpy")',
                'named("rules_python#pypi/scipy")',
                'named("rules_python#pypi/ml_dtypes")',
            ],
            max_groups = 2,
            require_match = True,
        ),
        grouping.bucket(name = "application", matches = ["//grain:__subpackages__"], require_match = True),'''
    repository = "@abseil-py//... union //grain/..."
else:
    package = ""
    build = root / "BUILD.bazel"
    binary = ":compiler_uberjar"
    buckets = '''grouping.bucket(name = "maven", matches = ["@maven//..."], max_groups = 2, require_match = True),
        grouping.bucket(name = "application", matches = ["//:__pkg__"], require_match = True),'''
    repository = "@maven//... union //..."

with build.open("a") as output:
    output.write('''
# RGI validation overlay
load("@rules_img//img:layer.bzl", "layer_from_binary")
load("@rules_runfiles_group//runfiles_group:policy.bzl", "grouping", "runfiles_group_policy")
''')
    output.write(f'runfiles_group_policy(name = "rgi_policy", buckets = [{buckets}])\n')
    output.write(f'runfiles_group_policy(name = "rgi_repos", buckets = [grouping.by_repo(["{repository}"])])\n')
    for name, policy, budget in [
        ("unlimited", "@rules_runfiles_group//runfiles_group:auto", 0),
        ("auto", "@rules_runfiles_group//runfiles_group:auto", 8),
        ("protected", ":rgi_policy", 8),
        ("by_repo", ":rgi_repos", 8),
    ]:
        output.write(f'''layer_from_binary(
    name = "rgi_{name}",
    testonly = True,
    binary = "{binary}",
    path = "/app/run",
    use_runfiles_groups = True,
    runfiles_group_policy = "{policy}",
    layer_budget = {budget},
)
''')

(support / "validation.bazelrc").write_text(f'''common --registry=https://bazel-contrib.github.io/rules_runfiles_group
common --registry=https://bcr.bazel.build
common --override_module=rules_runfiles_group={rgi}
common --override_module=rules_img={args.rules_img.resolve()}
common --incompatible_autoload_externally=+@rules_cc,+@rules_shell
common --incompatible_default_to_explicit_init_py
build --jobs=4
''')
print("Targets:", " ".join(f"//{package}:rgi_{suffix}" for suffix in ["unlimited", "auto", "protected", "by_repo"]))
