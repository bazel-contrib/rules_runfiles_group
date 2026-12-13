"""Check data ownership through the same aspect and policy API as a packager."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("@rules_runfiles_group//runfiles_group:identity_packager.bzl", "RunfilesGroupIdentityInfo", "runfiles_groups_identity_aspect")
load("@rules_runfiles_group//runfiles_group:lib.bzl", "runfiles_groups")
load("@rules_runfiles_group//runfiles_group:providers.bzl", "RunfilesGroupPolicyInfo")

def _label(name):
    return ("label", str(Label(name)))

def _impl(ctx):
    env = unittest.begin(ctx)
    resolved = runfiles_groups.finalize(
        ctx,
        ctx.attr.binary[RunfilesGroupIdentityInfo],
        runfiles_groups.IDENTITY_OPS,
        aspect_hints = [],
        policy = ctx.attr.policy[RunfilesGroupPolicyInfo],
        max_groups = 1,
    )
    report = runfiles_groups.policy_report(resolved)

    # Compare typed memberships independent of group order and representative.
    actual = [
        sorted([(m["type"], m["name"]) for m in group["members"]])
        for group in report["groups"]
    ]
    expected = [
        [_label("//src:a.txt")],
        [_label("//src:assets_ui"), _label("//src:data_bundle"), _label("//src:data_generated.txt")],
        [_label("@policy_context//:external.txt")],
        [_label("//src:b.txt")],
        [("named", "starlark_runfiles_group#" + name) for name in ["entrypoint", "interpreter", "std"]],
    ]
    asserts.equals(env, sorted(expected), sorted(actual))

    # The bucket's //:external.txt resolves in the external module.
    filtered = runfiles_groups.finalize(
        ctx,
        ctx.attr.binary[RunfilesGroupIdentityInfo],
        runfiles_groups.IDENTITY_OPS,
        aspect_hints = [],
        policy = ctx.attr.exclusion,
    )
    removed = runfiles_groups.policy_report(filtered)["excluded"][0]["members"]
    asserts.equals(env, [_label("@policy_context//:external.txt")], [(m["type"], m["name"]) for m in removed])
    asserts.false(env, Label("@policy_context//:external.txt") in filtered.by_name)
    return unittest.end(env)

data_policy_test = unittest.make(_impl, attrs = {
    "binary": attr.label(aspects = [runfiles_groups_identity_aspect]),
    "policy": attr.label(providers = [RunfilesGroupPolicyInfo]),
    "exclusion": attr.label(providers = [RunfilesGroupPolicyInfo]),
})

def _report_output_impl(ctx):
    env = unittest.begin(ctx)
    outputs = ctx.attr.package[OutputGroupInfo].runfiles_groups.to_list()
    asserts.equals(env, ["adder.star", "literal_names_pkg.groups.json"], sorted([f.basename for f in outputs]))
    return unittest.end(env)

report_output_test = unittest.make(_report_output_impl, attrs = {
    "package": attr.label(providers = [OutputGroupInfo]),
})
