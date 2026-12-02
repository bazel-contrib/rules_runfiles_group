# Grouping policies

Runfiles producers describe fine-grained groups. A packaging policy selects existing
groups, then overrides metadata, excludes content, or groups them into protected buckets.
Unselected groups retain weight-aware merging to the packager's group-count budget.
Weights are estimates, not byte-size limits.

## Selection

```starlark
load("@rules_runfiles_group//runfiles_group:policy.bzl", "grouping", "runfiles_group_policy")

runfiles_group_policy(
    name = "service",
    overrides = [grouping.override(["//assets/..."], weight = 100)],
    buckets = [
        grouping.bucket(
            name = "vendor",
            matches = ["@vendor//..."],
            max_groups = 2,
        ),
        grouping.bucket(
            name = "application",
            matches = ["//app/... except //app/generated/..."],
        ),
    ],
)
```

| Selector | Matches |
| --- | --- |
| `//foo:lib`, `:lib`, `//foo` | Exact label (`//foo` means `//foo:foo`) |
| `//foo:*`, `//foo:__pkg__` | Labels in exactly `foo` |
| `//foo/...`, `//foo:__subpackages__` | Labels in `foo` and descendant packages |
| `@vendor//...` | Labels in that repository |
| `named("rules_python#pypi/nvidia_*")` | Named string groups, with anchored `*` matching |
| `a union b`, `a intersect b`, `a except b` | Set union, intersection, difference |
| `(expression)` | Explicit precedence |

Every helper takes `matches`, a list of selector strings. Entries are automatically
unioned, like a visibility list; an empty list selects nothing. Each entry is an
independent expression, so an `except` in one entry cannot subtract from another.

Set operators have equal precedence and associate left to right, as in Bazel query.
Quote operands containing whitespace or parentheses. `named()` requires a quoted string;
inside a quoted operand, only the matching quote and backslash need escaping.

These expressions filter the groups already collected for the binary. They do not run
`bazel query`, load packages, enumerate a repository, follow aliases, or create dependency
edges. Both rule- and file-labelled groups match package patterns. Rule-only `:all`,
`:all-targets`, filesystem-relative paths, and graph functions such as `deps()` are rejected.
Named strings never match label patterns, even when they look like labels.

**Resolution belongs to the declaring BUILD file.** `//foo` is in its repository;
`@bar` uses its repository mapping. Package-relative `:x`, `:__pkg__`, and
`:__subpackages__` refer to that BUILD package. Compilation happens in the policy macro,
using `native.package_relative_label`, not `Label` in this ruleset's `.bzl` context.
A policy reused from another repository retains its original meaning. Targets used only
in selectors need not exist. The external `example/policy_context` fixture tests this
with a repository alias visible only to the declaring module.

## Operations

- `grouping.override(matches, **metadata)` changes weight, rank, kind, affinity
  (`merge_affinity`), or `do_not_merge`. Omitted fields stay unchanged; explicit `None`
  clears a weight. Later overrides win. Names cannot be overridden.
- `grouping.bucket(name=..., matches=[...], max_groups=1)` combines selected groups toward
  an upper count target. Outputs are named groups, protected from global merging.
- `grouping.keep(matches)` protects each selected group individually.
- `grouping.by_repo(matches, preserve_affinity=True)` protects one bucket per repository,
  rank, and affinity. Set `preserve_affinity=False` to combine affinities. Named groups
  are left alone. Explicit buckets and keeps take priority.
- `grouping.exclude(matches)` removes selected groups. Excluding the executable group is
  an error. Use `operations=[...]` for exclusions or a mixture of operations.

All helpers accept `require_match=True`; by default an empty match is allowed so that
one policy can serve many binaries. A policy's selectors all see its incoming identities.
Metadata overrides run first, then exclusions, then grouping. Bucket/keep overlaps fail
with both operation descriptions; overlapping repository operations also fail. Bucket
names must be unique within a policy.

Rank and `do_not_merge` constraints remain unless explicitly overridden. A bucket can
therefore exceed its requested count. Its output groups remain protected even when a
later `limit()` cannot meet the total budget. Affinity alone is a preference and cannot
provide this isolation. Merges preserve content handles and disjoint-piece tracking;
policies cannot split a producer's already combined group.

## Configuration and reports

Supporting packagers accept `runfiles_group_policy = "//packaging:service"`, including
`select()`. Without it they follow:

```text
--@rules_runfiles_group//runfiles_group:default_policy=//packaging:service
```

The flag is a label flag and can be set by a transition. Explicitly selecting
`@rules_runfiles_group//runfiles_group:auto` bypasses the workspace default.
Binary `aspect_hints` policies run first, in order; the selected packaging policy runs
last. The workspace policy is a default, not an additional policy applied underneath an
explicit selection. Each successive policy sees the prior policy's output identities.

In `rules_img`, enable `use_runfiles_groups=True`; `layer_budget=0` means no global
limit. A positive budget remains a soft target and never silently discards protection.
`image_from_binary` forwards the policy to its generated `<name>.layer` target.

```sh
bazel build //images:service.layer --output_groups=runfiles_groups
```

The JSON report records typed group identities, original members, weights, executable
ownership, matched instructions, protection reasons, and requested/actual counts with
rank and `do_not_merge` constraints. It contains group metadata, not expanded file lists.

## Python and Java

For Python, select the documented normalized distribution group name, not an extracted
wheel's generated repository name or its import-package directory:

```starlark
runfiles_group_policy(
    name = "ml",
    buckets = [grouping.bucket(
        name = "ml",
        matches = [
            'named("rules_python#pypi/torch")',
            'named("rules_python#pypi/tensorflow")',
            'named("rules_python#pypi/jax")',
            'named("rules_python#pypi/nvidia_*")',
        ],
        max_groups = 2,
    )],
)
```

Small, frequently updated dependencies outside this bucket cannot be merged into it.
For Java's label-named groups, use target/package/repository selectors such as
`@maven//...`. No new Python/Java producer configuration is required.

## Packager and extension API

Add `packager.POLICY_ATTRS` to the consuming rule and pass
`policy=packager.policy_from_ctx(ctx)` to `packager.finalize`. Continue passing the
binary's hints explicitly. Emit `packager.policy_report(resolved)` as JSON in an output
group. `finalize` and subsequent `limit` calls retain root-only protection and membership;
producer entries and aspect partials do not carry that extra metadata.

Custom rules can return `RunfilesGroupPolicyInfo(operations=..., owner=ctx.label,
callback=..., data=...)`. `grouping.compile(operation)` compiles an instruction in a
BUILD macro for storage in the custom rule's attributes. The optional module-level
`callback(resolved, data)` returns additional compiled operations. Pass explicit data;
do not capture analysis contexts in closures. Callbacks return instructions, not modified
packager handles. `grouping.compile` also accepts a context-aware `resolve_label` function
for integrations that compile outside a BUILD macro.

## Migration and reviewer concerns

The transform-only provider and the no-op `enabled` flag are removed. Replace interpreter
transforms with `grouping.exclude(['named("ruleset#interpreter")'])` and other metadata
transforms with `override`. Policies are valid in existing `aspect_hints` locations.
The old ignored `check_disabled` analysis-test argument is also removed.

The [Python review](https://github.com/bazel-contrib/rules_python/pull/4254) requests
central, reusable configuration and actual bucketing, not just affinity or per-wheel
`do_not_merge`. The attribute, flag, examples, and protected buckets address these.
Readable function contracts and analysis tests accompany the API. Unrelated Python
provider refactors remain separate work.

The [Java review](https://github.com/bazelbuild/rules_java/pull/368) asks for low retained
heap and generic aspect integration. Selection runs at consumers and retains Label
identities; it adds no aspect parameters or per-partial fields. Describers continue using
`_aspect_rule_hints`; any Java integration edits belong under `java/bazel`.

Remaining producer correctness issues from the [Python issue](https://github.com/bazel-contrib/rules_python/issues/3757)
are independent: duplicate paths across different contributions, namespace-package
ownership, and placement of venv symlinks must be verified in Python integration tests.
Grouping preserves the supplied runfiles; it does not repair incorrect ownership.
Toolchain alias resolution remains constrained by Bazel's propagation context, which
reports resolved toolchain identities. Do not claim these issues are fixed by policies.
