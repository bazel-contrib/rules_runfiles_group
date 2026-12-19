"""Destination ownership for the runfiles analysis test."""

load("@bazel_skylib//lib:paths.bzl", "paths")

def _claim(owners, conflicts, path, group, target):
    # Keep the first claim even after finding a conflict. In particular an
    # identical repeat must never hide a later claim from another group.
    claim = (group, target)
    previous = owners.setdefault(path, claim)
    if previous == claim:
        return
    other_group, other_target = previous
    conflicts.setdefault((other_group, group), {})[(
        path,
        other_target.path if other_target else "<empty>",
        target.path if target else "<empty>",
    )] = True

def runfiles_overlaps(workspace_name, groups):
    """Returns conflicts at the canonical destinations of declared runfiles.

    Bazel adds legacy external aliases only when constructing the manifest.
    Inferring them here would report false conflicts on the standard layout.

    Args:
        workspace_name: The main workspace directory (usually _main).
        groups: Pairs of canonical group names and runfiles objects.

    Returns:
        A dict mapping pairs of owners to sets of (destination, source, source).
    """
    owners = {}
    conflicts = {}
    prefix = workspace_name + "/"
    for name, rf in groups:
        # File.short_path and empty filenames in external repositories begin
        # with ../repo/. Root links are already relative to the runfiles root.
        for f in rf.files.to_list():
            _claim(owners, conflicts, paths.normalize(prefix + f.short_path), name, f)
        for path in rf.empty_filenames.to_list():
            _claim(owners, conflicts, paths.normalize(prefix + path), name, None)
        for link in rf.symlinks.to_list():
            _claim(owners, conflicts, paths.normalize(prefix + link.path), name, link.target_file)
        for link in rf.root_symlinks.to_list():
            _claim(owners, conflicts, paths.normalize(link.path), name, link.target_file)
    return conflicts
