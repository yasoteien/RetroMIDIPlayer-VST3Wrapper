# Retro MIDI Player VST3 ラッパー（捨てる前提の試作）

Cubase（VST3 しか読まない）から、App Store 版 Retro MIDI Player に同梱された AUv3 音源を使うための VST3 プラグイン。
ラッパー自身は音を作らない。中で AUv3 をプロセス外で生成し、MIDI・再生位置・テンポ・音声・画面・保存を受け渡すだけ。

## ビルドと配置

```sh
cd experiments/cubase-vst3-wrapper
# VST3 SDK（3.8 以降は MIT ライセンス。external/ は .gitignore 済み）
git clone --depth 1 --recurse-submodules --shallow-submodules \
  https://github.com/steinbergmedia/vst3sdk.git external/vst3sdk
cmake -S . -B build -G "Unix Makefiles" -DCMAKE_BUILD_TYPE=Release
cmake --build build --target RetroMIDIVST3Wrapper -j 8   # ビルド後に SDK の validator が自動で走る
# 配置（ad-hoc 署名）
codesign --force --sign - build/VST3/Release/RetroMIDIPlayerVST3Wrapper.vst3
ditto build/VST3/Release/RetroMIDIPlayerVST3Wrapper.vst3 \
  ~/Library/Audio/Plug-Ins/VST3/RetroMIDIPlayerVST3Wrapper.vst3
```

手で検査する時:

```sh
build/bin/Release/validator    build/VST3/Release/RetroMIDIPlayerVST3Wrapper.vst3   # 通常
build/bin/Release/validator -e build/VST3/Release/RetroMIDIPlayerVST3Wrapper.vst3   # 拡張
cmake --build build --target smoketest
build/bin/Release/smoketest    build/VST3/Release/RetroMIDIPlayerVST3Wrapper.vst3   # MIDI・状態・画面の通し試験
```

診断ログは `~/Library/Logs/RetroMIDIVST3Wrapper.log`（追記）。

## 仕組み

| 部品 | ファイル | 役割 |
|---|---|---|
| 入口 | `source/wrapper_entry.cpp` | ファクトリ。楽器（Instrument｜Synth）1種。メールは空文字 |
| 本体 | `source/wrapper_processor.*` | `SingleComponentEffect`。音声入力なし・ステレオ出力1・イベント入力1 |
| AU の呼び出し | `source/au_host.*` | 生成・allocate・MIDI 予約・描画・状態・画面。Objective-C はここに閉じる |
| 画面 | `source/wrapper_view.*` | `IPlugView`（NSView）。AU の画面を親いっぱいに貼る |
| ログ | `source/wrapper_log.*` | 音声スレッドは輪に貯めるだけ。専用の直列キューのタイマーが書き出す |
| 通し試験 | `tests/smoketest.mm` | validator が通さない MIDI・再生状態・状態の往復と境界値・画面 |

- **生成**: `initialize` で `'aumu' 'RmPl' 'RtMd'` を `LoadOutOfProcess` で生成。主スレッドならランループを回して最大 10 秒待つ。
  見つからない・失敗した時は落とさず無音を出し、画面に「Retro MIDI Player（App Store 版）が見つかりません」と出す。
- **準備**: `setActive(true)` で 出力形式（Float32・非インターリーブ・2ch）→ `maximumFramesToRender` →
  `transportStateBlock`・`musicalContextBlock` → 描画・MIDI ブロックの取得 → `allocateRenderResources` の順。
  **AU に求める最大フレーム数は 4096 で頭打ち**にし、それより長い process は分けて描画する（下記）。
- **process**: `ProcessContext` を写し（再生中か・位置・テンポ・拍子・拍位置・小節頭・サイクル）、
  NoteOn/NoteOff/ポリプレッシャーを `scheduleMIDIEventBlock(AUEventSampleTimeImmediate + ずれ)` で渡し、`renderBlock` で VST3 の出力バッファへ直接描く。
  再生・停止の切り替えと位置の飛びは `AUHostTransportStateChanged` で知らせる。
  VST 3.7 以降は申告しないと ProcessContext が来ないことがあるので、`IProcessContextRequirements` で
  拍位置・小節頭・サイクル・テンポ・拍子・再生状態を求めている（SingleComponentEffect の既定は「何も要らない」）。
- **保存**: `getState` は `fullStateForDocument` を binary plist（だめなら NSKeyedArchiver）にし、
  `"RMPW" + 版 + 形式 + 予備 + 本体の長さ(int64) + 本体` で書く。AU が無い時に来た状態は預かり、そのまま返す（プロジェクトから消さない）。

## 分かったこと

- **AU は 4096 フレームを超える描画を `-10874`（TooManyFramesToProcess）で拒む。**
  `maximumFramesToRender` に 8192 を入れると受け入れて読み返しも 8192 を返すが、描画の作業領域は
  生成時に `RetroMIDIAudioUnit.maxFrames`（4096）で固定確保されている（`HostSyncedPlayer.swift` の `scratchCapacity`）。
  validator の可変長ブロック試験で実測した。ラッパー側で 4096 に抑えて回避済み。
  AU 本体の不整合なので、ほかのホスト（大きなバッファで書き出すもの）でも起こりうる。
- 通し試験では、AU はホストブロック2つを描画1回につき1回ずつ、描画を呼んだのと同じスレッドから呼んだ
  （985 回ずつ、別スレッド 0）。MIDI の「今の描画の頭からのずれ」も効いている（ずれ 400 → 音の出始め 449）。

## Cubase での確認（2026-12-01、Cubase AI 15.0.30・Apple Silicon、メインセッションが画面で確認）

- **スキャン**: `vstscannermaster.log` に `RetroMIDIPlayerVST3Wrapper OK (302 ms)`。弾かれなかった。
- **窓**: インストゥルメントトラックの選択肢に「Retro MIDI Player (VST3 Wrapper)」が出て、挿すと AU の画面がそのまま開いた。
  「曲を開く…」のシートも出て、RCP（審査員向けサンプル）を読み込めた。
- **再生への追従**: Cubase の再生でプラグインの位置が進み、Stereo Out に約 -6.5dB の音が出た。
  ログは `再生=1 ppq=1.525→5.525→9.525…（2秒ごと）小節頭=4,8,12 tempo=120 文脈=あり`、描画失敗 0。
- **保存と開き直し**: 保存時の getState は 34698 バイト（曲入り）。元の RCP を隠してから開き直すと
  `setState: 34698 バイト、適用=1` で同じ曲が戻り、再生で音が出た（-4.9dB）。

### Cubase で操作して気づいたこと

- AU の窓（別プロセス）がキー入力を持つので、Cubase のショートカット（スペースで再生など）が効かない時がある。
  メニューか Cubase 側の窓をクリックしてから操作する。
- 確かめていないもの: 鍵盤（MIDI トラック）からの発音、書き出し（オーディオミックスダウン）、窓の大きさ変更、
  Intel Mac・Rosetta、AU が入っていない Mac での表示。

## 確かめていないこと（試作時点）

- ~~Cubase での動作すべて~~ → 上の節で確認した。
- Cubase のスキャナが `initialize` の AU 生成（初回 0.2〜0.5 秒、最大 10 秒待つ）をどう扱うか。
- 曲を読み込んだ状態での再生追従（試験は曲なし）と、曲入りの状態の大きさ・往復。
- AU が見つからない時の経路（この Mac には AU が入っているので通していない）。
- Intel Mac・Rosetta で動かした Cubase（arm64 だけをビルドしている。Cubase 15 本体は x86_64/arm64 の両対応）。
- `IPlugFrame::resizeView` を通る画面の大きさ合わせ（試験用ホストは IPlugFrame を渡していない）。
- NSKeyedArchiver への切り替え（今の AU の状態は binary plist にできたので通っていない）。
- CC・ピッチベンド・プログラムチェンジ（VST3 はイベントで来ないので未対応。`IMidiMapping` が要る）。
