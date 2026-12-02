"""BUILD helpers for selecting and grouping a binary's runfiles.

String selectors are compiled in the BUILD package declaring the policy, without
adding dependencies on any selected target. A policy itself is a normal label
dependency of a packaging rule, so that attribute may use select().
"""

load("//runfiles_group/private/lib:partial.bzl", "check_overrides")
load("//runfiles_group/private/lib:selector.bzl", "compile_selector")
load("//runfiles_group/private/providers:runfiles_group_policy_info.bzl", "RunfilesGroupPolicyInfo")

def _operation(kind, matches, require_match = False, **kwargs):
    if type(require_match) != "bool":
        fail("require_match must be a bool")
    if type(matches) != "list" or any([type(expression) != "string" for expression in matches]):
        fail("matches must be a list of selector strings")
    return dict(kind = kind, matches = matches, require_match = require_match, **kwargs)

def _bucket(*, name, matches, max_groups = 1, require_match = False):
    """Protect a selected set, merging toward max_groups within its constraints."""
    if type(name) != "string" or not name:
        fail("bucket name must be a non-empty string")
    if type(max_groups) != "int" or max_groups < 1:
        fail("bucket max_groups must be an int >= 1")
    return _operation("bucket", matches, require_match, name = name, max_groups = max_groups)

def _by_repo(matches, preserve_affinity = True, require_match = False):
    """Protect one bucket per repository, rank, and optionally affinity."""
    if type(preserve_affinity) != "bool":
        fail("preserve_affinity must be a bool")
    return _operation("by_repo", matches, require_match, preserve_affinity = preserve_affinity)

def _keep(matches, require_match = False):
    """Protect each selected group individually."""
    return _operation("keep", matches, require_match)

def _exclude(matches, require_match = False):
    """Exclude selected groups; excluding the executable group is an error."""
    return _operation("exclude", matches, require_match)

def _override(matches, require_match = False, **metadata):
    """Override selected metadata fields; omitted fields retain their values."""
    if "name" in metadata:
        fail("override cannot rename groups; use bucket instead")
    check_overrides("grouping.override", metadata)
    return _operation("override", matches, require_match, metadata = metadata)

def _compile_operation(operation, resolve_label = native.package_relative_label):
    """Compile an operation for a policy provider or a callback's explicit data."""
    result = dict(operation)
    program = []
    for index, expression in enumerate(operation["matches"]):
        program.extend(compile_selector(expression, resolve_label))
        if index:
            program.append(("union",))
    result["selector"] = tuple(program) if program else (("none",),)
    return result

def _policy_impl(ctx):
    return [RunfilesGroupPolicyInfo(
        operations = json.decode(ctx.attr.instructions),
        owner = ctx.label,
    )]

_policy = rule(
    implementation = _policy_impl,
    attrs = {"instructions": attr.string(mandatory = True)},
)

def runfiles_group_policy(name, *, overrides = [], buckets = [], operations = [], **kwargs):
    """Declare a reusable policy, also accepted in a binary's aspect_hints.

    Args:
        name: Policy target name.
        overrides: grouping.override instructions, applied in declaration order.
        buckets: grouping.bucket/by_repo/keep instructions.
        operations: Additional instructions, including exclude. All selectors
            see the incoming identities; overrides precede exclusions and grouping.
        **kwargs: Common rule attributes, such as visibility.
    """
    compiled = [_compile_operation(op) for op in overrides + buckets + operations]
    _policy(name = name, instructions = json.encode(compiled), **kwargs)

grouping = struct(
    bucket = _bucket,
    by_repo = _by_repo,
    keep = _keep,
    exclude = _exclude,
    override = _override,
    compile = _compile_operation,
)
