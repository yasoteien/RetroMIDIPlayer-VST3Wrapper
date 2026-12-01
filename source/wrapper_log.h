// 診断用のログ（~/Library/Logs/RetroMIDIVST3Wrapper.log へ追記。1MB を超えたら .log.old へ回す）。
// - 音声スレッド以外: rmwLog() でそのまま直列キューへ書き込みを頼む。
// - 音声スレッド: rmwLogRT() で固定長の輪に貯めるだけにする（確保もファイル操作もしない）。
//   輪は専用の直列キューのタイマー（0.5 秒ごと）が吐き出す。主スレッドのランループが回らない
//   validator（コマンドラインのツール）でもログが出るよう、主スレッドのタイマーにはしていない。
#pragma once

namespace RetroMIDIWrapper {

// 音声スレッド以外から呼ぶ（printf 形式）
void rmwLog (const char* format, ...) __attribute__ ((format (printf, 1, 2)));

// 音声スレッドから呼ぶ（printf 形式。輪が一杯なら黙って捨てる）
void rmwLogRT (const char* format, ...) __attribute__ ((format (printf, 1, 2)));

// 貯まっている分をすぐ書き出す（setActive(false)・terminate で同期的に呼ぶ）
void rmwLogFlush ();

} // namespace RetroMIDIWrapper
