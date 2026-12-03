#!/usr/bin/env bash
# Publish the Basecamp packages CI merged for linux-amd64, linux-arm64 and
# darwin-arm64: the foray view and foray_core.
#
# A release is a commit already on origin. This dispatches
# basecamp-packages.yml on that branch, waits for it, and uploads the merged
# packages as a GitHub release. It does not write the repository Basecamp
# installs from. That copy stays a separate step.
#
#   scripts/basecamp-publish.sh
set -euo pipefail

cd "$(dirname "$0")/.."

if [ -n "$(git status --porcelain)" ]; then
    echo "commit first; a release is a commit CI can build" >&2
    exit 1
fi

branch=$(git rev-parse --abbrev-ref HEAD)
if [ "$branch" = "HEAD" ]; then
    echo "checkout a branch; the workflow is dispatched by branch name" >&2
    exit 1
fi

sha=$(git rev-parse HEAD)
if ! git fetch origin "$branch"; then
    echo "push first; origin has no $branch" >&2
    exit 1
fi
if ! remote=$(git rev-parse --verify "origin/$branch" 2>/dev/null); then
    echo "push first; origin has no $branch" >&2
    exit 1
fi
if [ "$sha" != "$remote" ]; then
    echo "push first; CI builds origin/$branch ($remote), and HEAD is $sha" >&2
    exit 1
fi

# Remember the runs that already exist, so the one this dispatch creates is
# the one we wait on. A second dispatch of the same commit would otherwise
# be indistinguishable.
old_ids=$(gh run list --workflow basecamp-packages.yml --limit 50 \
    --json databaseId --jq '.[].databaseId' | tr '\n' ' ')

echo "==> building basecamp packages on $branch ($sha)"
gh workflow run basecamp-packages.yml --ref "$branch"

id=""
i=0
while [ "$i" -lt 60 ]; do
    i=$((i + 1))
    sleep 5
    while read -r cand; do
        [ -n "$cand" ] || continue
        case " $old_ids " in
            *" $cand "*) continue ;;
        esac
        id=$cand
        break
    done < <(gh run list --workflow basecamp-packages.yml --limit 20 \
        --json databaseId,event,headSha \
        --jq ".[] | select(.event==\"workflow_dispatch\" and .headSha==\"$sha\") | .databaseId")
    [ -n "$id" ] && break
done
if [ -z "$id" ]; then
    echo "no basecamp-packages run appeared for $sha" >&2
    exit 1
fi

echo "==> waiting for run $id"
gh run watch "$id" --exit-status

dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
gh run download "$id" -n basecamp-packages -D "$dir"

pkgs=()
for name in foray foray_core; do
    f=$(find "$dir" -name "${name}.lgx" | head -1)
    if [ -z "$f" ]; then
        echo "artifact basecamp-packages has no ${name}.lgx" >&2
        find "$dir" -type f >&2
        exit 1
    fi
    listing=$(tar tzf "$f")
    for v in linux-amd64 linux-arm64 darwin-arm64; do
        case "$listing" in
            *"variants/${v}/"*) ;;
            *) echo "$name is missing variants/${v}/" >&2; exit 1 ;;
        esac
    done
    pkgs+=("$f")
done

for lgx in "${pkgs[@]}"; do
    name=$(tar xzOf "$lgx" manifest.json | python3 -c 'import json,sys; print(json.load(sys.stdin)["name"])')
    ver=$(tar xzOf "$lgx" manifest.json | python3 -c 'import json,sys; print(json.load(sys.stdin)["version"])')
    tag=$name-v$ver
    tmp=$(mktemp -d)
    cp "$lgx" "$tmp/$name-$ver.lgx"
    cp "$lgx" "$tmp/$name.lgx"
    echo "==> publishing $tag"
    notes="A Basecamp package for Foray. Install through Basecamp. The view and foray_core are versioned separately, and the view needs the core. This package carries linux-amd64, linux-arm64 and darwin-arm64."
    if gh release view "$tag" >/dev/null 2>&1; then
        gh release upload "$tag" "$tmp"/*.lgx --clobber
    else
        gh release create "$tag" "$tmp"/*.lgx \
            --title "$name $ver" \
            --notes "$notes"
    fi
    rm -rf "$tmp"
    echo "    https://github.com/vpavlin/foray/releases/download/$tag/$name-$ver.lgx"
done

echo "==> GitHub releases only. The repository Basecamp installs from is unchanged."
