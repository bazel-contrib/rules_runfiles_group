"""Policy selection attributes for consuming rules only."""

load("//runfiles_group/private/providers:runfiles_group_policy_info.bzl", "RunfilesGroupPolicyInfo")

POLICY_ATTRS = {
    "runfiles_group_policy": attr.label(
        providers = [RunfilesGroupPolicyInfo],
        doc = "Grouping policy; unset follows the default_policy flag. :auto bypasses that default.",
    ),
    "_default_runfiles_group_policy": attr.label(default = Label("//runfiles_group:default_policy")),
}

def policy_from_ctx(ctx):
    """Select the explicit policy or workspace label flag in this configuration."""
    return ctx.attr.runfiles_group_policy or ctx.attr._default_runfiles_group_policy
