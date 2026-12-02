"""Selector, policy, configuration and budget regression tests."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts", "unittest")
load("//runfiles_group:policy.bzl", "grouping", "runfiles_group_policy")
load("//runfiles_group:providers.bzl", "RunfilesGroupPolicyInfo")
load(":entry.bzl", "make_entry")
load(":finalize.bzl", "finalize")
load(":limit.bzl", "limit")
load(":packager.bzl", "packager_ops")
load(":partial.bzl", "make_partial")
load(":policy.bzl", "apply_policy", "policy_report")
load(":policy_attrs.bzl", "POLICY_ATTRS", "policy_from_ctx")
load(":resolved.bzl", "resolved_groups")
load(":selector.bzl", "compile_selector", "matches")

def _compile(op):
    return grouping.compile(op, resolve_label = Label)

def _partial(name, weight = 1, rank = 0, do_not_merge = False, affinity = ""):
    entry = make_entry(name = name, content = depset(), weight = weight, rank = rank, do_not_merge = do_not_merge, merge_affinity = affinity)
    return make_partial(entry, contributor = name if type(name) == "Label" else Label("//pieces:" + name), handle = (name,))

def _merge(_ctx, _name, partials):
    # Flatten leaf handles. Tests assert exact preservation of distinct pieces.
    return tuple([piece for partial in partials for piece in partial.handle])

def _materialize(_ctx, entry):
    return (entry.name,)

_OPS = packager_ops(materialize = _materialize, merge = _merge)

def _selector_impl(ctx):
    env = unittest.begin(ctx)
    cases = [
        ("//foo/...", "//foo:a", True),
        ("//foo/...", "//foo/bar:a", True),
        ("//foo/...", "//foobar:a", False),
        ("//...", "//:root", True),
        ("//foo:*", "//foo:a", True),
        ("//foo:*", "//foo/bar:a", False),
        ("//foo:__pkg__", "//foo:a", True),
        ("//foo:__pkg__", "//foo/bar:a", False),
        ("//foo:__subpackages__", "//foo:a", True),
        ("//foo:__subpackages__", "//foo/bar:a", True),
        ("//foo:__subpackages__", "//foobar:a", False),
        ("//:__subpackages__", "//foo/bar:a", True),
        ("@bazel_skylib//:__subpackages__", "@bazel_skylib//lib:sets", True),
        ("@bazel_skylib//...", "@bazel_skylib//lib:sets", True),
        ("@bazel_skylib//...", "//lib:sets", False),
        ("//foo:a", "//foo:b", False),
        ("//foo", "//foo:foo", True),
        (":selector", "//runfiles_group/private/lib:selector", True),
        (":__pkg__", "//runfiles_group/private/lib:selector", True),
        ("//foo/... except //foo/generated/...", "//foo/generated:x", False),
        ("//foo/... except //foo/generated/...", "//foo:x", True),
        ("//foo:a union //foo:b intersect //foo:b", "//foo:a", False),
        ("//foo:a union (//foo:b intersect //foo:b)", "//foo:a", True),
        ('"//foo:union" union //foo:except', "//foo:union", True),
        ("((//foo:a))", "//foo:a", True),
    ]
    for expression, label, expected in cases:
        program = compile_selector(expression, Label)
        asserts.equals(env, expected, matches(program, Label(label)), expression + " / " + label)
        asserts.false(env, matches(program, label), "label patterns must not match string names")
    for pattern, name, expected in [
        ("ml*", "ml", True),
        ("ml*", "small", False),
        ("*foo*bar*", "xfooybarz", True),
        ("foo*foo", "foo", False),
        ("*", "any", True),
        ("ml", "ml2", False),
        ("a**b", "ab", True),
        ("a*b", "ac", False),
    ]:
        program = compile_selector("named({})".format(repr(pattern)), Label)
        asserts.equals(env, expected, matches(program, name))
        asserts.false(env, matches(program, Label("//foo:ml")))
    union = _compile(grouping.keep(["//foo:a", "//foo:a except //foo:a"]))["selector"]
    asserts.true(env, matches(union, Label("//foo:a")))
    asserts.false(env, matches(union, Label("//foo:b")))
    empty = _compile(grouping.keep([]))["selector"]
    asserts.false(env, matches(empty, Label("//foo:a")))
    asserts.false(env, matches(empty, "anything"))
    return unittest.end(env)

_selector_test = unittest.make(_selector_impl)

def _policy(operations):
    return RunfilesGroupPolicyInfo(operations = [_compile(op) for op in operations], owner = Label(":test_policy"))

def _policies_impl(ctx):
    env = unittest.begin(ctx)
    a, b, c, d = [Label("//foo:" + n) for n in ["a", "b", "c", "d"]]
    original = resolved_groups([_partial(a, 10), _partial(b, 20), _partial(c, 1), _partial(d, 2)], executable_group = d)
    policy = _policy([
        grouping.bucket(name = "stable", matches = ["//foo:a", "//foo:b", "//foo:a"]),
        grouping.override(["//foo:c"], weight = 3),
        grouping.override(["//foo:c"], weight = 4),
    ])
    grouped = apply_policy(ctx, _OPS, original, policy)
    asserts.equals(env, 3, grouped.group_count)
    asserts.equals(env, 4, grouped.by_name[c].weight)
    bucket = [g for g in grouped.groups if g.name in grouped.protected][0]
    asserts.equals(env, [a, b], sorted(bucket.handle))
    asserts.equals(env, "string", type(bucket.name))
    limited = limit(ctx, _OPS, grouped, max_groups = 1)
    asserts.equals(env, 2, limited.group_count)
    asserts.equals(env, bucket, limited.by_name[bucket.name])
    asserts.true(env, limited.budgets[-1].unmet)
    asserts.equals(env, [a, b, c, d], sorted([piece for g in limited.groups for piece in g.handle]))
    again = limit(ctx, _OPS, limited, max_groups = 0)
    asserts.equals(env, 2, again.group_count)
    asserts.equals(env, 4, len([member for g in policy_report(again)["groups"] for member in g["members"]]))

    # Explicit selection overrides repository grouping, and selectors do not see
    # new bucket names during the same policy application.
    repo = apply_policy(ctx, _OPS, original, _policy([
        grouping.keep(["//foo:a"]),
        grouping.by_repo(["//..."], preserve_affinity = False),
        grouping.override(['named("policy#*")'], weight = 999),
    ]))
    asserts.equals(env, 2, repo.group_count)
    asserts.equals(env, 10, repo.by_name[a].weight)
    asserts.true(env, all([g.weight != 999 for g in repo.groups]))

    constraints = resolved_groups([_partial(a, rank = -1), _partial(b), _partial(c, do_not_merge = True)])
    result = apply_policy(ctx, _OPS, constraints, _policy([grouping.bucket(name = "all", matches = ["//..."])]))
    asserts.equals(env, 3, result.group_count)
    asserts.true(env, result.budgets[-1].unmet)
    result = apply_policy(ctx, _OPS, constraints, _policy([
        grouping.override(["//..."], rank = 0, do_not_merge = False),
        grouping.bucket(name = "all", matches = ["//..."]),
    ]))
    asserts.equals(env, 1, result.group_count)
    result = apply_policy(ctx, _OPS, original, _policy([grouping.exclude(["//foo:a"])]))
    asserts.equals(env, [b, c, d], sorted(result.by_name))
    asserts.equals(env, original, apply_policy(ctx, _OPS, original, _policy([])))

    affinities = resolved_groups([_partial(a, affinity = "one"), _partial(b, affinity = "two")])
    for preserve, count in [(True, 2), (False, 1)]:
        result = apply_policy(ctx, _OPS, affinities, _policy([grouping.by_repo(["//..."], preserve_affinity = preserve)]))
        asserts.equals(env, count, result.group_count)
    return unittest.end(env)

_policies_test = unittest.make(_policies_impl)

def _record_merge(ctx, name, partials):
    ctx.calls.append(name)
    return _merge(ctx, name, partials)

def _callback(_resolved, data):
    return data

def _planning_impl(ctx):
    env = unittest.begin(ctx)
    calls = []
    recording_ctx = struct(runfiles = ctx.runfiles, calls = calls)
    ops = packager_ops(materialize = _materialize, merge = _record_merge)
    a, b, c = [Label("//foo:" + n) for n in ["a", "b", "c"]]

    # Fold a same-name collision, then bucket and limit without intermediate merges.
    # The callback uses explicit compiled data and must still result in one call.
    d = Label("//foo:d")
    extra = make_partial(_partial(a), contributor = d, handle = (d,))
    parts = [_partial(a), extra, _partial(b), _partial(c)]
    info = struct(owned = depset(parts), shared = depset(), fallback = None, executable_group = c)
    policy = RunfilesGroupPolicyInfo(
        callback = _callback,
        data = [_compile(grouping.bucket(name = "all", matches = ["//..."]))],
        owner = Label(":callback"),
    )
    result = finalize(recording_ctx, info, ops, aspect_hints = [], policy = policy, max_groups = 0)
    asserts.equals(env, 1, len(calls))
    asserts.equals(env, result.groups[0].name, calls[0])
    asserts.equals(env, [a, b, c, d], sorted(result.groups[0].handle))
    asserts.equals(env, result.groups[0].name, result.executable_group)
    asserts.true(env, result.budgets[-1].unmet)
    return unittest.end(env)

_planning_test = unittest.make(_planning_impl)

def _invalid_impl(ctx):
    if ctx.attr.expression:
        compile_selector(ctx.attr.expression, Label)
    else:
        group = _partial(Label("//foo:a"))
        original = resolved_groups([group], executable_group = group.name)
        operations = {
            "overlap": [grouping.keep(["//..."]), grouping.bucket(name = "all", matches = ["//..."])],
            "exclude": [grouping.exclude(["//..."])],
            "unmatched": [grouping.keep(["//absent/..."], require_match = True)],
        }[ctx.attr.case]
        apply_policy(ctx, _OPS, original, _policy(operations))
    return []

_invalid = rule(implementation = _invalid_impl, attrs = {"expression": attr.string(), "case": attr.string()})

def _failure_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.expect_failure(env, ctx.attr.message)
    return analysistest.end(env)

_failure_test = analysistest.make(_failure_impl, expect_failure = True, attrs = {"message": attr.string()})

_PolicyTestInfo = provider(doc = "The selected policy and final groups for analysis assertions.", fields = ["resolved", "policy"])

def _configured_impl(ctx):
    groups = [_partial(Label("//foo:a")), _partial(Label("//foo:b"))]
    info = struct(owned = depset(groups), shared = depset(), fallback = None, executable_group = None)
    selected = policy_from_ctx(ctx)
    return [_PolicyTestInfo(resolved = finalize(ctx, info, _OPS, aspect_hints = ctx.attr.hints, policy = selected, max_groups = 1), policy = selected.label)]

_configured = rule(implementation = _configured_impl, attrs = dict(POLICY_ATTRS, hints = attr.label_list()))

def _configured_test_impl(ctx):
    env = analysistest.begin(ctx)
    result = analysistest.target_under_test(env)[_PolicyTestInfo].resolved
    asserts.equals(env, ctx.attr.count, result.group_count)
    if ctx.attr.weight >= 0:
        asserts.equals(env, ctx.attr.weight, result.by_name[Label("//foo:a")].weight)
    return analysistest.end(env)

_configured_test = analysistest.make(_configured_test_impl, attrs = {"count": attr.int(), "weight": attr.int(default = -1)})
_flag_test = analysistest.make(_configured_test_impl, config_settings = {str(Label("//runfiles_group:default_policy")): str(Label("//runfiles_group/private/lib:policy_tests_keep"))}, attrs = {"count": attr.int(), "weight": attr.int(default = -1)})

_select_test = analysistest.make(_configured_test_impl, config_settings = {"//command_line_option:compilation_mode": "opt"}, attrs = {"count": attr.int(), "weight": attr.int(default = -1)})

def policy_test_suite(name):
    """Declare unit and analysis tests, including expected analysis failures.

    Args:
        name: Name prefix and test suite target.
    """
    _selector_test(name = name + "_selectors")
    _policies_test(name = name + "_operations")
    _planning_test(name = name + "_planning")
    tests = [name + "_selectors", name + "_operations", name + "_planning"]
    failures = [
        ("deps(//foo:a)", "", "unsupported function deps"),
        ("//foo:all", "", "use :*"),
        ("//foo:a union", "", "expected an operand"),
        ("(//foo:a", "", "unclosed parenthesis"),
        ("//foo:a)", "", "unmatched closing parenthesis"),
        ("named(foo)", "", "expected named"),
        ('named("unterminated)', "", "unterminated quote"),
        ("//foo:a //foo:b", "", "expected union"),
        ("@no_such_policy_repo//...", "", "unknown repository"),
        ("//foo::bar", "", "malformed label"),
        ("//foo/../bar:x", "", "malformed package"),
        ("//foo:", "", "malformed target"),
        ("", "overlap", "matches both"),
        ("", "exclude", "cannot exclude executable"),
        ("", "unmatched", "matched no groups"),
    ]
    for i, (expression, case, message) in enumerate(failures):
        target = name + "_invalid_" + str(i)
        _invalid(name = target, expression = expression, case = case, tags = ["manual"])
        _failure_test(name = target + "_test", target_under_test = target, message = message)
        tests.append(target + "_test")
    runfiles_group_policy(name = name + "_keep", buckets = [grouping.keep(["//foo/..."])])
    runfiles_group_policy(name = name + "_hint", overrides = [grouping.override(["//foo:a"], weight = 3)])
    runfiles_group_policy(name = name + "_explicit", buckets = [grouping.keep(["//foo/..."])], overrides = [grouping.override(["//foo:a"], weight = 7)])
    _configured(name = name + "_default")
    _configured(name = name + "_auto", runfiles_group_policy = "//runfiles_group:auto")
    _configured(name = name + "_precedence", hints = [":" + name + "_hint"], runfiles_group_policy = select({"//conditions:default": ":" + name + "_explicit"}))
    native.config_setting(name = name + "_opt", values = {"compilation_mode": "opt"})
    _configured(name = name + "_select", runfiles_group_policy = select({
        ":" + name + "_opt": ":" + name + "_keep",
        "//conditions:default": "//runfiles_group:auto",
    }))
    _select_test(name = name + "_select_test", target_under_test = name + "_select", count = 2)
    tests.append(name + "_select_test")
    for suffix, target, count, flag, weight in [
        ("default_test", "default", 1, False, -1),
        ("flag_test", "default", 2, True, -1),
        ("auto_test", "auto", 1, True, -1),
        ("precedence_test", "precedence", 2, True, 7),
    ]:
        test = _flag_test if flag else _configured_test
        test(name = name + "_" + suffix, target_under_test = name + "_" + target, count = count, weight = weight)
        tests.append(name + "_" + suffix)
    native.test_suite(name = name, tests = tests)
