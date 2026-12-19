"""Public API for packagers that consume runfiles groups through an aspect.

Attach packager.aspect to the binary attribute, use packager.with_policy(attrs)
and call packager.plan(ctx, binary, max_groups = ...). For each plan.outputs
entry, use output.name, output.executable and packager.runfiles(ctx, output)
or packager.files(output). packager.write_report(ctx, plan) writes the report.

Advanced packagers can use their own aspect with packager.plan_with_ops(
ctx, binary, info, ops, max_groups = ...). This returns ordered partials in
.groups with their original handles. Both paths select one policy.

    packager.packager_ops(materialize = , merge = , dedup = )
        The two operations a packager supplies: `materialize` turns one target's
        added runfiles into the packager's own artifact, and `merge` combines
        several of those into one.
    packager.PACKAGER_INFO_FIELDS
        The fields of the packager's own provider.
    packager.ATTR_ASPECTS / packager.TOOLCHAINS_ASPECTS
        The aspect's attr_aspects and toolchains_aspects. Bazel 7 has no
        toolchains_aspects parameter: pass it only when non-empty.
    packager.aspect_step(target, ctx, ops, info = )
        The aspect implementation's body: MyInfo(**aspect_step(...)).
    packager.finalize(ctx, info, ops, aspect_hints = , policy = , max_groups = ,
                      default_weight = , merged_group_name = )
        Runs once at the root to combine groups, apply one policy and order the outputs.
    packager.limit(ctx, ops, resolved, max_groups = , default_weight = , merged_group_name = )
        finalize()'s max_groups step on its own.
    packager.IDENTITY_OPS
        The packager whose handle is the runfiles content itself. Used for testing.
    packager.resolved(groups, executable_group = ) / packager.derive()
        Build a resolved group set or copy a partial with new metadata.
    packager.files(content) / packager.runfiles(ctx, content) / packager.union(ctx, contents)
        Read and combine runfiles content values.
    packager.name_str() / group_names() / index_by_name_str()
        Naming helpers.
    packager.KINDS / packager.DEFAULT_METADATA
        The closed set of `kind` values and the default group metadata.

See //runfiles_group:describe.bzl for the producer API.
"""

load("//runfiles_group:identity_packager.bzl", "RunfilesGroupIdentityInfo", "runfiles_groups_identity_aspect")
load("//runfiles_group/private/lib:aspect_step.bzl", "aspect_step")
load("//runfiles_group/private/lib:content.bzl", "content_files", "content_runfiles", "union_contents")
load("//runfiles_group/private/lib:finalize.bzl", "finalize")
load("//runfiles_group/private/lib:limit.bzl", "limit")
load("//runfiles_group/private/lib:names.bzl", "group_names", "index_by_name_str", "name_str")
load(
    "//runfiles_group/private/lib:packager.bzl",
    "ATTR_ASPECTS",
    "IDENTITY_OPS",
    "PACKAGER_INFO_FIELDS",
    "TOOLCHAINS_ASPECTS",
    "packager_ops",
)
load("//runfiles_group/private/lib:partial.bzl", "derive")
load("//runfiles_group/private/lib:policy.bzl", "default_group_hash", "output_names", "policy_report")
load("//runfiles_group/private/lib:policy_attrs.bzl", "POLICY_ATTRS", "policy_from_ctx", "with_policy")
load("//runfiles_group/private/lib:resolved.bzl", "resolved_groups")
load("//runfiles_group/private/providers:runfiles_group_info.bzl", "DEFAULT_METADATA", "KINDS")

def _plan_with_ops(ctx, binary, info, ops, *, max_groups = None, policy = None):
    """Resolve custom artifact handles using the same policy and budget as plan()."""
    executable = binary[DefaultInfo].files_to_run.executable
    return finalize(
        ctx,
        info,
        ops,
        binary = binary if executable else None,
        policy = policy,
        max_groups = max_groups,
    )

def _plan(ctx, binary, *, max_groups = None, policy = None, hash_fn = default_group_hash):
    """Resolve the binary's groups into ordered outputs using packager.aspect.

    For unnamed merges, hash_fn takes the sorted member names as separate
    strings and returns an integer. The default uses Starlark's hash().
    """
    resolved = _plan_with_ops(ctx, binary, binary[RunfilesGroupIdentityInfo], IDENTITY_OPS, policy = policy, max_groups = max_groups)
    outputs = []
    names = {}
    displays = output_names(resolved, hash_fn = hash_fn)
    for group in resolved.groups:
        name = displays[group.name]
        if name in names:
            fail("duplicate output name '{}', choose a different policy key".format(name))
        names[name] = True
        outputs.append(struct(
            name = name,
            executable = group.name == resolved.executable_group,
            content = group.handle,
            kind = group.kind,
            rank = group.rank,
            merge_affinity = group.merge_affinity,
            weight = group.weight,
            do_not_merge = group.do_not_merge,
        ))
    return struct(outputs = outputs, budgets = resolved.budgets, _resolved = resolved, _names = displays)

def _write_report(ctx, plan, *, hash_fn = default_group_hash):
    """Write membership and budget diagnostics for either kind of plan.

    Pass hash_fn here for plan_with_ops(). For plan(), reuse the output names
    already computed by the planner.
    """
    report = ctx.actions.declare_file(ctx.label.name + ".runfiles_groups.json")
    diagnostics = policy_report(
        getattr(plan, "_resolved", plan),
        displays = getattr(plan, "_names", None),
        hash_fn = hash_fn,
    )
    ctx.actions.write(report, json.encode_indent(diagnostics))
    return report

def _files(output):
    return content_files(getattr(output, "content", output))

def _runfiles(ctx, output):
    return content_runfiles(ctx, getattr(output, "content", output))

packager = struct(
    aspect = runfiles_groups_identity_aspect,
    plan = _plan,
    plan_with_ops = _plan_with_ops,
    write_report = _write_report,
    packager_ops = packager_ops,
    PACKAGER_INFO_FIELDS = PACKAGER_INFO_FIELDS,
    ATTR_ASPECTS = ATTR_ASPECTS,
    TOOLCHAINS_ASPECTS = TOOLCHAINS_ASPECTS,
    aspect_step = aspect_step,
    finalize = finalize,
    limit = limit,
    POLICY_ATTRS = POLICY_ATTRS,
    with_policy = with_policy,
    policy_from_ctx = policy_from_ctx,
    policy_report = policy_report,
    IDENTITY_OPS = IDENTITY_OPS,
    resolved = resolved_groups,
    derive = derive,
    files = _files,
    runfiles = _runfiles,
    union = union_contents,
    name_str = name_str,
    group_names = group_names,
    index_by_name_str = index_by_name_str,
    KINDS = KINDS,
    DEFAULT_METADATA = DEFAULT_METADATA,
)
