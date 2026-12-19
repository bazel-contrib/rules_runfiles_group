"""Selector, policy, configuration and budget regression tests."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts", "unittest")
load("//runfiles_group:advanced.bzl", "grouping", "runfiles_group_bucket", "runfiles_group_policy")
load("//runfiles_group:policy.bzl", bucket = "runfiles_group_bucket", layout = "runfiles_group_policy")
load("//runfiles_group:providers.bzl", "RunfilesGroupBucketInfo", "RunfilesGroupPolicyInfo")
load(":entry.bzl", "make_entry")
load(":finalize.bzl", "finalize")
load(":limit.bzl", "limit")
load(":packager.bzl", "packager_ops")
load(":partial.bzl", "make_partial")
load(":policy.bzl", "apply_policy", "policy_report")
load(":policy_attrs.bzl", "POLICY_ATTRS", "policy_from_ctx", "with_policy")
load(":resolved.bzl", "resolved_groups")
load(":selector.bzl", "compile_selector", "index_selector", "matches")

def _bucket(*, name, include, exclude = [], max_groups = None):
    # Low-level instruction fixture; public policies use bucket target labels.
    return dict(kind = "bucket", name = name, include = include, exclude = exclude, max_groups = max_groups)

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
    for pattern, label, expected in [
        ("//foo/...", "//foo:a", True),
        ("//foo/...", "//foo/bar:a", True),
        ("//foo/...", "//foobar:a", False),
        ("//foo:*", "//foo/bar:a", False),
        ("//foo:__pkg__", "//foo:a", True),
        ("//foo:__pkg__", "//foo/bar:a", False),
        ("//foo:__subpackages__", "//foo/bar:a", True),
        ("//foo:__subpackages__", "//foobar:a", False),
        ("//foo", "//foo:foo", True),
        ("@bazel_skylib//...", "@bazel_skylib//lib:sets", True),
        ("@bazel_skylib//...", "//lib:sets", False),
        (":local", "//runfiles_group/private/lib:local", False),
    ]:
        selector = compile_selector([pattern], resolve_label = Label)
        asserts.equals(env, expected, matches(index_selector(selector), Label(label)))
        asserts.false(env, matches(index_selector(selector), label))
    for pattern, name, expected in [
        ("ml*", "ml", True),
        ("ml*", "small", False),
        ("*foo*bar*", "xfooybarz", True),
        ("foo*foo", "foo", False),
        ("*", "any", True),
        ("ml", "ml2", False),
        ("a**b", "ab", True),
        ("a*b", "ac", False),
        (":local", ":local", True),
        ("assets (shared)", "assets", False),
        ("assets (shared)", "assets (shared)", True),
    ]:
        selector = compile_selector([pattern], resolve_label = Label)
        asserts.equals(env, expected, matches(index_selector(selector), name))
        asserts.false(env, matches(index_selector(selector), Label("//foo:ml")))
    selector = compile_selector(["//foo/...", "ml*", "//foo:a"], ["//foo/generated/...", "ml-debug"], Label)
    for name in [Label("//foo:a"), "ml-runtime"]:
        asserts.true(env, matches(index_selector(selector), name))
    for name in [Label("//foo/generated:x"), "ml-debug", "other"]:
        asserts.false(env, matches(index_selector(selector), name))
    asserts.false(env, matches(index_selector(compile_selector([], resolve_label = Label)), "anything"))
    asserts.false(env, matches(index_selector(compile_selector(["*"], resolve_label = Label)), Label("//foo:a")))

    # Exercise a large allow list with exact labels and distribution names.
    labels = ["//vendor:lib_{}".format(i) for i in range(2000)]
    distributions = ["pypi/pkg_{}".format(i) for i in range(2000)]
    indexed = index_selector(compile_selector(labels + distributions, ["pypi/pkg_1*"], Label))
    asserts.equals(env, 2000, len([label for label in labels if matches(indexed, Label(label))]))
    asserts.equals(env, 889, len([name for name in distributions if matches(indexed, name)]))
    return unittest.end(env)

_selector_test = unittest.make(_selector_impl)

def _policy(operations):
    return RunfilesGroupPolicyInfo(operations = [_compile(op) for op in operations], owner = Label(":test_policy"))

def _displays(result):
    return sorted([g["display_name"] for g in policy_report(result)["groups"]])

def _display_names_impl(ctx):
    env = unittest.begin(ctx)
    a = Label("//foo:a")
    b = Label("//foo:b")
    original = resolved_groups([_partial(a, 9), _partial(b, 1)])
    merged = limit(ctx, _OPS, original, max_groups = 1)
    report = policy_report(merged)["groups"][0]
    asserts.equals(env, {"type": "label", "name": str(a)}, report["identity"])
    expected = hash(json.encode([str(a), str(b)])) & 0xffffffff
    asserts.equals(env, "merged#%x" % expected, report["display_name"])
    asserts.equals(env, [str(a), str(b)], _displays(original))

    # Different representative, same members. A second limit also keeps the name.
    reversed_weights = resolved_groups([_partial(b, 9), _partial(a, 1)])
    other = limit(ctx, _OPS, reversed_weights, max_groups = 1)
    asserts.equals(env, [b], other.by_name.keys())
    asserts.equals(env, _displays(merged), _displays(other))
    asserts.equals(env, _displays(merged), _displays(limit(ctx, _OPS, merged, max_groups = 1)))

    def _custom_hash(*names):
        asserts.equals(env, (str(a), str(b)), names)
        return 0x123456789abcdef

    for result in [merged, other]:
        custom = policy_report(result, hash_fn = _custom_hash)
        asserts.equals(env, "merged#123456789abcdef", custom["groups"][0]["display_name"])
    different = resolved_groups([_partial(a, 9), _partial("runtime")])
    asserts.true(env, _displays(merged) != _displays(limit(ctx, _OPS, different, max_groups = 1)))

    # A negative Starlark hash keeps its high bit in the hexadecimal suffix.
    names = ["app", "runtime"]
    asserts.true(env, hash(json.encode(names)) < 0)
    named = resolved_groups([_partial(name) for name in names])
    asserts.equals(env, ["merged#ee24a6d5"], _displays(limit(ctx, _OPS, named, max_groups = 1)))

    # Repository boundaries can yield several outputs with the same short name.
    policy = _policy([grouping.by_repo(["//..."])])
    single = apply_policy(ctx, _OPS, original, policy)
    asserts.equals(env, ["repo#main"], _displays(single))
    split = resolved_groups([_partial(a, rank = -1), _partial(b)])
    asserts.equals(env, ["repo#main#0", "repo#main#1"], _displays(apply_policy(ctx, _OPS, split, policy)))

    # Advanced buckets retain identity order, even after the global limit.
    reverse = _policy([_bucket(name = "z", include = ["//foo:a"]), _bucket(name = "a", include = ["//foo:b"])])
    result = limit(ctx, _OPS, apply_policy(ctx, _OPS, original, reverse), max_groups = 1)
    asserts.equals(env, ["a", "z"], [g["display_name"] for g in policy_report(result)["groups"]])
    return unittest.end(env)

_display_names_test = unittest.make(_display_names_impl)

def _policies_impl(ctx):
    env = unittest.begin(ctx)
    a, b, c, d = [Label("//foo:" + n) for n in ["a", "b", "c", "d"]]
    original = resolved_groups([_partial(a, 10), _partial(b, 20), _partial(c, 1), _partial(d, 2)], executable_group = d)
    policy = _policy([
        _bucket(name = "stable", include = ["//foo:a", "//foo:b", "//foo:a"]),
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
    asserts.true(env, "stable" in _displays(again))
    asserts.equals(env, 4, len([member for g in policy_report(again)["groups"] for member in g["members"]]))

    # Explicit selection overrides repository grouping, and selectors do not see
    # new bucket names during the same policy application.
    repo = apply_policy(ctx, _OPS, original, _policy([
        grouping.keep(["//foo:a"]),
        grouping.by_repo(["//..."], preserve_affinity = False),
        grouping.override(["policy#*"], weight = 999),
    ]))
    asserts.equals(env, 2, repo.group_count)
    asserts.equals(env, 10, repo.by_name[a].weight)
    asserts.true(env, all([g.weight != 999 for g in repo.groups]))

    # An explicit count uses weights, leaving the largest input on its own.
    weighted = apply_policy(ctx, _OPS, original, _policy([
        _bucket(name = "weighted", include = ["//..."], max_groups = 2),
    ]))
    asserts.equals(env, 2, weighted.group_count)
    asserts.equals(env, ["weighted#0", "weighted#1"], _displays(weighted))
    asserts.equals(env, [a, c, d], sorted(weighted.by_name[weighted.executable_group].handle))
    asserts.true(env, (b,) in weighted.members.values())
    asserts.equals(env, [b, c, d], sorted(repo.trace[1].matches))

    constraints = resolved_groups([_partial(a, rank = -1), _partial(b), _partial(c, do_not_merge = True)])
    result = apply_policy(ctx, _OPS, constraints, _policy([_bucket(name = "all", include = ["//..."])]))
    asserts.equals(env, 1, result.group_count)
    asserts.equals(env, [a, b, c], sorted(result.groups[0].handle))
    asserts.equals(env, 3, result.groups[0].weight)
    result = apply_policy(ctx, _OPS, constraints, _policy([_bucket(name = "weighted", include = ["//..."], max_groups = 1)]))
    asserts.equals(env, 3, result.group_count)
    asserts.true(env, result.budgets[-1].unmet)
    result = apply_policy(ctx, _OPS, constraints, _policy([
        grouping.override(["//..."], rank = 0, do_not_merge = False),
        _bucket(name = "all", include = ["//..."], max_groups = 1),
    ]))
    asserts.equals(env, 1, result.group_count)
    result = apply_policy(ctx, _OPS, original, _policy([grouping.exclude(["//foo:a"])]))
    asserts.equals(env, [b, c, d], sorted(result.by_name))
    asserts.equals(env, original, apply_policy(ctx, _OPS, original, _policy([])))

    # A later packaging policy cannot absorb hint-protected outputs.
    kept = apply_policy(ctx, _OPS, original, _policy([grouping.keep(["//foo:a"])]))
    for op in [_bucket(name = "match_all", include = ["//..."]), grouping.by_repo(["//..."])]:
        result = apply_policy(ctx, _OPS, kept, _policy([op]))
        asserts.equals(env, 2, result.group_count)
        asserts.equals(env, kept.protected[a], result.protected[a])
        asserts.equals(env, [b, c, d], sorted(result.trace[-1].matches))
        asserts.equals(env, [b, c, d], sorted(result.by_name[result.executable_group].handle))
    named = resolved_groups([_partial("foo"), _partial("bar")])
    first = apply_policy(ctx, _OPS, named, _policy([_bucket(name = "first", include = ["foo"])]))
    second = apply_policy(ctx, _OPS, first, _policy([_bucket(name = "second", include = ["*"])]))
    asserts.equals(env, 2, second.group_count)
    asserts.equals(env, ("bar",), second.trace[-1].matches)
    result = apply_policy(ctx, _OPS, named, _policy([grouping.by_repo(["*"])]))
    asserts.equals(env, (), result.trace[0].matches)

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
        data = [_compile(_bucket(name = "all", include = ["//..."]))],
        owner = Label(":callback"),
    )
    result = finalize(recording_ctx, info, ops, aspect_hints = [], policy = policy, max_groups = 0)
    asserts.equals(env, ["all"], _displays(result))
    asserts.equals(env, 1, len(calls))
    asserts.equals(env, result.groups[0].name, calls[0])
    asserts.equals(env, [a, b, c, d], sorted(result.groups[0].handle))
    asserts.equals(env, result.groups[0].name, result.executable_group)
    asserts.true(env, result.budgets[-1].unmet)
    return unittest.end(env)

_planning_test = unittest.make(_planning_impl)

def _exclusions_impl(ctx):
    env = unittest.begin(ctx)
    a = Label("//foo:a")
    b = Label("//foo:b")
    foreign = Label("@bazel_skylib//lib:sets")
    parts = [
        _partial(a, do_not_merge = True),
        _partial(b),
        _partial(foreign),
        _partial("runtime"),
        _partial("debug"),
    ]
    info = struct(owned = depset(parts), shared = depset(), fallback = None, executable_group = b)
    calls = []
    ops = packager_ops(materialize = _materialize, merge = _record_merge)
    recording = struct(runfiles = ctx.runfiles, calls = calls)
    for hints in [[], [ctx.attr.hint]]:
        result = finalize(recording, info, ops, aspect_hints = hints, policy = ctx.attr.drop, max_groups = 1)
        asserts.equals(env, [(b,)], result.members.values())
        asserts.equals(env, b, result.executable_group)
        report = policy_report(limit(ctx, _OPS, result, max_groups = 0))
        removed = [m["name"] for op in report["excluded"] for m in op["members"]]
        asserts.equals(env, sorted([str(a), str(foreign), "runtime", "debug"]), sorted(removed))
        asserts.equals(env, str(ctx.attr.bucket.label), report["excluded"][0]["bucket"])
        asserts.equals(env, {}, result.bucket_origins)
        asserts.true(env, report["budgets"][-1].unmet)
    asserts.equals(env, [], calls)

    # The same bucket may have several protected outputs from a binary hint.
    hinted = finalize(ctx, info, _OPS, aspect_hints = [ctx.attr.hint], max_groups = 4)
    asserts.equals(env, [ctx.attr.bucket.label] * 2, hinted.bucket_origins.values())
    dropped = apply_policy(ctx, _OPS, hinted, ctx.attr.drop[RunfilesGroupPolicyInfo])
    asserts.equals(env, {}, dropped.bucket_origins)

    # Explicit exclusions beat a broader grouping selection and by_repo.
    for policy in [ctx.attr.overlap, ctx.attr.repo]:
        result = finalize(ctx, info, _OPS, aspect_hints = [], policy = policy)
        asserts.equals(env, [(b,)], result.members.values())
        asserts.equals(env, 1, len(result.protected))

    # Explicit and repository selections survive an excluded remainder.
    kept = finalize(ctx, info, _OPS, aspect_hints = [], policy = ctx.attr.allow, max_groups = 1)
    asserts.equals(env, [a, b], sorted([m for group in kept.members.values() for m in group]))
    asserts.equals(env, 2, kept.group_count)
    return unittest.end(env)

_exclusions_test = unittest.make(_exclusions_impl, attrs = {
    "bucket": attr.label(),
    "hint": attr.label(),
    "drop": attr.label(),
    "allow": attr.label(),
    "overlap": attr.label(),
    "repo": attr.label(),
})

def _invalid_impl(ctx):
    if ctx.attr.case == "attribute_collision":
        with_policy({"policy": None})
    elif ctx.attr.case == "multiple_hints":
        info = struct(owned = depset(), shared = depset(), fallback = None, executable_group = None)
        finalize(ctx, info, _OPS, aspect_hints = ctx.attr.hints)
    elif ctx.attr.case == "partial":
        original = resolved_groups([_partial(Label("//foo:a")), _partial(Label("//foo:b"))])
        combined = apply_policy(ctx, _OPS, original, ctx.attr.hints[0][RunfilesGroupPolicyInfo])
        apply_policy(ctx, _OPS, combined, ctx.attr.policy[RunfilesGroupPolicyInfo])
    elif ctx.attr.case in ["name_at", "name_slash"]:
        _partial("@bad" if ctx.attr.case == "name_at" else "/bad")
    elif ctx.attr.case == "named_repo":
        apply_policy(ctx, _OPS, resolved_groups([_partial("foo")]), _policy([grouping.by_repo(["foo"], require_match = True)]))
    elif ctx.attr.case == "drop_executable":
        exe = Label("//foo:app")
        original = resolved_groups([_partial(exe), _partial(Label("//foo:models"))], executable_group = exe)
        apply_policy(ctx, _OPS, original, ctx.attr.policy[RunfilesGroupPolicyInfo])
    elif ctx.attr.pattern:
        compile_selector([ctx.attr.pattern], resolve_label = Label)
    else:
        group = _partial(Label("//foo:a"))
        original = resolved_groups([group], executable_group = group.name)
        operations = {
            "overlap": [grouping.keep(["//..."]), _bucket(name = "all", include = ["//..."])],
            "exclude": [grouping.exclude(["//..."])],
            "unmatched": [grouping.keep(["//absent/..."], require_match = True)],
        }[ctx.attr.case]
        apply_policy(ctx, _OPS, original, _policy(operations))
    return []

_invalid = rule(implementation = _invalid_impl, attrs = dict(POLICY_ATTRS, pattern = attr.string(), case = attr.string(), hints = attr.label_list()))

def _failure_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.expect_failure(env, ctx.attr.message)
    return analysistest.end(env)

_failure_test = analysistest.make(_failure_impl, expect_failure = True, attrs = {"message": attr.string()})

_PolicyTestInfo = provider(doc = "Final groups for analysis assertions.", fields = ["resolved"])

def _configured_impl(ctx):
    groups = [_partial(Label("//foo:a")), _partial(Label("//foo:b"))]
    info = struct(owned = depset(groups), shared = depset(), fallback = None, executable_group = None)
    return [_PolicyTestInfo(resolved = finalize(ctx, info, _OPS, aspect_hints = ctx.attr.hints, max_groups = 1))]

_configured = rule(implementation = _configured_impl, attrs = dict(POLICY_ATTRS, hints = attr.label_list()))

def _configured_test_impl(ctx):
    env = analysistest.begin(ctx)
    result = analysistest.target_under_test(env)[_PolicyTestInfo].resolved
    asserts.equals(env, ctx.attr.count, result.group_count)
    if ctx.attr.check_exclusion:
        asserts.equals(env, [Label("//foo:b")], result.by_name.keys())
        asserts.equals(env, [str(Label("//foo:a"))], [m["name"] for op in policy_report(result)["excluded"] for m in op["members"]])
    if ctx.attr.check_bucket:
        asserts.equals(env, 1, len(result.protected))
        asserts.equals(env, [(Label("//foo:a"),)], [result.members[name] for name in result.protected])
        asserts.true(env, Label("//foo:b") in result.by_name)
    if ctx.attr.weight >= 0:
        asserts.equals(env, ctx.attr.weight, result.by_name[Label("//foo:a")].weight)
    return analysistest.end(env)

_configured_attrs = {"check_exclusion": attr.bool(), "count": attr.int(), "weight": attr.int(default = -1), "check_bucket": attr.bool()}
_configured_test = analysistest.make(_configured_test_impl, attrs = _configured_attrs)
_flag_test = analysistest.make(_configured_test_impl, config_settings = {str(Label("//runfiles_group:default_policy")): str(Label("//runfiles_group/private/lib:policy_tests_keep"))}, attrs = _configured_attrs)

_exclude_flag_test = analysistest.make(_configured_test_impl, config_settings = {str(Label("//runfiles_group:default_policy")): str(Label("//runfiles_group/private/lib:policy_tests_drop_a"))}, attrs = _configured_attrs)

_select_test = analysistest.make(_configured_test_impl, config_settings = {"//command_line_option:compilation_mode": "opt"}, attrs = _configured_attrs)

def _bucket_dependencies_impl(ctx):
    env = unittest.begin(ctx)
    bucket = ctx.attr.bucket[RunfilesGroupBucketInfo]
    asserts.equals(env, "depset", type(bucket.include))
    asserts.equals(env, "depset", type(bucket.exclude))
    asserts.equals(env, 2, len(bucket.include.to_list()))
    asserts.equals(env, 1, len(bucket.exclude.to_list()))
    asserts.equals(env, 2, bucket.max_groups)
    selector = dict(include = bucket.include.to_list(), exclude = bucket.exclude.to_list())
    asserts.true(env, matches(index_selector(selector), Label("//foo:a")))
    asserts.false(env, matches(index_selector(selector), Label("//foo:b")))
    return unittest.end(env)

_bucket_dependencies_test = unittest.make(_bucket_dependencies_impl, attrs = {"bucket": attr.label(providers = [RunfilesGroupBucketInfo])})

def _match_all_impl(ctx):
    env = unittest.begin(ctx)
    app = Label("//foo:a")
    local = Label("//other:main")
    external = Label("@bazel_skylib//lib:sets")
    original = resolved_groups([
        _partial(app),
        _partial(local),
        _partial(external, rank = -1, do_not_merge = True),
        _partial("runtime"),
        _partial("kept"),
        _partial("removed"),
        _partial("hint"),
    ], executable_group = local)
    incoming = apply_policy(ctx, _OPS, original, _policy([grouping.keep(["hint"])]))
    result = apply_policy(ctx, _OPS, incoming, ctx.attr.policy[RunfilesGroupPolicyInfo])
    rest = result.executable_group
    asserts.true(env, "match_all" in _displays(result))
    asserts.equals(env, 4, result.group_count)
    asserts.equals(env, 4, len(result.protected))
    asserts.equals(env, {local: True, external: True, "runtime": True}, {n: True for n in result.members[rest]})
    asserts.equals(env, {n: True for n in result.members[rest]}, {n: True for n in result.trace[-1].matches})
    asserts.false(env, "removed" in result.by_name)
    asserts.true(env, "kept" in result.by_name)
    asserts.true(env, "hint" in result.by_name)

    # Repository grouping wins over the catch-all even for external labels.
    repos = apply_policy(ctx, _OPS, original, ctx.attr.repos[RunfilesGroupPolicyInfo])
    asserts.equals(env, (external,), repos.trace[0].matches)
    asserts.false(env, external in repos.trace[-1].matches)
    asserts.equals(env, 2, repos.group_count)

    # Nothing remains after the explicit bucket, so no empty output is added.
    empty = apply_policy(ctx, _OPS, resolved_groups([_partial(app)]), ctx.attr.policy[RunfilesGroupPolicyInfo])
    asserts.equals(env, (), empty.trace[-1].matches)
    asserts.equals(env, 1, empty.group_count)
    return unittest.end(env)

_match_all_test = unittest.make(_match_all_impl, attrs = {
    "policy": attr.label(providers = [RunfilesGroupPolicyInfo]),
    "repos": attr.label(providers = [RunfilesGroupPolicyInfo]),
})

def _layout_impl(ctx):
    env = unittest.begin(ctx)
    app = Label("//app:main")
    settings = Label("//app/models:settings")
    weights = Label("//app/models:weights")
    original = resolved_groups([
        _partial(name)
        for name in [app, settings, weights, "wheel#jax", "wheel#numpy", "runtime", "extra"]
    ], executable_group = app)
    result = apply_policy(ctx, _OPS, original, ctx.attr.layout[RunfilesGroupPolicyInfo])
    result = limit(ctx, _OPS, result, max_groups = 3)
    report = policy_report(result)
    asserts.equals(env, ["z", "a", "models", "rest", "app"], [g["display_name"] for g in report["groups"]])
    asserts.equals(env, [["wheel#jax"], ["wheel#numpy"], [str(weights)], ["extra"], sorted([str(app), str(settings)])], [sorted([m["name"] for m in g["members"]]) for g in report["groups"]])
    asserts.true(env, report["groups"][-1]["executable"])
    asserts.true(env, report["budgets"][-1].unmet)
    asserts.equals(env, "runtime", report["excluded"][0]["members"][0]["name"])
    asserts.equals(env, str(ctx.attr.wheel.label), report["groups"][0]["bucket"])

    # A packaging policy replaces the hint. A hint replaces the workspace flag.
    hint = ctx.attr.layout
    default = ctx.attr._default_runfiles_group_policy
    asserts.equals(env, hint.label, policy_from_ctx(ctx, [hint]).label)
    asserts.equals(env, default.label, policy_from_ctx(ctx, [hint], default).label)
    asserts.equals(env, default.label, policy_from_ctx(ctx, [hint, default], default).label)
    asserts.equals(env, hint.label, policy_from_ctx(ctx, [ctx.attr.wheel, hint]).label)
    return unittest.end(env)

_layout_test = unittest.make(_layout_impl, attrs = dict(POLICY_ATTRS, layout = attr.label(), wheel = attr.label()))

def _external_bucket_impl(_ctx):
    # A provider from a ruleset that supplies only compiled selections.
    return [RunfilesGroupBucketInfo(include = depset([("named", "wheel#jax")]), exclude = depset())]

_external_bucket = rule(implementation = _external_bucket_impl)

def _stacked_impl(ctx):
    env = unittest.begin(ctx)
    a, b = Label("//foo:a"), Label("//foo:b")
    info = struct(owned = depset([_partial(a), _partial(b)]), shared = depset(), fallback = None, executable_group = None)

    # Finalization selects exactly one policy, even if a caller has already
    # resolved the hint or explicitly overrides multiple hints.
    hinted = finalize(ctx, info, _OPS, aspect_hints = [ctx.attr.hint], policy = ctx.attr.hint)
    asserts.equals(env, 1, len(hinted.trace))
    explicit = finalize(ctx, info, _OPS, aspect_hints = [ctx.attr.hint, ctx.attr.drop], policy = ctx.attr.rest)
    asserts.equals(env, [(a, b)], explicit.members.values())

    # Direct policy composition preserves protected groups unless a drop
    # explicitly selects their complete membership.
    for policy, count in [(ctx.attr.rest, 2), (ctx.attr.named, 2), (ctx.attr.drop, 1)]:
        resolved = apply_policy(ctx, _OPS, hinted, policy[RunfilesGroupPolicyInfo])
        resolved = limit(ctx, _OPS, resolved, max_groups = 1)
        asserts.true(env, (a,) in resolved.members.values())
        asserts.equals(env, count, resolved.group_count)
    for policy in [ctx.attr.by_bucket, ctx.attr.by_pattern]:
        result = apply_policy(ctx, _OPS, hinted, policy[RunfilesGroupPolicyInfo])
        asserts.equals(env, [(b,)], result.members.values())
        asserts.equals(env, {}, result.protected)
        asserts.equals(env, {}, result.bucket_names)
        asserts.equals(env, {}, result.bucket_origins)
        asserts.equals(env, (a,), result.trace[-1].removed)
    return unittest.end(env)

_stacked_test = unittest.make(_stacked_impl, attrs = {
    "hint": attr.label(),
    "rest": attr.label(),
    "named": attr.label(),
    "drop": attr.label(),
    "by_bucket": attr.label(),
    "by_pattern": attr.label(),
})

def policy_test_suite(name):
    """Declare unit and analysis tests, including expected analysis failures.

    Args:
        name: Name prefix and test suite target.
    """
    runfiles_group_bucket(name = name + "_leaf", include = ["//foo/..."], exclude = ["//foo:b"], max_groups = 7)
    runfiles_group_bucket(name = name + "_left", deps = [":" + name + "_leaf"])
    runfiles_group_bucket(name = name + "_right", deps = [":" + name + "_leaf"], include = ["//foo:b"])
    runfiles_group_bucket(name = name + "_composed", deps = [":" + name + "_left", ":" + name + "_right"], max_groups = 2)
    _bucket_dependencies_test(name = name + "_bucket_dependencies", bucket = ":" + name + "_composed")
    runfiles_group_policy(
        name = name + "_match_all_policy",
        operations = [grouping.keep(["kept"]), grouping.exclude(["removed"])],
        buckets = [":" + name + "_leaf", "//runfiles_group:match_all"],
    )
    runfiles_group_policy(
        name = name + "_match_all_repos",
        operations = [grouping.by_repo(["@bazel_skylib//..."])],
        buckets = ["//runfiles_group:match_all"],
    )
    _match_all_test(name = name + "_match_all", policy = ":" + name + "_match_all_policy", repos = ":" + name + "_match_all_repos")
    _display_names_test(name = name + "_display_names")
    _selector_test(name = name + "_selectors")
    _policies_test(name = name + "_operations")
    _planning_test(name = name + "_planning")
    tests = [name + "_display_names", name + "_match_all", name + "_bucket_dependencies", name + "_selectors", name + "_operations", name + "_planning"]
    wheel = ":" + name + "_wheel"
    _external_bucket(name = name + "_wheel")
    bucket(name = name + "_hub", includes = [wheel], patterns = ["wheel#numpy"])
    layout(
        name = name + "_layout",
        drop = ["runtime"],
        groups = {
            "z": wheel,
            "a": ":" + name + "_hub",
            "models": ["-//app/models:settings", "//app/models/..."],
            "app": ["//app/..."],
        },
        rest = "one",
        require_match = True,
    )
    _layout_test(name = name + "_layout_test", layout = ":" + name + "_layout", wheel = wheel)
    tests.append(name + "_layout_test")
    for suffix, groups, drop, rest, message in [
        ("shadow", {"first": ["//foo/..."], "second": ["//foo:app"]}, [], "auto", "already claimed by first"),
        ("omit_exe", {}, ["//foo:app"], "auto", "cannot exclude executable group"),
        ("rest_exe", {"models": ["//foo:models"]}, [], "drop", "Add it to groups"),
        ("missing_drop", {}, ["//absent/..."], "auto", "matched no groups"),
        ("negative", {"none": ["-//foo/..."]}, [], "auto", "only negative patterns"),
    ]:
        target = name + "_layout_" + suffix
        layout(name = target + "_policy", groups = groups, drop = drop, rest = rest, require_match = True, tags = ["manual"])
        _invalid(name = target, case = "drop_executable", policy = ":" + target + "_policy", tags = ["manual"])
        _failure_test(name = target + "_test", target_under_test = target, message = message)
        tests.append(target + "_test")
    failures = [
        ("//foo:all", "", "use :*"),
        ("@no_such_policy_repo//...", "", "unknown repository"),
        ("//foo::bar", "", "malformed label"),
        ("//foo/../bar:x", "", "malformed package"),
        ("//foo:", "", "malformed target"),
        ("/invalid", "", "label patterns must start with //"),
        ("", "name_at", "named groups must not start"),
        ("", "name_slash", "named groups must not start"),
        ("", "overlap", "matches both"),
        ("", "exclude", "cannot exclude executable"),
        ("", "named_repo", "matched no groups"),
        ("", "unmatched", "matched no groups"),
        ("", "attribute_collision", "attribute 'policy' already exists"),
    ]
    for i, (pattern, case, message) in enumerate(failures):
        target = name + "_invalid_" + str(i)
        _invalid(name = target, pattern = pattern, case = case, tags = ["manual"])
        _failure_test(name = target + "_test", target_under_test = target, message = message)
        tests.append(target + "_test")
    runfiles_group_policy(name = name + "_keep", operations = [grouping.keep(["//foo/..."])])
    runfiles_group_policy(name = name + "_hint", overrides = [grouping.override(["//foo:a"], weight = 3)])
    runfiles_group_policy(name = name + "_explicit", operations = [grouping.keep(["//foo/..."])], overrides = [grouping.override(["//foo:a"], weight = 7)])

    # The composed bucket protects a. The inherited exclusion leaves b outside,
    # so they cannot merge even with a total budget of one.
    runfiles_group_policy(name = name + "_assets", buckets = [":" + name + "_composed"])
    layout(name = name + "_all_remaining", rest = "one")
    layout(name = name + "_all_named", groups = {"all": ["*"]}, rest = "one")
    layout(name = name + "_omit_remaining", rest = "drop")
    layout(name = name + "_omit_composed", drop = ":" + name + "_composed")
    layout(name = name + "_omit_a", drop = ["//foo:a"])
    _stacked_test(
        name = name + "_stacked",
        hint = ":" + name + "_assets",
        rest = ":" + name + "_all_remaining",
        named = ":" + name + "_all_named",
        drop = ":" + name + "_omit_remaining",
        by_bucket = ":" + name + "_omit_composed",
        by_pattern = ":" + name + "_omit_a",
    )
    tests.append(name + "_stacked")
    _configured(name = name + "_with_bucket", policy = ":" + name + "_assets")
    _configured(name = name + "_default")
    _configured(name = name + "_auto", policy = "//runfiles_group:auto")
    _configured(name = name + "_precedence", hints = [":" + name + "_hint"], policy = select({"//conditions:default": ":" + name + "_explicit"}))
    native.config_setting(name = name + "_opt", values = {"compilation_mode": "opt"})
    _configured(name = name + "_select", policy = select({
        ":" + name + "_opt": ":" + name + "_keep",
        "//conditions:default": "//runfiles_group:auto",
    }))
    _select_test(name = name + "_select_test", target_under_test = name + "_select", count = 2)
    tests.append(name + "_select_test")
    for suffix, target, count, flag, weight in [
        ("composed_policy_test", "with_bucket", 2, False, -1),
        ("default_test", "default", 1, False, -1),
        ("flag_test", "default", 2, True, -1),
        ("auto_test", "auto", 1, True, -1),
        ("precedence_test", "precedence", 2, True, 7),
    ]:
        test = _flag_test if flag else _configured_test
        test(name = name + "_" + suffix, target_under_test = name + "_" + target, count = count, weight = weight, check_bucket = target == "with_bucket")
        tests.append(name + "_" + suffix)
    leaf = ":" + name + "_composed"
    payload = ":" + name + "_payload"
    rest = "//runfiles_group:match_all"
    runfiles_group_bucket(
        name = name + "_payload",
        deps = [leaf],
        include = ["@bazel_skylib//...", "runtime"],
        max_groups = 2,
        require_match = True,
    )
    runfiles_group_bucket(name = name + "_debug", include = ["debug", "//foo:a"])
    runfiles_group_bucket(name = name + "_both", include = ["//foo/..."])
    runfiles_group_policy(name = name + "_provide", buckets = [payload])
    exclusions = [payload, ":" + name + "_debug"]
    runfiles_group_policy(name = name + "_drop", exclude_buckets = exclusions)
    runfiles_group_policy(name = name + "_allow", buckets = [leaf], operations = [grouping.by_repo(["//foo/..."])], exclude_buckets = [rest])
    runfiles_group_policy(name = name + "_overlap", buckets = [":" + name + "_both"], exclude_buckets = exclusions)
    runfiles_group_policy(name = name + "_repo", operations = [grouping.by_repo(["//..."])], exclude_buckets = exclusions)
    _exclusions_test(
        name = name + "_exclusions",
        bucket = payload,
        hint = ":" + name + "_provide",
        drop = ":" + name + "_drop",
        allow = ":" + name + "_allow",
        overlap = ":" + name + "_overlap",
        repo = ":" + name + "_repo",
    )
    tests.append(name + "_exclusions")

    runfiles_group_policy(name = name + "_drop_a", exclude_buckets = [leaf])
    runfiles_group_policy(name = name + "_drop_select", exclude_buckets = select({
        ":" + name + "_opt": [leaf],
        "//conditions:default": [],
    }))
    _configured(name = name + "_drop_config", policy = ":" + name + "_drop_select")
    _select_test(name = name + "_drop_select_test", target_under_test = name + "_drop_config", count = 1, check_exclusion = True)
    _exclude_flag_test(name = name + "_drop_flag_test", target_under_test = name + "_default", count = 1, check_exclusion = True)
    tests.extend([name + "_drop_select_test", name + "_drop_flag_test"])

    runfiles_group_policy(name = name + "_conflict", buckets = [leaf], exclude_buckets = [leaf], tags = ["manual"])
    runfiles_group_policy(name = name + "_combine", buckets = [":" + name + "_both"])
    _invalid(name = name + "_partial", case = "partial", hints = [":" + name + "_combine"], policy = ":" + name + "_omit_a", tags = ["manual"])
    runfiles_group_bucket(name = name + "_missing", include = ["//missing/..."], require_match = True)
    runfiles_group_policy(name = name + "_strict", exclude_buckets = [":" + name + "_missing"])
    _configured(name = name + "_empty_exclusion", policy = ":" + name + "_strict", tags = ["manual"])
    layout(name = name + "_strict_drop", drop = ":" + name + "_missing")
    layout(name = name + "_strict_group", groups = {"missing": ":" + name + "_missing"})
    for mode in ["drop", "group"]:
        _configured(name = name + "_empty_" + mode, policy = ":" + name + "_strict_" + mode, tags = ["manual"])
    layout(name = name + "_weighted", groups = {"a": leaf}, tags = ["manual"])
    layout(name = name + "_drop_conflict", drop = wheel, groups = {"jax": name + "_wheel"}, tags = ["manual"])
    native.alias(name = name + "_wheel_alias", actual = wheel)
    layout(name = name + "_duplicate", groups = {"one": wheel, "two": ":" + name + "_wheel_alias"}, tags = ["manual"])
    _invalid(name = name + "_multiple_hints", case = "multiple_hints", hints = [":" + name + "_hint", "//runfiles_group:auto"], tags = ["manual"])
    runfiles_group_policy(name = name + "_drop_rest", exclude_buckets = [rest])
    _invalid(name = name + "_bad_rest", case = "drop_executable", policy = ":" + name + "_drop_rest", tags = ["manual"])
    for suffix, message in [
        ("multiple_hints", "expected at most one"),
        ("drop_conflict", "both drop and groups"),
        ("duplicate", "both 'one' and 'two'"),
        ("weighted", "max_groups"),
        ("empty_drop", "matched no groups"),
        ("empty_group", "matched no groups"),
        ("conflict", "both buckets and exclude_buckets"),
        ("partial", "selects 1 of 2 members"),
        ("bad_rest", "cannot exclude executable group"),
        ("empty_exclusion", "matched no groups"),
    ]:
        target = name + "_" + suffix
        _failure_test(name = target + "_test", target_under_test = target, message = message)
        tests.append(target + "_test")
    native.test_suite(name = name, tests = tests)
