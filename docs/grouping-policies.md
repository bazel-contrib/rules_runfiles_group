# Group runfiles for packaging

A binary's build rules describe the groups of files it needs at runtime.
A packaging rule decides how to bundle those groups. If you just want fewer
outputs, set the packager's group budget. Automatic merging prefers groups
with the same affinity and combines lighter groups first.

Use a **bucket** when you want particular files to stay together. A **policy**
lists the buckets for a package. You can use different policies for the same
binary without changing its BUILD target.

## Put the runtime in one group and everything else in another

Suppose a command-line tool ships with a large runtime. You want to reuse the
runtime archive when the tool changes. The examples use two fictional rules.
`lumen_binary` supplies runfiles groups and `bundle_archive` writes one archive
per output group.

In `app/BUILD.bazel`, the producer defines the tool.

```starlark
load("@rules_lumen//lumen:defs.bzl", "lumen_binary")

lumen_binary(
    name = "editor",
    srcs = ["editor.lm"],
    deps = [":commands"],
)
```

Suppose the producer names its runtime groups `lumen#runtime/core` and
`lumen#runtime/fonts`. It uses target labels for application libraries.
In `packaging/BUILD.bazel`, select the runtime by name and put the public
`match_all` bucket last.

```starlark
load("@rules_bundle//bundle:defs.bzl", "bundle_archive")
load("@rules_runfiles_group//runfiles_group:policy.bzl", "runfiles_group_bucket", "runfiles_group_policy")

runfiles_group_bucket(
    name = "runtime",
    include = ["lumen#runtime/*"],
)

runfiles_group_policy(
    name = "editor_policy",
    buckets = [
        ":runtime",
        "@rules_runfiles_group//runfiles_group:match_all",
    ],
    visibility = ["//visibility:public"],
)

bundle_archive(
    name = "editor_bundle",
    binary = "//app:editor",
    runfiles_group_policy = ":editor_policy",
)
```

Each nonempty bucket produces **one protected group** by default.

| Bucket | Contents in this example |
| --- | --- |
| `:runtime` | The runtime core and fonts |
| `@rules_runfiles_group//runfiles_group:match_all` | The editor, commands, and all other unclaimed groups |

`match_all` covers named groups and labels from **every repository**. It
leaves out groups already claimed by other buckets, kept individually,
grouped by repository, protected by an earlier policy, or removed from the
package. If nothing remains, it produces no output.

Omit `match_all` to let the packager merge the remaining groups automatically.
Use it alone to combine all eligible groups into a single output. Putting it
last makes the fallback easy to see. Bucket order does not determine output order.

## Leave groups out of a package

Suppose the destination already provides the Lumen runtime. Reuse the same
`:runtime` bucket from the standalone package above.

```starlark
runfiles_group_policy(
    name = "editor_without_runtime",
    exclude_buckets = [":runtime"],
)

bundle_archive(
    name = "editor_update",
    binary = "//app:editor",
    runfiles_group_policy = ":editor_without_runtime",
)
```

This removes the runtime groups before merging. Everything else follows
the usual automatic grouping rules. You can use `select()` on
`exclude_buckets` to vary the list by configuration.

| What you want | Where to put the selection |
| --- | --- |
| Package a bucket separately | Policy `buckets` |
| Omit a bucket from the package | Policy `exclude_buckets` |
| Leave a group out of just one bucket | Bucket `exclude` |
| Omit groups using inline patterns | Policy `operations` with `grouping.exclude` |

An excluded bucket uses its own include and exclude patterns, including
patterns from `deps`. Its `max_groups` has no effect. Its `require_match`
still applies. Several exclusions can overlap. Exclusion takes priority
over grouping, but listing the very same target in both attributes is an error.

### Package only selected groups

To omit everything else, put the public `match_all` bucket in
`exclude_buckets`. Make sure you keep the executable and everything it needs.

```starlark
runfiles_group_bucket(
    name = "editor_files",
    include = ["//app/..."],
)

runfiles_group_policy(
    name = "editor_minimal",
    buckets = [":editor_files", ":runtime"],
    exclude_buckets = ["@rules_runfiles_group//runfiles_group:match_all"],
)
```

The remainder skips groups claimed by ordinary buckets, `keep`, or
`by_repo`. Removing the executable group fails analysis. Other runtime
dependencies can still be omitted, so test the resulting package. If
multiple groups supply the same file, excluding just one can leave another
copy in the package.

## Choose which groups belong together

Use one pattern per list item. A group must match at least one entry in
`include` and no entry in `exclude`. For example, add this bucket before
`match_all` to package plugins separately while leaving experimental plugins
in the remaining group.

```starlark
runfiles_group_bucket(
    name = "plugins",
    include = ["//plugins/...", "lumen#plugin/*"],
    exclude = ["//plugins/experimental/..."],
)
```

A bucket's `exclude` leaves groups available for other buckets. To remove
groups from the package, use [`exclude_buckets`](#leave-groups-out-of-a-package)
or the inline [`grouping.exclude`](#advanced-policy-operations).

| To select | Pattern |
| --- | --- |
| One target | `//app:editor` or `//app` for `//app:app` |
| One package | `//app:*` or `//app:__pkg__` |
| A package and its descendants | `//app/...` or `//app:__subpackages__` |
| All label groups in this repository | `//...` |
| All label groups in another repository | `@vendor//...` |
| One named group | `lumen#runtime/core` |
| Named groups with a common prefix | `lumen#runtime/*` |
| All named groups | `*` |

Patterns starting with `//` or `@` match labels. The BUILD file declaring the
pattern determines which repository `//` refers to and how `@vendor` resolves.
`//app/...` includes `app/tools` and skips `apple`.

Other patterns match named groups. A wildcard `*` matches zero or more
characters, and the pattern must cover the entire name. Use full labels in
pattern lists, even in the same package. For example, `include = [":editor"]`
looks for a named group called `:editor`. Entries in `buckets` and `deps`
are ordinary Bazel target references, so `":runtime"` works there.

Patterns only filter groups the binary supplies. They cannot add a dependency,
follow an alias, or split files out of an existing group. They can match file
labels. Use `:*` for all labels in a package. Rule-only patterns ending in
`:all` or `:all-targets` are unsupported.

### Separate data files from application code

Suppose the editor has the following dependencies in its `data` attribute.

```starlark
data = [
    "//models:weights",
    "//models:tokenizer.json",
    "//models:local_settings.json",
]
```

When the producer gives each dependency its own label group, you can put
the weights and tokenizer together and leave local settings with the rest
of the application. Add this bucket before `match_all`.

```starlark
runfiles_group_bucket(
    name = "model_data",
    include = ["//models/..."],
    exclude = ["//models:local_settings.json"],
    require_match = True,
)
```

If `//models:weights` is a filegroup, select the filegroup itself. Its files
travel together. For large asset trees that always ship together, a filegroup
keeps analysis cheaper by giving the policy one group to process. For finer
control, expose smaller filegroups or list files directly in `data`.

Check the grouping report for the identities your producer exposes. A file
bundled into a distribution follows the distribution's group.

## Share a policy across packages

Set a workspace default in `.bazelrc` so supporting packagers can omit
`runfiles_group_policy`. Give the policy visibility to the packages that use it.

```text
build --@rules_runfiles_group//runfiles_group:default_policy=//packaging:editor_policy
```

An explicit policy replaces that default. To package the same binary with
automatic merging, add a second target.

```starlark
bundle_archive(
    name = "editor_auto",
    binary = "//app:editor",
    runfiles_group_policy = "@rules_runfiles_group//runfiles_group:auto",
)
```

The policy attribute accepts `select()`. A configuration transition can also
set the default flag.

## Reuse buckets from other packages or rulesets

Suppose the producer publishes `@rules_lumen//packaging:runtime` as a public
bucket. Use `deps` to extend it with your own patterns.

```starlark
runfiles_group_bucket(
    name = "custom_runtime",
    deps = ["@rules_lumen//packaging:runtime"],
    include = ["//fonts/..."],
    exclude = ["//fonts/experimental/..."],
)
```

List `:custom_runtime` in your policy to get one combined group. Each dependency
contributes its include and exclude patterns with the original BUILD file's
repository mapping. Inherited exclusions always win. The outer bucket controls
`max_groups` and `require_match`. Inheriting `match_all` also inherits its
fallback behavior, so you can exclude patterns from the remainder.

To get separate groups, list the buckets individually in `buckets`. Overlapping
ordinary buckets fail with the conflicting group and both bucket names.
Narrow one selection with `exclude`.

## Check the result

Start with `groups[].display_name` in the grouping report. Each name tells
you how the packager grouped the files.

| Output | Example display name |
| --- | --- |
| An individual group | `lumen#runtime/core` or `@@//app:editor` |
| A bucket producing one group | `model_data` |
| A bucket producing several groups | `plugins#0`, `plugins#1` |
| Repository grouping | `repo#main`, `repo#vendor` |
| Automatic merge | `merged#4bd5a96ed8f3c1a` |

A numeric suffix distinguishes outputs that share a bucket or repository
name. The automatic merge hash depends on the sorted member names. Changing
file contents alone leaves it unchanged.

Use `members` to see the original groups and `identity` for the internal
group key. Display names are for reading and can repeat. Write selectors
against the incoming group identities. Check `matches` for each operation's
selection, `protected_by` for protected outputs, and `budgets` for constraints.

For a group created by a bucket target, `bucket` gives the originating label.
The `excluded` list records the operation, bucket label (if any), and
original members removed. Overlapping exclusions report each removal once.
Use `matches` to see every matching operation.

Empty selections are allowed so different binaries can share a policy. Set
`require_match = True` on a bucket to catch a misspelled pattern or an
unexpected change in the producer's group names.

## Split a large bucket by weight

Set `max_groups` explicitly to let the packager choose how to merge members
of a bucket.

```starlark
runfiles_group_bucket(
    name = "runtime_parts",
    include = ["lumen#runtime/*"],
    max_groups = 2,
)
```

| Bucket setting | Result for matching groups |
| --- | --- |
| Omit `max_groups` | One group regardless of rank, weight, affinity, or `do_not_merge` |
| `max_groups = 1` | Try for one group while respecting rank and `do_not_merge` |
| `max_groups = N` | Try for at most N groups with those same constraints |

The weighted planner prefers groups with the same affinity, then lighter
groups. All outputs remain protected even when the requested count is
unreachable. A plain bucket uses the lowest member rank for placement.
The group carrying the executable comes last by default.

## Advanced policy operations

Load `grouping` alongside `runfiles_group_policy` to use inline operations.
This policy keeps individual plugins separate, groups other labels by
repository, and puts everything left into one group.

```starlark
load("@rules_runfiles_group//runfiles_group:policy.bzl", "grouping", "runfiles_group_policy")

runfiles_group_policy(
    name = "by_repository",
    operations = [
        grouping.keep(include = ["//plugins/..."]),
        grouping.by_repo(include = ["//...", "@vendor//..."]),
    ],
    buckets = ["@rules_runfiles_group//runfiles_group:match_all"],
)
```

All four operations accept `include`, `exclude`, and `require_match`.

- `grouping.keep` protects each matching group individually. A group can
  belong to only one ordinary bucket or keep operation.
- `grouping.by_repo` handles eligible labels, preserving rank and affinity
  boundaries. Set `preserve_affinity = False` to combine affinities. Named
  groups are skipped. Two repository operations cannot claim the same group.
- `grouping.override` changes `weight`, `rank`, `kind`, `merge_affinity`, or
  `do_not_merge`. Later values win. Use `weight = None` to clear an estimate.
- `grouping.exclude` removes matching groups from the package. For example,
  `grouping.exclude(include = ["lumen#runtime/*"])` can omit the runtime if
  the destination already supplies it. Removing the executable group fails.

### Evaluation order

Policies in the binary's `aspect_hints` run in order before the packaging
policy. Choosing `:auto` still honors those hints. Each policy sees the previous
policy's output identities. Within one policy, patterns match the incoming
groups before changes take effect.

Metadata overrides run first, followed by removals, ordinary buckets and
keeps, repository grouping, and finally `match_all`. Later grouping operations
skip previously protected outputs. Metadata overrides and explicit removals
can still affect them. The global budget only merges unprotected groups.

### Exclude groups created by binary hints

If an earlier policy already packaged `:runtime`, adding that bucket to
`exclude_buckets` removes all its outputs, even when it produced several.
The policy tracks the original bucket label independently of display names.

Other explicit bucket exclusions can remove an earlier output when they
select all its original members. Matching only some members fails analysis.
Exclude the whole bucket or change the earlier policy to group those members
separately. A remainder exclusion leaves earlier protected outputs alone,
unless it names the same bucket that produced them.

### For rule authors

Use Label identities for target groups. Named groups cannot start with `@`
or `/`. Publish stable names for groups that users may want to select.

Add `packager.POLICY_ATTRS` to the consuming rule. Pass
`policy = packager.policy_from_ctx(ctx)` and the binary's `aspect_hints` to
`packager.finalize`. Emit `packager.policy_report(resolved)` as JSON in the
`runfiles_groups` output group. The dependency-walking aspect stays shared
across policies. Each bucket carries two depsets of compiled patterns that
only the consumer flattens.

Custom rules can return `RunfilesGroupPolicyInfo` with compiled operations,
an owner label, and an optional module-level `callback(resolved, data)`.
Use `grouping.compile(operation)` in a BUILD macro to resolve inline patterns
in the caller's context. The callback receives explicit data and returns
additional compiled instructions. See the [packager API](../README.md#the-finalize-step).

## Ruleset examples

### Package a binary with rules_img

With the [policy-enabled version of rules_img](https://github.com/bazel-contrib/rules_img/tree/grouping-policies),
define a bucket for application labels and put the remaining groups in
another layer. This example assumes a binary at `//app:main` that supplies
runfiles groups. Put these targets in `images/BUILD.bazel`.

```starlark
load("@rules_img//img:image.bzl", "image_from_binary")
load("@rules_runfiles_group//runfiles_group:policy.bzl", "runfiles_group_bucket", "runfiles_group_policy")

runfiles_group_bucket(
    name = "application",
    include = ["//app/..."],
)

runfiles_group_policy(
    name = "service_policy",
    buckets = [
        ":application",
        "@rules_runfiles_group//runfiles_group:match_all",
    ],
)

image_from_binary(
    name = "service",
    binary = "//app:main",
    use_runfiles_groups = True,
    runfiles_group_policy = ":service_policy",
)
```

Each nonempty bucket produces one runfiles layer. The executable gets a
separate layer if no group carries it. The same policy attribute works on
`layer_from_binary`. To merge unclaimed groups automatically instead, omit
`match_all` and set a positive `layer_budget`.

If a base image supplies a bucket, put it in `exclude_buckets`. With shared
runfiles, the base also needs to provide the launcher links for repositories
that are absent from all remaining groups.

Inspect the generated layer target's report with these commands.

```sh
bazel build //images:service.layer --output_groups=runfiles_groups
jq '.groups[] | [.display_name, (.members | length)]' bazel-bin/images/service.layer.runfiles_groups.json
```
