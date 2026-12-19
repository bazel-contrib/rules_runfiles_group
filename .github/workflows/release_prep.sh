#!/usr/bin/env bash

set -o errexit -o nounset -o pipefail

# Argument provided by reusable workflow caller, see
# https://github.com/bazel-contrib/.github/blob/d197a6427c5435ac22e56e33340dff912bc9334e/.github/workflows/release_ruleset.yaml#L72
TAG=$1
# The prefix is chosen to match what GitHub generates for source archives.
# This guarantees that users can easily switch from a released artifact to a source archive
# with minimal differences in their code (e.g. strip_prefix remains the same).
PREFIX="rules_runfiles_group-${TAG:1}"
ARCHIVE="rules_runfiles_group-$TAG.tar.gz"

# NB: configuration for 'git archive' is in /.gitattributes
git archive --format=tar --prefix="${PREFIX}/" "$TAG" | gzip > "$ARCHIVE"

# Add generated API docs to the release, see https://github.com/bazelbuild/bazel-central-registry/issues/5593
docs="$(mktemp -d)"; targets="$(mktemp)"
bazel --output_base="$docs" query --output=label --output_file="$targets" 'kind("starlark_doc_extract rule", //.docextract/...)'
bazel --output_base="$docs" build --target_pattern_file="$targets"
tar --create --auto-compress \
    --directory "$(bazel --output_base="$docs" info bazel-bin)" \
    --file "$GITHUB_WORKSPACE/${ARCHIVE%.tar.gz}.docs.tar.gz" .

if [[ "$TAG" == *-rc.* ]]; then
    cat << EOF
> [!WARNING]
> **${TAG} is a release candidate for testing only.** The API may still change.
> Please wait for the stable release before upgrading downstream dependencies.

EOF
else
    cat << EOF
## Add to your \`MODULE.bazel\` file:

\`\`\`starlark
bazel_dep(name = "rules_runfiles_group", version = "${TAG:1}")
\`\`\`

EOF
fi

notes="docs/releases/$TAG.md"
if [[ -f "$notes" ]]; then
    cat "$notes"
fi
