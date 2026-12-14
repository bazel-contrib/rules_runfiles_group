"""The rule side: node(), merge_from() and the describer rule."""

load(
    "//runfiles_group/private/lib:constants.bzl",
    "FUNCTION_TYPE",
    "LABEL_TYPE",
    "LIST_TYPE",
    "STRING_TYPE",
    "STRUCT_TYPE",
    "TUPLE_TYPE",
)
load("//runfiles_group/private/lib:entry.bzl", "check_entry")
load("//runfiles_group/private/lib:names.bzl", "check_name")
load("//runfiles_group/private/lib:partial.bzl", "check_overrides")
load("//runfiles_group/private/providers:runfiles_group_describer_info.bzl", "RunfilesGroupDescriberInfo")

_FALLBACKS = ["ignore", "synthesize"]

def synthesize(*, name, **metadata):
    """Name and annotate only an opaque dependency's synthesized group."""
    check_name("describe.synthesize", name)
    check_overrides("describe.synthesize", metadata)
    return struct(synthesized = dict(metadata, name = name))

def make_merge_from(attr = None, *, toolchain = None, fallback = "ignore", on_described = None, into = None, regroup = None, **overrides):
    """Describes one attribute or toolchain whose runfiles groups a target merges in.

    Renaming, regrouping and overriding flatten the attribute's partials, which is
    O(their whole subtree) for this target. Reserve them for targets that sit near
    the top of a graph -- binaries, not libraries. Without them, forwarded
    partials are merged in by reference.

    Args:
        attr: Name of the attribute. If the rule has _runfiles_group_attrs, it
            MUST be listed there, because that is what the aspect walks. A rule
            without it has every attribute walked.
        toolchain: Instead of `attr`, the Label of a toolchain type the rule
            declares. It MUST be listed in the rule's _aspect_rule_hints, which
            is what the aspect walks. An optional toolchain that did not
            resolve contributes nothing.
        fallback: What a target in the attribute contributes when its rule does
            not describe its runfiles groups. "ignore" (the default) contributes
            nothing -- right for a ruleset's own dependency attributes, where such a
            target's DefaultInfo would claim its whole closure. "synthesize"
            contributes a group named by the dependency Label and holding its
            files and default runfiles. Use it for `data`-like attributes
            holding arbitrary targets and files. A module-level function
            (ctx, dep) -> RunfilesGroupInfo or None can synthesize the group
            itself. Use a custom fallback when the ruleset knows which files
            the dependency actually contributes at runtime, such as the
            transitive runtime jars of a foreign JVM rule. It runs on the merging
            target, with the aspect's ctx, for every dependency without a
            describer, files included; build the entry with
            describe.entry(), conventionally named dep.label. A toolchain
            is not a Target. Use "ignore", "synthesize" or describe.synthesize()
            to annotate only a synthesized fallback without altering described groups.
        on_described: Optional module-level function (ctx, dep) for attribute
            dependencies that describe their groups. Return "forward" to keep
            the usual groups, None to skip this edge, or one entry built with
            describe.entry() to replace the groups on this edge. Runs on
            the merging target before any relabeling. Without this function,
            described dependencies always forward their groups.
        into: Optional group name every incoming group is renamed to.
        regroup: Optional module-level def (partial, owner_label) -> dict | None,
            called once per incoming partial with the merging target's Label. A
            dict replaces any of name, kind, rank, do_not_merge, weight and
            merge_affinity; None keeps the partial unchanged. Mutually exclusive
            with `into`.
        **overrides: Metadata applied to every incoming group: any of kind, rank,
            do_not_merge, weight and merge_affinity. A regroup result wins over
            these.

    Returns:
        A struct, for describe.node(merge_from = [...]).
    """
    synthesized = getattr(fallback, "synthesized", None)
    if synthesized != None:
        fallback = "synthesize"
    if (attr == None) == (toolchain == None):
        fail("describe.merge_from: pass exactly one of attr and toolchain")
    if toolchain != None:
        if type(toolchain) != LABEL_TYPE:
            fail("describe.merge_from: toolchain must be the Label of a toolchain type, got ", repr(toolchain))
        where = "describe.merge_from(toolchain = {})".format(repr(toolchain))
        if fallback not in _FALLBACKS:
            fail("{}: fallback must be one of {}, got {}".format(where, _FALLBACKS, repr(fallback)))
    else:
        if type(attr) != STRING_TYPE or not attr:
            fail("describe.merge_from: attr must be a non-empty attribute name, got ", repr(attr))
        where = "describe.merge_from({})".format(repr(attr))
        if type(fallback) != FUNCTION_TYPE and fallback not in _FALLBACKS:
            fail("{}: fallback must be one of {} or a function, got {}".format(where, _FALLBACKS, repr(fallback)))
    if on_described != None:
        if toolchain != None:
            fail("{}: on_described requires an attribute".format(where))
        if type(on_described) != FUNCTION_TYPE:
            fail("{}: on_described must be a function, got {}".format(where, type(on_described)))
    if into != None:
        check_name(where + ": into", into)
        if regroup != None:
            fail("{}: into and regroup are mutually exclusive".format(where))
    if regroup != None and type(regroup) != FUNCTION_TYPE:
        fail("{}: regroup must be a function, got {}".format(where, type(regroup)))
    if "name" in overrides:
        fail("{}: use into = to rename incoming groups".format(where))
    check_overrides(where, overrides)
    return struct(
        attr = attr,
        toolchain = toolchain,
        where = where,
        synthesized = synthesized,
        fallback = fallback,
        on_described = on_described,
        into = into,
        regroup = regroup,
        overrides = overrides,
        relabels = into != None or regroup != None or len(overrides) > 0,
    )

# Marks a struct as the value of describe.node(), so aspect_step() can tell
# a describer that returned something else.
NODE_MARKER = "describe.node"

def make_node(*, add = [], merge_from = None, executable_group = None):
    """What a runfiles group describer returns: its own runfiles and its merge edges.

    Args:
        add: List of RunfilesGroupInfo, built with describe.entry(): the
            runfiles the target ITSELF adds -- its own sources, its own actions'
            outputs. Never a dependency's runfiles: those arrive through
            `merge_from`.
        merge_from: List of attribute names and/or describe.merge_from()
            values. A bare name means merge_from(name). None (the default) means
            every attribute in the rule's _runfiles_group_attrs, and nothing for
            a rule without it. Toolchains are only merged when named here.
        executable_group: The name of the group that should receive the
            executable and its supporting files, or None to let the packager
            decide. Only the root target's is used.

    Returns:
        A struct, for the describer to return.
    """
    if type(add) != LIST_TYPE and type(add) != TUPLE_TYPE:
        fail("describe.node: add must be a list of entries, got ", type(add))
    for entry in add:
        check_entry("describe.node", entry)
    specs = None
    if merge_from != None:
        specs = []
        seen = {}
        for spec in merge_from:
            if type(spec) == STRING_TYPE:
                spec = make_merge_from(spec)
            elif type(spec) != STRUCT_TYPE or not hasattr(spec, "relabels"):
                fail("describe.node: merge_from must hold attribute names or describe.merge_from() values, got ", type(spec))
            if spec.toolchain != None:
                if spec.toolchain in seen:
                    fail("describe.node: toolchain {} appears in merge_from twice".format(spec.toolchain))
                seen[spec.toolchain] = True
            else:
                if spec.attr in seen:
                    fail("describe.node: attribute '{}' appears in merge_from twice".format(spec.attr))
                seen[spec.attr] = True
            specs.append(spec)
    if executable_group != None:
        check_name("describe.node: executable_group", executable_group)
    return struct(
        marker = NODE_MARKER,
        add = add,
        merge_from = specs,
        executable_group = executable_group,
    )

def make_describer_rule(*, describe):
    """Makes the rule whose target a rule's _aspect_rule_hints holds.

    Args:
        describe: A module-level def (target, ctx) -> describe.node() or
            None. See RunfilesGroupDescriberInfo.

    Returns:
        A rule. Instantiate it once, next to the rule it describes.
    """
    if type(describe) != FUNCTION_TYPE:
        fail("describe.make_describer_rule: describe must be a function, got ", type(describe))
    return rule(
        implementation = lambda ctx: [RunfilesGroupDescriberInfo(describe = describe)],
        doc = "Holds the runfiles group describer of one rule. See RunfilesGroupDescriberInfo.",
    )
