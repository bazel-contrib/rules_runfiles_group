"""The root step: fold, apply one policy, limit and order."""

load("//runfiles_group/private/lib:entry.bzl", "make_entry")
load("//runfiles_group/private/lib:limit.bzl", "limit")
load("//runfiles_group/private/lib:names.bzl", "described_name", "sorted_name_strs")
load("//runfiles_group/private/lib:packager.bzl", "check_ctx", "check_ops", "packager_ops")
load("//runfiles_group/private/lib:partial.bzl", "make_partial")
load("//runfiles_group/private/lib:policy.bzl", "apply_policy")
load("//runfiles_group/private/lib:policy_attrs.bzl", "policy_from_ctx")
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
    return make_resolved(groups, resolved.executable_group, executable_group_last, previous = resolved)

def finalize(ctx, info, ops, *, aspect_hints = None, binary = None, policy = None, max_groups = None, default_weight = 0, merged_group_name = None, executable_group_last = True):
    """Turns a root target's packager info into its final, ordered groups.

    This is the only place in the protocol that flattens a whole closure, and it
    flattens partials -- one small record per (target, group) -- never files. Call
    it once per *consuming* target.

    Use the same policy precedence as plan(): an explicit choice overrides
    the binary's policy hint, which overrides the workspace default.

    Args:
        ctx: The rule or aspect context, handed to ops.merge.
        info: The root target's packager provider (PACKAGER_INFO_FIELDS).
        ops: From packager.packager_ops().
        binary: Executable target for automatic launcher placement in plan().
        aspect_hints: Override the hints collected by the aspect. Pass [] to ignore hints.
        policy: Optional RunfilesGroupPolicyInfo or policy Target with highest precedence.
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
            most often, comes last: after the policy it takes the highest rank
            of all present groups, so it still merges with the groups at that
            rank, and it sorts after them. If False, it is ordered like any other
            group.

    Returns:
        struct(groups, by_name, executable_group, group_count). `groups` are
        RunfilesGroupPartialInfo ordered by rank and then by layout declaration
        order or group identity, with the executable group
        last if executable_group_last; executable_group, if not None, names one of
        them. A root that does not describe its groups yields
        one synthesized group, which also carries the executable.
    """
    check_ctx("packager.finalize", ctx)
    check_ops("packager.finalize", ops)
    if aspect_hints == None:
        aspect_hints = getattr(info, "aspect_hints", ())
    selected = policy_from_ctx(ctx, aspect_hints, policy)
    if type(selected) == "Target":
        selected = selected[RunfilesGroupPolicyInfo]

    # Delay root merges until the policy and global budget have been planned.
    merge_ops = _PLAN_OPS if selected != None else ops
    executable_group = info.executable_group
    if info.fallback != None:
        by_name = {info.fallback.name: info.fallback}
        executable_group = info.fallback.name
    else:
        by_name = fold(ctx, merge_ops, depset(transitive = [info.owned, info.shared]).to_list())
    if executable_group != None and executable_group not in by_name:
        fail("packager.finalize: executable_group {} names no group. Present groups: {}".format(
            described_name(executable_group),
            sorted_name_strs(by_name),
        ))

    if binary != None and executable_group == None and binary.label in by_name:
        executable_group = binary.label
    resolved = make_resolved(by_name, executable_group)
    if selected != None:
        resolved = apply_policy(ctx, merge_ops, resolved, selected, default_weight = default_weight, executable_group_last = executable_group_last)

    if binary != None and resolved.executable_group == None:
        # An empty merge creates a handle in the packaging rule only. The
        # producer aspect never has to materialize speculative launcher layers.
        entry = make_entry(name = binary.label, content = depset(), do_not_merge = True)
        groups = dict(resolved.by_name)
        groups[binary.label] = make_partial(entry, contributor = binary.label, handle = ops.merge(ctx, binary.label, []))
        members = dict(resolved.members)
        members[binary.label] = (binary.label,)
        resolved = make_resolved(groups, binary.label, previous = resolved, members = members)

    if executable_group_last:
        resolved = make_resolved(
            raise_executable_group(resolved.by_name, resolved.executable_group),
            resolved.executable_group,
            executable_group_last = True,
            previous = resolved,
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
    return _materialize_plan(ctx, ops, resolved, executable_group_last) if selected != None else resolved
