"""Reusable, transitively composed bucket selections."""

RunfilesGroupBucketInfo = provider(
    doc = "Compiled include/exclude pattern depsets; dependencies contribute selections, not merge boundaries.",
    fields = {
        "include": "depset of compiled pattern tuples, resolved where declared.",
        "exclude": "depset of compiled pattern tuples, resolved where declared.",
        "match_all": "Select unclaimed groups across all repositories and named groups.",
        "max_groups": "None for one group, or a soft count for weight-aware merging.",
        "require_match": "Whether applying this bucket must select at least one group.",
    },
)
