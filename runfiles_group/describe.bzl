"""Public API for rules that describe their runfiles groups.

Use describe.node to list direct contributions and runtime dependencies.
For consuming groups see //runfiles_group:packager.bzl.

    describe.entry(name, content, kind, rank, do_not_merge, weight, merge_affinity)
        Runfiles this target adds to one group. `content` is either a runfiles
        object or, for a group that is only files, the depset of File itself.
    describe.merge_from(attr, toolchain = , fallback = , on_described = , into = , regroup = , **metadata)
        Merge in the groups of the targets in one attribute, or of one toolchain.
        on_described(ctx, dep) may forward, skip or replace a described dependency.
    describe.node(add = , merge_from = , executable_group = )
        The final grouping for a single target and return value of the describer.
    describe.make_describer_rule(describe = )
        The rule whose single target a rule's _aspect_rule_hints holds.

    describe.KINDS / describe.DEFAULT_METADATA
        The closed set of `kind` values and the metadata a group has when its
        producer doesn't set it.
    describe.RANK_FOUNDATION / describe.RANK_SHARED_DEPS / describe.RANK_EXECUTABLE
        Recommended rank anchors (-1000, -100 and 0).

    describe.synthesize(name = , **metadata)
        A fallback that names and annotates an opaque dependency only.
    describe.union(ctx, contents)
        Combine direct runfiles or depsets while preserving links and empty files.
"""

load("//runfiles_group/private/lib:constants.bzl", "RANK_EXECUTABLE", "RANK_FOUNDATION", "RANK_SHARED_DEPS")
load("//runfiles_group/private/lib:content.bzl", "union_contents")
load("//runfiles_group/private/lib:describe.bzl", "make_describer_rule", "make_merge_from", "make_node", "synthesize")
load("//runfiles_group/private/lib:entry.bzl", "make_entry")
load("//runfiles_group/private/providers:runfiles_group_info.bzl", "DEFAULT_METADATA", "KINDS")

describe = struct(
    entry = make_entry,
    union = union_contents,
    synthesize = synthesize,
    merge_from = make_merge_from,
    node = make_node,
    make_describer_rule = make_describer_rule,
    KINDS = KINDS,
    DEFAULT_METADATA = DEFAULT_METADATA,
    RANK_FOUNDATION = RANK_FOUNDATION,
    RANK_SHARED_DEPS = RANK_SHARED_DEPS,
    RANK_EXECUTABLE = RANK_EXECUTABLE,
)
