#!/bin/zsh
# 打包给别人用的 Mac 版：Developer ID 签名（hardened runtime + 安全时间戳）、Apple 公证、钉票据，
# 再打成同样签名、公证过的 DMG。任何 Mac 上打开都不会被 Gatekeeper 拦，离线也行。
#
# 用法：tools/release-mac.sh [--publish "这一版的更新说明"]
#   --publish  另外在 GitHub Releases（RickeyRen/KeyBoardMAX）上发 v<版本号>，附 DMG 和 SHA-256。
#              不加就只在本机打包，什么都不往外传。
# 公证要 App Store Connect API 密钥，从环境变量读：
#   NOTARY_KEY      AuthKey_XXXX.p8 的路径
#   NOTARY_KEY_ID   密钥 ID
#   NOTARY_ISSUER   Issuer ID
# 输出：$OUT/release-<版本>/KeyBoardMAX-<版本>.dmg（OUT 默认在 DerivedData 下面，不在仓库里）
set -euo pipefail

notes=""
if [[ ${1:-} == --publish ]]; then
  notes=${2:?"--publish 后面写这一版的更新说明"}
fi
REPO=RickeyRen/KeyBoardMAX
NAME=KeyBoardMAX

cd "$(dirname "$0")/.."
: "${NOTARY_KEY:?set NOTARY_KEY to the .p8 file}" "${NOTARY_KEY_ID:?set NOTARY_KEY_ID}" "${NOTARY_ISSUER:?set NOTARY_ISSUER}"
OUT="${OUT:-$HOME/Library/Developer/Xcode/DerivedData/RoyalKey-out}"
version=$(awk -F'"' '/MARKETING_VERSION/ {print $2; exit}' project.yml)
build=$(awk -F'"' '/CURRENT_PROJECT_VERSION/ {print $2; exit}' project.yml)
dir="$OUT/release-$version"
app="$dir/$NAME.app"
dmg="$dir/$NAME-$version.dmg"
notary=(--key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER")

step() { print -P "%B==> $1%b" }

staple() {
  for attempt in 1 2 3 4 5; do
    xcrun stapler staple -q "$1" && return
    print "钉票据失败（第 $attempt 次），重试" >&2; sleep 15
  done
  print "钉票据连续失败：$1" >&2; exit 1
}

notarize() {
  step "公证 $(basename "$1")"
  local result id
  result=$(xcrun notarytool submit "$1" "${notary[@]}" --output-format json)
  id=$(print -r -- "$result" | plutil -extract id raw -)
  for attempt in 1 2 3 4 5; do
    result=$(xcrun notarytool wait "$id" "${notary[@]}" --output-format json) && break
    print "等公证结果断了（第 $attempt 次），接着等 $id" >&2; sleep 10
  done
  if [[ $(print -r -- "$result" | plutil -extract status raw -) != Accepted ]]; then
    xcrun notarytool log "$id" "${notary[@]}" >&2
    print "公证没通过（$id），上面是 Apple 给的原因。" >&2
    exit 1
  fi
}

if [[ -n $notes ]] && gh release view "v$version" --repo $REPO >/dev/null 2>&1; then
  print "GitHub 上已经有 v$version 了：先改 project.yml 里的版本号" >&2; exit 1
fi
[[ -z $(git status --porcelain) ]] || { print "工作区有没提交的改动，发布的版本要和提交对得上" >&2; exit 1 }

rm -rf "$dir" && mkdir -p "$dir"
xcodegen generate >/dev/null

step "编译 Release $version ($build)"
xcodebuild -project RoyalKey.xcodeproj -scheme RoyalKey -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath "$OUT/dd" -quiet build
ditto "$OUT/dd/Build/Products/Release/$NAME.app" "$app"

step "Developer ID 签名"
codesign --force --sign "Developer ID Application" --options runtime --timestamp "$app"
codesign --verify --deep --strict "$app"
info=$(codesign -dvv "$app" 2>&1)
[[ $info == *"Authority=Developer ID Application"* && $info == *"Timestamp="* && $info == *"(runtime)"* ]] \
  || { print "没有 Developer ID 签名、安全时间戳或 hardened runtime：\n$info" >&2; exit 1 }
[[ $(lipo -archs "$app/Contents/MacOS/$NAME") == *arm64* && $(lipo -archs "$app/Contents/MacOS/$NAME") == *x86_64* ]] \
  || print "提醒：不是通用二进制（$(lipo -archs "$app/Contents/MacOS/$NAME")）" >&2

step "试启动"
pkill -f "MacOS/$NAME" 2>/dev/null && sleep 1 || true   # 两个实例会抢键盘
pkill -f "MacOS/御斧键盘" 2>/dev/null && sleep 1 || true   # 改名前的版本
"$app/Contents/MacOS/$NAME" >/dev/null 2>&1 &
pid=$!
sleep 6
kill -0 $pid 2>/dev/null || { print "一启动就退出了，看 ~/Library/Logs/DiagnosticReports 里的崩溃报告" >&2; exit 1 }
kill $pid; wait $pid 2>/dev/null || true

ditto -c -k --keepParent "$app" "$dir/app.zip"
notarize "$dir/app.zip"
staple "$app"
rm "$dir/app.zip"

step "打包 DMG"
staging="$dir/dmg"
mkdir -p "$staging"
ditto "$app" "$staging/$NAME.app"
ln -s /Applications "$staging/Applications"
for attempt in 1 2 3; do
  rm -f "$dmg"
  hdiutil create -quiet -volname "$NAME" -srcfolder "$staging" -fs HFS+ -format UDZO "$dmg"
  hdiutil verify -quiet "$dmg" 2>/dev/null || { print "DMG 第 $attempt 次打出来是坏的，重打" >&2; sleep 3; continue }
  codesign --sign "Developer ID Application" --timestamp "$dmg"
  hdiutil verify -quiet "$dmg" 2>/dev/null && break
  print "DMG 签名后坏了（第 $attempt 次），重打" >&2; sleep 3
done
rm -rf "$staging"
notarize "$dmg"
staple "$dmg"
spctl -a -t open --context context:primary-signature -v "$dmg"
spctl -a -t exec -v "$app"
(cd "$dir" && shasum -a 256 "$(basename "$dmg")" > "$(basename "$dmg").sha256")
print "打好了：$dmg"
cat "$dmg.sha256"

if [[ -n $notes ]]; then
  step "发布到 GitHub Releases"
  git push -q https://github.com/$REPO.git HEAD:main
  gh release create "v$version" "$dmg" "$dmg.sha256" --repo $REPO --target "$(git rev-parse HEAD)" \
    --title "KeyBoardMAX $version" --notes "$notes"
fi
