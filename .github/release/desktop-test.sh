#!/usr/bin/env bash
# desktop-test.sh clone|install|build|package|check|upload: a TEST build of the Windows desktop app (workflow release.yml,
# stage test). It is the dev channel, "Assumer Dev": it installs beside the released app in its own folder, keeps its own
# settings, and has no update feed, so it never updates itself and never replaces the released app. The installer goes to
# a DRAFT release named "Assumer Dev test <version>" of the PRIVATE repo 4BornGithub/assumer-releases (made on the first
# run, its installer replaced on the next). Drafts are visible only to people with access to that repo, and nothing is
# published. <version> only labels the build; it is not a release number and none is used up.
HERE=$(cd "$(dirname "$0")" && pwd)
source "$HERE/lib.sh"
D="$A/packages/desktop"
export ASSUMER_CHANNEL=dev ASSUMER_VERSION="$VERSION"
NAME="Assumer Dev test $VERSION"
TAG="desktop-test-v$VERSION"
EXE=dist/assumer-desktop-win-x64.exe

# The draft test release as JSON, or null.
test_release() {
  gh api "repos/$PRIVATE/releases?per_page=100" --jq "[.[] | select(.draft and .name == \"$NAME\")] | first"
}

case "$1" in
  clone)
    clone Assumer "$REF" "$A" || exit 1
    git -C "$A" log -1 --format='%H %s'
    ;;
  install)
    command -v node-gyp > /dev/null 2>&1 || npm i -g node-gyp
    cd "$A" && GITHUB_TOKEN="$GH_TOKEN" bun install --frozen-lockfile
    ;;
  build)
    cd "$D" && env -u GH_TOKEN -u GITHUB_TOKEN bun run build
    ;;
  package)
    cd "$D" && env -u GH_TOKEN -u GITHUB_TOKEN bun run package:win
    ;;
  check)
    cd "$D" || exit 1
    exe=$(ls dist/win-unpacked/*.exe | head -1)
    [ -n "$exe" ] || { echo "no app in dist/win-unpacked"; exit 1; }
    env -u GH_TOKEN -u GITHUB_TOKEN bun ./scripts/check-fuses.ts "$exe" || exit 1
    # The dev channel ships without an update feed: a test build must never update itself into the released app.
    [ ! -f dist/win-unpacked/resources/app-update.yml ] || { echo "a test build must not carry app-update.yml"; exit 1; }
    [ -f "$EXE" ] || { echo "no $EXE"; exit 1; }
    echo "$(sha256 "$EXE")  $(wc -c < "$EXE" | tr -d ' ')  $(basename "$EXE")"
    pwsh -NoProfile -Command "(Get-Item '$exe').VersionInfo | Format-List ProductVersion,FileVersion,ProductName"
    ;;
  upload)
    cd "$D" || exit 1
    sha=$(git -C "$A" rev-parse HEAD)
    notes="Test build of the desktop app (Assumer Dev) from Assumer $REF ($sha). It installs beside the released Assumer, keeps its own settings and never updates itself. Not a release."
    json=$(test_release)
    if [ -z "$json" ] || [ "$json" = null ]; then
      gh release create "$TAG" --repo "$PRIVATE" --draft --title "$NAME" --notes "$notes" || exit 1
      sleep 5
      json=$(test_release)
    else
      gh api -X PATCH "repos/$PRIVATE/releases/$(jq -r .id <<<"$json")" -f body="$notes" > /dev/null || exit 1
    fi
    [ -n "$json" ] && [ "$json" != null ] || { echo "draft $NAME not found"; exit 1; }
    [ "$(jq -r .draft <<<"$json")" = true ] || { echo "$NAME is not a draft"; exit 1; }
    # The same upload the release build uses for its draft (desktop.sh), by the draft's tag.
    gh release upload "$(jq -r .tag_name <<<"$json")" "$EXE" --repo "$PRIVATE" --clobber || exit 1
    remote=$(test_release | jq -r --arg n "$(basename "$EXE")" '.assets[] | select(.name == $n) | .size')
    [ "$remote" = "$(wc -c < "$EXE" | tr -d ' ')" ] || { echo "uploaded size $remote does not match"; exit 1; }
    echo "uploaded ok $(basename "$EXE") $remote bytes to draft $NAME"
    ;;
  *) exit 1 ;;
esac
