#!/bin/bash
# tested-already.sh <workflow file> – has a run of this workflow passed with exactly these files ($TREE, git's name for all of them)?
# Says run=false to the workflow then. Without a tree (a tag, "Run workflow"), or when GitHub gives no answer, everything runs.
set -uo pipefail
found=0
if [ -n "${TREE:-}" ]; then
  found=$(gh api "repos/$GITHUB_REPOSITORY/actions/workflows/$1/runs?status=success&per_page=50" \
    --jq "[.workflow_runs[] | select(.head_commit.tree_id == \"$TREE\")] | length") || found=0
fi
if [ "${found:-0}" -gt 0 ]; then
  echo "run=false" >> "$GITHUB_OUTPUT"
  echo "Nothing to do: these very files have passed already." | tee -a "$GITHUB_STEP_SUMMARY"
else echo "run=true" >> "$GITHUB_OUTPUT"; fi
