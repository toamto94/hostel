#!/usr/bin/env bash
# Pull an upstream opentelemetry-kube-stack release onto the `upstream` branch
# and merge it into the current branch.
#
# Usage: hack/sync-upstream.sh <upstream-chart-version>
#
# Chart.yaml is rebuilt from the new upstream file with the fork's name,
# version, description, home, icon, sources, maintainers and upstream annotations
# re-applied, as is the comment that marks it as modified. The chart README is generated from README.md.gotmpl (helm-docs). Any
# other conflicts are left for manual resolution.
set -euo pipefail

VERSION="${1:?usage: $0 <upstream-chart-version>}"
UPSTREAM_BRANCH=upstream
UPSTREAM_CHART=opentelemetry-kube-stack
UPSTREAM_REPO=https://open-telemetry.github.io/opentelemetry-helm-charts
CHART_DIR=charts/hostel

cd "$(git rev-parse --show-toplevel)"

if [ -n "$(git status --porcelain)" ]; then
  echo "error: working tree is not clean" >&2
  exit 1
fi
TARGET_BRANCH=$(git symbolic-ref --short HEAD)
if [ "$TARGET_BRANCH" = "$UPSTREAM_BRANCH" ]; then
  echo "error: run from the fork branch, not '$UPSTREAM_BRANCH'" >&2
  exit 1
fi

TMP=$(mktemp -d)
WORKTREE="$TMP/worktree"
cleanup() {
  git worktree remove --force "$WORKTREE" >/dev/null 2>&1 || true
  rm -rf "$TMP"
}
trap cleanup EXIT

helm pull "$UPSTREAM_CHART" --repo "$UPSTREAM_REPO" --version "$VERSION" \
  --untar --untardir "$TMP/pull"

git worktree add --quiet "$WORKTREE" "$UPSTREAM_BRANCH"
rm -rf "${WORKTREE:?}/$CHART_DIR"
mkdir -p "$(dirname "$WORKTREE/$CHART_DIR")"
mv "$TMP/pull/$UPSTREAM_CHART" "$WORKTREE/$CHART_DIR"
git -C "$WORKTREE" add -A "$CHART_DIR"
if git -C "$WORKTREE" diff --cached --quiet; then
  echo "'$UPSTREAM_BRANCH' already contains $UPSTREAM_CHART $VERSION"
else
  git -C "$WORKTREE" commit --quiet -m "upstream: $UPSTREAM_CHART $VERSION"
  echo "Committed $UPSTREAM_CHART $VERSION to '$UPSTREAM_BRANCH'"
fi

if git show "$UPSTREAM_BRANCH:$CHART_DIR/Chart.yaml" | grep -q '^annotations:'; then
  echo "error: upstream Chart.yaml now has annotations; update the Chart.yaml overlay in $0" >&2
  exit 1
fi

echo "Merging '$UPSTREAM_BRANCH' (Chart.yaml and README.md conflicts are expected and resolved automatically)"
if ! git merge --no-ff --no-commit "$UPSTREAM_BRANCH"; then
  if ! git rev-parse -q --verify MERGE_HEAD >/dev/null; then
    echo "error: merge could not start; inspect 'git status'" >&2
    exit 1
  fi
fi

# Rebuild Chart.yaml: upstream content plus the fork identity from HEAD.
# Top-level blocks continue on lines starting with a space or "-".
fork_block() {
  git show "HEAD:$CHART_DIR/Chart.yaml" |
    awk -v key="$1" '$0 ~ "^" key ":" {p=1; print; next} p && /^[^ -]/ {p=0} p'
}
FORK_NAME=$(fork_block name | sed 's/^name: //')
FORK_VERSION=$(fork_block version | sed 's/^version: //')
FORK_DESCRIPTION=$(fork_block description)
FORK_MAINTAINERS=$(fork_block maintainers)
FORK_HOME=$(fork_block home)
FORK_ICON=$(fork_block icon)
FORK_SOURCES=$(fork_block sources)
FORK_HEADER=$(git show "HEAD:$CHART_DIR/Chart.yaml" | awk '!/^#/ {exit} {print}')
git show "$UPSTREAM_BRANCH:$CHART_DIR/Chart.yaml" |
  FORK_HEADER="$FORK_HEADER" FORK_DESCRIPTION="$FORK_DESCRIPTION" FORK_MAINTAINERS="$FORK_MAINTAINERS" \
  FORK_HOME="$FORK_HOME" FORK_ICON="$FORK_ICON" FORK_SOURCES="$FORK_SOURCES" \
  awk -v name="$FORK_NAME" -v version="$FORK_VERSION" '
    BEGIN { print ENVIRON["FORK_HEADER"] }
    skip && /^[ -]/ { next }
    { skip = 0 }
    /^description:/ { print ENVIRON["FORK_DESCRIPTION"]; skip = 1; next }
    /^maintainers:/ { print ENVIRON["FORK_MAINTAINERS"]; skip = 1; next }
    /^home:/ { print ENVIRON["FORK_HOME"]; skip = 1; next }
    /^icon:/ { print ENVIRON["FORK_ICON"]; skip = 1; next }
    /^sources:/ { print ENVIRON["FORK_SOURCES"]; skip = 1; next }
    /^name: / { print "name: " name; next }
    /^version: / { print "version: " version; next }
    { print }
  ' > "$CHART_DIR/Chart.yaml"
cat >> "$CHART_DIR/Chart.yaml" <<EOF
# Fork tracking: the pristine upstream chart lives on the \`upstream\` git branch.
# Update with hack/sync-upstream.sh, never by editing these by hand.
annotations:
  artifacthub.io/license: Apache-2.0
  upstream-chart: $UPSTREAM_CHART
  upstream-repository: $UPSTREAM_REPO
  upstream-version: $VERSION
EOF
git add "$CHART_DIR/Chart.yaml"

# The chart README is generated from the fork's README.md.gotmpl, never taken
# from upstream.
git checkout --quiet HEAD -- "$CHART_DIR/README.md"
if command -v helm-docs >/dev/null; then
  helm-docs --chart-search-root charts --chart-to-generate "$CHART_DIR" \
    --skip-version-footer --log-level error
else
  echo "warning: helm-docs not found; regenerate $CHART_DIR/README.md before releasing" >&2
fi
git add "$CHART_DIR/README.md"

if ! git rev-parse -q --verify MERGE_HEAD >/dev/null && git diff --cached --quiet; then
  echo "'$TARGET_BRANCH' is already up to date with $UPSTREAM_CHART $VERSION"
  exit 0
fi

CONFLICTS=$(git diff --name-only --diff-filter=U)
if [ -n "$CONFLICTS" ]; then
  echo
  echo "Merge has conflicts to resolve manually:"
  printf '  %s\n' $CONFLICTS
  echo "Resolve them, run 'helm lint $CHART_DIR', then 'git commit'."
  exit 1
fi

helm lint "$CHART_DIR" --quiet
git commit --quiet -m "Merge upstream $UPSTREAM_CHART $VERSION"
echo "Merged $UPSTREAM_CHART $VERSION into '$TARGET_BRANCH'. Review the merge, bump the fork version if needed, and re-run render checks."
