# Query-style selection with reusable grouping policies

## Summary

Use **target patterns and set expressions to select groups**, then apply a grouping operation. Users write `@repo//...` or `//foo/...`; they do not enumerate labels or manufacture anchor labels.

Keep weight-aware merging to a group-count budget as the default. Explicit buckets provide protected boundaries. Policies work through packaging attributes, a workspace-wide flag, and binary hints.

The selection universe is the binary’s collected runfiles groups. This version does not support graph queries such as `deps()`.

## User-facing API

```starlark
runfiles_group_policy(
    name = "image_policy",
    buckets = [
        grouping.bucket(
            name = "vendor",
            match = "@vendor//...",
            max_groups = 2,
        ),
        grouping.bucket(
            name = "application",
            match = "//foo/... except //foo/generated/...",
            max_groups = 1,
        ),
        grouping.bucket(
            name = "ml",
            match = """
                named("rules_python#pypi/torch")
                union named("rules_python#pypi/tensorflow")
                union named("rules_python#pypi/jax")
                union named("rules_python#pypi/nvidia_*")
            """,
            max_groups = 2,
        ),
    ],
)

image_from_binary(
    name = "image",
    binary = "//app:main",
    use_runfiles_groups = True,
    runfiles_group_policy = ":image_policy",
    layer_budget = 8,
)
```

Expose four operations, all using the same selector language:

- `bucket(name, match, max_groups=1)`: merge selected groups toward a local count and protect the results from global merging.
- `by_repo(match, preserve_affinity=True)`: create protected buckets by repository, retaining affinity boundaries unless explicitly disabled.
- `keep(match)`: preserve selected groups individually.
- `override(match, ...)`: change weight, affinity, rank, kind, or `do_not_merge`.

Unselected groups retain automatic weight-aware merging. Provide `exclude(match)` for existing interpreter-exclusion use cases.

## Selector language and identity

Support:

| Expression | Meaning within the available groups |
|---|---|
| `//foo:lib`, `:lib` | Exact label |
| `//foo:*` | Labels in exactly this package |
| `//foo/...` | Labels in this package or its descendants |
| `@vendor//...` | Labels throughout this repository |
| `a union b` | Either selection |
| `a intersect b` | Both selections |
| `a except b` | First selection minus second |
| `(expression)` | Explicit grouping |
| `named("pattern")` | Named string groups; anchored matching with `*` wildcard |

Use Bazel’s equal-precedence, left-associative set operations and quoted operands where needed. [Bazel query reference](https://bazel.build/query/language#algebraic-set-operations-intersection-union-set-difference)

Implementation rules:

- Compile expressions once when declaring the policy; resolve apparent repositories and relative labels in the declaring BUILD package’s context.
- Preserve canonical repository identity and package components internally. Do not stringify every candidate label or match canonical-label prefixes.
- Match package boundaries correctly: `//foo/...` includes `foo/bar`, not `foobar`.
- Patterns filter existing label-named groups, including file-labelled groups. This is label matching, not Bazel package expansion. Reject unsupported rule-only `:all` syntax rather than silently giving it different semantics.
- Reject unsupported functions such as `deps()`, malformed expressions, and unresolved repository names with source-position diagnostics.
- Do not load selected packages, create target dependency edges, dereference target aliases, or enumerate repository contents.
- Named groups remain distinct from label groups. Generated Python repository names are not a stable substitute for documented distribution names.
- Compute every selector against the policy’s incoming identities before exclusions or grouping change the result. Do not infer ownership from a merged group’s representative label.

## Policy application and merging

Add `RunfilesGroupPolicyInfo`, holding compiled selectors and operations. Custom Starlark rules can construct the same policy instructions using module-level callbacks with explicit data.

Apply:

1. Producer collection and existing same-name resolution.
2. Binary policies from `aspect_hints`, in order.
3. The explicit packaging policy, otherwise the workspace default.
4. Automatic merging of eligible, unprotected groups.
5. Executable tracking and final ordering.

Configuration:

- Add `runfiles_group_policy` to `layer_from_binary` and both implementations of `image_from_binary`.
- Add `--@rules_runfiles_group//runfiles_group:default_policy`.
- Explicit `:auto` selects an empty policy and bypasses the flag.
- Support `select()` on the packaging attribute and transitions on the flag.
- Read policy only at consuming targets; do not parameterize the dependency-walking aspect.

Semantics:

- Metadata overrides run in declaration order; later values win.
- Overlapping bucket/keep operations fail with the matching identities and operation names.
- Explicit buckets take precedence over repository grouping.
- Rank and `do_not_merge` constraints remain unless explicitly overridden. Repository grouping preserves rank boundaries.
- Bucket counts and the total budget are upper targets, not guarantees. Protected outputs never merge with unrelated groups.
- Keep current affinity preference, unknown-weight handling, and deterministic tie-breaking.
- Preserve protection in the resolved result across subsequent `limit()` calls.
- Plan merges before materialization; merge each final output once using existing disjoint-piece handling.
- Do not split opaque producer groups or flatten file contents to reconstruct ownership.

Expose a grouping report with matches, final membership, weights, and unmet-budget reasons. Preserve `layer_budget` as a soft target, including when it is one; its fallback must not bypass protections.

## Integration, cleanup, and validation

Replace the transform-only API with policies, remove the deprecated no-op `enabled` flag, and migrate examples together. Retain the producer/packager separation, Label identities, depset-backed content, and generic `_aspect_rule_hints`.

Update `rules_img` and the demo with default selection, per-image overrides, repository grouping, protected ML buckets, and two differently packaged instances of the same binary.

Address the reviewer concerns explicitly:

- Central configuration without modifying every binary.
- Stable Python distribution selectors and readable, runnable examples.
- Low analysis overhead and shared aspect work.
- Preservation of symlinks, namespace-package ownership, and executable metadata.
- Separate tracking of remaining duplicate-path defects and toolchain-alias limitations; grouping does not itself fix these.
- Keep unrelated Python refactors separate and Java-specific changes under `java/bazel`.

Acceptance tests cover:

- Parser precedence, quoting, malformed syntax, repository mappings, relative labels, package boundaries, and named-group isolation.
- Default behavior, policy precedence, empty matches, overlap errors, protected buckets, and unreachable budgets.
- `select()`, flag transitions, multi-platform packaging, and unchanged dependency edges.
- Content preservation and disjoint merges.
- Small-dependency changes leaving protected ML layer digests unchanged.
- Existing stress cases and the Bazel 7/8/9/rolling matrix.

Defaults remain: group-count budgets, protected buckets, packaging policy last, BUILD helpers, and intentional API breaks. Full dependency-graph query support is deferred.
