"""Compile target-pattern set expressions and match existing group identities.

Compilation resolves repositories at the policy declaration, without creating
dependencies. The postfix program is JSON-serializable and has no graph queries.
"""

_OPERATORS = ["union", "intersect", "except"]

def _error(expression, position, message):
    fail("group selector at offset {}: {}\n{}\n{}^".format(position, message, expression, " " * position))

def _tokens(expression):
    tokens = []
    start = None
    quote = None
    escaped = False
    value = ""
    for i in range(len(expression)):
        char = expression[i]
        if quote != None:
            if escaped:
                if char not in [quote, "\\"]:
                    _error(expression, i, "only quote and backslash escapes are supported")
                value += char
                escaped = False
            elif char == "\\":
                escaped = True
            elif char == quote:
                tokens.append((value, start, True))
                start = None
                value = ""
                quote = None
            else:
                value += char
        elif char in ["'", '"']:
            if start != None:
                _error(expression, i, "quote must start an operand")
            start = i
            quote = char
        elif char in " \t\r\n()":
            if start != None:
                tokens.append((value, start, False))
                start = None
                value = ""
            if char in "()":
                tokens.append((char, i, False))
        else:
            if start == None:
                start = i
            value += char
    if quote != None:
        _error(expression, start, "unterminated quote")
    if start != None:
        tokens.append((value, start, False))
    return tokens

def _pattern(expression, word, position, resolve_label):
    if word.endswith(":all") or word.endswith(":all-targets"):
        _error(expression, position, "use :*; rule-only :all and :all-targets are unsupported")
    kind = "exact"
    base = word
    if word.endswith(":__pkg__") or word.endswith(":__subpackages__"):
        kind = "package" if word.endswith(":__pkg__") else "tree"
    elif word.endswith("/..."):
        kind = "tree"
        base = word[:-4]

        # //... and @repo//... have no package component.
        if base.endswith("/"):
            base += "/"
        base += ":__policy_anchor__"
    elif word.endswith(":*"):
        kind = "package"
        base = word[:-1] + "__policy_anchor__"
    if "*" in base or "..." in base or not (base.startswith("//") or base.startswith("@") or base.startswith(":")):
        _error(expression, position, "expected //package:target, :target, //package:*, or //package/...")

    # Validate components here so malformed labels also carry selector offsets.
    path = base
    if path.startswith("@"):
        repo_end = path.find("//")
        if repo_end < 0:
            _error(expression, position, "repository patterns require //")
        path = path[repo_end:]
    if path.count(":") > 1 or any([c in path for c in ["\\", "\n", "\r", "\t"]]):
        _error(expression, position, "malformed label " + word)
    package = path[2:].split(":")[0] if path.startswith("//") else ""
    if package and any([part in ["", ".", ".."] for part in package.split("/")]):
        _error(expression, position, "malformed package in " + word)
    if ":" in path:
        target = path.split(":")[1]
        if not target or any([part in ["", ".", ".."] for part in target.split("/")]):
            _error(expression, position, "malformed target in " + word)
    label = resolve_label(base)
    if str(label).startswith("@@[unknown repo") or str(label).startswith("@[unknown repo"):
        _error(expression, position, "unknown repository in " + word)
    return (kind, label.repo_name, label.package, label.name)

def compile_selector(expression, resolve_label = native.package_relative_label):
    """Return a postfix program, resolving labels in the caller's BUILD package.

    Args:
        expression: Target patterns, named("glob"), and set operations.
        resolve_label: Label resolver; the default is for macros. Tests or custom
            rule integrations may supply an equivalent context-aware resolver.

    Returns:
        Tuple of instruction tuples, containing strings only.
    """
    if type(expression) != "string":
        fail("group selector must be a string")
    tokens = _tokens(expression)
    output = []
    operators = []
    operand = True
    skip = 0
    for i in range(len(tokens)):
        if i < skip:
            continue
        word, position, quoted = tokens[i]
        if operand:
            if word == "(" and not quoted:
                operators.append((word, position))
            elif word == "named" and not quoted:
                tail = tokens[i + 1:i + 4]
                if len(tail) != 3 or tail[0][0] != "(" or tail[0][2] or not tail[1][2] or tail[2][0] != ")" or tail[2][2]:
                    _error(expression, position, 'expected named("pattern")')
                output.append(("named", tail[1][0]))
                skip = i + 4
                operand = False
            else:
                if word in _OPERATORS + [")"] and not quoted:
                    _error(expression, position, "expected an operand")
                if i + 1 < len(tokens) and tokens[i + 1][0] == "(":
                    _error(expression, position, "unsupported function " + word)
                output.append(_pattern(expression, word, position, resolve_label))
                operand = False
        elif word in _OPERATORS and not quoted:
            # Equal precedence and left associativity, as in bazel query.
            if operators and operators[-1][0] != "(":
                output.append((operators.pop()[0],))
            operators.append((word, position))
            operand = True
        elif word == ")" and not quoted:
            found = False
            for _ in range(len(operators)):
                op, _pos = operators.pop()
                if op == "(":
                    found = True
                    break
                output.append((op,))
            if not found:
                _error(expression, position, "unmatched closing parenthesis")
        else:
            _error(expression, position, "expected union, intersect, except, or closing parenthesis")
    if operand:
        _error(expression, len(expression), "expected an operand")
    for op, position in reversed(operators):
        if op == "(":
            _error(expression, position, "unclosed parenthesis")
        output.append((op,))
    return tuple(output)

def _glob(pattern, value):
    parts = pattern.split("*")
    if len(parts) == 1:
        return pattern == value
    if not value.startswith(parts[0]) or not value.endswith(parts[-1]):
        return False
    offset = len(parts[0])
    end = len(value) - len(parts[-1])
    for part in parts[1:-1]:
        index = value.find(part, offset, end)
        if index < 0:
            return False
        offset = index + len(part)
    return offset <= end

def matches(program, name):
    """Evaluate a compiled selector against one Label or named string group.

    Args:
        program: Postfix instructions from compile_selector.
        name: A group identity, either a Label or a named string.

    Returns:
        Whether the selector includes this identity.
    """
    stack = []
    is_label = type(name) == "Label"
    for instruction in program:
        kind = instruction[0]
        if kind in _OPERATORS:
            right = stack.pop()
            left = stack.pop()
            stack.append((left or right) if kind == "union" else (left and right) if kind == "intersect" else (left and not right))
        elif kind == "none":
            stack.append(False)
        elif kind == "named":
            stack.append(not is_label and _glob(instruction[1], name))
        elif not is_label or name.repo_name != instruction[1]:
            stack.append(False)
        elif kind == "tree":
            package = instruction[2]
            stack.append(not package or name.package == package or name.package.startswith(package + "/"))
        else:
            stack.append(name.package == instruction[2] and (kind == "package" or name.name == instruction[3]))
    return stack[0]
