"""Declare the outputs of a package and optionally share selections by label."""

load("//runfiles_group/private/lib:selector.bzl", "compile_selector")
load("//runfiles_group/private/providers:runfiles_group_bucket_info.bzl", "RunfilesGroupBucketInfo")
load("//runfiles_group/private/providers:runfiles_group_policy_info.bzl", "RunfilesGroupPolicyInfo")
load(":advanced.bzl", _bucket = "runfiles_group_bucket")

def _patterns(patterns):
    if type(patterns) != "list" or any([type(p) != "string" for p in patterns]):
        fail("expected a list of patterns")
    return (
        [p for p in patterns if not p.startswith("-")],
        [p[1:] for p in patterns if p.startswith("-")],
    )

def runfiles_group_bucket(name, *, patterns = [], includes = [], **kwargs):
    """Share patterns in their declaring repository's mapping.

    Args:
        name: Target name.
        patterns: Label patterns or named groups. Prefix a pattern with - to subtract it.
        includes: Other bucket labels. All exclusions apply to the combined selection.
        **kwargs: Common rule attributes such as visibility.
    """
    for option, replacement in [("include", "patterns"), ("exclude", "a '-' prefix in patterns"), ("deps", "includes")]:
        if option in kwargs:
            fail("{}: use {} instead of '{}' on runfiles_group_bucket".format(name, replacement, option))
    for option in ["max_groups", "require_match", "match_all"]:
        if option in kwargs:
            fail("{}: {} is not a selection option. Use the policy or advanced.bzl.".format(name, option))
    positive, negative = _patterns(patterns)
    _bucket(name, include = positive, exclude = negative, deps = includes, **kwargs)

def _selection(value, labels):
    if type(value) in ["string", "Label"]:
        # Resolve now, so a relative label and a fully qualified spelling of
        # the same target share a single attr.label_list dependency.
        label = native.package_relative_label(value) if type(value) == "string" else value
        return dict(index = labels.setdefault(label, len(labels)))
    positive, negative = _patterns(value)
    return dict(selector = compile_selector(positive, negative))

def _policy_impl(ctx):
    operations = json.decode(ctx.attr.entries)
    dropped = None
    assigned = {}
    for op in operations:
        op["require_match"] = ctx.attr.require_match
        if "index" in op:
            target = ctx.attr.selections[op.pop("index")]
            bucket = target[RunfilesGroupBucketInfo]
            if getattr(bucket, "match_all", False):
                fail("use rest instead of a match_all bucket")

            # Drop is always first. Compare resolved labels to catch aliases.
            if op["kind"] == "exclude":
                dropped = target.label
            elif target.label == dropped:
                fail("{}: {} appears in both drop and groups".format(ctx.label, dropped))
            elif target.label in assigned:
                fail("{}: {} selects both '{}' and '{}'. Use each bucket only once.".format(ctx.label, target.label, assigned[target.label], op["name"]))
            elif getattr(bucket, "max_groups", None) != None:
                fail("{}: {} sets max_groups. Use advanced.bzl to split a selection into multiple outputs.".format(ctx.label, target.label))
            else:
                assigned[target.label] = op["name"]
            op["require_match"] = ctx.attr.require_match or getattr(bucket, "require_match", False)
            op["bucket"] = target.label
            op["selector"] = dict(include = bucket.include, exclude = bucket.exclude)
        if op["selector"]["exclude"] and not op["selector"]["include"]:
            fail("{}: {} has only negative patterns".format(ctx.label, op["name"]))

    if ctx.attr.rest != "auto":
        operations.append(dict(
            kind = {"drop": "exclude", "one": "bucket", "by_repo": "by_repo"}[ctx.attr.rest],
            name = "rest",
            match_all = True,
            selector = dict(include = [], exclude = []),
        ))
    return [RunfilesGroupPolicyInfo(owner = ctx.label, operations = operations, ordered = True)]

_policy = rule(
    implementation = _policy_impl,
    attrs = {
        "entries": attr.string(mandatory = True),
        "selections": attr.label_list(providers = [RunfilesGroupBucketInfo]),
        "rest": attr.string(values = ["auto", "one", "by_repo", "drop"]),
        "require_match": attr.bool(),
    },
)

def runfiles_group_policy(name, *, groups = {}, drop = [], rest = "auto", require_match = False, **kwargs):
    """Assign each incoming group to at most one output.

    Args:
        name: Target name.
        groups: Ordered dict of output names to pattern lists or bucket labels.
            The first match wins. Each nonempty entry produces one protected output.
        drop: A pattern list or bucket label to omit before grouping.
        rest: How to handle unclaimed groups. One of auto, one, by_repo, drop.
            With drop, an executable group must be selected explicitly.
        require_match: Fail if a group or explicit drop claims nothing.
        **kwargs: Common rule attributes such as visibility.
    """
    if type(groups) != "dict":
        fail("groups must be a dictionary of output names to selections")
    labels = {}
    entries = []
    if drop != []:
        entries.append(dict(kind = "exclude", name = "drop", **_selection(drop, labels)))
    for key, value in groups.items():
        if type(key) != "string" or not key or (key == "rest" and rest == "one"):
            fail("expected a nonempty output name distinct from the remainder, got {}".format(repr(key)))
        entries.append(dict(kind = "bucket", name = key, **_selection(value, labels)))

    # Preserve order independently of JSON object key order and label sorting.
    _policy(name = name, entries = json.encode(entries), selections = labels.keys(), rest = rest, require_match = require_match, **kwargs)
