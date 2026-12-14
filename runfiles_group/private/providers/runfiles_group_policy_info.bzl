"""A consuming target's reusable grouping policy."""

def _init(*, operations = (), callback = None, data = None, owner = None, ordered = False):
    return dict(operations = tuple(operations), callback = callback, data = data, owner = owner, ordered = ordered)

RunfilesGroupPolicyInfo, _ = provider(
    doc = """Compiled grouping instructions, optionally extended by callback(resolved, data).

The callback must be a module-level def and return compiled operations, using
selectors resolved in the policy declaration's repository context. It cannot
change packager handles. The data is explicit, rather than captured in a closure.
owner is the policy target Label, used for diagnostics and output group names.
""",
    init = _init,
    fields = ["operations", "callback", "data", "owner", "ordered"],
)
