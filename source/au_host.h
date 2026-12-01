// AUv3（Retro MIDI Player の音源）を呼び出す部品。Objective-C の型はこのヘッダに出さない。
// - 生成（プロセス外）、処理の準備（allocate）と片付け、MIDI の予約、描画、状態の保存と復元、画面の取得。
// - 描画と MIDI の予約は音声スレッドから、それ以外は主スレッド（validator・Cubase の初期化の流れ）から呼ぶ。
#pragma once

#include <cstddef>
#include <cstdint>
#include <functional>
#include <string>
#include <vector>

namespace RetroMIDIWrapper {

// ホストの再生状態の写し。process が描画の前に書き、AU へ渡すブロック2つが読むだけ。
struct HostTimeInfo
{
	double sampleRate = 44100.0;
	double tempo = 120.0;
	double timeSigNumerator = 4.0;
	long timeSigDenominator = 4;
	double ppqPosition = 0.0; // 拍位置（4分音符単位）
	double barStartPpq = 0.0; // 今の小節の頭の拍位置
	double samplePosition = 0.0; // 再生位置（サンプル）
	double cycleStartPpq = 0.0;
	double cycleEndPpq = 0.0;
	bool playing = false;
	bool recording = false;
	bool cycling = false;
	bool changed = false; // 再生・停止の切り替え、位置の飛びがあった
};

class AUHost
{
public:
	AUHost ();
	~AUHost ();

	AUHost (const AUHost&) = delete;
	AUHost& operator= (const AUHost&) = delete;

	// AU をプロセス外で生成する。主スレッドならランループを回しながら、それ以外ならセマフォで最大 timeoutSeconds 待つ
	bool instantiate (double timeoutSeconds);
	bool isInstantiated () const;
	const std::string& lastError () const { return error; }

	// 出力形式・最大フレーム数・ホストブロックを設定してから allocate する。
	// offline は書き出しなど実時間でない処理の時に true（AU へ renderingOffline で伝える）
	bool allocate (double sampleRate, uint32_t maxFrames, bool offline);
	void deallocate ();
	bool isAllocated () const;
	uint32_t maximumFramesToRender () const;

	// ---- 音声スレッド ----
	// 描画の前に書く（ブロック2つが読む）
	HostTimeInfo& timeInfo () { return info; }
	// 3バイトまでの MIDI を、次の描画の頭からのずれ（サンプル）で予約する。
	// 渡せた時だけ true（allocate 前・MIDI ブロックが無い時は false）
	bool scheduleMIDI (int64_t sampleOffset, const uint8_t* bytes, int length);
	// 2ch を描画する。frames は maximumFramesToRender 以下。失敗時は無音で埋めて false。
	// 2026-12-01 の実測（tests/smoketest の --au-fault・--au-hang）:
	// - AU のプロセスが落ちた（SIGKILL）後は、2 ミリ秒以内に失敗が返る。
	// - AU のプロセスを止めた（SIGSTOP）間は、描画の呼び出しが 30 秒待っても戻らなかった
	//   （止まっていたのは AUAudioUnit_XPC の描画の中の待ち。期限があるのかは確かめていない）。
	//   このラッパーの側には、この待ちを打ち切る手立てを入れていない。
	bool render (float* left, float* right, uint32_t frames);
	// 最後に失敗した描画の OSStatus（ログ用。失敗が無ければ 0）
	int32_t lastRenderStatus () const;

	// ---- 状態（音声スレッド以外。AU 側はどのスレッドからでも受ける作り） ----
	// AU の fullStateForDocument を直列化する（先頭に印を付ける）。AU のプロセスが落ちていると false
	bool copyState (std::vector<uint8_t>& out);
	// copyState の形を読み戻して AU へ渡す
	bool applyState (const uint8_t* data, size_t length);

	// ---- 画面（主スレッド） ----
	// AU の画面（NSViewController）を求める。完了は主スレッドで必ず 1 回呼ばれる
	// （結果が届く前にこの AUHost が破棄された時も nullptr で呼ぶ。呼び出し側の後始末を漏らさないため）。
	// controller は (__bridge void*) の NSViewController*、取れなければ nullptr。
	void requestViewController (std::function<void (void* controller)> completion);
	// 一度取れた画面の NSViewController*（無ければ nullptr）
	void* cachedViewController () const;

private:
	// AU へ渡したホストブロックを外す（ブロックはこの AUHost の中を生のポインタで指している）
	void clearHostBlocks ();

	struct Impl;
	Impl* impl;
	HostTimeInfo info;
	std::string error;
};

} // namespace RetroMIDIWrapper
