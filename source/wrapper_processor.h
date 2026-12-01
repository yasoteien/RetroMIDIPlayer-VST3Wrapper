// VST3 の本体（処理と制御を1つにした SingleComponentEffect）。
// 自分では音を作らず、中の AUv3 へ MIDI・再生位置・テンポを渡し、描画した音をそのまま出す。
// - ノート系（NoteOn/NoteOff/ポリプレッシャー）は VST3 のイベントで来る。
// - CC・アフタータッチ・ピッチベンドは、IMidiMapping でホストに割り当ててもらった隠しパラメータで来る。
//   どれも process の中でサンプル位置つきの MIDI に直して AU へ渡す。
// - プログラムチェンジは受け付けない（中の AU がホストからのプログラムチェンジを意図して捨てるため。
//   wrapper_ids.h の予約番号の説明を参照）。
#pragma once

#include "au_host.h"
#include "wrapper_ids.h"
#include "public.sdk/source/vst/vstsinglecomponenteffect.h"
#include "pluginterfaces/vst/ivsteditcontroller.h"

#include <memory>
#include <mutex>
#include <vector>

namespace RetroMIDIWrapper {

class WrapperProcessor : public Steinberg::Vst::SingleComponentEffect, public Steinberg::Vst::IMidiMapping
{
public:
	WrapperProcessor ();
	~WrapperProcessor () override;

	static Steinberg::FUnknown* createInstance (void*)
	{
		return static_cast<Steinberg::Vst::IAudioProcessor*> (new WrapperProcessor);
	}

	// ---- IComponent / IPluginBase ----
	Steinberg::tresult PLUGIN_API initialize (Steinberg::FUnknown* context) override;
	Steinberg::tresult PLUGIN_API terminate () override;
	Steinberg::tresult PLUGIN_API setActive (Steinberg::TBool state) override;
	Steinberg::tresult PLUGIN_API setState (Steinberg::IBStream* state) override;
	Steinberg::tresult PLUGIN_API getState (Steinberg::IBStream* state) override;

	// ---- IAudioProcessor ----
	Steinberg::tresult PLUGIN_API setBusArrangements (Steinberg::Vst::SpeakerArrangement* inputs,
	                                                  Steinberg::int32 numIns,
	                                                  Steinberg::Vst::SpeakerArrangement* outputs,
	                                                  Steinberg::int32 numOuts) override;
	Steinberg::tresult PLUGIN_API setupProcessing (Steinberg::Vst::ProcessSetup& setup) override;
	Steinberg::tresult PLUGIN_API process (Steinberg::Vst::ProcessData& data) override;
	// 曲は中の AU が持っていて、ホストから MIDI が来なくても再生に合わせて鳴る。
	// 「入力が無く無音なら処理を止める」ホストに止められないよう、余韻は無限と答える
	Steinberg::uint32 PLUGIN_API getTailSamples () override { return Steinberg::Vst::kInfiniteTail; }

	// ---- IEditController ----
	Steinberg::IPlugView* PLUGIN_API createView (Steinberg::FIDString name) override;

	// ---- IMidiMapping ----
	Steinberg::tresult PLUGIN_API getMidiControllerAssignment (Steinberg::int32 busIndex, Steinberg::int16 channel,
	                                                           Steinberg::Vst::CtrlNumber midiControllerNumber,
	                                                           Steinberg::Vst::ParamID& id) override;

	// IMidiMapping を足したので、問い合わせと参照の数え方を明示する
	OBJ_METHODS (WrapperProcessor, SingleComponentEffect)
	Steinberg::tresult PLUGIN_API queryInterface (const Steinberg::TUID iid, void** obj) override;
	REFCOUNT_METHODS (SingleComponentEffect)

	// 画面から使う
	AUHost* auHost () const { return host.get (); }
	bool isAUAvailable () const { return host && host->isInstantiated (); }

private:
	// AU へ渡す前の MIDI 1件
	struct PendingMIDI
	{
		Steinberg::int32 sampleOffset;
		Steinberg::int32 priority; // 同じ位置での順番（小さいほど先）
		Steinberg::uint32 sequence; // 集めた順（並べ替えを安定にする）
		Steinberg::uint8 bytes[3];
		Steinberg::uint8 length;
	};

	// パラメータの登録（CC 等の隠しパラメータ）
	void registerMidiParameters ();
	// ProcessContext を HostTimeInfo へ写す（チャンクの頭のずれも足す）
	void updateTimeInfo (const Steinberg::Vst::ProcessContext* context, Steinberg::int32 numSamples);
	// 入力のパラメータ変更とイベントを MIDI へ直して events へ集める（確保はしない）
	void collectParameterMIDI (Steinberg::Vst::IParameterChanges* changes, Steinberg::int32 numSamples);
	void collectEventMIDI (Steinberg::Vst::IEventList* list, Steinberg::int32 numSamples);
	bool pushEvent (const PendingMIDI& m);
	// 1件を AU へ予約する。ホストが送った物は、同じ値の繰り返しでも省かずにそのまま渡す
	// （音源の状態は中の AU の曲や画面の操作でも変わるので、こちらの控えと比べて省くと、送り直しを落とす）
	void scheduleEvent (const PendingMIDI& m, Steinberg::int64 offset);

	// 共有にしているのは、initialize が AU の生成を待つ間（主スレッドのランループを回す）に terminate が
	// 割り込んでも、生成の途中の AUHost を足元から壊さないため（initialize が手元でも握る）
	std::shared_ptr<AUHost> host;

	// 状態の控え。AU から取れない時に getState で返す中身で、次の 2 つを兼ねる。
	// - AU の生成前・生成失敗時に setState で来た中身（生成できたら適用する。プロジェクトから消さない）
	// - AU へ適用できた・AU から取れた最後の中身（AU のプロセスが落ちた後に保存されても、曲を消さない）
	std::vector<uint8_t> heldState;
	bool heldStateNeedsApply = false; // まだ AU へ適用していない
	// getState/setState が主スレッド以外から来ても控えを壊さない（音声スレッドでは取らない）。
	// AU とのやり取りの途中で同じスレッドから入り直されても固まらないよう、再入できる鍵にする
	std::recursive_mutex stateMutex;

	// 1回の process で集める MIDI（initialize で確保し、process では確保しない）
	std::vector<PendingMIDI> events;
	Steinberg::uint32 eventSequence = 0;
	Steinberg::int32 droppedThisBlock = 0;

	// 位置の飛びを見るための前回値
	double previousSamplePosition = -1;
	Steinberg::int32 previousNumSamples = 0;
	bool previousPlaying = false;

	// ログの間引きと数え上げ
	uint64_t processCalls = 0;
	uint64_t samplesSinceLog = 0;
	uint64_t samplesSinceProblemLog = 0;
	bool problemLogged = false;
	uint64_t noteEventsTotal = 0;
	uint64_t paramMidiTotal = 0;
	uint64_t droppedTotal = 0;
	uint64_t renderFailures = 0;
	int paramMidiLogged = 0; // setActive ごとに最初の何件かだけ中身をログに出す
};

} // namespace RetroMIDIWrapper
