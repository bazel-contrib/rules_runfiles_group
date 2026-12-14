"""Check a custom packager on an executable without its own group."""

load("//runfiles_group:describe.bzl", "describe")
load("//runfiles_group:packager.bzl", "packager")

def _describe(_target, ctx):
    if ctx.rule.attr.deps:
        return describe.node(merge_from = ["deps"])
    return describe.node(add = [describe.entry(name = "fixture#runtime", content = depset())])

launcher_describer = describe.make_describer_rule(describe = _describe)

def _binary_impl(ctx):
    out = ctx.actions.declare_file(ctx.label.name)
    ctx.actions.write(out, "", is_executable = True)
    return [DefaultInfo(executable = out)]

launcher_binary = rule(
    implementation = _binary_impl,
    executable = True,
    attrs = {
        "deps": attr.label_list(),
        "_aspect_rule_hints": attr.label_list(default = [Label(":launcher_description")]),
        "_runfiles_group_attrs": attr.string_list(default = ["deps"]),
    },
)

_Info = provider(doc = "Custom handles from the aspect.", fields = packager.PACKAGER_INFO_FIELDS)

def _materialize(ctx, entry):
    if ctx.rule.attr.deps or entry.name != "fixture#runtime":
        fail("only the dependency's declared group should be materialized")
    return entry.name

def _merge(ctx, name, partials):
    if partials or name != ctx.attr.binary.label:
        fail("expected an empty launcher at the packaging root")
    return ("launcher", name)

_OPS = packager.packager_ops(materialize = _materialize, merge = _merge)

def _aspect_impl(target, ctx):
    return [_Info(**packager.aspect_step(target, ctx, _OPS, info = _Info))]

_aspect = aspect(implementation = _aspect_impl, attr_aspects = ["deps"], provides = [_Info])

def _launcher_test_impl(ctx):
    binary = ctx.attr.binary
    info = binary[_Info]
    if info.owned or [p.name for p in info.shared.to_list()] != ["fixture#runtime"]:
        fail("a parent must not inherit the launcher")
    plan = packager.plan_with_ops(ctx, binary, info, _OPS, max_groups = 1)
    if plan.executable_group != binary.label or [g.handle for g in plan.groups] != ["fixture#runtime", ("launcher", binary.label)]:
        fail("expected one launcher after the dependency")
    if not plan.budgets[-1].unmet:
        fail("the launcher must count against the budget")
    return [AnalysisTestResultInfo(success = True, message = "")]

launcher_test = rule(
    implementation = _launcher_test_impl,
    analysis_test = True,
    attrs = dict(packager.POLICY_ATTRS, binary = attr.label(aspects = [_aspect])),
)
