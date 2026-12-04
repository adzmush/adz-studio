#!/bin/bash
# Sends the current code and the built app to GitHub:  ./publish.sh "What changed"
# Run ./build.sh first. Needs GitHub's "gh" tool, signed in.
set -euo pipefail
cd "$(dirname "$0")"
export PATH="$HOME/.local/bin:$PATH"
MESSAGE="${1:?Say what changed, e.g. ./publish.sh \"Add crop\"}"

git add -A
git diff --cached --quiet || git commit -q -m "$MESSAGE"
git push -q origin HEAD

# The app itself, as a download. Older versions stay available.
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
ditto -c -k --keepParent "Adz Studio.app" "$TMP/Adz-Studio.zip"
TAG="v$(date +%Y.%m.%d-%H%M)"
gh release create "$TAG" "$TMP/Adz-Studio.zip" --target "$(git rev-parse HEAD)" --title "Adz Studio ${TAG#v}" --notes "${MESSAGE%%$'\n'*}"
