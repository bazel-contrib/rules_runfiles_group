# Real-project validation results

The candidate grouping rules were exercised with real producer dependency graphs,
using the reproducible overlays in [README.md](README.md). Application sources
were unchanged, apart from a temporary comment used for the cache-isolation check.

## Projects and configuration

- Google Grain, commit `999b27fd384502cbad3639ebd7fed3ba12248332`:
  `//grain/_src/python/dataset/transformations:batch_test`. The original baseline
  passed on Bazel 7.2.1. The candidate uses Bazel 9.3.3 and Python 3.11, with
  explicit Python rule loads and a protobuf compatibility upgrade.
- Closure Compiler, commit `46c5e2daf0a12eda7eadbcd51e5a8f33f16982a3`:
  `//:compiler_uberjar`. The original baseline built and ran on Bazel 8.6.0.
  The candidate uses Bazel 9.3.3, explicit Java/shell loads, and a compatibility
  patch for the old jar-jar rule. Node 22.14.0 is on the genrule action PATH.

Producer snapshots: rules_python `99.0.0-dev.20261022.1.a87d772` and rules_java
`99.0.0-dev.20261016.1.3a1aeaa`. The image integration is based on rules_img
`origin/main` commit `0e14df82`, with the local policy changes and its source-built
image tool. These are candidate-integration results, not a claim that upstream
projects work without the documented build-system overlays.

## Content and grouping

All four variants of each project have identical extracted file bytes, symlink
targets, and file modes. The automatic, protected, and repository variants use a
soft budget of eight; unlimited has no budget.

| Project | Policy | Layers | Files and links | Protected outputs |
| --- | --- | ---: | ---: | ---: |
| Google Grain | unlimited | 64 | 5911 | 0 |
| Google Grain | auto | 8 | 5911 | 0 |
| Google Grain | protected | 8 | 5911 | 3 |
| Google Grain | by_repo | 8 | 5911 | 3 |
| Closure Compiler | unlimited | 22 | 147 | 0 |
| Closure Compiler | auto | 8 | 147 | 0 |
| Closure Compiler | protected | 8 | 147 | 3 |
| Closure Compiler | by_repo | 7 | 147 | 2 |

Grain's protected ML bucket selects five distribution identities and produces two
layers. Its application bucket produces one protected layer. Closure Compiler's
protected policy groups Maven dependencies and application targets separately.

The Grain source-change check passed: both protected ML layer digests stayed
identical after appending a comment to `grain/_src/python/options.py`, while the
application layer changed. The check restored the source, and packaging was rebuilt.

## Runtime and regression checks

- All four extracted Grain packages passed all 80 batching tests.
- All four extracted Closure Compiler packages ran `--version`, compiled a small
  JavaScript program with advanced optimizations, and produced code that returned
  the expected value (`49`) when executed with Node.
- The grouping core passed 24 tests on Bazel 7.7.1, 8.5.0, 9.3.3, and rolling
  (`11.0.0-pre.20261206.2`). The full example suite passed 29 tests on Bazel 9.3.3.
- The rebased image integration passed eight focused tests covering protected
  budgets, content, symlinks, and layer stability. The demo built Python and Java
  policy variants for Linux amd64 and arm64.

## Separate limitations

- Producer duplicate paths remain visible: Grain includes wheel entrypoints such
  as `portserver.py`; Closure Compiler includes repeated Java dependency paths.
  Extracted contents agree across policies. Grouping does not fix producer
  ownership or duplicate-path defects.
- Bazel 8 candidate trials exposed a Python toolchain-alias failure and a Java
  autoload cycle. The candidate integration was validated on Bazel 9.3.3; these
  older-version language-rule limitations remain separate from selector semantics.
- Two empty Java groups produce empty gzip payloads in unlimited packaging. The
  comparison handles these consistently with the image tool's tar reader.
- This exercises representative targets and their production dependency graphs,
  not all upstream test suites or Grain's TensorFlow compatibility.

Raw reports, extraction summaries, runtime logs, and stability digests are retained
locally under `/home/maltep/.cache/rgi-validation/`. The scripts in this directory
reproduce the checks without committing large generated artifacts.

## Follow-up validation of data labels

Using the same project revisions and overlays on Bazel 9.3.3, we repeated
the checks with local producer checkouts. The Python checkout started at
`7c28465` and included the change to label plain data files. The Java checkout
started at `5f6c476` and added regression tests. To reproduce these runs, add
`--override_module=rules_python=/path/to/rules_python` to the Grain builds and
`--override_module=rules_java=/path/to/rules_java` to the Closure Compiler builds.

| Project | Unlimited | Automatic | Protected | By repo | Files and links |
| --- | ---: | ---: | ---: | ---: | ---: |
| Grain | 59 | 8 | 8 | 8 | 5,689 |
| Closure Compiler | 22 | 8 | 8 | 7 | 147 |

For each project, the four extracted trees agreed on file contents, modes,
and symlink targets. Grain's unlimited tree also matched an extraction built
with the unmodified Python revision. The file count differs from the earlier
snapshot above because the producer revision changed. All four Grain packages
passed the 80 batching tests. Each compiler package compiled a program that
printed `49`. The Java duplicate paths remain visible in the reports.

The two greeter demos exercise direct data selection. In both protected images
the translations bucket contains the label `//resources:greetings.json`.
The label `//resources:settings.json` remains eligible for automatic merging.
Changing each JSON file independently changed only its own layer digest in
both images. Restoring the inputs restored the original digests.

## Excluding dependencies supplied by a base image

The exclusion policy removed five ML groups from Grain and nine Maven groups
from Closure Compiler. Neither package retained any of the removed identities
or paths owned exclusively by those groups. Paths shared with retained groups
can still appear in the package.

For each project, the test used the protected dependency layers as a simulated
base image and supplied the launcher links for repositories missing from the
application layers. Overlaying the eight application layers reproduced the
unlimited package's file contents, modes, and symlink targets. The combined
trees contained 5,689 files and links for Grain and 147 for Closure Compiler.
Grain passed all 80 batching tests, and the compiled JavaScript printed `49`.
