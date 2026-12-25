#!/bin/zsh
# Ships the build that scripts/release.sh left in dist/: pushes main, makes the GitHub release (Prism.dmg for
# the website, Prism-<version>.zip for the updater) and adds it to docs/appcast.xml, which Prism checks daily.
#
#   scripts/publish.sh notes.md
#
# notes.md is plain Markdown (paragraphs and "- " bullets); it's the release's notes on GitHub and in the
# update window.
set -euo pipefail
# 1Password's shell plugins make gh an alias, which a script doesn't inherit. Has to come before gh is used.
OP_PLUGINS=${XDG_CONFIG_HOME:-$HOME/.config}/op/plugins.sh
[[ -f $OP_PLUGINS ]] && source "$OP_PLUGINS"
REPO=CreatechStudio/prism   # named outright, or gh may pick the repository this one was forked from
cd "$(dirname "$0")/.."
NOTES=${1:?usage: scripts/publish.sh notes.md}
VERSION=$(awk -F'"' '/MARKETING_VERSION/{print $2; exit}' Prism/project.yml)
BUILD=$(awk -F'"' '/CURRENT_PROJECT_VERSION/{print $2; exit}' Prism/project.yml)
for f in dist/Prism-$VERSION.dmg dist/Prism-$VERSION.zip dist/Prism-$VERSION.sig; do
  [[ -f $f ]] || { echo "Missing $f: run scripts/release.sh first." >&2; exit 1; }
done
[[ -z $(git status --porcelain) ]] || { echo "Commit your changes first." >&2; exit 1; }
# Before anything is pushed, so a locked 1Password or a signed-out gh can't leave a release half made.
gh repo view "$REPO" --json name >/dev/null || { echo "gh can't reach $REPO: unlock 1Password or run gh auth login." >&2; exit 1; }

echo "▸ Pushing main"
git push -q origin HEAD:main

echo "▸ Creating release v$VERSION"
STAGE=$(mktemp -d)
cp "dist/Prism-$VERSION.dmg" "$STAGE/Prism.dmg"
gh release create -R "$REPO" "v$VERSION" "$STAGE/Prism.dmg" "dist/Prism-$VERSION.zip" --target main \
  --title "Prism $VERSION" --notes-file "$NOTES"
rm -rf "$STAGE"

echo "▸ Adding $VERSION to the update feed"
python3 -I scripts/appcast.py docs/appcast.xml "$VERSION" "$BUILD" "dist/Prism-$VERSION.sig" "$NOTES"
git add docs/appcast.xml
git commit -q -m "Offer Prism $VERSION as an update"
git push -q origin HEAD:main
echo "✓ Prism $VERSION is out: https://github.com/$REPO/releases/tag/v$VERSION"
