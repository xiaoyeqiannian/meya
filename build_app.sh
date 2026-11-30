#!/bin/zsh
set -euo pipefail

project_dir="${0:A:h}"
build_dir="$project_dir/.build"
output_app_dir="$project_dir/麦芽 Meya.app"
staging_app_dir="$build_dir/Meya.app.staging"
app_dir="$staging_app_dir"
module_cache="$project_dir/.cache/swift-app-modules"

mkdir -p "$build_dir" "$module_cache"

rm -rf "$staging_app_dir"
cleanup_staging() {
  rm -rf "$staging_app_dir"
}
trap cleanup_staging EXIT

xcrun swiftc \
  "$project_dir/app/MeyaFramedProtocol.swift" \
  "$project_dir/app/LocalVoiceInput.swift" \
  -o "$build_dir/Meya" \
  -parse-as-library \
  -module-cache-path "$module_cache" \
  -framework Cocoa \
  -framework AVFoundation \
  -framework Carbon \
  -framework ApplicationServices \
  -framework InputMethodKit

xcrun swiftc \
  "$project_dir/app/RegisterInputMethod.swift" \
  -o "$build_dir/register-input-method" \
  -module-cache-path "$module_cache" \
  -framework Carbon

xcrun swiftc \
  "$project_dir/app/GenerateIcon.swift" \
  -o "$build_dir/generate-icon" \
  -module-cache-path "$module_cache" \
  -framework AppKit

xcrun swiftc \
  "$project_dir/app/PackIcns.swift" \
  -o "$build_dir/pack-icns" \
  -module-cache-path "$module_cache"

mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Helpers" "$app_dir/Contents/Resources"
cp "$build_dir/Meya" "$app_dir/Contents/MacOS/Meya"
cp "$build_dir/register-input-method" "$app_dir/Contents/Helpers/register-input-method"
cp "$project_dir/app/Info.plist" "$app_dir/Contents/Info.plist"
/usr/bin/plutil -replace LocalVoiceProjectPath -string "$project_dir" "$app_dir/Contents/Info.plist"
"$build_dir/generate-icon" "$app_dir/Contents/Resources/MeyaInputSource-v3.pdf" 512 app "$project_dir/app/MayaMascot3D.png"
"$build_dir/generate-icon" "$app_dir/Contents/Resources/MeyaStatus-v5.pdf" 128 template
cp "$project_dir/app/MayaMascot3D.png" "$app_dir/Contents/Resources/MayaMascot3D.png"

iconset_dir="$build_dir/Meya.iconset"
rm -rf "$iconset_dir"
mkdir -p "$iconset_dir"
for spec in \
  "16 icon_16x16.png" \
  "32 icon_16x16@2x.png" \
  "32 icon_32x32.png" \
  "64 icon_32x32@2x.png" \
  "128 icon_128x128.png" \
  "256 icon_128x128@2x.png" \
  "256 icon_256x256.png" \
  "512 icon_256x256@2x.png" \
  "512 icon_512x512.png" \
  "1024 icon_512x512@2x.png"; do
  size="${spec%% *}"
  name="${spec#* }"
  "$build_dir/generate-icon" "$iconset_dir/$name" "$size" app "$project_dir/app/MayaMascot3D.png"
done
"$build_dir/pack-icns" "$iconset_dir" "$app_dir/Contents/Resources/Meya-v3.icns"
mkdir -p "$app_dir/Contents/Resources/zh_CN.lproj"
cp "$project_dir/app/zh_CN.lproj/InfoPlist.strings" "$app_dir/Contents/Resources/zh_CN.lproj/InfoPlist.strings"
chmod +x "$app_dir/Contents/MacOS/Meya"
chmod +x "$app_dir/Contents/Helpers/register-input-method"
# 不用 hardened runtime，也不用默认的 anchor apple generic。
# TCC 按代码签名要求保存授权。临时签名的 cdhash 会随每次编译变化，
# 设置页可能仍显示已勾选，但新进程会被 tccd 当成另一个应用。
local_signing_keychain_v2="$HOME/Library/Keychains/MeyaSigningV2.keychain-db"
legacy_signing_keychain="$HOME/Library/Keychains/MeyaLocalSigning.keychain-db"
stable_signing_keychain="$HOME/Library/Keychains/MeyaSigningStable.keychain-db"
stable_signing_keychain_passphrase="${MEYA_SIGNING_KEYCHAIN_PASSWORD:-}"
stable_signing_name="Meya Local Code Signing Stable"
codesign_keychain=()
certificate_keychain=()
codesign_identity=""
using_generated_stable_identity=false

find_codesign_identity() {
  local keychain="$1"
  local name="$2"
  security find-identity -v -p codesigning "$keychain" 2>/dev/null \
    | awk -F'"' -v wanted="$name" '$2 == wanted {print $1}' \
    | awk '{print $NF; exit}'
}

create_stable_signing_identity() {
  local keychain="$1"
  local password="$2"
  local name="$3"
  local temp_dir
  local private_key
  local certificate
  local bundle

  if [[ ! -f "$keychain" ]]; then
    security create-keychain -p "$password" "$keychain"
  fi
  security unlock-keychain -p "$password" "$keychain"
  security set-keychain-settings -lut 21600 "$keychain" >/dev/null 2>&1 || true

  temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/meya-signing.XXXXXX")"
  private_key="$temp_dir/meya-signing.key"
  certificate="$temp_dir/meya-signing.crt"
  bundle="$temp_dir/meya-signing.p12"
  trap 'rm -rf "$temp_dir"' RETURN

  /usr/bin/openssl req -new -x509 -newkey rsa:2048 -nodes -sha256 \
    -days 3650 \
    -subj "/CN=$name/OU=$name" \
    -addext "basicConstraints=critical,CA:false" \
    -addext "keyUsage=digitalSignature" \
    -addext "extendedKeyUsage=codeSigning" \
    -keyout "$private_key" \
    -out "$certificate" >/dev/null 2>&1
  /usr/bin/openssl pkcs12 -export \
    -inkey "$private_key" \
    -in "$certificate" \
    -out "$bundle" \
    -passout "pass:$password" \
    -name "$name" >/dev/null 2>&1
  security import "$bundle" -k "$keychain" -P "$password" -T /usr/bin/codesign >/dev/null
  security set-key-partition-list \
    -S apple-tool:,apple:,codesign: \
    -s -k "$password" "$keychain" >/dev/null 2>&1 || true
  trap - RETURN
  rm -rf "$temp_dir"
}

select_keychain_identity() {
  local keychain="$1"
  local name="$2"
  local identity
  identity="$(find_codesign_identity "$keychain" "$name")"
  if [[ -n "$identity" ]]; then
    codesign_identity="$identity"
    codesign_keychain=(--keychain "$keychain")
    certificate_keychain=("$keychain")
    return 0
  fi
  return 1
}

if [[ -f "$local_signing_keychain_v2" ]]; then
  if security unlock-keychain -p '' "$local_signing_keychain_v2" 2>/dev/null; then
    select_keychain_identity "$local_signing_keychain_v2" "Meya Local Code Signing V2" || true
  else
    echo "MeyaSigningV2 钥匙串不可用，改用其他持久签名身份。" >&2
  fi
fi
if [[ -z "$codesign_identity" ]]; then
  codesign_identity="$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development/{print $2; exit}')"
fi
if [[ -z "$codesign_identity" && -f "$legacy_signing_keychain" ]]; then
  select_keychain_identity "$legacy_signing_keychain" "Meya Local Code Signing" || true
fi
if [[ -z "$codesign_identity" ]]; then
  if ! select_keychain_identity "$stable_signing_keychain" "$stable_signing_name" 2>/dev/null; then
    echo "未找到可复用的签名身份，正在创建麦芽的持久本地签名身份。" >&2
    create_stable_signing_identity \
      "$stable_signing_keychain" \
      "$stable_signing_keychain_passphrase" \
      "$stable_signing_name"
  fi
  if select_keychain_identity "$stable_signing_keychain" "$stable_signing_name"; then
    using_generated_stable_identity=true
  else
    echo "无法取得麦芽的持久签名身份；拒绝使用临时签名，因为它会让麦克风、辅助功能和输入监控权限在重装后失效。" >&2
    exit 1
  fi
fi
signed_req_file="$build_dir/meya-signed.req"
sign_nested() {
  local identity="$1"
  codesign "${codesign_keychain[@]}" --force --sign "$identity" "$app_dir/Contents/Helpers/register-input-method"
}

if [[ -n "$codesign_identity" ]]; then
  if ! sign_nested "$codesign_identity"; then
    echo "签名身份存在但不可用；已停止构建，避免临时签名导致麦芽权限失效。" >&2
    exit 1
  fi
  # Derive the signing OU from the selected certificate at build time.
  # This preserves the stable TCC requirement without publishing a maintainer
  # identifier in the repository. Self-signed certificates fall back to their
  # public certificate hash.
  identity_upper="$(printf '%s' "$codesign_identity" | tr '[:lower:]' '[:upper:]')"
  certificate_alias="$(security find-certificate -a -Z "${certificate_keychain[@]}" \
    | awk -v wanted="$identity_upper" '
      $0 == "SHA-1 hash: " wanted { found=1; next }
      found && /"alis"<blob>=/ {
        line=$0
        sub(/^.*"alis"<blob>="/, "", line)
        sub(/".*$/, "", line)
        print line
        exit
      }
    ')"
  certificate_ou=""
  if [[ -n "$certificate_alias" ]]; then
    certificate_ou="$(security find-certificate -c "$certificate_alias" -p \
      "${certificate_keychain[@]}" \
      | openssl x509 -noout -subject -nameopt RFC2253 2>/dev/null \
      | awk -F'OU=' 'NF > 1 {split($2, value, ","); print value[1]; exit}')"
  fi
  if [[ "$using_generated_stable_identity" == true ]]; then
    certificate_ou="Meya Local Code Signing Stable"
  fi
  if [[ -n "$certificate_ou" && ${#certificate_ou} -le 64 ]]; then
    printf 'designated => identifier "com.dp.inputmethod.LocalVoiceInput" and certificate leaf[subject.OU] = "%s"\n' \
      "$certificate_ou" > "$signed_req_file"
  else
    printf 'designated => identifier "com.dp.inputmethod.LocalVoiceInput" and certificate leaf = H"%s"\n' \
      "$codesign_identity" > "$signed_req_file"
  fi
  if ! codesign --force \
      "${codesign_keychain[@]}" \
      --entitlements "$project_dir/app/LocalVoiceInput.entitlements" \
      --requirements "$signed_req_file" \
      --sign "$codesign_identity" "$app_dir"; then
    echo "签名身份存在但不可用；已停止构建，避免临时签名导致麦芽权限失效。" >&2
    exit 1
  fi
else
  echo "签名身份初始化失败；未生成应用。" >&2
  exit 1
fi
codesign --verify --deep --strict "$app_dir"
rm -rf "$output_app_dir"
mv "$staging_app_dir" "$output_app_dir"
app_dir="$output_app_dir"
echo "签名身份: $codesign_identity"
echo "签名要求: $(codesign -d -r- "$app_dir" 2>&1 | awk '/designated/{print}')"

echo "已构建: $app_dir"
