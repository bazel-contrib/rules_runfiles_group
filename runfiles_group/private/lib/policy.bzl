"""Apply grouping policies at the consuming target, without walking files."""

load("@hash63.bzl", "hash63")
load(":limit.bzl", "limit")
load(":names.bzl", "described_name", "name_str", "sort_key")
load(":partial.bzl", "combine", "derive")
load(":resolve.bzl", "disjoint_inputs", "make_merged")
load(":resolved.bzl", "make_resolved", "raise_executable_group")
load(":selector.bzl", "index_selector", "matches")

def _description(policy, index, operation):
    if operation["kind"] == "bucket":
        selection = operation["name"]
    else:
        selection = "include = {}".format(operation["include"])
        if operation["exclude"]:
            selection += ", exclude = {}".format(operation["exclude"])
    return "{} operation {} ({} {})".format(policy.owner, index + 1, operation["kind"], selection)

def _single_group(ctx, ops, subset):
    # Combine metadata like same-name contributions. No pair selection, rank
    # partitioning or intermediate handles are needed for a single output.
    parts = subset.groups
    if len(parts) == 1:
        return subset
    metadata = parts[0]
    for part in parts[1:]:
        weight = None if metadata.weight == None and part.weight == None else (metadata.weight or 0) + (part.weight or 0)
        metadata = combine(metadata, part, weight)
    group = make_merged(ctx, ops, metadata.name, disjoint_inputs(parts), metadata, metadata.weight)
    return make_resolved(
        {group.name: group},
        group.name if subset.executable_group != None else None,
        members = {group.name: tuple([member for part in parts for member in subset.members[part.name]])},
    )

def apply_policy(ctx, ops, resolved, policy, *, default_weight = 0, executable_group_last = True):
    """Apply compiled operations and retain protection for subsequent limit calls.

    All matching precedes mutation. Callbacks return instructions, never handles.
    Only buckets with a count target use the weighted merge planner.

    Args:
        ctx: Consuming rule or aspect context, passed to merge operations.
        ops: Packager operations, or deferred operations during finalize.
        resolved: The incoming resolved groups and their root-only metadata.
        policy: RunfilesGroupPolicyInfo with compiled instructions.
        default_weight: Effective weight for groups without weight estimates.
        executable_group_last: Whether executable ordering raises its rank.

    Returns:
        Resolved groups with protection, original membership, and report details.
    """
    operations = list(policy.operations)
    if policy.callback != None:
        operations.extend(policy.callback(resolved, policy.data))
    if not operations:
        return resolved
    selected = []
    trace = list(resolved.trace)
    explicit = {}
    repo_matches = {}
    for operation in operations:
        kind = operation["kind"]
        if kind not in ["override", "exclude", "bucket", "keep", "by_repo"]:
            fail("unknown policy operation: " + operation["kind"])

        match_all = kind == "bucket" and operation.get("match_all", False)
        selector = index_selector(operation["selector"], match_all = match_all)
        names = []
        for group in resolved.groups:
            name = group.name
            if kind in ("bucket", "keep", "by_repo") and name in resolved.protected:
                continue
            if kind == "by_repo" and type(name) != "Label":
                continue
            if matches(selector, name):
                names.append(name)
        if kind == "by_repo":
            repo_matches.update({name: True for name in names})
        elif kind in ("bucket", "keep", "exclude") and not match_all:
            explicit.update({name: True for name in names})
        selected.append(names)

    # Explicit selections take priority even when declared after by_repo.
    for i, operation in enumerate(operations):
        if operation["kind"] == "by_repo":
            selected[i] = [name for name in selected[i] if name not in explicit]
        elif operation.get("match_all", False):
            selected[i] = [name for name in selected[i] if name not in explicit and name not in repo_matches]
        names = selected[i]
        description = _description(policy, i, operation)
        if operation.get("require_match", False) and not names:
            fail("{} matched no groups".format(description))
        trace.append(struct(operation = description, matches = tuple(names)))

    by_name = dict(resolved.by_name)
    protected = dict(resolved.protected)
    members = dict(resolved.members)
    bucket_names = dict(resolved.bucket_names)
    executable = resolved.executable_group
    for operation, names in zip(operations, selected):
        if operation["kind"] == "override":
            for name in names:
                by_name[name] = derive(by_name[name], **operation["metadata"])
    for operation, names in zip(operations, selected):
        if operation["kind"] == "exclude":
            if executable in names:
                fail("policy {} cannot exclude executable group {}".format(policy.owner, described_name(executable)))
            for name in names:
                by_name.pop(name, None)
                protected.pop(name, None)
                members.pop(name, None)
                bucket_names.pop(name, None)
    if executable_group_last:
        by_name = raise_executable_group(by_name, executable)

    claimed = {}
    batches = []
    seen_buckets = {}
    for i, operation in enumerate(operations):
        kind = operation["kind"]
        if kind not in ["bucket", "keep"]:
            continue
        description = _description(policy, i, operation)
        names = [name for name in selected[i] if name in by_name]
        for name in names:
            if name in claimed:
                fail("{} matches both {} and {}".format(described_name(name), claimed[name], description))
            claimed[name] = description
        if kind == "keep":
            for name in names:
                protected[name] = description
        else:
            if operation["name"] in seen_buckets:
                fail("duplicate bucket name: " + operation["name"])
            seen_buckets[operation["name"]] = True
            display = operation.get("display_name", operation["name"])
            batches.append((operation["name"], display, names, operation["max_groups"], description))

    repo_claimed = {}
    for i, operation in enumerate(operations):
        if operation["kind"] != "by_repo":
            continue
        description = _description(policy, i, operation)
        repos = {}
        for name in selected[i]:
            if name not in by_name:
                continue
            if name in repo_claimed:
                fail("{} matches both {} and {}".format(described_name(name), repo_claimed[name], description))
            repo_claimed[name] = description
            group = by_name[name]
            key = (name.repo_name, group.rank, group.merge_affinity if operation["preserve_affinity"] else "")
            repos.setdefault(key, []).append(name)
        for key in sorted(repos):
            # Shorten canonical extension repo names only for presentation.
            # Selection and partitioning always use the complete repository key.
            short = key[0].rstrip("+").rsplit("+", 1)[-1] or "main"
            batches.append(("repo/" + json.encode(key), "repo#" + short, repos[key], 1, description))

    budgets = list(resolved.budgets)
    for bucket, display, names, maximum, description in batches:
        if not names:
            continue
        subset = make_resolved(
            {name: by_name[name] for name in names},
            executable if executable in names else None,
            members = {name: members[name] for name in names},
        )
        if maximum == None:
            limited = _single_group(ctx, ops, subset)
        else:
            limited = limit(ctx, ops, subset, max_groups = maximum, default_weight = default_weight, executable_group_last = False)
        for budget in limited.budgets:
            budgets.append(struct(scope = description, **{field: getattr(budget, field) for field in dir(budget) if field not in ["to_json", "to_proto"]}))
        for name in names:
            by_name.pop(name)
            protected.pop(name, None)
            members.pop(name)
        for index, group in enumerate(limited.groups):
            # A bucket identity is explicitly named, never a representative Label.
            new_name = "policy#{}#{}#{}".format(policy.owner, json.encode(bucket), index)
            if new_name in by_name:
                fail("policy output name collides with an existing group: " + new_name)
            by_name[new_name] = derive(group, name = new_name)
            protected[new_name] = description
            bucket_names[new_name] = display
            members[new_name] = limited.members[group.name]
            if group.name == limited.executable_group:
                executable = new_name
    return make_resolved(by_name, executable, executable_group_last, protected = protected, members = members, bucket_names = bucket_names, trace = trace, budgets = budgets)

def _identity(name):
    return dict(type = "label" if type(name) == "Label" else "named", name = name_str(name))

def _reported_groups(resolved):
    # Index actual outputs, including rank/affinity splits and equally named
    # buckets from different packages. Preserve the planner's numeric order.
    by_base = {}
    for name, base in resolved.bucket_names.items():
        by_base.setdefault(base, []).append(name)
    displays = {}
    for base, names in by_base.items():
        for i, name in enumerate(names):
            displays[name] = base if len(names) == 1 else "{}#{}".format(base, i)

    groups = []
    for group in resolved.groups:
        members = [_identity(name) for name in sorted(resolved.members[group.name], key = sort_key)]
        display = displays.get(group.name)
        if display == None:
            # Label spellings and named groups have disjoint prefixes. hash63
            # frames each argument, so separators in names are unambiguous.
            display = name_str(group.name) if len(members) == 1 else "merged#%x" % hash63(*[m["name"] for m in members])
        groups.append(dict(
            display_name = display,
            identity = _identity(group.name),
            members = members,
            weight = group.weight,
            rank = group.rank,
            merge_affinity = group.merge_affinity,
            do_not_merge = group.do_not_merge,
            protected_by = resolved.protected.get(group.name),
            executable = group.name == resolved.executable_group,
        ))
    return groups

def policy_report(resolved):
    """Return JSON-ready membership and budget diagnostics, without file paths."""
    return dict(
        groups = _reported_groups(resolved),
        matches = [dict(operation = step.operation, groups = [_identity(name) for name in step.matches]) for step in resolved.trace],
        budgets = resolved.budgets,
    )
