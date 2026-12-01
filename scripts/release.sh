#!/bin/zsh
# 配布用の zip を作る台本。
#
# 使い方:
#   zsh scripts/release.sh               # 本番（ビルド → 署名 → 公証 → staple → zip → 検査）
#   zsh scripts/release.sh --dry-run     # 署名・公証を飛ばす（ビルド → zip → 検査）。未署名の試し用
#   zsh scripts/release.sh --check-dist  # dist/ の検査（手順7）だけをやり直す
#
# 環境変数:
#   RMW_SIGN_IDENTITY   署名に使う身元。省略時はキーチェーンから "Developer ID Application:" を1つだけ選ぶ
#   RMW_NOTARY_PROFILE  公証に使うキーチェーンのプロファイル名（既定 RMWNotary）。
#                       Apple ID・パスワードはこの台本に書かず、事前に次で登録しておく:
#                       xcrun notarytool store-credentials RMWNotary
#
# commit・push・GitHub への操作はしない。

set -e
set -u
set -o pipefail

# --- 場所と定数 ---
readonly ROOT="${0:A:h:h}"
readonly BUILD_DIR="$ROOT/build/release"
readonly DIST_DIR="$ROOT/dist"
readonly BUNDLE_NAME="RetroMIDIPlayerVST3Wrapper.vst3"
readonly PACKAGE_BASE="RetroMIDIPlayerVST3Wrapper"
readonly SDK_LICENSE="$ROOT/external/vst3sdk/LICENSE.txt"
readonly NOTARY_PROFILE="${RMW_NOTARY_PROFILE:-RMWNotary}"
# ツールのシェルでは grep が別物に差し替わっていることがあるので、実体を直接呼ぶ
readonly GREP=/usr/bin/grep
# メールアドレスの形（x@y.z）
readonly EMAIL_RE='[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}'

# --- 小道具 ---
step() { print -r -- ""; print -r -- "=== $* ==="; }
fail() { print -r -- "エラー: $*" >&2; exit 1; }

# --- 引数 ---
MODE=release
case "${1:-}" in
    "") ;;
    --dry-run) MODE=dry-run ;;
    --check-dist) MODE=check-dist ;;
    *) fail "知らない引数です: $1（使えるのは --dry-run と --check-dist だけ）" ;;
esac
[[ $# -le 1 ]] || fail "引数は1つまでです"

# --- 手順7: dist/ の検査（メールアドレスと /Users/ が無いこと） ---
# zip は展開した中身も見る。バイナリも文字列として走査する。
check_dist() {
    step "7. dist/ の検査（メールアドレス・/Users/）"
    [[ -d "$DIST_DIR" ]] || fail "dist/ がありません"
    local scan_dir
    scan_dir="$(mktemp -d "$ROOT/build/scan.XXXXXX")"
    local found=0 f z hits

    # zip を1つずつ別の場所へ展開する
    for z in "$DIST_DIR"/**/*.zip(N); do
        local dest="$scan_dir/${z:t:r}"
        mkdir -p "$dest"
        ditto -x -k "$z" "$dest" || fail "展開できません: ${z:t}"
    done

    for f in "$DIST_DIR"/**/*(.ND) "$scan_dir"/**/*(.ND); do
        hits="$(LC_ALL=C $GREP -a -o -E "$EMAIL_RE" "$f" | sort -u | head -5 || true)"
        if [[ -n "$hits" ]]; then
            print -r -- "  メールアドレスの形: ${f#$ROOT/}" >&2
            print -r -- "$hits" | sed 's/^/      /' >&2
            found=1
        fi
        if LC_ALL=C $GREP -a -q -F "/Users/" "$f"; then
            print -r -- "  /Users/ を含む: ${f#$ROOT/}" >&2
            LC_ALL=C $GREP -a -o -E "/Users/[^[:space:][:cntrl:]\"']{0,60}" "$f" | sort -u | head -5 | sed 's/^/      /' >&2 || true
            found=1
        fi
    done
    typeset -a all_files
    all_files=("$DIST_DIR"/**/*(.ND) "$scan_dir"/**/*(.ND))
    local count=${#all_files}
    rm -rf "$scan_dir"
    [[ $found -eq 0 ]] || fail "dist/ にメールアドレスか /Users/ が入っています。配らずに原因を直してください"
    print -r -- "検査した物: ${count} 件（zip の展開分を含む）。メールアドレス・/Users/ ともに無し"
}

if [[ $MODE == check-dist ]]; then
    check_dist
    exit 0
fi

# --- 手順1: 版を読む（project( … VERSION x.y.z … ) は複数行にまたがる） ---
step "1. 版を読む"
VERSION="$(/usr/bin/perl -0777 -ne 'print $1 if /\bproject\s*\(\s*\w+[^)]*?\bVERSION\s+(\S+)/s' "$ROOT/CMakeLists.txt")"
[[ "$VERSION" =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]] || fail "CMakeLists.txt から版を読めません（読めた値: '${VERSION}'）"
print -r -- "版: $VERSION（モード: $MODE）"

# --- 事前検査（長いビルドの前に、足りない物で止める） ---
step "事前検査"
for tool in cmake ditto lipo shasum codesign; do
    command -v "$tool" >/dev/null || fail "$tool がありません"
done
[[ -f "$ROOT/external/vst3sdk/CMakeLists.txt" ]] || fail "VST3 SDK がありません。README の手順で external/vst3sdk に clone してください"
[[ -f "$SDK_LICENSE" ]] || fail "VST3 SDK のライセンス文がありません: ${SDK_LICENSE#$ROOT/}"
[[ -f "$ROOT/README.md" && -f "$ROOT/LICENSE" ]] || fail "README.md か LICENSE がありません"

SIGN_IDENTITY=""
if [[ $MODE == release ]]; then
    xcrun --find notarytool >/dev/null 2>&1 || fail "notarytool がありません（Xcode を入れてください）"
    xcrun --find stapler >/dev/null 2>&1 || fail "stapler がありません（Xcode を入れてください）"
    if [[ -n "${RMW_SIGN_IDENTITY:-}" ]]; then
        SIGN_IDENTITY="$RMW_SIGN_IDENTITY"
    else
        # 有効な署名用の身元から "Developer ID Application:" で始まる物だけを拾う
        typeset -a ids
        ids=("${(@f)$(security find-identity -v -p codesigning | sed -n 's/^ *[0-9][0-9]*) [0-9A-F]\{40\} "\(Developer ID Application:.*\)"$/\1/p')}")
        ids=(${ids:#})  # 空行を除く
        if (( ${#ids} == 0 )); then
            fail "署名に使う \"Developer ID Application:\" の証明書がキーチェーンにありません。
  Apple Developer の「Certificates」で Developer ID Application を作って入れるか、
  RMW_SIGN_IDENTITY で身元を指定してください。署名・公証なしで試すだけなら --dry-run を使います。"
        elif (( ${#ids} > 1 )); then
            print -r -- "候補:" >&2
            print -l -- "${ids[@]}" | sed 's/^/  /' >&2
            fail "\"Developer ID Application:\" の証明書が ${#ids} 個あります。RMW_SIGN_IDENTITY でどれか1つを指定してください"
        fi
        SIGN_IDENTITY="${ids[1]}"
    fi
    print -r -- "署名の身元: $SIGN_IDENTITY"
    print -r -- "公証のプロファイル: $NOTARY_PROFILE"
fi

# --- 手順2: クリーンな場所で Release ビルド（ユニバーサル） ---
step "2. Release ビルド（build/release を作り直す）"
rm -rf "$BUILD_DIR"
# __FILE__ などに作業場所の絶対パスが焼かれないよう、ソースの場所を "." に置き換える
typeset -a prefix_flags
for lang in C CXX OBJC OBJCXX; do
    prefix_flags+=("-DCMAKE_${lang}_FLAGS=-ffile-prefix-map=$ROOT=.")
done
cmake -S "$ROOT" -B "$BUILD_DIR" -G "Unix Makefiles" \
    -DCMAKE_BUILD_TYPE=Release \
    -DRMW_TEST_MISSING_AU=OFF \
    "${prefix_flags[@]}"
# validator はビルドの後処理で走り、通らなければビルドが失敗する
cmake --build "$BUILD_DIR" --target RetroMIDIVST3Wrapper -j "$(sysctl -n hw.ncpu)"

BUNDLE="$BUILD_DIR/VST3/Release/$BUNDLE_NAME"
[[ -d "$BUNDLE" ]] || fail "ビルドの生成物がありません: ${BUNDLE#$ROOT/}"
BINARY="$BUNDLE/Contents/MacOS/${PACKAGE_BASE}"
[[ -f "$BINARY" ]] || fail "実行ファイルがありません: ${BINARY#$ROOT/}"
archs="$(lipo -archs "$BINARY")"
[[ " $archs " == *" arm64 "* && " $archs " == *" x86_64 "* ]] || fail "ユニバーサルになっていません（$archs）"
print -r -- "アーキテクチャ: $archs"

# 後処理の validator とは別に、できた物へもう一度かけて終了コードを確かめる
VALIDATOR="$BUILD_DIR/bin/Release/validator"
[[ -x "$VALIDATOR" ]] || fail "validator がありません: ${VALIDATOR#$ROOT/}"
"$VALIDATOR" "$BUNDLE" > "$BUILD_DIR/validator.log" 2>&1 || {
    tail -40 "$BUILD_DIR/validator.log" >&2
    fail "validator が通りません（全文: ${BUILD_DIR#$ROOT/}/validator.log）"
}
print -r -- "validator: $(LC_ALL=C $GREP -m1 "^Result:" "$BUILD_DIR/validator.log" || print -r -- "通過")"

if [[ $MODE == release ]]; then
    # --- 手順3: 署名（これより後にバンドルへ手を入れてよいのは staple だけ） ---
    step "3. 署名"
    # 拡張属性（provenance や SDK が moduleinfo.json に付ける署名の属性）を外してから署名する
    xattr -cr "$BUNDLE"
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$BUNDLE"
    codesign --verify --deep --strict --verbose=2 "$BUNDLE"
    sig_info="$(codesign -dvv "$BUNDLE" 2>&1)"
    [[ "$sig_info" == *"Authority=Developer ID Application:"* ]] || fail "Developer ID で署名されていません"
    [[ "$sig_info" =~ "flags=0x[0-9a-f]+\([^)]*runtime" ]] || fail "Hardened Runtime が付いていません"
    [[ "$sig_info" == *"Timestamp="* ]] || fail "署名にタイムスタンプがありません"
    print -r -- "署名: Developer ID・Hardened Runtime・タイムスタンプを確認"

    # --- 手順4: 公証 ---
    step "4. 公証"
    NOTARY_ZIP="$BUILD_DIR/${PACKAGE_BASE}-${VERSION}-notarize.zip"
    ditto -c -k --keepParent "$BUNDLE" "$NOTARY_ZIP"
    NOTARY_JSON="$BUILD_DIR/notary-submit.json"
    # 終了コードには頼らず、結果の status を読む（ここで落ちるとログを出せないので || true）
    xcrun notarytool submit "$NOTARY_ZIP" --keychain-profile "$NOTARY_PROFILE" \
        --wait --output-format json > "$NOTARY_JSON" || true
    notary_status="$(plutil -extract status raw -o - "$NOTARY_JSON" 2>/dev/null || true)"
    notary_id="$(plutil -extract id raw -o - "$NOTARY_JSON" 2>/dev/null || true)"
    print -r -- "公証の結果: ${notary_status:-（読めず）} id=${notary_id:-（なし）}"
    if [[ "$notary_status" != "Accepted" ]]; then
        cat "$NOTARY_JSON" >&2 || true
        if [[ -n "$notary_id" ]]; then
            xcrun notarytool log "$notary_id" --keychain-profile "$NOTARY_PROFILE" >&2 || true
        fi
        fail "公証が Accepted になりませんでした"
    fi

    # --- 手順5: staple ---
    step "5. staple"
    xcrun stapler staple "$BUNDLE"
    xcrun stapler validate "$BUNDLE"
    codesign --verify --deep --strict --verbose=2 "$BUNDLE"
    # spctl は参考表示だけにする。.vst3 のようなアプリでないバンドルは、
    # 公証済みでも「アプリではない」として rejected と出ることがあるため、合否には使わない
    print -r -- "参考: spctl の判定（合否には使わない）"
    spctl -a -t open --context context:primary-signature -vv "$BUNDLE" 2>&1 | sed 's/^/  /' || true
fi

# --- 手順6: 配布の zip ---
step "6. 配布の zip"
if [[ $MODE == release ]]; then
    ZIP_NAME="${PACKAGE_BASE}-${VERSION}.zip"
else
    # 未署名の試し用だと名前で分かるようにする（誤って配らないため）
    ZIP_NAME="${PACKAGE_BASE}-${VERSION}-dryrun-unsigned.zip"
fi
rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"
STAGE="$BUILD_DIR/stage/${PACKAGE_BASE}-${VERSION}"
rm -rf "$BUILD_DIR/stage"
mkdir -p "$STAGE/THIRD_PARTY_LICENSES"
ditto "$BUNDLE" "$STAGE/$BUNDLE_NAME"
cp "$ROOT/README.md" "$ROOT/LICENSE" "$STAGE/"
cp "$SDK_LICENSE" "$STAGE/THIRD_PARTY_LICENSES/VST3_SDK_LICENSE.txt"
ditto -c -k --norsrc --noextattr --keepParent "$STAGE" "$DIST_DIR/$ZIP_NAME"
# 絶対パスが .sha256 に入らないよう、dist の中でファイル名だけを渡す
( cd "$DIST_DIR" && shasum -a 256 "$ZIP_NAME" > "$ZIP_NAME.sha256" )
print -r -- "作った物:"
ls -l "$DIST_DIR" | sed 's/^/  /'
print -r -- "zip の中身:"
unzip -l "$DIST_DIR/$ZIP_NAME" | sed 's/^/  /'

# --- 手順7 ---
check_dist

step "完了"
if [[ $MODE == dry-run ]]; then
    print -r -- "注意: --dry-run の zip は署名・公証をしていません。配らないでください。"
fi
print -r -- "dist/$ZIP_NAME"
