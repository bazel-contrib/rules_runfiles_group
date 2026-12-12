"""Compile include/exclude lists against existing Label or named identities."""

def _error(location, pattern, message):
    fail("{}: {} (pattern: {})".format(location, message, repr(pattern)))

def _label_pattern(word, resolve_label, location):
    if word.endswith(":all") or word.endswith(":all-targets"):
        _error(location, word, "use :*; rule-only :all and :all-targets are unsupported")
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
    if "*" in base or "..." in base or not (base.startswith("//") or base.startswith("@")):
        _error(location, word, "expected //package:target, //package:*, or //package/...")

    # Validate components here so malformed labels also carry the list and index.
    path = base
    if path.startswith("@"):
        repo_end = path.find("//")
        if repo_end < 0:
            _error(location, word, "repository patterns require //")
        path = path[repo_end:]
    if path.count(":") > 1 or any([c in path for c in ["\\", "\n", "\r", "\t"]]):
        _error(location, word, "malformed label")
    package = path[2:].split(":")[0] if path.startswith("//") else ""
    if package and any([part in ["", ".", ".."] for part in package.split("/")]):
        _error(location, word, "malformed package")
    if ":" in path:
        target = path.split(":")[1]
        if not target or any([part in ["", ".", ".."] for part in target.split("/")]):
            _error(location, word, "malformed target")
    label = resolve_label(base)
    if str(label).startswith("@@[unknown repo") or str(label).startswith("@[unknown repo"):
        _error(location, word, "unknown repository")
    return (kind, label.repo_name, label.package, label.name)

def _compile_patterns(patterns, resolve_label, field):
    if type(patterns) != "list" or any([type(pattern) != "string" for pattern in patterns]):
        fail(field + " must be a list of strings")
    result = []
    for index, pattern in enumerate(patterns):
        location = "{}[{}]".format(field, index)
        if not pattern:
            _error(location, pattern, "patterns must not be empty")
        if pattern.startswith("//") or pattern.startswith("@"):
            result.append(_label_pattern(pattern, resolve_label, location))
        elif pattern.startswith("/"):
            _error(location, pattern, "label patterns must start with //; named groups cannot start with /")
        else:
            result.append(("glob",) + tuple(pattern.split("*")) if "*" in pattern else ("named", pattern))
    return tuple(result)

def compile_selector(include, exclude = [], resolve_label = native.package_relative_label):
    """Compile independent allow and deny lists in the declaring BUILD context.

    Args:
        include: Patterns to include. An empty list selects nothing.
        exclude: Patterns subtracted from the included identities.
        resolve_label: Context-aware resolver for label patterns.

    Returns:
        A JSON-serializable dict of compiled include and exclude patterns.
    """
    return dict(
        include = _compile_patterns(include, resolve_label, "include"),
        exclude = _compile_patterns(exclude, resolve_label, "exclude"),
    )

def _index(patterns):
    exact = {}
    packages = {}
    trees = {}
    named = {}
    globs = []
    for pattern in patterns.to_list() if type(patterns) == "depset" else patterns:
        kind = pattern[0]
        if kind == "named":
            named[pattern[1]] = True
        elif kind == "glob":
            globs.append(pattern[1:])
        elif kind == "exact":
            exact[(pattern[1], pattern[2], pattern[3])] = True
        elif kind == "package":
            packages[(pattern[1], pattern[2])] = True
        else:
            trees.setdefault(pattern[1], {})[pattern[2]] = True
    return struct(exact = exact, packages = packages, trees = trees, named = named, globs = globs)

def index_selector(selector, *, match_all = False):
    """Index a selection once at the consumer, after bucket composition."""
    return struct(include = None if match_all else _index(selector["include"]), exclude = _index(selector["exclude"]))

def _glob(parts, value):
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

def _matches(index, name):
    if type(name) != "Label":
        if name in index.named:
            return True
        for parts in index.globs:
            if _glob(parts, name):
                return True
        return False
    repo = name.repo_name
    package = name.package
    if (repo, package, name.name) in index.exact or (repo, package) in index.packages:
        return True
    trees = index.trees.get(repo)
    if not trees:
        return False
    if "" in trees or package in trees:
        return True
    for _ in range(package.count("/")):
        package = package[:package.rfind("/")]
        if package in trees:
            return True
    return False

def matches(selector, name):
    """Match an identity against an indexed selector."""
    return (selector.include == None or _matches(selector.include, name)) and not _matches(selector.exclude, name)
