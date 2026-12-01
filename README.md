# Cubase でも Retro MIDI Player で、レコンポーザっぽいステップ入力と MIMPI の WRD/SRY 再生ができます

![Cubase でも、レコンポーザっぽく打ち込み。MIMPI の WRD・SRY も動く](docs/images/header.jpg)

Cubase のインストゥルメントトラックに VST® 3 プラグインとして読み込むと、App Store 版「Retro MIDI Player」（macOS）の画面がそのまま開きます。Synthesizer V のピアノロールと並べてレコンポーザっぽく打ち込めて、MIMPI の WRD・Sherry の SRY の歌詞や絵も、Cubase の再生に合わせて動きます。

![Cubase の中で、Retro MIDI Player（左）と Synthesizer V Studio 2 のピアノロール（右）を並べて鳴らしているところ](docs/images/cubase_rmp_synthv.jpg)

▶ 紹介動画（YouTube）: https://www.youtube.com/watch?v=8b2PafOL73M

▶ 紹介記事（note）: https://note.com/yasoteien/n/n56218ff44917

- **App Store 版 Retro MIDI Player が必要です。** https://apps.apple.com/app/id6800318755
- このプラグイン（ラッパー）は音を作りません。中で Retro MIDI Player の音源（Audio Unit）を呼び出して、MIDI・再生位置・テンポ・音声・画面・保存を受け渡します。**単体では音が出ません。**

## ラッパーって何？

DAW には、プラグインを読み込む「差し込み口」があります。Logic Pro や GarageBand の差し込み口は Audio Unit という形で、Retro MIDI Player はこの形で入っています。ところが Cubase の差し込み口は VST3 という別の形だけで、Audio Unit は入りません。

ラッパー（wrapper、包む物）は、元のソフトを包んで、外から見た API（ソフト同士の呼び出し方の決まり）だけを相手に合わせる「層」です。今回は、プラグインの規格の違い（VST3 と Audio Unit）を吸収する役目を担っています。海外旅行のコンセントの変換プラグと同じで、Retro MIDI Player 本体は変えずに、Cubase の差し込み口に合う形にしています。

![Logic Pro・GarageBand は Audio Unit で直接つながり、Cubase は VST3 ラッパーをはさんで同じ Retro MIDI Player の Audio Unit につながる図](docs/images/layers.png)

Cubase から見ると、ふつうの VST3 プラグインが 1 つ入っているだけに見えます。中ではラッパーが、Cubase から来た MIDI・再生位置・テンポ・保存の合図を Retro MIDI Player へ渡し、返ってきた音と画面を Cubase へ戻しています。音を出しているのも画面を描いているのも App Store 版の Retro MIDI Player なので、Logic Pro で使う時と同じ音・同じ画面になります。

## 動作を確かめた環境

| 項目 | 確かめた物 |
|---|---|
| DAW | Cubase AI 15.0.30 |
| Retro MIDI Player | 2.0.1（音源の Audio Unit が入っているのは 1.9.0 以降です） |
| macOS | macOS 27 |
| Mac | Apple Silicon |

Intel Mac、Cubase 以外の VST 3 ホストは**未確認**です。

## 入れ方

1. Releases から zip をダウンロードして展開します。
2. 中の `RetroMIDIPlayerVST3Wrapper.vst3` を、次のフォルダへ入れます。

   ```
   ~/Library/Audio/Plug-Ins/VST3/
   ```

3. Cubase を起動します。一覧に出てこない時は、Cubase の「VST プラグインマネージャー」で再スキャンしてください。

## 使い方

1. インストゥルメントトラックを作り、音源に「Retro MIDI Player (VST3 Wrapper)」を選びます。
2. 開いた画面の「曲を開く…」で、曲（RCP / R36 / G36 / MID）を選びます。
3. Cubase で再生すると、Cubase の再生位置に合わせて曲が鳴ります。

選んだ曲は、ファイルの中身ごと Cubase のプロジェクトに保存されます。元のファイルを動かしたり消したりしても、プロジェクトを開き直せば同じ曲が戻ります。

## 気をつけること

- プラグインの画面がキー入力を受けている間は、Cubase のショートカット（スペースキーで再生など）が効かないことがあります。その時は、Cubase のメニューを使うか、Cubase の窓を一度クリックしてから操作してください。
- App Store 版 Retro MIDI Player が入っていない Mac では、音源の代わりに案内の画面が出ます。Retro MIDI Player を入れてから、DAW を開き直してください。
- 音源は DAW とは別のプロセスで動きます。音源が異常終了すると、このプラグインは無音になります（DAW は落ちません）。その時は、プロジェクトを開き直してください。音源が終了する前に、DAW が最後に保存・読み込みをした時点の曲が戻ります。

## 開発者向け: ビルドのしかた

Xcode（コマンドラインツールを含む）と CMake 3.25 以上が要ります。

VST 3 SDK を `external/vst3sdk` に取得します（`external/` はリポジトリに含めていません）。試作は v3.8.1_build_84 で作りました。

```sh
git clone --depth 1 --branch v3.8.1_build_84 --recurse-submodules --shallow-submodules \
  https://github.com/steinbergmedia/vst3sdk.git external/vst3sdk
```

ビルドします。Apple Silicon と Intel の両方（`arm64;x86_64`）向けに作り、配置先の下限は macOS 14.0 です。ビルドの後に SDK の validator が自動で走ります。

```sh
cmake -S . -B build -G "Unix Makefiles" -DCMAKE_BUILD_TYPE=Release
cmake --build build --target RetroMIDIVST3Wrapper -j 8
```

手元で試す時は、ad-hoc 署名をして配置します。

```sh
codesign --force --sign - build/VST3/Release/RetroMIDIPlayerVST3Wrapper.vst3
ditto build/VST3/Release/RetroMIDIPlayerVST3Wrapper.vst3 \
  ~/Library/Audio/Plug-Ins/VST3/RetroMIDIPlayerVST3Wrapper.vst3
```

検査の道具:

```sh
build/bin/Release/validator -e build/VST3/Release/RetroMIDIPlayerVST3Wrapper.vst3   # SDK の拡張検査
cmake --build build --target smoketest
build/bin/Release/smoketest build/VST3/Release/RetroMIDIPlayerVST3Wrapper.vst3       # MIDI・状態・画面の通し試験
build/bin/Release/smoketest --au-fault build/VST3/Release/RetroMIDIPlayerVST3Wrapper.vst3   # 音源のプロセスが落ちた時の試験
```

`--au-fault` は、試験が起こした音源のプロセスを強制終了します。ほかの DAW でこのプラグインを使っている最中には走らせないでください。

- `-DRMW_TEST_MISSING_AU=ON` を付けると、わざと音源を見つけられないようにして、案内の画面を試せます。別のビルドフォルダで作り、配らないでください。
- 診断の記録は `~/Library/Logs/RetroMIDIVST3Wrapper.log` に追記されます。
- 版の正本は `CMakeLists.txt` の `project(VERSION)` です。

配布用の zip は `scripts/release.sh` で作ります（`build/release` でビルドし、Developer ID で署名・公証・staple して `dist/` に zip と SHA-256 を出します）。公証の認証は、事前に `xcrun notarytool store-credentials RMWNotary` で登録したキーチェーンのプロファイルを使います。署名・公証を飛ばして流れだけ試す時は `--dry-run` を付けます（できた zip は配りません）。

```sh
zsh scripts/release.sh            # 本番
zsh scripts/release.sh --dry-run  # 署名・公証なしの試し
```

## ライセンスと商標

- このラッパーのソースコードは MIT ライセンスです（[LICENSE](LICENSE)）。
- VST 3 SDK（Steinberg Media Technologies GmbH）を MIT ライセンスのもとで使っています。SDK の著作権表示とライセンス文は [LICENSE](LICENSE) の後半に載せています。
- VST is a registered trademark of Steinberg Media Technologies GmbH.
- Cubase は Steinberg Media Technologies GmbH の商標です。Mac・macOS・App Store・Apple Silicon は Apple Inc. の商標です。
- このラッパーは Steinberg とは関係のない、個人が作った物です。

## 問い合わせ

https://sites.google.com/view/retro-midi-player

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/steinbergmedia/vst3_doc/8bfca19d3b76a61d093951ba9297047f544caea1/artwork/VST_Compatible_Logo_Steinberg_with_TM_negative.png">
  <img src="https://raw.githubusercontent.com/steinbergmedia/vst3_doc/8bfca19d3b76a61d093951ba9297047f544caea1/artwork/VST_Compatible_Logo_Steinberg_with_TM.png" alt="VST Compatible Logo" width="120">
</picture>
