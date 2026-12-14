"""The identity packager: groups whose handles are the runfiles contents themselves.

It is the reference implementation of a packager and the fixture runfiles_group_analysis_test
checks producers with. A packager that builds real artifacts follows the same shape with
its own provider and its own ops.
"""

load("//runfiles_group/private/lib:aspect_step.bzl", "aspect_step")
load("//runfiles_group/private/lib:packager.bzl", "ATTR_ASPECTS", "IDENTITY_OPS", "PACKAGER_INFO_FIELDS", "TOOLCHAINS_ASPECTS")

RunfilesGroupIdentityInfo = provider(
    doc = """\
The identity packager's view of a target's runfiles groups. Each partial's handle
is a runfiles content value: read it with packager.files(handle) or
packager.runfiles(ctx, handle).

Most packagers should call packager.plan(ctx, binary).
""",
    fields = PACKAGER_INFO_FIELDS,
)

def _runfiles_groups_identity_aspect_impl(target, ctx):
    return [RunfilesGroupIdentityInfo(**aspect_step(
        target,
        ctx,
        IDENTITY_OPS,
        info = RunfilesGroupIdentityInfo,
    ))]

# Bazel 7 has no toolchains_aspects parameter, and walks no toolchains either.
_TOOLCHAINS_ASPECTS = {"toolchains_aspects": TOOLCHAINS_ASPECTS} if TOOLCHAINS_ASPECTS else {}

runfiles_groups_identity_aspect = aspect(
    implementation = _runfiles_groups_identity_aspect_impl,
    attr_aspects = ATTR_ASPECTS,
    provides = [RunfilesGroupIdentityInfo],
    doc = "Collects RunfilesGroupIdentityInfo from a target and everything its runfiles groups merge in.",
    **_TOOLCHAINS_ASPECTS
)
