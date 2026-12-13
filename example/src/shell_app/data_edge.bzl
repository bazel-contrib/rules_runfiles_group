"""Compare an edge description with the actual runfiles of rules_shell's sh_binary."""

load("@rules_runfiles_group//runfiles_group:describe.bzl", "describe")

def _plugin_description(target, ctx):
    return describe.node(add = [describe.entry(name = ctx.label, content = target[DefaultInfo].default_runfiles)])

plugin_describer = describe.make_describer_rule(describe = _plugin_description)

def _plugin_impl(ctx):
    info = ctx.attr.plugin[DefaultInfo]
    return [DefaultInfo(files = info.files, runfiles = info.default_runfiles)]

described_plugin = rule(
    implementation = _plugin_impl,
    attrs = {
        "plugin": attr.label(),
        "_aspect_rule_hints": attr.label_list(default = [Label(":plugin_description")]),
        "_runfiles_group_attrs": attr.string_list(default = []),
    },
)

def _data(ctx, dep):
    info = dep[DefaultInfo]
    content = info.default_runfiles
    if ctx.rule.attr.include_files:
        content = content.merge(ctx.runfiles(transitive_files = info.files))
    return describe.entry(name = dep.label, content = content)

def _shell_description(_target, ctx):
    return describe.node(
        add = [describe.entry(name = ctx.label, content = ctx.rule.attr.binary[DefaultInfo].files)],
        merge_from = [describe.merge_from("data", fallback = _data, on_described = _data)],
    )

shell_describer = describe.make_describer_rule(describe = _shell_description)

def _shell_impl(ctx):
    return [DefaultInfo(runfiles = ctx.attr.binary[DefaultInfo].default_runfiles)]

shell_description = rule(
    implementation = _shell_impl,
    attrs = {
        "binary": attr.label(),
        "data": attr.label_list(),
        "include_files": attr.bool(),
        "_aspect_rule_hints": attr.label_list(default = [Label(":shell_description")]),
        "_runfiles_group_attrs": attr.string_list(default = ["data"]),
    },
)
