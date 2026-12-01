// ラッパーの識別子・表記・パラメータ番号の決まり。メールアドレスは書かない（公開する前提のため）。
// パラメータ番号は Cubase のプロジェクトとオートメーションに保存されるので、公開した後は変えない。
#pragma once

#include "pluginterfaces/base/funknown.h"
#include "pluginterfaces/vst/ivstmidicontrollers.h"
#include "pluginterfaces/vst/vsttypes.h"

namespace RetroMIDIWrapper {

// 2026-12-01 に uuidgen で新しく作った値（278C7B2B-A477-466C-8D25-AB54049ACA4B）
static const Steinberg::FUID kProcessorUID (0x278C7B2B, 0xA477466C, 0x8D25AB54, 0x049ACA4B);

#define RMW_VENDOR_NAME "Retro MIDI"
#define RMW_VENDOR_URL "https://sites.google.com/view/retro-midi-player"
#define RMW_VENDOR_EMAIL ""
#define RMW_PLUGIN_NAME "Retro MIDI Player (VST3 Wrapper)"
// 版の正本は CMakeLists.txt の project(VERSION)。ビルド時に -D で渡る
#ifndef RMW_VERSION_STR
#error "RMW_VERSION_STR は CMakeLists.txt から渡す"
#endif

// App Store 版 Retro MIDI Player（AU が見つからない時の案内で開く）
#define RMW_APP_STORE_URL "macappstore://apps.apple.com/app/id6800318755"

// 呼び出す AUv3（App Store 版 Retro MIDI Player に同梱。Info.plist から確認済み）
// type 'aumu' / subtype 'RmPl' / manufacturer 'RtMd'
constexpr unsigned int kAUType = 'aumu';
#if RMW_TEST_MISSING_AU
// 試験ビルドだけ: 存在しない subtype にして「見つからない時の画面」を出す
constexpr unsigned int kAUSubType = 'RmXX';
#else
constexpr unsigned int kAUSubType = 'RmPl';
#endif
constexpr unsigned int kAUManufacturer = 'RtMd';

// ---- MIDI のパラメータ（IMidiMapping でホストが CC などを割り当てる先） ----
constexpr int kMidiChannelCount = 16;
// CC 0〜127・アフタータッチ（128）・ピッチベンド（129）の 130 個。
// この数はパラメータ番号の計算（チャンネル × 130 + 番号）に入るので、SDK の列挙（kCountCtrlNumber）から
// 取らずに直値で持つ。SDK の更新で列挙が伸びても、公開済みの番号がずれないようにするため。
constexpr int kMidiControllerCount = 130;
// SDK 側の番号が変わったら、ここで気づく（番号の決まりは変えず、IMidiMapping の受け付けを見直す）
static_assert (Steinberg::Vst::kAfterTouch == 128 && Steinberg::Vst::kPitchBend == 129,
               "SDK のアフタータッチ・ピッチベンドの番号が変わった");
static_assert (Steinberg::Vst::kCountCtrlNumber == kMidiControllerCount,
               "SDK のコントローラの数が変わった。公開済みのパラメータ番号（1 チャンネル 130 個）は変えない");
// CC 用の番号: kMidiCCParamBase + チャンネル × 130 + コントローラ番号（1000〜3079）
constexpr Steinberg::Vst::ParamID kMidiCCParamBase = 1000;
// 4000〜4015 は使わない予約（将来も別の用途に割り当てない）。
// 公開前の試作で、プログラムチェンジの選択パラメータ（4000 + チャンネル）に使っていた番号。
// 中の AU はホストからのプログラムチェンジを意図して捨てる（鍵盤側の音色ボタンで、選んだチャンネルの
// 音色が変わらないようにする仕様。Logic Pro などで直接使う時も同じ）ので、効かない操作部を公開しない
// ために外した。プログラム一覧・チャンネルごとの単位（Unit）も同じ理由で持たない。
constexpr Steinberg::Vst::ParamID kReservedParamFirst = 4000;
constexpr Steinberg::Vst::ParamID kReservedParamLast = 4015;

constexpr Steinberg::Vst::ParamID midiCCParamID (int channel, int controller)
{
	return kMidiCCParamBase + (Steinberg::Vst::ParamID)(channel * kMidiControllerCount + controller);
}
} // namespace RetroMIDIWrapper
