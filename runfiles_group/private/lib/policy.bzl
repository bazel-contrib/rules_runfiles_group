"""Apply grouping policies at the consuming target, without walking files."""

load(":limit.bzl", "limit")
load(":names.bzl", "described_name", "name_str", "sort_key")
load(":partial.bzl", "combine", "derive")
load(":resolve.bzl", "disjoint_inputs", "make_merged")
load(":resolved.bzl", "make_resolved", "raise_executable_group")
load(":selector.bzl", "index_selector", "matches")

def _description(policy, index, operation):
    if policy.ordered:
        return "{} {}".format(policy.owner, operation["name"])
    if "bucket" in operation:
        selection = operation["bucket"]
    elif operation["kind"] == "bucket":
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

def _matches_exclusion(resolved, name, operation, selector):
    # An earlier operation may have combined several groups. Only whole outputs
    # can be removed. Never infer ownership from a synthetic name.
    if "bucket" in operation and resolved.bucket_origins.get(name) == operation["bucket"]:
        return True
    if operation.get("match_all", False) and name in resolved.protected:
        return False
    members = resolved.members[name]
    if len(members) == 1:
        return matches(selector, members[0])
    count = 0
    for member in members:
        if matches(selector, member):
            count += 1
    if count and count != len(members):
        fail(("Cannot exclude {}: selects {} of {} members of {}. " +
              "Exclude the whole group or change the earlier grouping policy.").format(
            operation.get("bucket", "selection"),
            count,
            len(members),
            resolved.protected.get(name, described_name(name)),
        ))
    return count == len(members)

def _ordered_select(resolved, operations, policy):
    # Match original identities only. A negative pattern leaves an input
    # available to later entries. No operation can reclaim a dropped input.
    # Only an explicit drop may remove a protected output. The remainder
    # and later grouping entries must leave it intact.
    claimed = dict(resolved.protected)
    selections = []
    for op in operations:
        selector = index_selector(op["selector"], match_all = op.get("match_all", False))
        drop = op["kind"] == "exclude" and not op.get("match_all", False)
        names = []
        shadowed = {}
        for group in resolved.groups:
            name = group.name
            if op["kind"] == "by_repo" and type(name) != "Label":
                continue
            if drop:
                if _matches_exclusion(resolved, name, op, selector):
                    claimed[name] = op["name"]
                    names.append(name)
                continue
            if not matches(selector, name):
                continue
            if name in claimed:
                if op.get("require_match"):
                    shadowed[claimed[name]] = True
                continue
            claimed[name] = op["name"]
            names.append(name)
        if op.get("require_match") and not names:
            detail = " (already claimed by {})".format(", ".join(shadowed.keys())) if shadowed else ""
            fail("{} matched no groups{}".format(_description(policy, len(selections), op), detail))
        selections.append(names)
    return selections

def _select(resolved, operations, policy):
    if policy.ordered:
        return _ordered_select(resolved, operations, policy)

    # Evaluate every selector on the same incoming groups. Explicit exclusions
    # win, then buckets/keep, then by_repo, then remainder exclusions/buckets.
    selected = []
    excluded = {}
    explicit = {}
    repos = {}
    dropped_rest = {}
    for operation in operations:
        kind = operation["kind"]
        if kind not in ["override", "exclude", "bucket", "keep", "by_repo"]:
            fail("unknown policy operation: " + kind)
        remainder = operation.get("match_all", False)
        selector = index_selector(operation["selector"], match_all = remainder)
        names = []
        for group in resolved.groups:
            name = group.name
            if kind in ("bucket", "keep", "by_repo") and name in resolved.protected:
                continue
            if kind == "by_repo" and type(name) != "Label":
                continue
            if kind == "exclude" and "bucket" in operation:
                if not _matches_exclusion(resolved, name, operation, selector):
                    continue
            elif not matches(selector, name):
                continue
            names.append(name)
        if kind == "exclude":
            dest = dropped_rest if remainder else excluded
            dest.update({name: True for name in names})
        elif kind == "by_repo":
            repos.update({name: True for name in names})
        elif kind in ("bucket", "keep") and not remainder:
            explicit.update({name: True for name in names})
        selected.append(names)

    for i, operation in enumerate(operations):
        kind = operation["kind"]
        names = selected[i]
        if operation.get("match_all", False):
            names = [n for n in names if n not in excluded and n not in explicit and n not in repos]
            if kind != "exclude":
                names = [n for n in names if n not in dropped_rest]
        elif kind == "by_repo":
            names = [n for n in names if n not in excluded and n not in explicit]
        elif kind in ("bucket", "keep"):
            names = [n for n in names if n not in excluded]
        if operation.get("require_match", False) and not names:
            fail("{} matched no groups".format(_description(policy, i, operation)))
        selected[i] = names
    return selected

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
    selected = _select(resolved, operations, policy)
    trace = list(resolved.trace)
    by_name = dict(resolved.by_name)
    protected = dict(resolved.protected)
    members = dict(resolved.members)
    bucket_names = dict(resolved.bucket_names)
    declared = dict(resolved.declared)
    origins = dict(resolved.bucket_origins)
    executable = resolved.executable_group
    for operation, names in zip(operations, selected):
        if operation["kind"] == "override":
            for name in names:
                by_name[name] = derive(by_name[name], **operation["metadata"])
    for i, operation in enumerate(operations):
        names = selected[i]
        description = _description(policy, i, operation)
        removed = []
        if operation["kind"] == "exclude":
            if executable in names:
                if policy.ordered and operation.get("match_all"):
                    fail("{} cannot exclude executable group {}. Add it to groups when using rest = \"drop\".".format(description, described_name(executable)))
                fail("{} cannot exclude executable group {}".format(description, described_name(executable)))
            for name in names:
                # Overlapping exclusions are allowed. Credit each removal once.
                if name in by_name:
                    removed.extend(members.pop(name))
                    by_name.pop(name)
                    protected.pop(name, None)
                    bucket_names.pop(name, None)
                    declared.pop(name, None)
                    origins.pop(name, None)
        trace.append(struct(
            operation = description,
            matches = tuple(names),
            removed = tuple(removed),
            bucket = operation.get("bucket"),
        ))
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
        names = selected[i]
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
            batches.append((operation["name"], display, names, operation.get("max_groups"), description, operation.get("bucket")))

    repo_claimed = {}
    for i, operation in enumerate(operations):
        if operation["kind"] != "by_repo":
            continue
        description = _description(policy, i, operation)
        repos = {}
        for name in selected[i]:
            if name in repo_claimed:
                fail("{} matches both {} and {}".format(described_name(name), repo_claimed[name], description))
            repo_claimed[name] = description
            group = by_name[name]
            key = (name.repo_name, group.rank, group.merge_affinity if operation.get("preserve_affinity", True) else "")
            repos.setdefault(key, []).append(name)
        for key in sorted(repos):
            # Shorten canonical extension repo names only for presentation.
            # Selection and partitioning always use the complete repository key.
            short = key[0].rstrip("+").rsplit("+", 1)[-1] or "main"
            batches.append(("repo/" + json.encode(key), "repo#" + short, repos[key], 1, description, None))

    budgets = list(resolved.budgets)
    for bucket, display, names, maximum, description, origin in batches:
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
            if policy.ordered:
                declared[new_name] = True
            if origin != None:
                origins[new_name] = origin
            members[new_name] = limited.members[group.name]
            if group.name == limited.executable_group:
                executable = new_name
    return make_resolved(
        by_name,
        executable,
        executable_group_last,
        previous = resolved,
        protected = protected,
        members = members,
        bucket_names = bucket_names,
        declared = declared,
        bucket_origins = origins,
        trace = trace,
        budgets = budgets,
    )

def _identity(name):
    return dict(type = "label" if type(name) == "Label" else "named", name = name_str(name))

def default_group_hash(*names):
    """Hash the member names as one unambiguous string and return an unsigned 32-bit value."""
    return hash(json.encode(names)) & 0xffffffff

def output_names(resolved, *, hash_fn = default_group_hash):
    """Name the outputs shared by the packager and the report.

    Args:
        resolved: The final groups and their original members.
        hash_fn: Takes one string per sorted member and returns an integer.

    Returns:
        A map from internal identities to output names.
    """

    # Index actual outputs, including rank/affinity splits and equally named
    # buckets from different packages. Preserve the planner's numeric order.
    by_base = {}
    for name, base in resolved.bucket_names.items():
        by_base.setdefault(base, []).append(name)
    displays = {}
    for base, names in by_base.items():
        for i, name in enumerate(names):
            displays[name] = base if len(names) == 1 else "{}#{}".format(base, i)

    for group in resolved.groups:
        if group.name in displays:
            continue
        members = resolved.members[group.name]
        if len(members) == 1:
            displays[group.name] = name_str(group.name)
        else:
            # Stable across file edits and independent of the merge order.
            displays[group.name] = "merged#%x" % hash_fn(*[name_str(n) for n in sorted(members, key = sort_key)])
    return displays

def _reported_groups(resolved, displays):
    groups = []
    for group in resolved.groups:
        members = [_identity(name) for name in sorted(resolved.members[group.name], key = sort_key)]
        groups.append(dict(
            display_name = displays[group.name],
            identity = _identity(group.name),
            members = members,
            weight = group.weight,
            rank = group.rank,
            merge_affinity = group.merge_affinity,
            do_not_merge = group.do_not_merge,
            protected_by = resolved.protected.get(group.name),
            bucket = str(resolved.bucket_origins[group.name]) if group.name in resolved.bucket_origins else None,
            executable = group.name == resolved.executable_group,
        ))
    return groups

def policy_report(resolved, *, displays = None, hash_fn = default_group_hash):
    """Return JSON-ready membership and budget diagnostics, without file paths."""
    if displays == None:
        displays = output_names(resolved, hash_fn = hash_fn)
    return dict(
        groups = _reported_groups(resolved, displays),
        matches = [dict(operation = step.operation, groups = [_identity(name) for name in step.matches]) for step in resolved.trace],
        excluded = [dict(
            operation = step.operation,
            bucket = str(step.bucket) if step.bucket != None else None,
            members = [_identity(name) for name in sorted(step.removed, key = sort_key)],
        ) for step in resolved.trace if step.removed],
        budgets = resolved.budgets,
    )
