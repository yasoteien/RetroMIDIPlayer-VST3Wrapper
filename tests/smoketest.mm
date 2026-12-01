// ラッパーの通し試験（validator が通さない経路を通す）。
// 使い方:
//   smoketest <.vst3 のパス>                       本物の AU が入っている前提の試験
//   smoketest --expect-missing-au <.vst3 のパス>   RMW_TEST_MISSING_AU=ON で作った試験ビルド用
//   smoketest --au-fault <.vst3 のパス>            AU のプロセスを落とす試験（下の注意を読む）
//   smoketest --au-hang <.vst3 のパス>             既知の制約の再現用。AU のプロセスを止めて（SIGSTOP）から落とす。
//                                                  2026-12-01 の実測では、止めている間 process が戻らず、
//                                                  30 秒で打ち切って NG になる（合格する試験ではない）
// 本物の AU の時に見るもの:
//   1. NoteOn/NoteOff で音が出る（MIDI → AU → 音声の経路）
//   2. 再生中の ProcessContext を渡しても落ちない
//   3. getState → setState の往復と、壊れた状態（境界値）を渡しても落ちない。
//      NSKeyedArchiver の形（形式 2）は値だけのクラスなら読め、それ以外のクラスが入っていると拒否する
//   4. ブロック内のずれが効く
//   5. IMidiMapping の答え、CC・ピッチベンド・アフタータッチが MIDI に直って AU へ届く。
//      プログラムチェンジは受け付けない（割り当てなし・予約番号 4000〜4015 へ値を送っても何も出ない・
//      単位とプログラム一覧を持たない）。
//      届いたことは、CC7=0 で音が消えることと、ログに出た MIDI のバイト列で確かめる。
//      同じ位置での順番、同じ値の繰り返しも省かずに送ること、長さ 0 のフラッシュで落とさないこと
//   5d. 書き出し（実時間でない処理）の指定で音が出て、AU へ renderingOffline が伝わる。余韻は無限と答える
//   6. 画面: AU の画面が貼られる、IPlugFrame::resizeView でホストへ大きさが伝わる、
//      AU の preferredContentSize の変化（KVO）が resizeView になる、大きさの下限
//   7. 画面を求めた直後に terminate されても落ちない（結果が後から届く）
// --au-fault で見るもの（この試験が起こした AU のプロセスを SIGKILL する。
// ほかのホストが使っている AU を巻き込まないよう、試験の前後で増えた 1 個だけを対象にし、特定できなければやめる）:
//   AU が落ちた時に process が戻ってくること、無音になること、
//   落ちた後の getState が最後に取れた状態を返すこと（プロジェクトから曲を消さない）
// AU が無い時に見るもの:
//   初期化・処理・状態の預かりが落ちずに動き、画面に案内と App Store のボタンが出る（ボタンは押さない）
#include "wrapper_ids.h"

#include "public.sdk/source/common/memorystream.h"
#include "public.sdk/source/vst/hosting/eventlist.h"
#include "public.sdk/source/vst/hosting/hostclasses.h"
#include "public.sdk/source/vst/hosting/module.h"
#include "public.sdk/source/vst/hosting/parameterchanges.h"
#include "public.sdk/source/vst/hosting/plugprovider.h"
#include "public.sdk/source/vst/hosting/processdata.h"

#include "pluginterfaces/gui/iplugview.h"
#include "pluginterfaces/vst/ivstaudioprocessor.h"
#include "pluginterfaces/vst/ivstcomponent.h"
#include "pluginterfaces/vst/ivsteditcontroller.h"
#include "pluginterfaces/vst/ivstmidicontrollers.h"
#include "pluginterfaces/vst/ivstprocesscontext.h"
#include "pluginterfaces/vst/ivstunits.h"

#import <AppKit/AppKit.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <csignal>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <string>
#include <thread>
#include <unistd.h>
#include <vector>

using namespace Steinberg;
using namespace Steinberg::Vst;
using namespace RetroMIDIWrapper;

static int gFailures = 0;
#define CHECK(cond, ...)                                                                                     \
	do                                                                                                       \
	{                                                                                                        \
		bool ok_ = (cond);                                                                                   \
		printf ("[%s] ", ok_ ? "OK" : "NG");                                                                 \
		printf (__VA_ARGS__);                                                                                \
		printf ("\n");                                                                                       \
		if (!ok_)                                                                                            \
			gFailures++;                                                                                     \
	} while (0)

static ParameterChanges* gChanges = nullptr;

// パラメータ変更を1点足す（次の process で届く）
static void addParam (ParamID id, ParamValue value, int32 offset = 0)
{
	int32 queueIndex = 0, pointIndex = 0;
	if (IParamValueQueue* q = gChanges->addParameterData (id, queueIndex))
		q->addPoint (offset, value, pointIndex);
}

// 出力の最大値を測りながら blocks 回 process する
static float runBlocks (IAudioProcessor* proc, HostProcessData& data, EventList& events, ProcessContext& ctx,
                        int blocks, int32 blockSize, bool playing, int noteOnBlock, int noteOffBlock,
                        int64& samplePos)
{
	float peak = 0;
	for (int b = 0; b < blocks; b++)
	{
		events.clear ();
		if (b > 0)
			gChanges->clearQueue (); // 最初のブロックだけ、呼ぶ前に足したパラメータ変更を届ける
		if (b == noteOnBlock)
		{
			Event e {};
			e.type = Event::kNoteOnEvent;
			e.sampleOffset = 100;
			e.noteOn.channel = 0;
			e.noteOn.pitch = 60;
			e.noteOn.velocity = 0.9f;
			events.addEvent (e);
		}
		if (b == noteOffBlock)
		{
			Event e {};
			e.type = Event::kNoteOffEvent;
			e.sampleOffset = 0;
			e.noteOff.channel = 0;
			e.noteOff.pitch = 60;
			e.noteOff.velocity = 0.0f;
			events.addEvent (e);
		}
		ctx.state = ProcessContext::kTempoValid | ProcessContext::kTimeSigValid |
		            ProcessContext::kProjectTimeMusicValid | ProcessContext::kBarPositionValid;
		if (playing)
			ctx.state |= ProcessContext::kPlaying;
		ctx.sampleRate = 44100;
		ctx.tempo = 120;
		ctx.timeSigNumerator = 4;
		ctx.timeSigDenominator = 4;
		ctx.projectTimeSamples = samplePos;
		ctx.projectTimeMusic = (double)samplePos / 44100.0 * 2.0;
		ctx.barPositionMusic = floor (ctx.projectTimeMusic / 4.0) * 4.0;
		data.numSamples = blockSize;
		proc->process (data);
		for (int ch = 0; ch < 2; ch++)
		{
			float* buf = data.outputs[0].channelBuffers32[ch];
			for (int i = 0; i < blockSize; i++)
				peak = std::max (peak, fabsf (buf[i]));
		}
		if (playing)
			samplePos += blockSize;
	}
	gChanges->clearQueue ();
	return peak;
}

static tresult setStateBytes (IComponent* component, const std::vector<uint8_t>& bytes)
{
	MemoryStream stream;
	int32 written = 0;
	if (!bytes.empty ())
		stream.write ((void*)bytes.data (), (int32)bytes.size (), &written);
	stream.seek (0, IBStream::kIBSeekSet, nullptr);
	return component->setState (&stream);
}

static std::vector<uint8_t> getStateBytes (IComponent* component)
{
	MemoryStream stream;
	component->getState (&stream);
	int64 size = 0;
	stream.seek (0, IBStream::kIBSeekEnd, &size);
	std::vector<uint8_t> bytes ((size_t)size);
	stream.seek (0, IBStream::kIBSeekSet, nullptr);
	int32 got = 0;
	if (size > 0)
		stream.read (bytes.data (), (int32)size, &got);
	return bytes;
}

// このプロセスがログへ書いた「CC 等:」の行を、書かれた順に読む（withOffset なら「（ずれ N）」も残す）
static std::vector<std::string> readParamMidiLog (bool withOffset = false)
{
	std::vector<std::string> lines;
	std::string path = std::string (getenv ("HOME")) + "/Library/Logs/RetroMIDIVST3Wrapper.log";
	std::ifstream file (path);
	std::string pidTag = "[pid " + std::to_string ((int)getpid ()) + "]";
	std::string marker = "CC 等: ";
	std::string line;
	while (std::getline (file, line))
	{
		if (line.find (pidTag) == std::string::npos)
			continue;
		size_t at = line.find (marker);
		if (at == std::string::npos)
			continue;
		std::string rest = line.substr (at + marker.size ());
		size_t paren = rest.find ("（");
		lines.push_back (paren == std::string::npos || withOffset ? rest : rest.substr (0, paren));
	}
	return lines;
}

// このプロセスがログへ書いた行のうち、what を含む行の数
static int countLogLinesContaining (const std::string& what)
{
	std::string path = std::string (getenv ("HOME")) + "/Library/Logs/RetroMIDIVST3Wrapper.log";
	std::ifstream file (path);
	std::string pidTag = "[pid " + std::to_string ((int)getpid ()) + "]";
	std::string line;
	int n = 0;
	while (std::getline (file, line))
		if (line.find (pidTag) != std::string::npos && line.find (what) != std::string::npos)
			n++;
	return n;
}

// 状態の入れ物（印 RMPW・版 1・形式 kind・本体の長さ・本体）を組み立てる
static std::vector<uint8_t> makeStateBlob (uint32_t kind, NSData* body)
{
	std::vector<uint8_t> b (24 + body.length, 0);
	memcpy (b.data (), "RMPW", 4);
	uint32_t version = 1;
	uint64_t length = body.length;
	memcpy (b.data () + 4, &version, 4);
	memcpy (b.data () + 8, &kind, 4);
	memcpy (b.data () + 16, &length, 8);
	memcpy (b.data () + 24, body.bytes, body.length);
	return b;
}

// 状態の入れ物から本体の辞書を取り出す（形式 1 = binary plist だけ）
static NSDictionary* stateDictionary (const std::vector<uint8_t>& bytes)
{
	if (bytes.size () <= 24)
		return nil;
	NSData* body = [NSData dataWithBytes:bytes.data () + 24 length:bytes.size () - 24];
	id object = [NSPropertyListSerialization propertyListWithData:body options:0 format:nil error:nil];
	return [object isKindOfClass:[NSDictionary class]] ? object : nil;
}

static int countOf (const std::vector<std::string>& lines, const std::string& what)
{
	int n = 0;
	for (auto& l : lines)
		if (l == what)
			n++;
	return n;
}

static int indexOf (const std::vector<std::string>& lines, const std::string& what)
{
	for (size_t i = 0; i < lines.size (); i++)
		if (lines[i] == what)
			return (int)i;
	return -1;
}

// 試験用の IPlugFrame。resizeView が来たら窓の大きさを変え、onSize で返す（ホストの振る舞いを真似る）
class TestPlugFrame : public IPlugFrame
{
public:
	tresult PLUGIN_API resizeView (IPlugView* view, ViewRect* newSize) override
	{
		calls++;
		last = *newSize;
		if (window)
			[window setContentSize:NSMakeSize (newSize->getWidth (), newSize->getHeight ())];
		return view->onSize (newSize);
	}
	tresult PLUGIN_API queryInterface (const TUID iid, void** obj) override
	{
		QUERY_INTERFACE (iid, obj, FUnknown::iid, IPlugFrame)
		QUERY_INTERFACE (iid, obj, IPlugFrame::iid, IPlugFrame)
		*obj = nullptr;
		return kNoInterface;
	}
	uint32 PLUGIN_API addRef () override { return 1; }
	uint32 PLUGIN_API release () override { return 1; }

	NSWindow* window = nil;
	int calls = 0;
	ViewRect last;
};

// 親の下を深さ優先でたどり、条件に合う部品を探す
static NSView* findSubview (NSView* root, BOOL (^match) (NSView*))
{
	for (NSView* v in root.subviews)
	{
		if (match (v))
			return v;
		if (NSView* found = findSubview (v, match))
			return found;
	}
	return nil;
}

// 動いている AU 拡張（RetroMIDIAudioUnit）のプロセス番号の一覧
static std::vector<int> auProcessIDs ()
{
	std::vector<int> pids;
	if (FILE* pipe = popen ("/usr/bin/pgrep -x RetroMIDIAudioUnit", "r"))
	{
		int pid = 0;
		while (fscanf (pipe, "%d", &pid) == 1)
			pids.push_back (pid);
		pclose (pipe);
	}
	return pids;
}

// --au-hang: 落とす前に、AU を SIGSTOP で止めた時（応答しない AU）も見る。既知の制約の再現用で、
// 2026-12-01 の実測では process が戻らず、主スレッドの見張りが 30 秒で打ち切る
static bool gFaultHang = false;

static double nowSeconds () { return CFAbsoluteTimeGetCurrent (); }

// 呼んだスレッドを、DAW の音声スレッドと同じリアルタイム優先度（時間制約つき）にする
static bool makeCurrentThreadRealtime (double periodSeconds)
{
	mach_timebase_info_data_t timebase;
	mach_timebase_info (&timebase);
	const double ticksPerSecond = 1e9 * (double)timebase.denom / (double)timebase.numer;
	thread_time_constraint_policy_data_t policy;
	policy.period = (uint32_t)(periodSeconds * ticksPerSecond);
	policy.computation = (uint32_t)(periodSeconds * 0.5 * ticksPerSecond);
	policy.constraint = (uint32_t)(periodSeconds * ticksPerSecond);
	policy.preemptible = 1;
	return thread_policy_set (pthread_mach_thread_np (pthread_self ()), THREAD_TIME_CONSTRAINT_POLICY,
	                          (thread_policy_t)&policy, THREAD_TIME_CONSTRAINT_POLICY_COUNT) == KERN_SUCCESS;
}

// AU のプロセスを止める・落とす試験。
// DAW と同じ形にする: process は別スレッド（音声スレッドの代わり）、主スレッドはランループを回し、
// setActive・getState は主スレッドで呼ぶ。process が戻らなくなったら、主スレッドの見張りが打ち切る。
static int runAUFault (IComponent* component, IAudioProcessor* proc, const std::vector<int>& pidsBefore)
{
	// この試験が起こした AU のプロセスを 1 個に特定する
	int auPid = 0;
	int added = 0;
	for (int pid : auProcessIDs ())
	{
		if (std::find (pidsBefore.begin (), pidsBefore.end (), pid) == pidsBefore.end ())
		{
			auPid = pid;
			added++;
		}
	}
	CHECK (added == 1, "この試験が起こした AU のプロセスを 1 個に特定できる（増えた数 %d、pid %d）", added, auPid);
	if (added != 1)
		return 1;

	const int32 blockSize = 512;
	ProcessSetup setup {kRealtime, kSample32, blockSize, 44100.0};
	CHECK (proc->setupProcessing (setup) == kResultOk, "setupProcessing");
	component->activateBus (kAudio, kOutput, 0, true);
	component->activateBus (kEvent, kInput, 0, true);
	CHECK (component->setActive (true) == kResultOk, "setActive(true)");
	proc->setProcessing (true);
	HostProcessData data;
	data.prepare (*component, blockSize, kSample32);
	EventList events;
	ProcessContext ctx {};
	ParameterChanges changes (16);
	gChanges = &changes;
	data.inputEvents = &events;
	data.processContext = &ctx;
	data.inputParameterChanges = &changes;
	int64 samplePos = 0;
	HostProcessData* dataPtr = &data;
	EventList* eventsPtr = &events;
	ProcessContext* ctxPtr = &ctx;

	// 主スレッドで実行する（process のスレッドから頼む）
	auto onMain = [] (void (^work) ()) { dispatch_sync (dispatch_get_main_queue (), work); };
	// 1 ブロックの process にかかった時間の最大を測る
	auto timeBlocks = [&] (int blocks, float& peakOut) {
		double worst = 0;
		peakOut = 0;
		for (int b = 0; b < blocks; b++)
		{
			double t0 = nowSeconds ();
			float p = runBlocks (proc, *dataPtr, *eventsPtr, *ctxPtr, 1, blockSize, false, -1, -1, samplePos);
			worst = std::max (worst, nowSeconds () - t0);
			peakOut = std::max (peakOut, p);
		}
		return worst;
	};

	std::atomic<bool> finished {false};
	std::atomic<double> phaseStart {nowSeconds ()};
	const char* phase = "準備";
	auto enter = [&] (const char* name) {
		phase = name;
		phaseStart = nowSeconds ();
		printf ("    --- %s\n", name);
	};

	std::thread worker ([&] {
		bool realtime = makeCurrentThreadRealtime ((double)blockSize / 44100.0);
		printf ("    process のスレッドをリアルタイム優先度にした=%d\n", realtime ? 1 : 0);
		enter ("落とす前");
		float peak = runBlocks (proc, *dataPtr, *eventsPtr, *ctxPtr, 60, blockSize, false, 2, 40, samplePos);
		CHECK (peak > 0.001f, "落とす前は NoteOn で音が出る（最大値 %.6f）", peak);
		__block std::vector<uint8_t> before;
		onMain (^{ before = getStateBytes (component); });
		CHECK (before.size () > 24, "落とす前の getState が中身を書く（%zu バイト）", before.size ());
		float p = 0;
		double normal = timeBlocks (50, p);
		printf ("    ふだんの process 1 回の最大 = %.4f 秒\n", normal);

		if (gFaultHang)
		{
			enter ("AU を SIGSTOP（応答しない AU）");
			kill (auPid, SIGSTOP);
			double stopped = timeBlocks (5, p);
			printf ("    AU を SIGSTOP した時の process 1 回の最大 = %.4f 秒（最大値 %.6f）\n", stopped, p);
			CHECK (stopped < 5.0, "AU が応答しなくても process は戻ってくる（最大 %.3f 秒）", stopped);
			kill (auPid, SIGCONT);
			enter ("SIGCONT の後");
			double resumed = timeBlocks (20, p);
			printf ("    SIGCONT の後の process 1 回の最大 = %.4f 秒\n", resumed);
			float peakResumed = runBlocks (proc, *dataPtr, *eventsPtr, *ctxPtr, 60, blockSize, false, 2, 40, samplePos);
			printf ("    止めて再開した後の NoteOn の最大値 = %.6f\n", peakResumed);
		}

		enter ("AU を SIGKILL（落ちた AU）");
		kill (auPid, SIGKILL);
		double dead = timeBlocks (50, p);
		printf ("    AU を SIGKILL した後の process 1 回の最大 = %.4f 秒（最大値 %.6f）\n", dead, p);
		CHECK (dead < 5.0, "AU が落ちても process は戻ってくる（最大 %.3f 秒）", dead);
		float peakDead = runBlocks (proc, *dataPtr, *eventsPtr, *ctxPtr, 60, blockSize, false, 2, 40, samplePos);
		CHECK (peakDead == 0.0f, "AU が落ちた後は無音（最大値 %.6f）", peakDead);

		enter ("落ちた後の getState");
		__block std::vector<uint8_t> after;
		onMain (^{ after = getStateBytes (component); });
		CHECK (after == before, "AU が落ちた後の getState は、最後に取れた状態を返す（%zu バイト、前は %zu バイト）",
		       after.size (), before.size ());

		enter ("落ちた後の setActive の入れ直し");
		__block tresult off = kResultFalse, on = kResultFalse;
		onMain (^{
			proc->setProcessing (false);
			off = component->setActive (false);
			on = component->setActive (true);
			proc->setProcessing (true);
		});
		CHECK (off == kResultOk && on == kResultOk, "AU が落ちた後も setActive の入れ直しが成功を返す（落とさず無音で続ける）");
		float peakAgain = runBlocks (proc, *dataPtr, *eventsPtr, *ctxPtr, 60, blockSize, false, 2, 40, samplePos);
		printf ("    落ちた後に入れ直した時の NoteOn の最大値 = %.6f\n", peakAgain);
		__block std::vector<uint8_t> again;
		onMain (^{ again = getStateBytes (component); });
		CHECK (again == before, "入れ直した後の getState も最後に取れた状態を返す（%zu バイト）", again.size ());
		onMain (^{
			proc->setProcessing (false);
			off = component->setActive (false);
		});
		CHECK (off == kResultOk, "setActive(false)");
		finished = true;
	});

	// 主スレッド: ランループを回しながら見張る（1 つの段が 30 秒を超えたら打ち切る）
	while (!finished)
	{
		CFRunLoopRunInMode (kCFRunLoopDefaultMode, 0.05, true);
		if (nowSeconds () - phaseStart > 30.0)
		{
			CHECK (false, "「%s」の段が 30 秒たっても戻らない（process などが止まったまま）", phase);
			kill (auPid, SIGCONT);
			kill (auPid, SIGKILL);
			printf ("\n結果: NG %d 件（打ち切り）\n", gFailures);
			_exit (1);
		}
	}
	worker.join ();
	gChanges = nullptr;
	return 0;
}

// AU が無い試験ビルド用
static int runMissingAU (IComponent* component, IAudioProcessor* proc, IEditController* controller,
                         HostApplication& hostApp)
{
	(void)hostApp;
	const int32 blockSize = 512;
	ProcessSetup setup {kRealtime, kSample32, blockSize, 44100.0};
	CHECK (proc->setupProcessing (setup) == kResultOk, "setupProcessing");
	component->activateBus (kAudio, kOutput, 0, true);
	component->activateBus (kEvent, kInput, 0, true);
	CHECK (component->setActive (true) == kResultOk, "setActive(true)（AU なし）");
	proc->setProcessing (true);
	HostProcessData data;
	data.prepare (*component, blockSize, kSample32);
	EventList events;
	ProcessContext ctx {};
	data.inputEvents = &events;
	data.processContext = &ctx;
	ParameterChanges changes (16);
	gChanges = &changes;
	data.inputParameterChanges = &changes;
	int64 samplePos = 0;
	addParam (midiCCParamID (0, kCtrlVolume), 1.0);
	float peak = runBlocks (proc, data, events, ctx, 40, blockSize, false, 2, 30, samplePos);
	CHECK (peak == 0.0f, "AU なしでは無音（最大値 %.6f）", peak);

	CHECK (getStateBytes (component).empty (), "AU なしで何も預かっていなければ getState は 0 バイト");
	std::vector<uint8_t> blob (64, 0x5A);
	memcpy (blob.data (), "RMPW", 4);
	CHECK (setStateBytes (component, blob) == kResultOk, "AU なしの setState は預かって成功を返す");
	CHECK (getStateBytes (component) == blob, "預かった状態をそのまま getState で返す（プロジェクトから消さない）");

	IPtr<IPlugView> view = owned (controller->createView (ViewType::kEditor));
	CHECK (view != nullptr, "createView(editor)");
	if (view)
	{
		ViewRect r;
		view->getSize (&r);
		CHECK (r.getWidth () == 560 && r.getHeight () == 240, "案内の大きさ（%d x %d）", r.getWidth (), r.getHeight ());
		CHECK (view->canResize () == kResultFalse, "案内は大きさを変えない");
		NSWindow* window = [[NSWindow alloc] initWithContentRect:NSMakeRect (0, 0, r.getWidth (), r.getHeight ())
		                                               styleMask:NSWindowStyleMaskTitled
		                                                 backing:NSBackingStoreBuffered
		                                                   defer:NO];
		window.releasedWhenClosed = NO;
		NSView* parent = window.contentView;
		CHECK (view->attached ((__bridge void*)parent, kPlatformTypeNSView) == kResultOk, "attached（例外なし）");
		NSTextField* title = (NSTextField*)findSubview (parent, ^BOOL (NSView* v) {
			return [v isKindOfClass:[NSTextField class]] &&
			       [((NSTextField*)v).stringValue containsString:@"Retro MIDI Player（App Store 版）が必要です"];
		});
		CHECK (title != nil, "「Retro MIDI Player（App Store 版）が必要です」が出る");
		NSButton* button = (NSButton*)findSubview (parent, ^BOOL (NSView* v) {
			return [v isKindOfClass:[NSButton class]] && [((NSButton*)v).title isEqualToString:@"App Store で開く"];
		});
		CHECK (button != nil, "「App Store で開く」ボタンがある");
		if (button)
		{
			// 受け手はボタンから弱参照なので、自動解放が一巡した後もまだ居るかを見る
			@autoreleasepool
			{
				CFRunLoopRunInMode (kCFRunLoopDefaultMode, 0.1, true);
			}
			CHECK (button.target != nil && button.action == @selector (openAppStore:) &&
			           [button.target respondsToSelector:button.action],
			       "ボタンの受け手がいて、openAppStore: に応じる（押さずに確かめる）");
		}
		[window layoutIfNeeded];
		NSTextField* body = (NSTextField*)findSubview (parent, ^BOOL (NSView* v) {
			return [v isKindOfClass:[NSTextField class]] && [((NSTextField*)v).stringValue containsString:@"単体では音が出ません"];
		});
		CHECK (body != nil, "説明の本文が出る");
		for (NSView* part in @[title ?: (NSView*)[NSNull null], body ?: (NSView*)[NSNull null], button ?: (NSView*)[NSNull null]])
		{
			if (![part isKindOfClass:[NSView class]])
				continue;
			NSRect f = [part convertRect:part.bounds toView:parent];
			CHECK (NSContainsRect (parent.bounds, f) && f.size.width > 0 && f.size.height > 0,
			       "%s が窓の中に収まる（%.0f,%.0f %.0fx%.0f）", NSStringFromClass ([part class]).UTF8String, f.origin.x,
			       f.origin.y, f.size.width, f.size.height);
		}
		CHECK (view->removed () == kResultOk, "removed");
		CHECK (parent.subviews.count == 0, "removed で親から外れた（残り %lu）", (unsigned long)parent.subviews.count);
		view = nullptr;
		[window close];
	}
	proc->setProcessing (false);
	CHECK (component->setActive (false) == kResultOk, "setActive(false)");
	gChanges = nullptr;
	return 0;
}

int main (int argc, char* argv[])
{
	@autoreleasepool
	{
		bool expectMissing = false;
		bool auFault = false;
		const char* path = nullptr;
		for (int i = 1; i < argc; i++)
		{
			if (strcmp (argv[i], "--expect-missing-au") == 0)
				expectMissing = true;
			else if (strcmp (argv[i], "--au-fault") == 0)
				auFault = true;
			else if (strcmp (argv[i], "--au-hang") == 0)
				auFault = gFaultHang = true;
			else
				path = argv[i];
		}
		if (!path)
		{
			printf ("使い方: smoketest [--expect-missing-au | --au-fault | --au-hang] <.vst3>\n");
			return 2;
		}
		setvbuf (stdout, nullptr, _IONBF, 0); // 落ちた時にも出力が残るよう無バッファにする
		[NSApplication sharedApplication];

		std::string error;
		auto module = VST3::Hosting::Module::create (path, error);
		CHECK (module != nullptr, "モジュールを読む（%s）", error.c_str ());
		if (!module)
			return 1;
		HostApplication hostApp;
		PluginContextFactory::instance ().setPluginContext (&hostApp);
		auto factory = module->getFactory ();
		factory.setHostContext (&hostApp);
		VST3::UID uid;
		bool found = false;
		for (auto& ci : factory.classInfos ())
		{
			printf ("    クラス: %s / %s / %s / vendor=%s / 版=%s\n", ci.name ().c_str (), ci.category ().c_str (),
			        ci.subCategoriesString ().c_str (), ci.vendor ().c_str (), ci.version ().c_str ());
			if (ci.category () == kVstAudioEffectClass)
			{
				uid = ci.ID ();
				found = true;
			}
		}
		printf ("    ファクトリ: vendor=%s url=%s email=\"%s\"\n", factory.info ().vendor ().c_str (),
		        factory.info ().url ().c_str (), factory.info ().email ().c_str ());
		CHECK (found, "楽器のクラスがある");
		CHECK (factory.info ().email ().empty (), "ファクトリのメール欄は空");
		auto component = factory.createInstance<IComponent> (uid);
		CHECK (component != nullptr, "インスタンスを作る");
		const std::vector<int> auPidsBefore = auProcessIDs (); // --au-fault で、この試験が起こした AU を見分ける
		CHECK (component->initialize (&hostApp) == kResultOk, "initialize");
		FUnknownPtr<IAudioProcessor> proc (component);
		FUnknownPtr<IEditController> controller (component);
		CHECK (proc && controller, "IAudioProcessor と IEditController を持つ");
		printf ("    パラメータの数 = %d\n", controller->getParameterCount ());

		if (expectMissing)
		{
			runMissingAU (component, proc, controller, hostApp);
			CHECK (component->terminate () == kResultOk, "terminate");
			component = nullptr;
			PluginContextFactory::instance ().setPluginContext (nullptr);
			printf ("\n結果: NG %d 件\n", gFailures);
			return gFailures == 0 ? 0 : 1;
		}

		if (auFault)
		{
			runAUFault (component, proc, auPidsBefore);
			CHECK (component->terminate () == kResultOk, "terminate");
			component = nullptr;
			PluginContextFactory::instance ().setPluginContext (nullptr);
			printf ("\n結果: NG %d 件\n", gFailures);
			return gFailures == 0 ? 0 : 1;
		}

		// ---- 5a. 割り当ての問い合わせ（処理を始める前） ----
		FUnknownPtr<IMidiMapping> mapping (component);
		CHECK (mapping, "IMidiMapping を持つ");
		if (mapping)
		{
			ParamID id = 0;
			CHECK (mapping->getMidiControllerAssignment (0, 0, kCtrlVolume, id) == kResultTrue &&
			           id == midiCCParamID (0, kCtrlVolume),
			       "ch1 CC7 → パラメータ %u", id);
			CHECK (mapping->getMidiControllerAssignment (0, 15, kPitchBend, id) == kResultTrue && id == 3079,
			       "ch16 ピッチベンド → パラメータ %u（3079 であるべき）", id);
			CHECK (mapping->getMidiControllerAssignment (0, 3, kCtrlProgramChange, id) == kResultFalse,
			       "プログラムチェンジは割り当てなし（中の AU が捨てるので受け付けない）");
			CHECK (mapping->getMidiControllerAssignment (1, 0, kCtrlVolume, id) == kResultFalse, "バス 1 は割り当てなし");
			CHECK (mapping->getMidiControllerAssignment (0, 16, kCtrlVolume, id) == kResultFalse, "ch17 は割り当てなし");
			CHECK (mapping->getMidiControllerAssignment (0, 0, kSystemActiveSensing, id) == kResultFalse,
			       "範囲外の番号は割り当てなし");
		}
		// 単位（Unit）とプログラム一覧は持たない。予約番号 4000〜4015 のパラメータも無い
		FUnknownPtr<IUnitInfo> units (component);
		if (units)
		{
			UnitID unit = -99;
			CHECK (units->getProgramListCount () == 0, "プログラム一覧は無い（%d 個）", units->getProgramListCount ());
			CHECK (units->getUnitByBus (kEvent, kInput, 0, 9, unit) != kResultTrue, "イベント入力のチャンネルに単位を答えない");
		}
		CHECK (controller->getParameterCount () == kMidiChannelCount * kMidiControllerCount,
		       "パラメータは CC 等の 2080 個だけ（%d 個）", controller->getParameterCount ());
		{
			bool reservedFound = false, programChangeFound = false;
			ParameterInfo pi {};
			for (int32 i = 0; i < controller->getParameterCount (); i++)
			{
				controller->getParameterInfo (i, pi);
				reservedFound = reservedFound || (pi.id >= kReservedParamFirst && pi.id <= kReservedParamLast);
				programChangeFound = programChangeFound || (pi.flags & ParameterInfo::kIsProgramChange) != 0;
			}
			CHECK (!reservedFound && !programChangeFound, "予約番号 4000〜4015 とプログラムチェンジのパラメータは無い");
		}
		ParameterInfo info {};
		bool hiddenOK = false;
		for (int32 i = 0; i < controller->getParameterCount (); i++)
		{
			controller->getParameterInfo (i, info);
			if (info.id == midiCCParamID (0, 1))
			{
				hiddenOK = (info.flags & ParameterInfo::kIsHidden) != 0 && (info.flags & ParameterInfo::kCanAutomate) == 0;
				break;
			}
		}
		CHECK (hiddenOK, "CC のパラメータは隠し（オートメーションの一覧に出ない）");
		CHECK (fabs (controller->getParamNormalized (midiCCParamID (0, kPitchBend)) - 8192.0 / 16383.0) < 1e-9,
		       "ピッチベンドの初期値は中央");

		const int32 blockSize = 512;
		ProcessSetup setup {kRealtime, kSample32, blockSize, 44100.0};
		CHECK (proc->setupProcessing (setup) == kResultOk, "setupProcessing");
		component->activateBus (kAudio, kOutput, 0, true);
		component->activateBus (kEvent, kInput, 0, true);
		CHECK (component->setActive (true) == kResultOk, "setActive(true)");
		proc->setProcessing (true);

		HostProcessData data;
		data.prepare (*component, blockSize, kSample32);
		EventList events;
		ProcessContext ctx {};
		ParameterChanges changes (64);
		gChanges = &changes;
		data.inputEvents = &events;
		data.processContext = &ctx;
		data.inputParameterChanges = &changes;
		int64 samplePos = 0;

		// 1. 停止中に NoteOn → NoteOff（約 1.2 秒）
		float peakSilence = runBlocks (proc, data, events, ctx, 20, blockSize, false, -1, -1, samplePos);
		printf ("    最大値（何も送らない 20 ブロック）= %.6f\n", peakSilence);
		float peakNote = runBlocks (proc, data, events, ctx, 100, blockSize, false, 2, 60, samplePos);
		CHECK (peakNote > 0.001f, "NoteOn で音が出る（最大値 %.6f）", peakNote);

		// 2. 再生中（曲は読み込んでいないので音は出なくてよい）
		samplePos = 44100 * 4;
		float peakPlaying = runBlocks (proc, data, events, ctx, 200, blockSize, true, -1, -1, samplePos);
		printf ("    最大値（再生中 200 ブロック、曲なし）= %.6f\n", peakPlaying);

		// 3. 状態の往復と境界値
		std::vector<uint8_t> savedBytes = getStateBytes (component);
		printf ("    getState の大きさ = %zu バイト\n", savedBytes.size ());
		CHECK (savedBytes.size () > 24, "getState が中身を書く");
		CHECK (savedBytes.size () >= 4 && memcmp (savedBytes.data (), "RMPW", 4) == 0, "先頭の印が RMPW");
		CHECK (setStateBytes (component, savedBytes) == kResultOk, "setState（今の状態をそのまま戻す）");
		CHECK (setStateBytes (component, {}) == kResultOk, "setState: 0 バイト（何もしない）");
		CHECK (setStateBytes (component, {1, 2, 3}) != kResultOk, "setState: 3 バイトは拒否");
		{
			std::vector<uint8_t> b (24, 0);
			memcpy (b.data (), "RMPW", 4);
			uint32_t v = 1, k = 1;
			memcpy (b.data () + 4, &v, 4);
			memcpy (b.data () + 8, &k, 4);
			CHECK (setStateBytes (component, b) != kResultOk, "setState: 本体 0 バイトの plist は拒否");
		}
		{
			std::vector<uint8_t> b = savedBytes;
			b[0] = 'X';
			CHECK (setStateBytes (component, b) != kResultOk, "setState: 印違いは拒否");
		}
		{
			std::vector<uint8_t> b = savedBytes;
			uint64_t len = 0;
			memcpy (&len, b.data () + 16, 8);
			len += 1;
			memcpy (b.data () + 16, &len, 8);
			CHECK (setStateBytes (component, b) != kResultOk, "setState: 長さが実際より 1 長いと拒否");
		}
		{
			std::vector<uint8_t> b = savedBytes;
			uint64_t len = 0xFFFFFFFFFFFFull;
			memcpy (b.data () + 16, &len, 8);
			CHECK (setStateBytes (component, b) != kResultOk, "setState: 長さが巨大だと拒否");
		}
		{
			std::vector<uint8_t> b = savedBytes;
			if (b.size () > 40)
				memset (b.data () + 24, 0x55, 16);
			CHECK (setStateBytes (component, b) != kResultOk, "setState: 本体が壊れていると拒否");
		}
		{
			// 形式 2（NSKeyedArchiver）: 値だけのクラスでできた辞書は読める
			NSDictionary* dict = stateDictionary (savedBytes);
			CHECK (dict != nil, "getState の本体は辞書（binary plist）");
			NSData* archived = dict ? [NSKeyedArchiver archivedDataWithRootObject:dict requiringSecureCoding:YES error:nil] : nil;
			CHECK (archived != nil && setStateBytes (component, makeStateBlob (2, archived)) == kResultOk,
			       "setState: 形式 2（NSKeyedArchiver）でも、値だけの辞書なら読める");
			NSDictionary* after = stateDictionary (getStateBytes (component));
			CHECK (after != nil && [after isEqualToDictionary:dict], "形式 2 で戻した後の getState は元と同じ中身");
			// 許していないクラス（ここでは NSIndexSet）が入っている物は拒否する（任意のクラスを復元しない）
			NSData* hostile = [NSKeyedArchiver archivedDataWithRootObject:@{@"x" : [NSIndexSet indexSetWithIndex:1]}
			                                        requiringSecureCoding:NO
			                                                        error:nil];
			CHECK (hostile != nil && setStateBytes (component, makeStateBlob (2, hostile)) != kResultOk,
			       "setState: 形式 2 に許していないクラスが入っていると拒否");
			// 知らない形式の番号も拒否
			CHECK (dict && setStateBytes (component, makeStateBlob (3, archived)) != kResultOk, "setState: 知らない形式は拒否");
			NSDictionary* still = stateDictionary (getStateBytes (component));
			CHECK (still != nil && [still isEqualToDictionary:dict], "拒否した後も AU の状態は変わっていない");
		}
		// AU は受け取った状態を、自分の主スレッドで後から曲へ反映し、次の描画で音源を既定へ戻す。
		// この試験は実時間より速く process を回すので、反映が後ろの試験（CC7 など）の途中に落ちないよう、
		// ここで少し待ってから描画を回して反映を済ませる（2026-12-01、待たないと CC7=0 が既定へ戻された）
		usleep (300 * 1000);
		runBlocks (proc, data, events, ctx, 20, blockSize, false, -1, -1, samplePos);
		float peakAfter = runBlocks (proc, data, events, ctx, 60, blockSize, false, 2, 40, samplePos);
		CHECK (peakAfter > 0.001f, "壊れた状態を渡した後も NoteOn で音が出る（最大値 %.6f）", peakAfter);

		// 4. ブロック内のずれ
		runBlocks (proc, data, events, ctx, 200, blockSize, false, -1, -1, samplePos);
		auto processOne = [&] (int32 offset, bool noteOn, int pitch) {
			events.clear ();
			changes.clearQueue ();
			if (offset >= 0)
			{
				Event e {};
				e.type = noteOn ? Event::kNoteOnEvent : Event::kNoteOffEvent;
				e.sampleOffset = offset;
				if (noteOn)
				{
					e.noteOn.channel = 0;
					e.noteOn.pitch = (int16)pitch;
					e.noteOn.velocity = 1.0f;
				}
				else
				{
					e.noteOff.channel = 0;
					e.noteOff.pitch = (int16)pitch;
				}
				events.addEvent (e);
			}
			ctx.state = ProcessContext::kTempoValid;
			data.numSamples = blockSize;
			proc->process (data);
		};
		auto firstNonZero = [&] (float threshold) {
			for (int i = 0; i < blockSize; i++)
				if (fabsf (data.outputs[0].channelBuffers32[0][i]) > threshold ||
				    fabsf (data.outputs[0].channelBuffers32[1][i]) > threshold)
					return i;
			return -1;
		};
		processOne (-1, true, 0);
		int quietIndex = firstNonZero (1e-6f);
		CHECK (quietIndex < 0, "ずれの試験の前は無音（最初の非ゼロ位置 %d）", quietIndex);
		for (int32 offset : {400, 100})
		{
			processOne (offset, true, 72);
			int onset = firstNonZero (1e-6f);
			CHECK (onset >= offset, "NoteOn をずれ %d に置くと、音の出始めは %d（%d 以降であるべき）", offset, onset, offset);
			processOne (0, false, 72);
			runBlocks (proc, data, events, ctx, 200, blockSize, false, -1, -1, samplePos);
		}

		// ---- 5b. CC が AU に届く: 音を出したまま CC7=0 にすると消え、100 に戻すと戻る ----
		// ピアノは自然に減衰するので、CC を送らない対照と同じ時間の区間で比べる
		auto measureVolume = [&] (bool sendCC, std::vector<float>& trace) {
			runBlocks (proc, data, events, ctx, 200, blockSize, false, -1, -1, samplePos); // 前の音を消す
			runBlocks (proc, data, events, ctx, 20, blockSize, false, 0, -1, samplePos); // 鳴らし始める
			if (sendCC)
				addParam (midiCCParamID (0, kCtrlVolume), 0.0);
			float peak = 0;
			for (int b = 0; b < 30; b++)
			{
				float p = runBlocks (proc, data, events, ctx, 1, blockSize, false, -1, -1, samplePos);
				trace.push_back (p);
				if (b >= 10) // なじむまで 10 ブロック（約 0.12 秒）待ってから測る
					peak = std::max (peak, p);
			}
			return peak;
		};
		std::vector<float> controlTrace, mutedTrace;
		float control = measureVolume (false, controlTrace);
		float muted = measureVolume (true, mutedTrace);
		printf ("    ブロックごとの最大値（対照 / CC7=0）:");
		for (size_t i = 0; i < mutedTrace.size (); i += 3)
			printf (" %.4f/%.4f", controlTrace[i], mutedTrace[i]);
		printf ("\n");
		CHECK (control > 0.001f && muted < control * 0.05f, "CC7=0 で音が消える（対照 %.6f に対し %.6f）", control, muted);
		addParam (midiCCParamID (0, kCtrlVolume), 100.0 / 127.0);
		runBlocks (proc, data, events, ctx, 4, blockSize, false, -1, -1, samplePos);
		float restored = runBlocks (proc, data, events, ctx, 10, blockSize, false, -1, 9, samplePos);
		CHECK (restored > muted * 5 && restored > 0.0005f, "CC7=100 に戻すと音が戻る（%.6f）", restored);
		runBlocks (proc, data, events, ctx, 100, blockSize, false, -1, -1, samplePos);

		// ---- 5b'. 同じ値の送り直しが効く ----
		// 音源の状態は AU の側でも変わる（ここでは setState で AU が音源を既定へ戻す）。その後にホストが
		// 前と同じ値をもう一度送ったら、省かずに AU へ渡って効かなければならない
		{
			addParam (midiCCParamID (0, kCtrlVolume), 0.0); // 1 回目の CC7=0
			runBlocks (proc, data, events, ctx, 20, blockSize, false, -1, -1, samplePos);
			CHECK (setStateBytes (component, savedBytes) == kResultOk, "setState（AU が音源を既定へ戻す）");
			usleep (300 * 1000); // AU が状態を曲へ反映するのを待つ（上の 3. と同じ理由）
			runBlocks (proc, data, events, ctx, 20, blockSize, false, -1, -1, samplePos);
			float audible = runBlocks (proc, data, events, ctx, 30, blockSize, false, 0, 29, samplePos);
			CHECK (audible > 0.001f, "AU が音源を既定へ戻したので、CC7=0 を送った後でも音が出る（最大値 %.6f）", audible);
			runBlocks (proc, data, events, ctx, 200, blockSize, false, -1, -1, samplePos);
			addParam (midiCCParamID (0, kCtrlVolume), 0.0); // 前と同じ値の 2 回目
			runBlocks (proc, data, events, ctx, 4, blockSize, false, -1, -1, samplePos);
			float again = runBlocks (proc, data, events, ctx, 30, blockSize, false, 0, 29, samplePos);
			CHECK (again < audible * 0.05f, "同じ値の CC7=0 を送り直すと、もう一度効いて音が消える（%.6f、送り直す前 %.6f）", again,
			       audible);
			addParam (midiCCParamID (0, kCtrlVolume), 100.0 / 127.0);
			runBlocks (proc, data, events, ctx, 100, blockSize, false, -1, -1, samplePos);
		}

		// ---- 5c. 各種の変換・順番・重複よけ・モード系・フラッシュ（ログのバイト列で確かめる） ----
		addParam (midiCCParamID (0, kPitchBend), 8192.0 / 16383.0, 10); // 中央 → E0 00 40
		addParam (midiCCParamID (0, kAfterTouch), 64.0 / 127.0, 10); // → D0 40
		runBlocks (proc, data, events, ctx, 1, blockSize, false, -1, -1, samplePos);
		addParam (midiCCParamID (0, kPitchBend), 0.0, 0); // 一番下 → E0 00 00
		addParam (midiCCParamID (0, kPitchBend), 1.0, 200); // 一番上 → E0 7F 7F
		runBlocks (proc, data, events, ctx, 1, blockSize, false, -1, -1, samplePos);
		// 同じ位置で、ほかの CC → バンク LSB → バンク MSB の順に足しても、MSB → LSB → ほかの CC で出る
		addParam (midiCCParamID (2, kCtrlModWheel), 3.0 / 127.0, 50);
		addParam (midiCCParamID (2, kCtrlBankSelectLSB), 2.0 / 127.0, 50);
		addParam (midiCCParamID (2, kCtrlBankSelectMSB), 1.0 / 127.0, 50);
		runBlocks (proc, data, events, ctx, 1, blockSize, false, -1, -1, samplePos);
		// 同じ値を 2 ブロック続けて送っても、省かずに 2 回とも AU へ渡す（音源の状態は中の曲や画面の操作でも
		// 変わるので、ラッパーの側で「前と同じ値」を省くと送り直しを落とす）。モード系（CC123）も毎回送る
		for (int i = 0; i < 2; i++)
		{
			addParam (midiCCParamID (0, kCtrlFilterCutoff), 64.0 / 127.0, 0); // B0 47 40
			addParam (midiCCParamID (0, kCtrlAllNotesOff), 0.0, 0); // B0 7B 00
			runBlocks (proc, data, events, ctx, 1, blockSize, false, -1, -1, samplePos);
		}
		// 長さ 0・出力なしの process（フラッシュ）で来たパラメータも落とさない
		{
			changes.clearQueue ();
			events.clear ();
			addParam (midiCCParamID (3, kCtrlModWheel), 10.0 / 127.0, 0); // B3 01 0A
			ProcessData flush {};
			flush.processMode = kRealtime;
			flush.symbolicSampleSize = kSample32;
			flush.numSamples = 0;
			flush.inputParameterChanges = &changes;
			CHECK (proc->process (flush) == kResultOk, "フラッシュ（長さ 0・出力なし）の process");
			changes.clearQueue ();
		}
		runBlocks (proc, data, events, ctx, 2, blockSize, false, -1, -1, samplePos);
		// 番号の端: ch1 の CC0（1000）・ch16 のピッチベンド（3079）・ch16 の CC127 を値 1.0 で
		addParam (midiCCParamID (0, 0), 1.0, 0); // B0 00 7F
		addParam (midiCCParamID (15, kPitchBend), 1.0, 0); // EF 7F 7F
		addParam (midiCCParamID (15, 127), 1.0, 0); // BF 7F 7F
		// 範囲のすぐ外の番号と、予約番号（プログラムチェンジに使わない 4000〜4015）は何も送らない
		addParam (kMidiCCParamBase - 1, 1.0, 0); // 999
		addParam (midiCCParamID (15, kPitchBend) + 1, 1.0, 0); // 3080
		addParam (kReservedParamFirst - 1, 1.0, 0); // 3999
		addParam (kReservedParamFirst, 1.0, 0); // 4000
		addParam (kReservedParamFirst + 1, 5.0 / 127.0, 0); // 4001
		addParam (kReservedParamLast, 1.0, 0); // 4015
		addParam (kReservedParamLast + 1, 1.0, 0); // 4016
		// 隣のチャンネルに同じ CC・同じ値 → 両方出る
		addParam (midiCCParamID (4, kCtrlFilterCutoff), 64.0 / 127.0, 0); // B4 47 40
		addParam (midiCCParamID (5, kCtrlFilterCutoff), 64.0 / 127.0, 0); // B5 47 40
		runBlocks (proc, data, events, ctx, 1, blockSize, false, -1, -1, samplePos);

		// 4096 を超えるブロック: AU へは 4096 ずつ分けて描くので、ずれ 5000 の CC は 2 つ目の区切りの 904 に入る
		{
			proc->setProcessing (false);
			component->setActive (false);
			ProcessSetup big {kRealtime, kSample32, 8192, 44100.0};
			CHECK (proc->setupProcessing (big) == kResultOk, "setupProcessing（最大 8192）");
			CHECK (component->setActive (true) == kResultOk, "setActive(true)（最大 8192）");
			proc->setProcessing (true);
			HostProcessData bigData;
			bigData.prepare (*component, 8192, kSample32);
			bigData.inputEvents = &events;
			bigData.processContext = &ctx;
			bigData.inputParameterChanges = &changes;
			events.clear ();
			changes.clearQueue ();
			addParam (midiCCParamID (5, kCtrlExpression), 64.0 / 127.0, 5000); // B5 0B 40（ずれ 904）
			ctx.state = ProcessContext::kTempoValid;
			bigData.numSamples = 8192;
			CHECK (proc->process (bigData) == kResultOk, "8192 サンプルの process");
			changes.clearQueue ();
		}

		// ---- 5d. 書き出し（実時間でない処理）の指定でも音が出る。余韻は無限 ----
		{
			proc->setProcessing (false);
			component->setActive (false);
			ProcessSetup offline {kOffline, kSample32, blockSize, 44100.0};
			CHECK (proc->setupProcessing (offline) == kResultOk, "setupProcessing（書き出し = kOffline）");
			CHECK (component->setActive (true) == kResultOk, "setActive(true)（書き出し）");
			proc->setProcessing (true);
			events.clear ();
			changes.clearQueue ();
			float peakOffline = runBlocks (proc, data, events, ctx, 100, blockSize, false, 2, 60, samplePos);
			CHECK (peakOffline > 0.001f, "書き出しの指定でも NoteOn で音が出る（最大値 %.6f）", peakOffline);
			CHECK (proc->getTailSamples () == kInfiniteTail, "余韻は無限と答える（ホストに処理を止めさせない）");
			runBlocks (proc, data, events, ctx, 100, blockSize, false, -1, -1, samplePos);

			// 64bit は canProcessSampleSize で断っている。それでも 64bit のバッファで呼ばれた時は、
			// 32bit の音を書き込まず、64bit の無音にして返す
			CHECK (proc->canProcessSampleSize (kSample64) != kResultTrue, "64bit の処理は断る");
			HostProcessData data64;
			data64.prepare (*component, blockSize, kSample64);
			data64.inputEvents = &events;
			data64.processContext = &ctx;
			data64.inputParameterChanges = &changes;
			events.clear ();
			changes.clearQueue ();
			for (int ch = 0; ch < 2; ch++)
				for (int i = 0; i < blockSize; i++)
					data64.outputs[0].channelBuffers64[ch][i] = 1.0; // 無音になったかを見るための目印
			data64.numSamples = blockSize;
			CHECK (proc->process (data64) == kResultOk, "64bit のバッファで process を呼ばれても落ちない");
			bool allZero = true;
			for (int ch = 0; ch < 2; ch++)
				for (int i = 0; i < blockSize; i++)
					allZero = allZero && data64.outputs[0].channelBuffers64[ch][i] == 0.0;
			CHECK (allZero, "64bit のバッファは無音で埋まる（32bit の音を半分だけ書き込まない）");
			runBlocks (proc, data, events, ctx, 20, blockSize, false, -1, -1, samplePos);
		}

		// ---- 6. 画面 ----
		TestPlugFrame frame;
		IPtr<IPlugView> view = owned (controller->createView (ViewType::kEditor));
		CHECK (view != nullptr, "createView(editor)");
		if (view)
		{
			CHECK (view->isPlatformTypeSupported (kPlatformTypeNSView) == kResultTrue, "NSView に対応");
			CHECK (view->canResize () == kResultTrue, "大きさを変えられる");
			ViewRect small (0, 0, 100, 100);
			CHECK (view->checkSizeConstraint (&small) == kResultTrue && small.getWidth () == 720 &&
			           small.getHeight () == 420,
			       "下限より小さい大きさは 720x420 へ直す（%d x %d）", small.getWidth (), small.getHeight ());
			ViewRect r;
			view->getSize (&r);
			printf ("    getSize = %d x %d\n", r.getWidth (), r.getHeight ());
			NSWindow* window = [[NSWindow alloc] initWithContentRect:NSMakeRect (0, 0, r.getWidth (), r.getHeight ())
			                                               styleMask:NSWindowStyleMaskTitled
			                                                 backing:NSBackingStoreBuffered
			                                                   defer:NO];
			window.releasedWhenClosed = NO;
			frame.window = window;
			CHECK (view->setFrame (&frame) == kResultTrue, "setFrame");
			NSView* parent = window.contentView;
			CHECK (view->attached ((__bridge void*)parent, kPlatformTypeNSView) == kResultOk, "attached");
			NSView* auView = nil;
			for (int i = 0; i < 200; i++)
			{
				CFRunLoopRunInMode (kCFRunLoopDefaultMode, 0.05, true);
				if (parent.subviews.count > 0 && [NSStringFromClass ([parent.subviews[0] class]) isEqualToString:@"NSRemoteView"])
				{
					auView = parent.subviews[0];
					break;
				}
			}
			CHECK (auView != nil, "AU の画面が親に貼られた（%s）",
			       parent.subviews.count ? NSStringFromClass ([parent.subviews[0] class]).UTF8String : "届かず");
			NSViewController* auController = nil;
			if (auView)
			{
				id responder = auView.nextResponder;
				if ([responder isKindOfClass:[NSViewController class]])
					auController = (NSViewController*)responder;
				NSSize pref = auController ? auController.preferredContentSize : NSZeroSize;
				printf ("    AU の望む大きさ = %.0f x %.0f、resizeView の回数 = %d（最後 %d x %d）\n", pref.width,
				        pref.height, frame.calls, frame.last.getWidth (), frame.last.getHeight ());
				view->getSize (&r);
				NSRect f = auView.frame;
				CHECK (fabs (f.size.width - r.getWidth ()) < 1 && fabs (f.size.height - r.getHeight ()) < 1,
				       "貼った画面の枠 %.0f x %.0f がプラグインの大きさ %d x %d と一致", f.size.width, f.size.height,
				       r.getWidth (), r.getHeight ());
			}
			// AU の望む大きさが変わると、ホストへ resizeView が行く（KVO）
			CHECK (auController != nil, "AU の画面の NSViewController を取れる");
			if (auController)
			{
				NSSize original = auController.preferredContentSize;
				int before = frame.calls;
				auController.preferredContentSize = NSMakeSize (1000, 700);
				CFRunLoopRunInMode (kCFRunLoopDefaultMode, 0.1, true);
				CHECK (frame.calls == before + 1 && frame.last.getWidth () == 1000 && frame.last.getHeight () == 700,
				       "preferredContentSize を 1000x700 にすると resizeView(1000 x 700) が来る（回数 %d→%d、%d x %d）",
				       before, frame.calls, frame.last.getWidth (), frame.last.getHeight ());
				CHECK (fabs (auView.frame.size.width - 1000) < 1 && fabs (auView.frame.size.height - 700) < 1,
				       "onSize で中身の枠も 1000x700 になる（%.0f x %.0f）", auView.frame.size.width,
				       auView.frame.size.height);
				before = frame.calls;
				auController.preferredContentSize = NSMakeSize (300, 200);
				CFRunLoopRunInMode (kCFRunLoopDefaultMode, 0.1, true);
				CHECK (frame.calls == before + 1 && frame.last.getWidth () == 720 && frame.last.getHeight () == 420,
				       "下限より小さい望みは 720x420 に直して伝える（%d x %d）", frame.last.getWidth (),
				       frame.last.getHeight ());
				auController.preferredContentSize = original;
				CFRunLoopRunInMode (kCFRunLoopDefaultMode, 0.1, true);
			}
			CHECK (view->removed () == kResultOk, "removed");
			CHECK (parent.subviews.count == 0, "removed で親から外れた（残り %lu）", (unsigned long)parent.subviews.count);
			// 外した後に AU の望みが変わっても、ホストへは何も行かない（見張りを外している）
			if (auController)
			{
				int before = frame.calls;
				NSSize original = auController.preferredContentSize;
				auController.preferredContentSize = NSMakeSize (900, 650);
				CFRunLoopRunInMode (kCFRunLoopDefaultMode, 0.1, true);
				CHECK (frame.calls == before, "removed の後は resizeView が来ない（回数 %d→%d）", before, frame.calls);
				auController.preferredContentSize = original;
			}
			view->setFrame (nullptr);
			view = nullptr;

			// 開き直し（控えた画面をすぐ貼る経路）
			IPtr<IPlugView> view2 = owned (controller->createView (ViewType::kEditor));
			CHECK (view2 != nullptr, "2 回目の createView");
			if (view2)
			{
				CHECK (view2->attached ((__bridge void*)parent, kPlatformTypeNSView) == kResultOk, "2 回目の attached");
				NSString* cls = parent.subviews.count > 0 ? NSStringFromClass ([parent.subviews[0] class]) : @"なし";
				CHECK ([cls isEqualToString:@"NSRemoteView"], "2 回目は待たずに AU の画面が貼られる（%s）", cls.UTF8String);
				CHECK (view2->removed () == kResultOk, "2 回目の removed");
				view2 = nullptr;
			}
			frame.window = nil;
			[window close];
		}

		proc->setProcessing (false);
		CHECK (component->setActive (false) == kResultOk, "setActive(false)"); // ここでログが書き出される

		// ---- 5c の結果をログで確かめる ----
		std::vector<std::string> log = readParamMidiLog ();
		printf ("    ログの CC 等（このプロセス、%zu 行）:", log.size ());
		for (auto& l : log)
			printf (" [%s]", l.c_str ());
		printf ("\n");
		CHECK (countOf (log, "B0 07 00") == 3 && countOf (log, "B0 07 64") == 2,
		       "CC7=0 が 3 回（うち 1 回は同じ値の送り直し）、CC7=100 が 2 回 AU へ渡った（%d 回、%d 回）",
		       countOf (log, "B0 07 00"), countOf (log, "B0 07 64"));
		CHECK (countOf (log, "E0 00 40") == 1, "ピッチベンド中央は E0 00 40");
		CHECK (countOf (log, "E0 00 00") == 1 && countOf (log, "E0 7F 7F") == 1, "ピッチベンドの端は E0 00 00 と E0 7F 7F");
		CHECK (countOf (log, "D0 40") == 1, "アフタータッチは 2 バイトの D0 40");
		{
			int programChanges = 0;
			for (auto& l : log)
				if (l.size () >= 1 && l[0] == 'C')
					programChanges++;
			CHECK (programChanges == 0, "プログラムチェンジ（Cx）は 1 つも AU へ渡っていない（%d 行）", programChanges);
		}
		{
			int msb = indexOf (log, "B2 00 01"), lsb = indexOf (log, "B2 20 02"), other = indexOf (log, "B2 01 03");
			CHECK (msb >= 0 && lsb > msb && other > lsb, "同じ位置ではバンク MSB → LSB → ほかの CC の順（%d, %d, %d）", msb, lsb,
			       other);
		}
		CHECK (countOf (log, "B0 47 40") == 2, "同じ値の CC74 を 2 回送ると、省かずに 2 回とも AU へ渡る（%d 回）",
		       countOf (log, "B0 47 40"));
		CHECK (countOf (log, "B0 7B 00") == 2, "モード系の CC123 は同じ値でも毎回送る（%d 回）", countOf (log, "B0 7B 00"));
		CHECK (countOf (log, "B3 01 0A") == 1, "フラッシュで来た CC1 も AU へ渡った");
		CHECK (countOf (log, "B0 00 7F") == 1 && countOf (log, "EF 7F 7F") == 1 && countOf (log, "BF 7F 7F") == 1,
		       "番号の端（ch1 の CC0 = 1000、ch16 のピッチベンド = 3079、ch16 の CC127）が値 1.0 で正しく出る");
		CHECK (countOf (log, "B4 47 40") == 1 && countOf (log, "B5 47 40") == 1,
		       "隣のチャンネルの同じ CC・同じ値は両方出る");
		CHECK (log.size () == 23,
		       "ログの行数は期待どおり 23（範囲外の 999・3080・3999・4016 と予約の 4000・4001・4015 は何も送らない）: %zu 行",
		       log.size ());
		CHECK (countLogLinesContaining ("実時間でない=1") == 1 && countLogLinesContaining ("実時間でない=0") >= 2,
		       "書き出しの時だけ AU へ renderingOffline を伝えた（=1 が %d 行、=0 が %d 行）",
		       countLogLinesContaining ("実時間でない=1"), countLogLinesContaining ("実時間でない=0"));
		{
			std::vector<std::string> withOffset = readParamMidiLog (true);
			CHECK (countOf (withOffset, "B5 0B 40（ずれ 904）") == 1,
			       "8192 サンプルのブロックのずれ 5000 の CC は、2 つ目の区切りの 904 で渡る");
		}

		CHECK (component->terminate () == kResultOk, "terminate");
		component = nullptr;
		gChanges = nullptr;

		// ---- 7. 画面を求めた直後に terminate されても落ちない ----
		// 新しいインスタンスで画面を初めて求め（結果は後から主スレッドへ届く）、届く前に terminate する。
		// 届いた結果は破棄済みの AUHost に触らず、画面の側へは「取れなかった」と知らせる
		{
			auto second = factory.createInstance<IComponent> (uid);
			CHECK (second != nullptr && second->initialize (&hostApp) == kResultOk, "2 つ目のインスタンスの initialize");
			FUnknownPtr<IEditController> secondController (second);
			IPtr<IPlugView> lateView = secondController ? owned (secondController->createView (ViewType::kEditor)) : nullptr;
			CHECK (lateView != nullptr, "2 つ目のインスタンスの createView");
			if (lateView)
			{
				NSWindow* window = [[NSWindow alloc] initWithContentRect:NSMakeRect (0, 0, 800, 600)
				                                               styleMask:NSWindowStyleMaskTitled
				                                                 backing:NSBackingStoreBuffered
				                                                   defer:NO];
				window.releasedWhenClosed = NO;
				NSView* parent = window.contentView;
				int before = countLogLinesContaining ("結果が届いたが AUHost は破棄済み");
				CHECK (lateView->attached ((__bridge void*)parent, kPlatformTypeNSView) == kResultOk, "attached（画面を求める）");
				CHECK (second->terminate () == kResultOk, "画面の結果が届く前に terminate");
				for (int i = 0; i < 40; i++)
					CFRunLoopRunInMode (kCFRunLoopDefaultMode, 0.05, true);
				usleep (200 * 1000); // ログの書き出しを待つ
				int after = countLogLinesContaining ("結果が届いたが AUHost は破棄済み");
				CHECK (after == before + 1, "terminate の後に届いた画面の結果を、破棄済みとして扱った（ログ %d→%d 行）", before, after);
				NSTextField* message = (NSTextField*)findSubview (parent, ^BOOL (NSView* v) {
					return [v isKindOfClass:[NSTextField class]] &&
					       [((NSTextField*)v).stringValue containsString:@"画面を取得できませんでした"];
				});
				CHECK (message != nil, "画面の側へ「取れなかった」が伝わり、案内に替わる");
				CHECK (lateView->removed () == kResultOk, "terminate の後の removed");
				CHECK (parent.subviews.count == 0, "removed で親から外れた（残り %lu）", (unsigned long)parent.subviews.count);
				lateView = nullptr;
				[window close];
			}
			secondController = nullptr;
			second = nullptr;
		}

		PluginContextFactory::instance ().setPluginContext (nullptr);
		printf ("\n結果: NG %d 件\n", gFailures);
		return gFailures == 0 ? 0 : 1;
	}
}
