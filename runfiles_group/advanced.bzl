"""Advanced operation-based policies for weighted splits, keeps and overrides.

Start with policy.bzl for ordered grouping, exclusions and remainder handling.
The operations here retain strict overlap checking.

String selectors are compiled in the BUILD package declaring each bucket or policy, without
adding dependencies on any selected target. A policy itself is a normal label
dependency of a packaging rule, so that attribute may use select().
"""

load("//runfiles_group/private/lib:partial.bzl", "check_overrides")
load("//runfiles_group/private/lib:selector.bzl", "compile_selector")
load("//runfiles_group/private/providers:runfiles_group_bucket_info.bzl", "RunfilesGroupBucketInfo")
load("//runfiles_group/private/providers:runfiles_group_policy_info.bzl", "RunfilesGroupPolicyInfo")

def _operation(kind, include, exclude, require_match = False, **kwargs):
    if type(require_match) != "bool":
        fail("require_match must be a bool")
    return dict(kind = kind, include = include, exclude = exclude, require_match = require_match, **kwargs)

def _by_repo(include, exclude = [], preserve_affinity = True, require_match = False):
    """Protect one bucket per repository, rank, and optionally affinity."""
    if type(preserve_affinity) != "bool":
        fail("preserve_affinity must be a bool")
    return _operation("by_repo", include, exclude, require_match, preserve_affinity = preserve_affinity)

def _keep(include, exclude = [], require_match = False):
    """Protect each selected group individually."""
    return _operation("keep", include, exclude, require_match)

def _exclude(include, exclude = [], require_match = False):
    """Exclude selected groups; excluding the executable group is an error."""
    return _operation("exclude", include, exclude, require_match)

def _override(include, exclude = [], require_match = False, **metadata):
    """Override selected metadata fields; omitted fields retain their values."""
    if "name" in metadata:
        fail("override cannot rename groups; use runfiles_group_bucket to group them")
    check_overrides("grouping.override", metadata)
    return _operation("override", include, exclude, require_match, metadata = metadata)

def _compile_operation(operation, resolve_label = native.package_relative_label):
    """Compile an operation for a policy provider or a callback's explicit data."""
    result = dict(operation)
    result["selector"] = compile_selector(operation["include"], operation["exclude"], resolve_label)
    return result

def _bucket_impl(ctx):
    return [RunfilesGroupBucketInfo(
        include = depset(
            [tuple(json.decode(pattern)) for pattern in ctx.attr.include],
            transitive = [dep[RunfilesGroupBucketInfo].include for dep in ctx.attr.deps],
        ),
        exclude = depset(
            [tuple(json.decode(pattern)) for pattern in ctx.attr.exclude],
            transitive = [dep[RunfilesGroupBucketInfo].exclude for dep in ctx.attr.deps],
        ),
        match_all = ctx.attr.match_all or any([getattr(dep[RunfilesGroupBucketInfo], "match_all", False) for dep in ctx.attr.deps]),
        max_groups = ctx.attr.max_groups or None,
        require_match = ctx.attr.require_match,
    )]

_bucket_rule = rule(
    implementation = _bucket_impl,
    attrs = {
        "include": attr.string_list(),
        "exclude": attr.string_list(),
        "deps": attr.label_list(providers = [RunfilesGroupBucketInfo]),
        "match_all": attr.bool(),
        "max_groups": attr.int(),
        "require_match": attr.bool(),
    },
)

def runfiles_group_bucket(name, *, include = [], exclude = [], deps = [], match_all = False, max_groups = None, require_match = False, **kwargs):
    """Declare a reusable bucket; deps contribute their includes and excludes.

    Patterns resolve in this BUILD's context. Dependencies retain the context of
    their own declarations. The parent's max_groups controls the merged selection.
    A group must match an included pattern and no excluded pattern, including
    patterns inherited from deps. Only the consuming packager flattens the depsets.

    Args:
        name: Bucket target name.
        include: Label patterns and named group patterns to select.
        exclude: Patterns to leave out of this bucket. Their files stay packaged.
        deps: Bucket targets whose patterns this bucket inherits.
        match_all: Select all remaining label and named groups after other
            selections. Exclusions still apply. Usually use the public :match_all bucket.
        max_groups: Omit to make one protected group regardless of member ranks,
            affinities, weights, or do_not_merge. Set a positive count to opt into
            weight-aware merging with rank and do_not_merge constraints.
        require_match: Fail if this bucket selects no groups when used in a policy.
        **kwargs: Common rule attributes, such as visibility.
    """
    if max_groups != None and (type(max_groups) != "int" or max_groups < 1):
        fail("bucket max_groups must be an int >= 1")
    selector = compile_selector(include, exclude)
    _bucket_rule(
        name = name,
        include = [json.encode(pattern) for pattern in selector["include"]],
        exclude = [json.encode(pattern) for pattern in selector["exclude"]],
        deps = deps,
        match_all = match_all,
        max_groups = max_groups or 0,
        require_match = require_match,
        **kwargs
    )

def _bucket_operation(target, kind):
    bucket = target[RunfilesGroupBucketInfo]
    return dict(
        kind = kind,
        bucket = target.label,
        name = str(target.label),
        display_name = target.label.name,
        selector = dict(include = bucket.include, exclude = bucket.exclude),
        match_all = getattr(bucket, "match_all", False),
        max_groups = getattr(bucket, "max_groups", None) if kind == "bucket" else None,
        require_match = getattr(bucket, "require_match", False),
    )

def _policy_impl(ctx):
    operations = json.decode(ctx.attr.instructions)
    included = {target.label: True for target in ctx.attr.buckets}
    for target in ctx.attr.buckets:
        operations.append(_bucket_operation(target, "bucket"))
    for target in ctx.attr.exclude_buckets:
        if target.label in included:
            fail("{}: {} appears in both buckets and exclude_buckets".format(ctx.label, target.label))
        operations.append(_bucket_operation(target, "exclude"))
    return [RunfilesGroupPolicyInfo(operations = operations, owner = ctx.label)]

_policy = rule(
    implementation = _policy_impl,
    attrs = {
        "instructions": attr.string(mandatory = True),
        "buckets": attr.label_list(providers = [RunfilesGroupBucketInfo]),
        "exclude_buckets": attr.label_list(providers = [RunfilesGroupBucketInfo]),
    },
)

def runfiles_group_policy(name, *, overrides = [], buckets = [], exclude_buckets = [], operations = [], **kwargs):
    """Declare a policy with bucket target labels and inline metadata operations.

    Args:
        name: Policy target name.
        overrides: Metadata override instructions, in declaration order.
        buckets: Labels of reusable runfiles_group_bucket targets.
        exclude_buckets: Bucket targets whose selections to remove from the package.
            Exclusion wins over grouping. Excluding match_all drops unclaimed groups.
            The executable group must survive. Bucket count limits are ignored.
        operations: Inline keep, by_repo, exclude, or override instructions.
        **kwargs: Common rule attributes, such as visibility.
    """
    compiled = [_compile_operation(op) for op in overrides + operations]
    _policy(name = name, instructions = json.encode(compiled), buckets = buckets, exclude_buckets = exclude_buckets, **kwargs)

grouping = struct(
    by_repo = _by_repo,
    keep = _keep,
    exclude = _exclude,
    override = _override,
    compile = _compile_operation,
)
