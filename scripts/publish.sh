#!/bin/zsh
# Ships the build that scripts/release.sh left in dist/: pushes main, makes the GitHub release (Unsung.dmg for
# the website, Unsung-<version>.zip for the updater) and adds it to docs/appcast.xml, which Unsung checks daily.
#
#   scripts/publish.sh notes.md
#
# notes.md is plain Markdown (paragraphs and "- " bullets); it's the release's notes on GitHub and in the
# update window.
set -euo pipefail
# 1Password's shell plugins make gh an alias, which a script doesn't inherit. Has to come before gh is used.
OP_PLUGINS=${XDG_CONFIG_HOME:-$HOME/.config}/op/plugins.sh
[[ -f $OP_PLUGINS ]] && source "$OP_PLUGINS"
REPO=CreatechStudio/unsung   # named outright, or gh may pick `upstream`, the original Prism
cd "$(dirname "$0")/.."
NOTES=${1:?usage: scripts/publish.sh notes.md}
VERSION=$(awk -F'"' '/MARKETING_VERSION/{print $2; exit}' Prism/project.yml)
BUILD=$(awk -F'"' '/CURRENT_PROJECT_VERSION/{print $2; exit}' Prism/project.yml)
for f in dist/Unsung-$VERSION.dmg dist/Unsung-$VERSION.zip dist/Unsung-$VERSION.sig; do
  [[ -f $f ]] || { echo "Missing $f: run scripts/release.sh first." >&2; exit 1; }
done
[[ -z $(git status --porcelain) ]] || { echo "Commit your changes first." >&2; exit 1; }
# Before anything is pushed, so a locked 1Password or a signed-out gh can't leave a release half made.
gh repo view "$REPO" --json name >/dev/null || { echo "gh can't reach $REPO: unlock 1Password or run gh auth login." >&2; exit 1; }

echo "▸ Pushing main"
git push -q origin HEAD:main

echo "▸ Creating release v$VERSION"
STAGE=$(mktemp -d)
cp "dist/Unsung-$VERSION.dmg" "$STAGE/Unsung.dmg"
gh release create -R "$REPO" "v$VERSION" "$STAGE/Unsung.dmg" "dist/Unsung-$VERSION.zip" --target main \
  --title "Unsung $VERSION" --notes-file "$NOTES"
rm -rf "$STAGE"

echo "▸ Adding $VERSION to the update feed"
python3 -I scripts/appcast.py docs/appcast.xml "$VERSION" "$BUILD" "dist/Unsung-$VERSION.sig" "$NOTES"
git add docs/appcast.xml
git commit -q -m "Offer Unsung $VERSION as an update"
git push -q origin HEAD:main
echo "✓ Unsung $VERSION is out: https://github.com/$REPO/releases/tag/v$VERSION"
