// VST3 の本体の実装。仕組みは wrapper_processor.h と README_POC.md を参照。
#include "wrapper_processor.h"
#include "wrapper_log.h"
#include "wrapper_view.h"

#include "public.sdk/source/vst/vstparameters.h"
#include "pluginterfaces/base/ibstream.h"
#include "pluginterfaces/gui/iplugview.h"
#include "pluginterfaces/vst/ivstevents.h"
#include "pluginterfaces/vst/ivstparameterchanges.h"
#include "pluginterfaces/vst/ivstprocesscontext.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>

using namespace Steinberg;
using namespace Steinberg::Vst;

namespace RetroMIDIWrapper {

namespace {
constexpr double kInstantiateTimeoutSeconds = 10.0;
// 1回の process で集める MIDI の上限。validator は全パラメータ（2096 個）を一度に動かすので、それを超える大きさにする
constexpr size_t kEventCapacity = 16384;
constexpr uint64_t kStateReadLimit = 512ull * 1024 * 1024 + 64; // 壊れたストリームで延々読まない
constexpr double kRoutineLogSeconds = 60.0; // 通常のログの間隔
constexpr double kProblemLogSeconds = 10.0; // 取りこぼし・描画失敗のログの最短間隔
constexpr int kParamMidiLogLimit = 64; // setActive ごとに中身をログへ出す、パラメータ由来の MIDI の件数

// 同じサンプル位置での順番。バンクセレクト（MSB → LSB）→ ほかの CC → ノート
enum Priority : int32
{
	kPriorityBankMSB = 0,
	kPriorityBankLSB = 1,
	kPriorityController = 2,
	kPriorityNote = 3,
};

inline uint8_t clamp7 (int v) { return (uint8_t)std::min (127, std::max (0, v)); }

// ASCII の文字列を VST3 の String128 へ写す
void toString128 (const char* text, String128 out)
{
	int i = 0;
	for (; text[i] && i < 127; i++)
		out[i] = (TChar)text[i];
	out[i] = 0;
}

// CC の隠しパラメータの初期値（ホストが初期値を流してきても、音が消えたり音程がずれたりしない値）
ParamValue defaultValueFor (int controller)
{
	switch (controller)
	{
		case kPitchBend: return 8192.0 / 16383.0;
		case kCtrlVolume: return 100.0 / 127.0;
		case kCtrlPan: return 64.0 / 127.0;
		case kCtrlBalance: return 64.0 / 127.0;
		case kCtrlExpression: return 1.0;
		default: return 0.0;
	}
}
} // namespace

WrapperProcessor::WrapperProcessor ()
{
	// 再生情報の申告（VST 3.7 以降は申告しないと ProcessContext が来ないことがある。
	// SingleComponentEffect の既定は「何も要らない」なので、AU へ渡す項目をすべて求める）
	processContextRequirements.needProjectTimeMusic ()
	    .needBarPositionMusic ()
	    .needCycleMusic ()
	    .needTempo ()
	    .needTimeSignature ()
	    .needTransportState ();
}

WrapperProcessor::~WrapperProcessor () = default;

tresult PLUGIN_API WrapperProcessor::queryInterface (const TUID iid, void** obj)
{
	QUERY_INTERFACE (iid, obj, IMidiMapping::iid, IMidiMapping)
	return SingleComponentEffect::queryInterface (iid, obj);
}

void WrapperProcessor::registerMidiParameters ()
{
	char text[64];
	String128 name;

	// CC 0〜127・アフタータッチ・ピッチベンドを 16ch 分。オートメーションの一覧を汚さないよう隠す。
	// 単位（Unit）とプログラム一覧は持たない（wrapper_ids.h の予約番号の説明を参照）
	for (int channel = 0; channel < kMidiChannelCount; channel++)
	{
		for (int controller = 0; controller < kMidiControllerCount; controller++)
		{
			if (controller == kAfterTouch)
				snprintf (text, sizeof (text), "Ch%d Aftertouch", channel + 1);
			else if (controller == kPitchBend)
				snprintf (text, sizeof (text), "Ch%d Pitch Bend", channel + 1);
			else
				snprintf (text, sizeof (text), "Ch%d CC%d", channel + 1, controller);
			toString128 (text, name);
			parameters.addParameter (name, nullptr, 0, defaultValueFor (controller), ParameterInfo::kIsHidden,
			                         midiCCParamID (channel, controller), kRootUnitId);
		}
	}
}

tresult PLUGIN_API WrapperProcessor::initialize (FUnknown* context)
{
	tresult result = SingleComponentEffect::initialize (context);
	if (result != kResultOk)
		return result;

	// 音声入力なし・ステレオ出力1・イベント入力1（16ch）
	addAudioOutput (STR16 ("Stereo Out"), SpeakerArr::kStereo);
	addEventInput (STR16 ("Event In"), kMidiChannelCount);
	registerMidiParameters ();
	events.clear ();
	events.reserve (kEventCapacity);

	// 生成の待ちは主スレッドのランループを回すので、その間にホストの処理（タイマーなど）が割り込みうる。
	// - setState が割り込んだら、控えに預かって下で適用する（状態の鍵は生成の間は持たない）。
	// - terminate が割り込んだら host が外れる。生成の途中の AUHost は手元の keep が生かしておく。
	const std::shared_ptr<AUHost> keep = std::make_shared<AUHost> ();
	host = keep;
	rmwLog ("initialize: 版 %s、AU の生成を始める（%p、パラメータ %d 個）", RMW_VERSION_STR, (void*)this,
	        (int)parameters.getParameterCount ());
	const bool instantiated = keep->instantiate (kInstantiateTimeoutSeconds);
	if (host != keep)
	{
		rmwLog ("initialize: AU の生成を待つ間に terminate された（%p）", (void*)this);
		return kResultFalse;
	}
	if (instantiated)
	{
		std::lock_guard<std::recursive_mutex> lock (stateMutex);
		if (heldStateNeedsApply && !heldState.empty ())
		{
			bool ok = host->applyState (heldState.data (), heldState.size ());
			rmwLog ("initialize: 先に来ていた状態 %zu バイトを適用=%d", heldState.size (), ok ? 1 : 0);
		}
		heldStateNeedsApply = false;
	}
	else
	{
		// 落とさず、無音を出し、画面に「Retro MIDI Player（App Store 版）が必要です」を出す
		rmwLog ("initialize: AU が見つからない・生成できないので無音で続ける（%s）。"
		        "App Store 版 Retro MIDI Player が入っているか確かめる",
		        host->lastError ().c_str ());
	}
	return kResultOk;
}

tresult PLUGIN_API WrapperProcessor::terminate ()
{
	rmwLog ("terminate（%p、process 回数=%llu、ノート=%llu、CC 等=%llu、取りこぼし=%llu、描画失敗=%llu）",
	        (void*)this, (unsigned long long)processCalls, (unsigned long long)noteEventsTotal,
	        (unsigned long long)paramMidiTotal, (unsigned long long)droppedTotal,
	        (unsigned long long)renderFailures);
	host.reset ();
	rmwLogFlush ();
	return SingleComponentEffect::terminate ();
}

tresult PLUGIN_API WrapperProcessor::getMidiControllerAssignment (int32 busIndex, int16 channel,
                                                                  CtrlNumber midiControllerNumber, ParamID& id)
{
	if (busIndex != 0 || channel < 0 || channel >= kMidiChannelCount)
		return kResultFalse;
	if (midiControllerNumber >= 0 && midiControllerNumber < kMidiControllerCount)
	{
		id = midiCCParamID (channel, midiControllerNumber);
		return kResultTrue;
	}
	// プログラムチェンジ（kCtrlProgramChange）は割り当てない（wrapper_ids.h の予約番号の説明を参照）
	return kResultFalse;
}

tresult PLUGIN_API WrapperProcessor::setBusArrangements (SpeakerArrangement* /*inputs*/, int32 numIns,
                                                         SpeakerArrangement* outputs, int32 numOuts)
{
	// 入力なし・ステレオ出力1つだけを受け付ける
	if (numIns == 0 && numOuts == 1 && outputs && outputs[0] == SpeakerArr::kStereo)
		return kResultTrue;
	return kResultFalse;
}

tresult PLUGIN_API WrapperProcessor::setupProcessing (ProcessSetup& setup)
{
	tresult result = SingleComponentEffect::setupProcessing (setup);
	rmwLog ("setupProcessing: sr=%.0f max=%d 32bit=%d 結果=%d", setup.sampleRate, setup.maxSamplesPerBlock,
	        setup.symbolicSampleSize == kSample32 ? 1 : 0, (int)result);
	return result;
}

tresult PLUGIN_API WrapperProcessor::setActive (TBool state)
{
	if (host && host->isInstantiated ())
	{
		if (state)
		{
			// 失敗しても setActive は失敗させない（無音で続ける）。
			// 書き出し（オーディオミックスダウンなど）の時は、実時間でない処理であることを AU へ伝える
			bool ok = host->allocate (processSetup.sampleRate, (uint32_t)std::max (1, processSetup.maxSamplesPerBlock),
			                          processSetup.processMode == kOffline);
			if (!ok)
				rmwLog ("setActive(true): allocate 失敗のため無音で続ける（%s）", host->lastError ().c_str ());
			previousSamplePosition = -1;
			previousPlaying = false;
			samplesSinceLog = 0;
			problemLogged = false;
			paramMidiLogged = 0;
		}
		else
		{
			host->deallocate ();
			rmwLogFlush ();
		}
	}
	else
	{
		rmwLog ("setActive(%d): AU が無いので何もしない", state ? 1 : 0);
	}
	return SingleComponentEffect::setActive (state);
}

void WrapperProcessor::updateTimeInfo (const ProcessContext* context, int32 numSamples)
{
	HostTimeInfo& t = host->timeInfo ();
	t.sampleRate = processSetup.sampleRate;
	if (!context)
	{
		// 再生状態が来ない時は停止扱い
		t.playing = false;
		t.changed = previousPlaying;
		previousPlaying = false;
		return;
	}
	const uint32 s = context->state;
	t.playing = (s & ProcessContext::kPlaying) != 0;
	t.recording = (s & ProcessContext::kRecording) != 0;
	t.cycling = (s & ProcessContext::kCycleActive) != 0;
	if (s & ProcessContext::kTempoValid)
		t.tempo = context->tempo;
	if (s & ProcessContext::kTimeSigValid)
	{
		t.timeSigNumerator = context->timeSigNumerator;
		t.timeSigDenominator = context->timeSigDenominator;
	}
	if (s & ProcessContext::kProjectTimeMusicValid)
		t.ppqPosition = context->projectTimeMusic;
	if (s & ProcessContext::kBarPositionValid)
		t.barStartPpq = context->barPositionMusic;
	if (s & ProcessContext::kCycleValid)
	{
		t.cycleStartPpq = context->cycleStartMusic;
		t.cycleEndPpq = context->cycleEndMusic;
	}
	t.samplePosition = (double)context->projectTimeSamples;

	// 再生・停止の切り替え、または位置の飛び（再生中は前回＋前回の長さ、停止中は前回と同じ位置が期待値）
	bool changed = (t.playing != previousPlaying);
	if (previousSamplePosition >= 0)
	{
		double expected = previousPlaying ? previousSamplePosition + previousNumSamples : previousSamplePosition;
		if (t.samplePosition != expected)
			changed = true;
	}
	else
	{
		changed = true;
	}
	t.changed = changed;
	previousSamplePosition = t.samplePosition;
	previousNumSamples = numSamples;
	previousPlaying = t.playing;
}

bool WrapperProcessor::pushEvent (const PendingMIDI& m)
{
	if (events.size () >= events.capacity ())
	{
		droppedThisBlock++;
		return false;
	}
	events.push_back (m);
	events.back ().sequence = eventSequence++;
	return true;
}

void WrapperProcessor::collectParameterMIDI (IParameterChanges* changes, int32 numSamples)
{
	if (!changes)
		return;
	const int32 lastOffset = std::max<int32> (0, numSamples - 1);
	const int32 count = changes->getParameterCount ();
	for (int32 i = 0; i < count; i++)
	{
		IParamValueQueue* queue = changes->getParameterData (i);
		if (!queue)
			continue;
		const ParamID id = queue->getParameterId ();
		// CC 等の番号（1000〜3079）だけを MIDI に直す。予約の 4000〜4015 を含め、ほかの番号は何も送らない
		if (id < kMidiCCParamBase || id >= kMidiCCParamBase + (ParamID)(kMidiChannelCount * kMidiControllerCount))
			continue;
		const int index = (int)(id - kMidiCCParamBase);
		const int channel = index / kMidiControllerCount;
		const int controller = index % kMidiControllerCount; // 0〜129

		const int32 points = queue->getPointCount ();
		for (int32 j = 0; j < points; j++)
		{
			int32 offset = 0;
			ParamValue value = 0;
			if (queue->getPoint (j, offset, value) != kResultOk)
				continue;
			value = std::min (1.0, std::max (0.0, value));
			PendingMIDI m {};
			m.sampleOffset = std::min (std::max<int32> (0, offset), lastOffset);
			const uint8_t ch = (uint8_t)channel;
			if (controller == kPitchBend)
			{
				const int bend = std::min (16383, std::max (0, (int)lround (value * 16383.0)));
				m.priority = kPriorityController;
				m.bytes[0] = (uint8_t)(0xE0 | ch);
				m.bytes[1] = (uint8_t)(bend & 0x7F);
				m.bytes[2] = (uint8_t)((bend >> 7) & 0x7F);
				m.length = 3;
			}
			else if (controller == kAfterTouch)
			{
				const int pressure = (int)lround (value * 127.0);
				m.priority = kPriorityController;
				m.bytes[0] = (uint8_t)(0xD0 | ch);
				m.bytes[1] = clamp7 (pressure);
				m.length = 2;
			}
			else
			{
				const int ccValue = (int)lround (value * 127.0);
				m.priority = controller == kCtrlBankSelectMSB   ? kPriorityBankMSB
				             : controller == kCtrlBankSelectLSB ? kPriorityBankLSB
				                                                : kPriorityController;
				m.bytes[0] = (uint8_t)(0xB0 | ch);
				m.bytes[1] = (uint8_t)controller;
				m.bytes[2] = clamp7 (ccValue);
				m.length = 3;
			}
			pushEvent (m);
		}
	}
}

void WrapperProcessor::collectEventMIDI (IEventList* list, int32 numSamples)
{
	if (!list)
		return;
	const int32 lastOffset = std::max<int32> (0, numSamples - 1);
	const int32 count = list->getEventCount ();
	for (int32 i = 0; i < count; i++)
	{
		Event e {};
		if (list->getEvent (i, e) != kResultOk)
			continue;
		PendingMIDI m {};
		m.sampleOffset = std::min (std::max<int32> (0, e.sampleOffset), lastOffset);
		m.priority = kPriorityNote;
		m.length = 3;
		switch (e.type)
		{
			case Event::kNoteOnEvent:
			{
				int velocity = (int)lround (e.noteOn.velocity * 127.0f);
				// 強さ 0 の NoteOn は NoteOff 扱いになるので、最低 1 にする
				if (velocity <= 0)
					velocity = 1;
				m.bytes[0] = (uint8_t)(0x90 | (e.noteOn.channel & 0x0F));
				m.bytes[1] = clamp7 (e.noteOn.pitch);
				m.bytes[2] = clamp7 (velocity);
				break;
			}
			case Event::kNoteOffEvent:
				m.bytes[0] = (uint8_t)(0x80 | (e.noteOff.channel & 0x0F));
				m.bytes[1] = clamp7 (e.noteOff.pitch);
				m.bytes[2] = clamp7 ((int)lround (e.noteOff.velocity * 127.0f));
				break;
			case Event::kPolyPressureEvent:
				m.bytes[0] = (uint8_t)(0xA0 | (e.polyPressure.channel & 0x0F));
				m.bytes[1] = clamp7 (e.polyPressure.pitch);
				m.bytes[2] = clamp7 ((int)lround (e.polyPressure.pressure * 127.0f));
				break;
			default:
				m.length = 0;
				break;
		}
		if (m.length == 0)
			continue;
		if (pushEvent (m))
			noteEventsTotal++;
	}
}

void WrapperProcessor::scheduleEvent (const PendingMIDI& m, int64 offset)
{
	if (!host->scheduleMIDI (offset, m.bytes, m.length))
		return;
	if (m.priority == kPriorityNote)
		return;
	paramMidiTotal++;
	if (paramMidiLogged < kParamMidiLogLimit)
	{
		paramMidiLogged++;
		if (m.length == 2)
			rmwLogRT ("CC 等: %02X %02X（ずれ %lld）", m.bytes[0], m.bytes[1], (long long)offset);
		else
			rmwLogRT ("CC 等: %02X %02X %02X（ずれ %lld）", m.bytes[0], m.bytes[1], m.bytes[2], (long long)offset);
	}
}

tresult PLUGIN_API WrapperProcessor::process (ProcessData& data)
{
	processCalls++;
	const int32 numSamples = data.numSamples;
	const bool running = host && host->isAllocated ();

	// MIDI を集めて、位置 → 同じ位置での順番 → 集めた順 に並べる（std::sort は確保しない）
	events.clear ();
	eventSequence = 0;
	droppedThisBlock = 0;
	if (running)
	{
		collectParameterMIDI (data.inputParameterChanges, numSamples);
		collectEventMIDI (data.inputEvents, numSamples);
		std::sort (events.begin (), events.end (), [] (const PendingMIDI& a, const PendingMIDI& b) {
			if (a.sampleOffset != b.sampleOffset)
				return a.sampleOffset < b.sampleOffset;
			if (a.priority != b.priority)
				return a.priority < b.priority;
			return a.sequence < b.sequence;
		});
	}
	droppedTotal += (uint64_t)droppedThisBlock;

	// 出力が無い・長さ 0 の呼び出し（パラメータだけを届けるフラッシュなど）は、
	// 集めた MIDI を次の描画の頭へ予約するだけにする（落とさない）
	const bool hasBuffers = numSamples > 0 && data.numOutputs > 0 && data.outputs &&
	                        data.outputs[0].numChannels >= 2 && data.outputs[0].channelBuffers32 &&
	                        data.outputs[0].channelBuffers32[0] && data.outputs[0].channelBuffers32[1];
	// 64bit は canProcessSampleSize で断っている。それでも 64bit で呼ばれた時は、同じ場所を指す
	// 32bit 用のポインタへ float を書くと半分しか埋まらないので、64bit の無音を書いて返す
	if (hasBuffers && data.symbolicSampleSize != kSample32)
	{
		for (int32 ch = 0; ch < data.outputs[0].numChannels; ch++)
		{
			if (data.outputs[0].channelBuffers64[ch])
				memset (data.outputs[0].channelBuffers64[ch], 0, (size_t)numSamples * sizeof (double));
		}
		data.outputs[0].silenceFlags = (1ull << std::min<int32> (data.outputs[0].numChannels, 63)) - 1;
	}
	const bool hasOutput = hasBuffers && data.symbolicSampleSize == kSample32;
	if (!hasOutput)
	{
		if (running)
		{
			for (const PendingMIDI& m : events)
				scheduleEvent (m, 0);
		}
		return kResultOk;
	}

	AudioBusBuffers& out = data.outputs[0];
	float* left = out.channelBuffers32[0];
	float* right = out.channelBuffers32[1];
	if (!running)
	{
		memset (left, 0, numSamples * sizeof (float));
		memset (right, 0, numSamples * sizeof (float));
		out.silenceFlags = 0x3;
		return kResultOk;
	}

	updateTimeInfo (data.processContext, numSamples);
	HostTimeInfo& t = host->timeInfo ();
	const double baseSamplePosition = t.samplePosition;
	const double basePpq = t.ppqPosition;
	const double baseBarStartPpq = t.barStartPpq;
	const bool firstChanged = t.changed;

	// AU の最大フレーム数を超える長さは分けて描画する
	const uint32_t maxFrames = std::max<uint32_t> (1, host->maximumFramesToRender ());
	bool allOk = true;
	size_t nextEvent = 0;
	int32 position = 0;
	while (position < numSamples)
	{
		int32 length = std::min<int32> (numSamples - position, (int32)maxFrames);

		// このチャンクの頭へ再生状態を合わせる
		t.samplePosition = baseSamplePosition + position;
		if (t.playing && t.tempo > 0 && t.sampleRate > 0)
		{
			t.ppqPosition = basePpq + (double)position / t.sampleRate * t.tempo / 60.0;
			double barLength = t.timeSigDenominator > 0 ? t.timeSigNumerator * 4.0 / t.timeSigDenominator : 4.0;
			while (barLength > 0 && t.ppqPosition >= t.barStartPpq + barLength)
				t.barStartPpq += barLength;
		}
		t.changed = (position == 0) ? firstChanged : false;

		// このチャンクに入る MIDI を、チャンクの頭からのずれで予約する
		while (nextEvent < events.size () && events[nextEvent].sampleOffset < position + length)
		{
			const PendingMIDI& m = events[nextEvent];
			scheduleEvent (m, m.sampleOffset - position);
			nextEvent++;
		}

		if (!host->render (left + position, right + position, (uint32_t)length))
			allOk = false;
		position += length;
	}
	// 再生状態は「この process の頭」へ戻しておく（次回の飛びの判定は updateTimeInfo 側の前回値で行う）
	t.samplePosition = baseSamplePosition;
	t.ppqPosition = basePpq;
	t.barStartPpq = baseBarStartPpq;

	out.silenceFlags = 0;
	if (!allOk)
		renderFailures++;

	// ログは間引く（最初の1回と約 60 秒ごと。取りこぼし・描画失敗は最短 10 秒おき）
	const double sr = processSetup.sampleRate > 0 ? processSetup.sampleRate : 44100.0;
	samplesSinceLog += (uint64_t)numSamples;
	samplesSinceProblemLog += (uint64_t)numSamples;
	const bool problem = droppedThisBlock > 0 || !allOk;
	const bool routine = processCalls == 1 || samplesSinceLog >= (uint64_t)(sr * kRoutineLogSeconds);
	const bool reportProblem = problem && (!problemLogged || samplesSinceProblemLog >= (uint64_t)(sr * kProblemLogSeconds));
	if (routine || reportProblem)
	{
		// 音声スレッドなので、小数の書式（%f）は使わない（C ライブラリの小数の変換は内部で鍵や確保を使いうる）。
		// 1000 倍・100 倍の整数にしてから、整数の書式だけで小数点つきに組む
		auto scaled = [] (double v, double scale) -> long long {
			return std::isfinite (v) ? (long long)llround (v * scale) : 0;
		};
		const long long ppq = scaled (basePpq, 1000), bar = scaled (baseBarStartPpq, 1000), tempo = scaled (t.tempo, 100);
		rmwLogRT ("process#%llu n=%d 再生=%d 変化=%d pos=%lld ppq=%s%lld.%03lld 小節頭=%s%lld.%03lld tempo=%lld.%02lld "
		          "拍子=%lld/%ld ノート累計=%llu CC等累計=%llu 取りこぼし(今回)=%d 描画=%s(最後の失敗 OSStatus=%d) "
		          "AU最大=%u 文脈=%s",
		          (unsigned long long)processCalls, numSamples, t.playing ? 1 : 0, firstChanged ? 1 : 0,
		          scaled (baseSamplePosition, 1), ppq < 0 ? "-" : "", std::llabs (ppq) / 1000, std::llabs (ppq) % 1000,
		          bar < 0 ? "-" : "", std::llabs (bar) / 1000, std::llabs (bar) % 1000, std::llabs (tempo) / 100,
		          std::llabs (tempo) % 100, scaled (t.timeSigNumerator, 1), t.timeSigDenominator,
		          (unsigned long long)noteEventsTotal, (unsigned long long)paramMidiTotal, droppedThisBlock,
		          allOk ? "成功" : "失敗", (int)host->lastRenderStatus (), (unsigned)maxFrames,
		          data.processContext ? "あり" : "なし");
		if (routine)
			samplesSinceLog = 0;
		if (reportProblem)
		{
			problemLogged = true;
			samplesSinceProblemLog = 0;
		}
	}
	return kResultOk;
}

tresult PLUGIN_API WrapperProcessor::getState (IBStream* state)
{
	if (!state)
		return kInvalidArgument;
	std::lock_guard<std::recursive_mutex> lock (stateMutex);
	bool fromAU = false;
	if (host && host->isInstantiated ())
	{
		std::vector<uint8_t> fresh;
		if (host->copyState (fresh))
		{
			heldState = std::move (fresh);
			heldStateNeedsApply = false;
			fromAU = true;
		}
	}
	// AU から取れない時（AU が無い・AU のプロセスが落ちた）は、控え（受け取った中身・最後に取れた中身）を
	// そのまま返す。0 バイトを成功で返すと、保存されたプロジェクトから曲が消える
	int32 written = 0;
	tresult result = kResultOk;
	if (!heldState.empty ())
		result = state->write (heldState.data (), (int32)heldState.size (), &written);
	rmwLog ("getState: %zu バイト（AU から=%d、書けた=%d、結果=%d）", heldState.size (), fromAU ? 1 : 0, written,
	        (int)result);
	return result == kResultOk ? kResultOk : kResultFalse;
}

tresult PLUGIN_API WrapperProcessor::setState (IBStream* state)
{
	if (!state)
		return kInvalidArgument;
	// 長さが分からないので、尽きるまで読む（上限あり）。失敗と一緒に途中まで返す実装もあるので、
	// 読めた分は足してから終わりを判断する
	std::vector<uint8_t> bytes;
	std::vector<uint8_t> chunk (64 * 1024);
	while (bytes.size () < kStateReadLimit)
	{
		int32 got = 0;
		const tresult result = state->read (chunk.data (), (int32)chunk.size (), &got);
		if (got > 0)
			bytes.insert (bytes.end (), chunk.begin (), chunk.begin () + std::min<int32> (got, (int32)chunk.size ()));
		if (result != kResultOk || got <= 0)
			break;
	}
	if (bytes.empty ())
	{
		rmwLog ("setState: 0 バイト（何もしない）");
		return kResultOk;
	}
	std::lock_guard<std::recursive_mutex> lock (stateMutex);
	if (host && host->isInstantiated ())
	{
		bool ok = host->applyState (bytes.data (), bytes.size ());
		rmwLog ("setState: %zu バイト、適用=%d", bytes.size (), ok ? 1 : 0);
		if (!ok)
			return kResultFalse; // 読めない中身では、控えも今の AU の状態も変えない
		heldState = std::move (bytes);
		heldStateNeedsApply = false;
	}
	else
	{
		heldState = std::move (bytes);
		heldStateNeedsApply = true;
		rmwLog ("setState: AU が無いので %zu バイトを預かる", heldState.size ());
	}
	return kResultOk;
}

IPlugView* PLUGIN_API WrapperProcessor::createView (FIDString name)
{
	if (name && strcmp (name, ViewType::kEditor) == 0)
	{
		rmwLog ("createView（AU=%s）", isAUAvailable () ? "あり" : "なし");
		return createWrapperView (this);
	}
	return nullptr;
}

} // namespace RetroMIDIWrapper
