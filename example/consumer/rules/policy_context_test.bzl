"""Verify a policy declared in a differently mapped external module."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("@rules_runfiles_group//runfiles_group:providers.bzl", "RunfilesGroupBucketInfo", "RunfilesGroupPolicyInfo")

def _impl(ctx):
    env = unittest.begin(ctx)
    program = ctx.attr.policy[RunfilesGroupPolicyInfo].operations[0]["selector"]["include"]
    asserts.equals(env, ["tree", Label("@policy_context//foo:missing").repo_name, "foo", "__subpackages__"], program[0])
    asserts.equals(env, ["tree", Label("@bazel_skylib//:missing").repo_name, "", "__policy_anchor__"], program[1])
    asserts.equals(env, ["exact", Label("@policy_context//:missing").repo_name, "", "local"], program[2])
    asserts.true(env, program[0][1] != Label("//foo:missing").repo_name)
    bucket = ctx.attr.bucket[RunfilesGroupBucketInfo]
    includes = bucket.include.to_list()
    asserts.equals(env, "depset", type(bucket.include))
    asserts.true(env, ("exact", Label("//src:adder").repo_name, "src", "adder") in includes)
    asserts.true(env, ("tree", Label("@policy_context//foo:x").repo_name, "foo", "__subpackages__") in includes)
    asserts.equals(env, Label("@policy_context//foo:x").repo_name, bucket.exclude.to_list()[0][1])
    return unittest.end(env)

policy_context_test = unittest.make(_impl, attrs = {"bucket": attr.label(default = Label("//src:imported_bucket")), "policy": attr.label(default = Label("@policy_context//:policy"))})
