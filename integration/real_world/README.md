# Real-project validation

See [recorded results](RESULTS.md) for the tested revisions, layer counts, and
known compatibility limitations.

These scripts add validation targets to **disposable checkouts**. They do not
change the projects' application source. `prepare.py` updates the language rule
dependency, adds the local grouping and image rules,
and declares five packagings of the same executable with unlimited, automatic,
protected, repository and excluded-bucket policies.

Projects selected:

- [Google Grain](https://github.com/google/grain), revision
  `999b27fd384502cbad3639ebd7fed3ba12248332`:
  `//grain/_src/python/dataset/transformations:batch_test`. This exercises the
  batching/data-loader stack, JAX, NumPy, SciPy, protobuf, and a native pybind
  extension. Use its CI Bazel version, 7.2.1, and Python 3.11. Its pinned protobuf
  28.3 does not load under Bazel 8.6.0's autoload defaults.
- [Closure Compiler](https://github.com/google/closure-compiler), revision
  `46c5e2daf0a12eda7eadbcd51e5a8f33f16982a3`: `//:compiler_uberjar`.
  Use its `.bazelversion` (8.6.0). Its generation actions require `node` on the
  action PATH; validation uses Node 22.14.0, downloaded from nodejs.org and
  checked against the release's SHA-256 manifest.

First build/run the original targets to establish a baseline. The candidate producer snapshots are validated on **Bazel 9.3.3**. Grain's
validation overlay upgrades protobuf to 36.2 and migrates its one Python proto
rule to the current API. This is necessary for newer Bazel; it does not validate
Grain's TensorFlow compatibility. Closure Compiler also receives explicit Java
and shell rule loads, and its old jar-jar rule gets explicit Java provider loads.
C++/shell autoloading remains enabled for older transitive build macros.
Bazel 8 trials exposed a Python toolchain-alias
failure and a Java autoload cycle, tracked separately from grouping policies.

Then run:

```sh
python3 integration/real_world/prepare.py grain /path/to/grain \
  --rules-img /path/to/rules_img --img-tool /path/to/built/img
python3 integration/real_world/prepare.py closure-compiler /path/to/closure-compiler \
  --rules-img /path/to/rules_img --img-tool /path/to/built/img
```

The image tool must come from the same rules_img checkout. Reusing its already
built executable avoids adding the image tool's own Go/protobuf development
module graph to these projects. The generated `rgi_validation/validation.bazelrc`
contains the registry and local override flags; pass it with Bazel's startup
option `--bazelrc=rgi_validation/validation.bazelrc` in addition to the project's
own `.bazelrc`.

Grain's Bazel 7 BUILD files use native Python rules. The overlay adds explicit
rules_python loads so the candidate producer implementation is actually used.
The application and test source remain unchanged. Protected ML selectors use
stable distribution names. Repository selectors use the project's own mapping.

The registry snapshots predate the split into `describe.bzl` and `packager.bzl`.
Use the local producer branches with this checkout. Add the corresponding
option to each build, including the stability check below.

| Project | Bazel option |
| --- | --- |
| Grain | `--override_module=rules_python=/path/to/rules_python` |
| Closure Compiler | `--override_module=rules_java=/path/to/rules_java` |

Build each `rgi_unlimited`, `rgi_auto`, `rgi_protected`, `rgi_by_repo` and `rgi_excluded` target
printed by `prepare.py`, adding `--output_groups=+runfiles_groups`. For Grain,
also set `--@rules_python//python/config_settings:python_version=3.11` and
`--@com_google_protobuf//bazel/toolchains:prefer_prebuilt_protoc=true`. Set
`USE_BAZEL_VERSION=9.3.3` for candidate builds. For Closure Compiler, pass
`--action_env=PATH=/path/to/node/bin:/usr/local/bin:/usr/bin:/bin`; changing only
the client shell PATH does not set the genrule action environment.

```sh
python3 integration/real_world/compare.py /path/to/grain \
  grain/_src/python/dataset/transformations /path/to/new/grain-extractions
python3 integration/real_world/compare.py /path/to/closure-compiler \
  '' /path/to/new/compiler-extractions
```

The excluded variant omits Grain's ML bucket or Closure Compiler's Maven bucket.
The comparison checks the removed identities and verifies that files owned only
by the omitted bucket are absent. It restores those dependency layers and their
shared runfiles links from the protected build to simulate a base image before
comparing and running the combined package.

Comparison extracts all layers in order and checks that every policy preserves
file contents, symlinks, and file modes relative to unlimited packaging. It
records selector matches, budgets, duplicate paths, and layer digests in
`summary.json`. Each extraction contains `app/run`; run the actual batching test
or compiler from that extraction as the runtime check. This checks representative
production dependency graphs, not the entirety of either upstream test suite.

To check cache isolation, run the following command. Additional Bazel build options
after the result path apply to both builds.

```sh
python3 integration/real_world/grain_stability.py /path/to/grain /path/to/stability.json \
  --override_module=rules_python=/path/to/rules_python
```

The script builds a baseline, appends a comment to `grain/_src/python/options.py`,
then rebuilds with the same options. It checks that both ML layer digests stay
identical and the application layer changes. It restores the source in a
`finally` block. Rebuild the target afterward to restore the output artifacts.
