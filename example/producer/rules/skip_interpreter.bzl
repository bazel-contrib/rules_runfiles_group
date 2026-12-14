"""Policy mixin excluding an interpreter supplied by the base image."""

load("@rules_runfiles_group//runfiles_group:policy.bzl", "runfiles_group_policy")

def skip_interpreter(name, **kwargs):
    """Declare an interpreter-exclusion policy usable as an aspect hint."""
    runfiles_group_policy(
        name = name,
        drop = ["starlark_runfiles_group#interpreter"],
        **kwargs
    )
