"""Policy selection attributes for consuming rules only."""

load("//runfiles_group/private/providers:runfiles_group_policy_info.bzl", "RunfilesGroupPolicyInfo")

POLICY_ATTRS = {
    "policy": attr.label(
        providers = [RunfilesGroupPolicyInfo],
        doc = "Overrides the binary policy hint and workspace default. Use :auto to bypass both.",
    ),
    "_default_runfiles_group_policy": attr.label(default = Label("//runfiles_group:default_policy")),
}

def with_policy(attrs):
    """Add grouping attributes without overwriting a consumer's attributes.

    Args:
        attrs: Attribute definitions for the packaging rule.

    Returns:
        A new dictionary with the policy label and workspace default.
    """
    for name in POLICY_ATTRS:
        if name in attrs:
            fail("packager.with_policy: attribute '{}' already exists. Rename it or pass the grouping policy directly to packager.plan().".format(name))
    return dict(attrs, **POLICY_ATTRS)

def policy_from_ctx(ctx, hints = (), policy = None):
    """Select one policy from the explicit setting, root hint or workspace flag.

    Args:
        ctx: Consumer context. Only consumers with POLICY_ATTRS read the workspace default.
        hints: The binary's aspect_hints, including unrelated hints.
        policy: Optional policy passed directly to the planner.

    Returns:
        The explicit policy, the binary's sole policy hint, or the workspace default.
    """
    if policy != None:
        return policy
    attrs = getattr(ctx, "attr", None)
    default = getattr(attrs, "_default_runfiles_group_policy", None)
    if default != None and attrs.policy != None:
        return attrs.policy
    policies = [hint for hint in hints if RunfilesGroupPolicyInfo in hint]
    if len(policies) > 1:
        fail("{}: expected at most one runfiles grouping policy in aspect_hints".format(ctx.label))
    return policies[0] if policies else default
