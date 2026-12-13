"""A JVM-like dependency with three different runtime contributions."""

load("//runfiles_group:describe.bzl", "describe")
load("//runfiles_group:identity_packager.bzl", "RunfilesGroupIdentityInfo", "runfiles_groups_identity_aspect")

_LibraryInfo = provider("Separate classpath and resource contributions.", fields = ["runtime", "resources"])

def _library_impl(ctx):
    jar = ctx.actions.declare_file("runtime.jar")
    output = ctx.actions.declare_file("extra.out")
    resource = ctx.actions.declare_file("resource.txt")
    for f in [jar, output, resource]:
        ctx.actions.write(f, f.basename)
    resources = ctx.runfiles(
        files = [resource],
        symlinks = {"etc/config": resource},
        root_symlinks = {"root/config": jar},
    )
    return [
        _LibraryInfo(runtime = depset([jar]), resources = resources),
        DefaultInfo(
            files = depset([jar, output]),
            runfiles = ctx.runfiles(files = [jar]).merge(resources),
        ),
    ]

def _describe_library(target, ctx):
    return describe.node(add = [
        describe.entry(name = ctx.label, content = target[_LibraryInfo].runtime),
        describe.entry(name = "fixture#resources", content = target[_LibraryInfo].resources),
    ])

library_describer = describe.make_describer_rule(describe = _describe_library)

library = rule(
    implementation = _library_impl,
    attrs = {
        "_aspect_rule_hints": attr.label_list(default = [Label(":library_description")]),
        "_runfiles_group_attrs": attr.string_list(default = []),
    },
)

def _consumer_impl(ctx):
    # Independent oracle for the runtime semantics of each attribute.
    runfiles = ctx.runfiles(files = ctx.files.data)
    for dep in ctx.attr.associates:
        runfiles = runfiles.merge(ctx.runfiles(transitive_files = dep[_LibraryInfo].runtime))
    return [DefaultInfo(runfiles = runfiles.merge_all([
        dep[DefaultInfo].default_runfiles
        for dep in ctx.attr.data + ctx.attr.deps + ctx.attr.forward
    ]))]

def _classpath(_ctx, dep):
    return describe.entry(name = dep.label, content = dep[_LibraryInfo].runtime)

def _data(ctx, dep):
    info = dep[DefaultInfo]
    return describe.entry(name = dep.label, content = ctx.runfiles(transitive_files = info.files).merge(info.default_runfiles))

def _skip(_ctx, _dep):
    return None

def _forward(_ctx, _dep):
    return "forward"

def _unexpected(_ctx, dep):
    fail("unexpected fallback for {}".format(dep.label))

def _describe_consumer(_target, _ctx):
    return describe.node(merge_from = [
        "deps",
        describe.merge_from("associates", on_described = _classpath, fallback = _unexpected),
        describe.merge_from("data", on_described = _data, fallback = "synthesize"),
        describe.merge_from("ignored", on_described = _skip, fallback = "synthesize"),
        describe.merge_from("forward", on_described = _forward, fallback = _unexpected),
    ])

consumer_describer = describe.make_describer_rule(describe = _describe_consumer)

consumer = rule(
    implementation = _consumer_impl,
    attrs = {
        "associates": attr.label_list(),
        "data": attr.label_list(allow_files = True),
        "deps": attr.label_list(),
        "forward": attr.label_list(),
        "ignored": attr.label_list(),
        "_aspect_rule_hints": attr.label_list(default = [Label(":consumer_description")]),
        "_runfiles_group_attrs": attr.string_list(default = ["deps", "associates", "data", "ignored", "forward"]),
    },
)

def _ownership_test_impl(ctx):
    original = ctx.attr.lib[RunfilesGroupIdentityInfo]
    unchanged = ctx.attr.forward[RunfilesGroupIdentityInfo]
    if unchanged.owned.to_list() != original.owned.to_list() or unchanged.shared.to_list() != original.shared.to_list():
        fail("forward must preserve both sets of original partials")
    for target in ctx.attr.replaced:
        info = target[RunfilesGroupIdentityInfo]
        pieces = info.shared.to_list()
        if info.owned or len(pieces) != 1 or pieces[0].name != ctx.attr.lib.label:
            fail("{}: expected one shared group named by the dependency".format(target.label))
        contributors = [key[0] for key in pieces[0].pieces.to_list()] or [pieces[0].contributor]
        if any([owner != ctx.attr.lib.label for owner in contributors]):
            fail("{}: unexpected contributors {}".format(target.label, contributors))
    return [AnalysisTestResultInfo(success = True, message = "")]

ownership_test = rule(
    implementation = _ownership_test_impl,
    analysis_test = True,
    attrs = {
        "forward": attr.label(aspects = [runfiles_groups_identity_aspect]),
        "lib": attr.label(aspects = [runfiles_groups_identity_aspect]),
        "replaced": attr.label_list(aspects = [runfiles_groups_identity_aspect]),
    },
)
