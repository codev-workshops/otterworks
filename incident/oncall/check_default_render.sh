#!/usr/bin/env bash
set -euo pipefail

root="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
base="${1:-origin/main}"
scratch="$(mktemp -d)"
trap 'rm -r "$scratch"' EXIT
git -C "$root" archive "$base" infrastructure/helm | tar -x -C "$scratch"

for chart in "$root"/infrastructure/helm/*; do
  [[ -f "$chart/templates/deployment.yaml" ]] || continue
  name="${chart##*/}"
  args=("$name" --namespace otterworks-main --set image.tag=render-check)
  helm template "${args[@]}" "$scratch/infrastructure/helm/$name" > "$scratch/base"
  helm template "${args[@]}" "$chart" > "$scratch/current"
  diff -u "$scratch/base" "$scratch/current"
  echo "$name: byte-identical"
done
