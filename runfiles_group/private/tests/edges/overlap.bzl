"""Regression cases for repeated contributions and path ownership."""

load("//runfiles_group:describe.bzl", "describe")
load("//runfiles_group/private/rules:overlap.bzl", "runfiles_overlaps")

def _parts(ctx, a, b):
    return [
        ctx.runfiles(files = [a], symlinks = {"alias": a}, root_symlinks = {"root": a}),
        ctx.runfiles(files = [b], symlinks = {"alias": a}, root_symlinks = {"root": a, ctx.workspace_name + "/alias": a}),
    ]

def _impl(ctx):
    return [DefaultInfo(runfiles = ctx.runfiles().merge_all(_parts(ctx, ctx.file.a, ctx.file.b)))]

def _describe(_target, ctx):
    a, b = [t[DefaultInfo].files.to_list()[0] for t in [ctx.rule.attr.a, ctx.rule.attr.b]]
    return describe.node(add = [
        describe.entry(name = ctx.label, content = part)
        for part in _parts(ctx, a, b)
    ])

repeat_describer = describe.make_describer_rule(describe = _describe)

repeat = rule(
    implementation = _impl,
    attrs = {
        "a": attr.label(allow_single_file = True),
        "b": attr.label(allow_single_file = True),
        "_aspect_rule_hints": attr.label_list(default = [Label(":repeat_description")]),
        "_runfiles_group_attrs": attr.string_list(default = []),
    },
)

def _generated_impl(ctx):
    output = ctx.actions.declare_file("edges.bzl")
    ctx.actions.write(output, "generated")
    return [DefaultInfo(files = depset([output]))]

generated = rule(implementation = _generated_impl)

def _check_external(ctx):
    external = ctx.file.external_file
    local = ctx.file.src
    path = external.short_path.removeprefix("../")
    files = ctx.runfiles(files = [external])
    root = ctx.runfiles(root_symlinks = {path: local})
    result = runfiles_overlaps(ctx.workspace_name, [("dep", files), ("app", root)])
    if result != {("dep", "app"): {(path, external.path, local.path): True}}:
        fail("missed external file at its canonical destination: {}".format(result))

    # A workspace link under external/ is independent of the canonical file.
    # An explicit root link to that workspace path still participates.
    alias = "external/" + path
    workspace = ctx.runfiles(symlinks = {alias: local})
    groups = [("dep", files), ("app", workspace)]
    if runfiles_overlaps(ctx.workspace_name, groups):
        fail("inferred a legacy external alias from a canonical file")
    rooted = ctx.runfiles(root_symlinks = {ctx.workspace_name + "/" + alias: external})
    if not runfiles_overlaps(ctx.workspace_name, groups + [("dep", rooted)]):
        fail("missed an explicitly declared external alias")

def _check_shared(ctx):
    a = ctx.file.generated
    b = ctx.file.shared
    other = ctx.file.configured
    if a == b or a.path != b.path or a.owner == b.owner:
        fail("expected distinct artifacts from two owners of one shared output")
    if a.short_path != other.short_path or a.path == other.path:
        fail("expected distinct configurations of the same output")
    path = a.short_path
    root = ctx.workspace_name + "/" + path
    first = ctx.runfiles(files = [a])
    for equivalent in [
        ctx.runfiles(files = [b]),
        ctx.runfiles(symlinks = {path: b}),
        ctx.runfiles(root_symlinks = {root: b}),
    ]:
        groups = [("same", first), ("same", equivalent)]
        if runfiles_overlaps(ctx.workspace_name, groups):
            fail("shared action reported as a conflict")
        if not runfiles_overlaps(ctx.workspace_name, groups + [("other", equivalent)]):
            fail("a shared output still needs a single group owner")
        for different in [other, ctx.file.src]:
            conflicts = runfiles_overlaps(ctx.workspace_name, groups + [("same", ctx.runfiles(files = [different]))])
            if conflicts != {("same", "same"): {(root, a.path, different.path): True}}:
                fail("shared actions masked a later conflict: {}".format(conflicts))

def _overlap_test_impl(ctx):
    _check_shared(ctx)
    _check_external(ctx)
    a = ctx.file.src
    b = ctx.file.generated
    path = a.short_path
    root = ctx.workspace_name + "/" + path
    ordinary = ctx.runfiles(files = [a])
    workspace = ctx.runfiles(symlinks = {path: a})
    rooted = ctx.runfiles(root_symlinks = {root: a})
    for left in [ordinary, workspace, rooted]:
        for right in [
            ctx.runfiles(files = [b]),
            ctx.runfiles(symlinks = {path: b}),
            ctx.runfiles(root_symlinks = {root: b}),
        ]:
            for other in ["same", "different"]:
                result = runfiles_overlaps(ctx.workspace_name, [("same", left), (other, right)])
                if result != {("same", other): {(root, a.path, b.path): True}}:
                    fail("missed source/generated conflict: {}".format(result))
        if not runfiles_overlaps(ctx.workspace_name, [("a", left), ("a", workspace), ("b", rooted)]):
            fail("identical claims by different owners must conflict")
        if runfiles_overlaps(ctx.workspace_name, [("a", left), ("a", rooted), ("b", ctx.runfiles(root_symlinks = {path: b}))]):
            fail("workspace and runfiles-root destinations must remain distinct")
    return [AnalysisTestResultInfo(success = True, message = "")]

overlap_test = rule(
    implementation = _overlap_test_impl,
    analysis_test = True,
    attrs = {
        "src": attr.label(allow_single_file = True),
        "external_file": attr.label(allow_single_file = True),
        "generated": attr.label(allow_single_file = True),
        "shared": attr.label(allow_single_file = True),
        "configured": attr.label(allow_single_file = True, cfg = "exec"),
    },
)
