# Choose the layers of a package

A binary supplies groups of runfiles. A packaging rule combines them into
outputs, such as image layers. In `rules_img`, set `use_runfiles_groups = True`
and choose a `layer_budget` to let the packager merge lighter groups first.
Add a policy to control which files travel together.

## Put models in one layer and the application in another

Suppose `//app:editor` supplies a group per model and an application group
that carries the executable. In `images/BUILD.bazel`, write one policy.

```starlark
load("@rules_img//img:image.bzl", "image_from_binary")
load("@rules_runfiles_group//runfiles_group:policy.bzl", "runfiles_group_policy")

runfiles_group_policy(
    name = "layout",
    groups = {"models": ["//models/...", "-//models:local_settings.json"]},
    rest = "one",
    require_match = True,
)

image_from_binary(
    name = "editor",
    binary = "//app:editor",
    policy = ":layout",
    use_runfiles_groups = True,
)
```

Local settings stay in the application layer. To let the packager use the
remaining budget for the application and dependencies, omit `rest` and set
`layer_budget` on the image.

## Match inputs in order

```starlark
runfiles_group_policy(
    name = "service",
    groups = {
        "jax": ["rules_python#pypi/jax", "rules_python#pypi/jaxlib"],
        "other_wheels": ["rules_python#pypi/*"],
        "models": ["//app/models/...", "-//app/models:settings"],
        "app": ["//app/..."],
    },
    drop = ["rules_python#runtime"],
)
```

Use this layout when the base image supplies the Python runtime.
In shared runfiles mode it must also provide the launcher links for
repositories omitted entirely.

1. **Drop** matching groups from the package. Dropping the executable group
   fails analysis. If another group also contains a file, that copy remains.
2. **Assign** each surviving group to the first matching entry. JAX and jaxlib
   stay out of `other_wheels`. Settings fall through to `app`. Every nonempty
   entry produces one protected output even across ranks. An empty entry
   costs no slots. Set `require_match = True` to fail if an entry or an explicit
   drop selection claims nothing, including when an earlier entry won.
3. **Handle the remainder** according to `rest`.

| `rest` | What happens to unclaimed groups |
| --- | --- |
| `"auto"` (default) | Merge to fit the remaining budget, respecting ranks, affinity, weights and `do_not_merge`. With no limit, leave groups separate. |
| `"one"` | Combine into one protected output named `rest`. |
| `"by_repo"` | Group labels by repository, rank and affinity. Named groups follow automatic merging. |
| `"drop"` | Omit them. Include the executable group explicitly in `groups` or analysis fails. |

For example, if `//app:editor` carries the executable, use
`groups = {"models": ["//models/..."], "app": ["//app:editor"]}`
with `rest = "drop"` to retain the models and the application. The base
image must supply any other required dependencies.

The order of entries decides membership. Layers are ordered by rank, using
the lowest member rank for a combined output. Within a rank, declared outputs
come first in declaration order. The executable comes last. If the binary
has neither an explicit executable group nor its own label group, the planner
reserves an additional launcher output. An opaque binary yields one group
from `DefaultInfo`.

Four named outputs in a budget of eight leave four slots for everything else.
The budget is a soft limit. The packager reports an unmet budget when protected
outputs or rank boundaries prevent further merging.

Use [advanced.bzl](../runfiles_group/advanced.bzl) to split a selection by
weight, keep individual groups separate or override group metadata. Advanced
policies order outputs of equal rank by identity.

## Share a selection by label

Both `groups` values and `drop` accept a list of patterns or one bucket label.
For example, `["//app:assets"]` matches a group with that label.
`"//app:assets"` depends on a bucket target that supplies patterns.
Use each bucket label only once per policy, including in `drop`. Different
selections can overlap. The first matching entry wins.

If an advanced bucket requires a match, that check applies in either position.
A bucket with `max_groups` can appear in `drop`, which creates no outputs.
Use an advanced policy to package that bucket with its own budget.

```starlark
load("@rules_runfiles_group//runfiles_group:policy.bzl", "runfiles_group_bucket", "runfiles_group_policy")

runfiles_group_bucket(
    name = "ml",
    includes = ["@pypi//jax:runfiles_group", "@pypi//jaxlib:runfiles_group"],
    patterns = ["//third_party/ml/..."],
)

runfiles_group_policy(
    name = "standalone",
    groups = {"ml": ":ml", "other_wheels": "@pypi//:runfiles_group"},
)

runfiles_group_policy(
    name = "with_ml_base",
    drop = ":ml",
)
```

The Python pip extension supplies a public bucket per wheel and another for
the entire hub. Users only need the hub's labels. A hub that produces named
groups can match `rules_python#pypi/jax`. A hub that produces label groups
can select version-specific repositories with `@pypi_312_jax//...`.
Two hubs emitting the same named identity coalesce before selection.

### Pattern reference

| Pattern | Matches |
| --- | --- |
| `//app:editor` | One target or file label |
| `//app:*` or `//app:__pkg__` | All labels in one package |
| `//app/...` or `//app:__subpackages__` | A package and its descendants |
| `//...` or `@vendor//...` | Labels in the declaring repository or in vendor |
| `rules_python#pypi/*` | Named groups with a common prefix |
| `*` | All named groups |

Patterns resolve where declared. Use full labels inside lists. Short labels
such as `":ml"` work as bucket references. Combine all positive patterns from
the bucket and its `includes`, then subtract all negative patterns, regardless
of their position. A negative pattern leaves the input available for later
entries. Patterns never add selected targets to a binary, follow aliases or
split a group. To separate individual files, first expose them as groups in
the producer.

## Pick a policy and inspect the result

The packaging target's `policy` wins, followed by a single policy in the
binary's `aspect_hints`, then the workspace default. Multiple policy hints are
an error only when the packaging target has no explicit policy.
Use `select()` on the packaging label to vary the entire layout.
Set a default in `.bazelrc` with a visible policy target.

```text
build --@rules_runfiles_group//runfiles_group:default_policy=//images:layout
```

Explicit `policy = "@rules_runfiles_group//runfiles_group:auto"` bypasses
both the hint and the workspace default.

```sh
bazel build //images:editor.layer --output_groups=runfiles_groups
jq '.groups[] | [.display_name, .members, .executable]' bazel-bin/images/editor.layer.runfiles_groups.json
```

The report lists original members, bucket labels when present, selections,
excluded inputs and budgets. Use `members` for patterns. Display names and
generated output identities describe the result.
