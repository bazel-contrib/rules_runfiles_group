"""The resolved group set that finalize() returns and policies rebuild."""

load("//runfiles_group/private/lib:constants.bzl", "LABEL_TYPE")
load(
    "//runfiles_group/private/lib:names.bzl",
    "check_name",
    "described_name",
    "name_str",
    "sorted_name_strs",
)
load("//runfiles_group/private/lib:partial.bzl", "check_partial", "relabel")

def order_key(entry):
    # A module-level def, so sorted(key = order_key) allocates no function value
    # and no closure cell per call site. The name is wrapped in its form
    # discriminator so a Label and a string are never compared against each other.
    name = entry.name
    if type(name) == LABEL_TYPE:
        return (entry.rank, 0, name)
    return (entry.rank, 1, name)

def _rank(group):
    return group.rank

def ordered_groups(by_name, executable_group, executable_group_last, declared = None):
    """Order by rank, then layout declaration order or group identity.

    With executable_group_last, the executable group already holds the highest rank
    (see raise_executable_group), so moving it to the end keeps the rank order.

    Args:
        by_name: dict of group name to RunfilesGroupPartialInfo.
        executable_group: The name of the executable group, or None.
        declared: Ordered layout outputs. Advanced buckets use identity order.
        executable_group_last: Whether to move the executable group to the end.

    Returns:
        The list of RunfilesGroupPartialInfo, in order.
    """
    if declared:
        # Stable sort preserves declaration order within a rank. Automatic
        # groups follow declared outputs, in deterministic identity order.
        explicit = [by_name[name] for name in declared]
        others = sorted([g for name, g in by_name.items() if name not in declared], key = order_key)
        groups = sorted(explicit + others, key = _rank)
    else:
        groups = sorted(by_name.values(), key = order_key)
    if not executable_group_last or executable_group == None:
        return groups
    exe = by_name[executable_group]
    return [group for group in groups if group.name != executable_group] + [exe]

def raise_executable_group(by_name, executable_group):
    """Gives the executable group the highest rank among by_name's groups.

    The executable group then sorts after every other group, and still shares a
    rank with the groups at the top, so a group limit can merge it with them.

    Args:
        by_name: dict of group name to RunfilesGroupPartialInfo. Not modified.
        executable_group: The name of the executable group, or None.

    Returns:
        by_name, or a copy of it with the executable group re-ranked.
    """
    if executable_group == None:
        return by_name
    exe = by_name[executable_group]
    top = exe.rank
    for group in by_name.values():
        if group.rank > top:
            top = group.rank
    if top == exe.rank:
        return by_name
    by_name = dict(by_name)
    by_name[executable_group] = relabel(exe, {"rank": top})
    return by_name

def make_resolved(by_name, executable_group, executable_group_last = False, *, previous = None, protected = None, members = None, bucket_names = None, declared = None, bucket_origins = None, trace = None, budgets = None):
    """Rebuild the ordered result, inheriting unchanged metadata from previous.

    Args:
        by_name: Current partials keyed by group identity.
        executable_group: Identity that carries the executable, or None.
        executable_group_last: Whether to order the executable last.
        previous: Optional result supplying all omitted metadata. Pass an
            empty collection to clear a field.
        protected: Reasons to keep groups separate.
        members: Original identities represented by each group.
        bucket_names: Display names for grouped outputs.
        declared: Ordered policy outputs in declaration order.
        bucket_origins: Bucket label for each output selected by label.
        trace: Policy matches and exclusions.
        budgets: Group counts and limits.

    Returns:
        The ordered groups, indexes and metadata used by the next step.
    """
    if declared == None:
        declared = getattr(previous, "declared", {})
    if members == None:
        members = getattr(previous, "members", None)
    return struct(
        groups = ordered_groups(by_name, executable_group, executable_group_last, declared),
        by_name = by_name,
        executable_group = executable_group,
        group_count = len(by_name),
        protected = protected if protected != None else getattr(previous, "protected", {}),
        bucket_names = bucket_names if bucket_names != None else getattr(previous, "bucket_names", {}),
        declared = declared,
        bucket_origins = bucket_origins if bucket_origins != None else getattr(previous, "bucket_origins", {}),
        members = members if members != None else {name: (name,) for name in by_name},
        trace = tuple(trace) if trace != None else getattr(previous, "trace", ()),
        budgets = tuple(budgets) if budgets != None else getattr(previous, "budgets", ()),
    )

def resolved_groups(groups, *, executable_group = None):
    """Builds a resolved group set from a list of partials, ordered by (rank, name).

    Args:
        groups: List of RunfilesGroupPartialInfo. Names must be unique.
        executable_group: The name (Label or string) of the group carrying the
            executable, or None. It must name one of `groups`.

    Returns:
        struct(groups, by_name, executable_group).
    """
    by_name = {}
    for partial in groups:
        check_partial("packager.resolved", partial)
        if partial.name in by_name:
            fail("packager.resolved: duplicate group name '{}'".format(name_str(partial.name)))
        by_name[partial.name] = partial
    if executable_group != None:
        check_name("packager.resolved: executable_group", executable_group)
        if executable_group not in by_name:
            fail("packager.resolved: executable_group {} names no group. Present groups: {}".format(
                described_name(executable_group),
                sorted_name_strs(by_name),
            ))
    return make_resolved(by_name, executable_group)
