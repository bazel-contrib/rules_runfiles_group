"""The root step: fold, apply policies, limit and order."""

load("//runfiles_group/private/lib:limit.bzl", "limit")
load("//runfiles_group/private/lib:names.bzl", "described_name", "sorted_name_strs")
load("//runfiles_group/private/lib:packager.bzl", "check_ctx", "check_ops", "packager_ops")
load("//runfiles_group/private/lib:policy.bzl", "apply_policy")
load("//runfiles_group/private/lib:resolve.bzl", "disjoint_inputs", "fold", "make_merged")
load("//runfiles_group/private/lib:resolved.bzl", "make_resolved", "raise_executable_group")
load("//runfiles_group/private/providers:runfiles_group_policy_info.bzl", "RunfilesGroupPolicyInfo")

def _plan_merge(_ctx, _name, partials):
    # Flatten only our pending merge plans, never producer content or ownership.
    inputs = []
    for part in partials:
        if getattr(part.handle, "_rgi_plan_marker", None) == _plan_merge:
            inputs.extend(part.handle.inputs)
        else:
            inputs.append(part)
    return struct(_rgi_plan_marker = _plan_merge, inputs = tuple(inputs))

def _unused_materialize(_ctx, _entry):
    fail("root merge planning cannot materialize producer entries")

_PLAN_OPS = packager_ops(materialize = _unused_materialize, merge = _plan_merge)

def _materialize_plan(ctx, ops, resolved, executable_group_last):
    groups = {}
    for group in resolved.groups:
        if getattr(group.handle, "_rgi_plan_marker", None) == _plan_merge:
            group = make_merged(ctx, ops, group.name, disjoint_inputs(group.handle.inputs), group, group.weight)
        groups[group.name] = group
    return make_resolved(
        groups,
        resolved.executable_group,
        executable_group_last,
        protected = resolved.protected,
        members = resolved.members,
        bucket_names = resolved.bucket_names,
        bucket_origins = resolved.bucket_origins,
        trace = resolved.trace,
        budgets = resolved.budgets,
    )

def finalize(ctx, info, ops, *, aspect_hints, policy = None, max_groups = None, default_weight = 0, merged_group_name = None, executable_group_last = True):
    """Turns a root target's packager info into its final, ordered groups.

    This is the only place in the protocol that flattens a whole closure, and it
    flattens partials -- one small record per (target, group) -- never files. Call
    it once per *consuming* target.

    `aspect_hints` is a mandatory keyword: with a default, the correct call and the
    call that silently ignores every user hint look identical. Pass the root's
    aspect_hints, or [].

    Args:
        ctx: The rule or aspect context, handed to ops.merge.
        info: The root target's packager provider (PACKAGER_INFO_FIELDS).
        ops: From runfiles_groups.packager_ops().
        aspect_hints: The root's aspect_hints (list of Targets), or [].
        policy: Optional RunfilesGroupPolicyInfo or policy Target, applied after binary hints.
        max_groups: If set, merge groups until at most this many remain. Merges
            stay within a rank and never touch a do_not_merge group, prefer pairs
            that share a merge_affinity ("" is the shared "no affinity" bucket),
            and then the two lightest by weight. The caller MUST check
            group_count: those constraints can make max_groups unreachable.
        default_weight: Weight to assume for groups whose weight is None.
        merged_group_name: Optional function
            (lighter_name, lighter_weight, heavier_name, heavier_weight) -> name
            naming a group merged for max_groups. The names it receives are in their
            original Label-or-string form. If None, the heavier group's name is kept.
        executable_group_last: If True, the executable group, which usually changes
            most often, comes last: after the policies it takes the highest rank
            of all present groups, so it still merges with the groups at that
            rank, and it sorts after them. If False, it is ordered like any other
            group.

    Returns:
        struct(groups, by_name, executable_group, group_count). `groups` are
        RunfilesGroupPartialInfo ordered by (rank, name), with the executable group
        last if executable_group_last; executable_group, if not None, names one of
        them. A root that does not describe its groups yields
        one synthesized group, which also carries the executable.
    """
    check_ctx("runfiles_groups.finalize", ctx)
    check_ops("runfiles_groups.finalize", ops)
    policies = [hint[RunfilesGroupPolicyInfo] for hint in aspect_hints if RunfilesGroupPolicyInfo in hint]
    if policy != None:
        policies.append(policy[RunfilesGroupPolicyInfo] if type(policy) == "Target" else policy)

    # Delay root merges until all policies and the global budget have been planned.
    merge_ops = _PLAN_OPS if policies else ops
    executable_group = info.executable_group
    if info.fallback != None:
        by_name = {info.fallback.name: info.fallback}
        executable_group = info.fallback.name
    else:
        by_name = fold(ctx, merge_ops, depset(transitive = [info.owned, info.shared]).to_list())
    if executable_group != None and executable_group not in by_name:
        fail("runfiles_groups.finalize: executable_group {} names no group. Present groups: {}".format(
            described_name(executable_group),
            sorted_name_strs(by_name),
        ))

    resolved = make_resolved(by_name, executable_group)
    for selected_policy in policies:
        resolved = apply_policy(ctx, merge_ops, resolved, selected_policy, default_weight = default_weight, executable_group_last = executable_group_last)

    if executable_group_last:
        resolved = make_resolved(
            raise_executable_group(resolved.by_name, resolved.executable_group),
            resolved.executable_group,
            executable_group_last = True,
            protected = resolved.protected,
            members = resolved.members,
            bucket_names = resolved.bucket_names,
            bucket_origins = resolved.bucket_origins,
            trace = resolved.trace,
            budgets = resolved.budgets,
        )

    if max_groups != None:
        resolved = limit(
            ctx,
            merge_ops,
            resolved,
            max_groups = max_groups,
            default_weight = default_weight,
            merged_group_name = merged_group_name,
            executable_group_last = executable_group_last,
        )
    return _materialize_plan(ctx, ops, resolved, executable_group_last) if policies else resolved
