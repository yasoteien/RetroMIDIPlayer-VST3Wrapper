// AUv3 を呼び出す部品の実装。仕組みは au_host.h を参照。
#include "au_host.h"
#include "wrapper_ids.h"
#include "wrapper_log.h"

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudioKit/CoreAudioKit.h>
#import <Foundation/Foundation.h>

#include <atomic>
#include <cmath>
#include <cstring>
#include <memory>

namespace RetroMIDIWrapper {

// 状態の直列化の印（先頭 16 バイト: 印 4 + 版 4 + 形式 4 + 予備 4、続いて本体の長さ int64、本体）
static const char kStateMagic[4] = {'R', 'M', 'P', 'W'};
static const uint32_t kStateVersion = 1;
static const uint32_t kStateKindPlist = 1; // NSPropertyListSerialization（binary）
static const uint32_t kStateKindArchiver = 2; // NSKeyedArchiver（secure coding。読むのは値だけのクラスに限る）
static const uint32_t kAUFrameCap = 4096; // AU の描画の作業領域の大きさ（RetroMIDIAudioUnit.maxFrames）
static const uint64_t kStateMaxBytes = 512ull * 1024 * 1024; // 壊れた長さで巨大な確保をしない

struct AUHost::Impl
{
	AUAudioUnit* audioUnit = nil;
	AURenderBlock renderBlock = nil;
	AUScheduleMIDIEventBlock midiBlock = nil;
	NSViewController* viewController = nil;
	bool allocated = false;
	uint32_t maxFrames = 0;
	double renderSampleTime = 0; // 自前の累積サンプル数（描画の timestamp に使う）
	int32_t lastRenderStatus = 0; // 最後に失敗した描画の OSStatus（ログ用）
	// ホストブロックが AU から呼ばれた回数（deallocate のログで、再生情報が渡っていたかを見る）
	std::atomic<uint64_t> transportCalls {0};
	std::atomic<uint64_t> musicalCalls {0};
	// 非同期の完了が AUHost の破棄後に来た時に触らないための印
	std::shared_ptr<bool> alive = std::make_shared<bool> (true);
};

AUHost::AUHost () : impl (new Impl) {}

AUHost::~AUHost ()
{
	deallocate ();
	// allocate が途中で失敗した時はホストブロックが AU に残っている。AU が画面などに握られて
	// この AUHost より長く生きても、破棄済みの領域を指すブロックを残さない
	clearHostBlocks ();
	delete impl;
}

void AUHost::clearHostBlocks ()
{
	AUAudioUnit* au = impl->audioUnit;
	if (!au)
		return;
	au.transportStateBlock = nil;
	au.musicalContextBlock = nil;
}

bool AUHost::isInstantiated () const { return impl->audioUnit != nil; }
bool AUHost::isAllocated () const { return impl->allocated; }
uint32_t AUHost::maximumFramesToRender () const { return impl->maxFrames; }

bool AUHost::instantiate (double timeoutSeconds)
{
	if (impl->audioUnit)
		return true;

	AudioComponentDescription desc = {};
	desc.componentType = kAUType;
	desc.componentSubType = kAUSubType;
	desc.componentManufacturer = kAUManufacturer;

	if (AudioComponentFindNext (nullptr, &desc) == nullptr)
	{
		auto fourCC = [] (unsigned int v) {
			return std::string {(char)(v >> 24), (char)(v >> 16), (char)(v >> 8), (char)v};
		};
		error = "AudioComponentFindNext: '" + fourCC (kAUType) + "' '" + fourCC (kAUSubType) + "' '" +
		        fourCC (kAUManufacturer) + "' が見つからない";
		rmwLog ("生成: 失敗（%s）", error.c_str ());
		return false;
	}

	// 完了ハンドラは待ち切れなかった後に来ることもあるので、結果は共有の箱に入れる。
	// 結果を読むのは、セマフォを受け取れた時だけ（完了ハンドラは別スレッドで書くので、合図より前には読まない）
	__block AUAudioUnit* result = nil;
	__block NSError* failure = nil;
	bool done = false;
	dispatch_semaphore_t semaphore = dispatch_semaphore_create (0);
	const bool onMain = [NSThread isMainThread];
	CFAbsoluteTime start = CFAbsoluteTimeGetCurrent ();

	[AUAudioUnit instantiateWithComponentDescription:desc
	                                         options:kAudioComponentInstantiation_LoadOutOfProcess
	                               completionHandler:^(AUAudioUnit* unit, NSError* err) {
		                               result = unit;
		                               failure = err;
		                               dispatch_semaphore_signal (semaphore);
	                               }];

	if (onMain)
	{
		// 主スレッドを塞ぐと完了が主キュー経由で来た時に届かないので、ランループを回しながら待つ。
		// 回している間は主スレッドのタイマーや主キューの処理も動く（ホストの処理が割り込みうる）が、
		// ここで触るのは上の箱とセマフォだけで、この AUHost の中身は結果が出るまで書き換えない
		while (!done && CFAbsoluteTimeGetCurrent () - start < timeoutSeconds)
		{
			CFRunLoopRunInMode (kCFRunLoopDefaultMode, 0.05, true);
			done = dispatch_semaphore_wait (semaphore, DISPATCH_TIME_NOW) == 0;
		}
	}
	else
	{
		done = dispatch_semaphore_wait (semaphore, dispatch_time (DISPATCH_TIME_NOW,
		                                                          (int64_t)(timeoutSeconds * NSEC_PER_SEC))) == 0;
	}

	double elapsed = CFAbsoluteTimeGetCurrent () - start;
	if (!done)
	{
		error = "生成が時間内に終わらなかった";
		rmwLog ("生成: 失敗（%.2f 秒で打ち切り。主スレッド=%d）", elapsed, onMain ? 1 : 0);
		return false;
	}
	if (!result)
	{
		error = std::string ("生成に失敗: ") +
		        (failure ? failure.description.UTF8String : "（理由不明）");
		rmwLog ("生成: 失敗（%s）", error.c_str ());
		return false;
	}

	impl->audioUnit = result;
	rmwLog ("生成: 成功（%.2f 秒、主スレッド=%d、名前=%s、出力バス=%lu、最大フレーム=%u）", elapsed,
	        onMain ? 1 : 0, result.audioUnitName.UTF8String ?: "?",
	        (unsigned long)result.outputBusses.count, (unsigned)result.maximumFramesToRender);
	return true;
}

bool AUHost::allocate (double sampleRate, uint32_t maxFrames, bool offline)
{
	AUAudioUnit* au = impl->audioUnit;
	if (!au)
		return false;
	if (impl->allocated)
		deallocate ();

	if (au.outputBusses.count < 1)
	{
		error = "出力バスが無い";
		rmwLog ("allocate: 失敗（%s）", error.c_str ());
		return false;
	}

	// 1. 出力形式（Float32・非インターリーブ・2ch）
	AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:sampleRate channels:2];
	NSError* err = nil;
	if (![au.outputBusses[0] setFormat:format error:&err])
	{
		error = std::string ("出力形式を設定できない: ") + (err ? err.description.UTF8String : "?");
		rmwLog ("allocate: 失敗（sr=%.0f、%s）", sampleRate, error.c_str ());
		return false;
	}

	// 2. 最大フレーム数。AU は大きい値を受け入れて読み返しにも返すが、描画の作業領域は生成時に
	//    4096 で固定確保されており（HostSyncedPlayer.scratchCapacity）、超えると
	//    kAudioUnitErr_TooManyFramesToProcess(-10874) を返す（2026-12-01 validator で実測）。
	//    だから 4096 を上限にし、それより長いブロックは process 側で分けて描画する。
	uint32_t requested = maxFrames > 0 ? maxFrames : 1024;
	if (requested > kAUFrameCap)
		requested = kAUFrameCap;
	au.maximumFramesToRender = requested;

	// 3. ホストブロック2つ（AU は allocate の中で取り込むので、必ずこの前に設定する）
	HostTimeInfo* time = &info;
	Impl* counters = impl;
	counters->transportCalls = 0;
	counters->musicalCalls = 0;
	au.transportStateBlock = ^BOOL (AUHostTransportStateFlags* flags, double* samplePosition,
	                                double* cycleStart, double* cycleEnd) {
		counters->transportCalls.fetch_add (1, std::memory_order_relaxed);
		if (flags)
		{
			AUHostTransportStateFlags f = 0;
			if (time->changed)
				f |= AUHostTransportStateChanged;
			if (time->playing)
				f |= AUHostTransportStateMoving;
			if (time->recording)
				f |= AUHostTransportStateRecording;
			if (time->cycling)
				f |= AUHostTransportStateCycling;
			*flags = f;
		}
		if (samplePosition)
			*samplePosition = time->samplePosition;
		if (cycleStart)
			*cycleStart = time->cycleStartPpq;
		if (cycleEnd)
			*cycleEnd = time->cycleEndPpq;
		return YES;
	};
	au.musicalContextBlock = ^BOOL (double* tempo, double* numerator, NSInteger* denominator,
	                                double* beatPosition, NSInteger* sampleOffsetToNextBeat,
	                                double* measureDownbeat) {
		counters->musicalCalls.fetch_add (1, std::memory_order_relaxed);
		if (tempo)
			*tempo = time->tempo;
		if (numerator)
			*numerator = time->timeSigNumerator;
		if (denominator)
			*denominator = time->timeSigDenominator;
		if (beatPosition)
			*beatPosition = time->ppqPosition;
		if (sampleOffsetToNextBeat)
		{
			double fraction = time->ppqPosition - floor (time->ppqPosition);
			double beatsToNext = fraction > 0 ? 1.0 - fraction : 0.0;
			double samples = time->tempo > 0 ? beatsToNext * 60.0 / time->tempo * time->sampleRate : 0;
			*sampleOffsetToNextBeat = (NSInteger)llround (samples);
		}
		if (measureDownbeat)
			*measureDownbeat = time->barStartPpq;
		return YES;
	};

	// 4. 描画・MIDI のブロックは allocate の前に取って控える（AUAudioUnit.h の指示）
	impl->renderBlock = au.renderBlock;
	impl->midiBlock = au.scheduleMIDIEventBlock;

	// 5. 書き出しなど実時間でない処理かどうかを伝える（AUAudioUnit.h: allocate の前に設定する）
	au.renderingOffline = offline ? YES : NO;

	// 6. allocate
	info.sampleRate = sampleRate;
	err = nil;
	if (![au allocateRenderResourcesAndReturnError:&err])
	{
		error = std::string ("allocateRenderResources に失敗: ") + (err ? err.description.UTF8String : "?");
		rmwLog ("allocate: 失敗（sr=%.0f max=%u、%s）", sampleRate, maxFrames, error.c_str ());
		impl->renderBlock = nil;
		impl->midiBlock = nil;
		clearHostBlocks ();
		return false;
	}

	impl->maxFrames = (uint32_t)au.maximumFramesToRender;
	if (impl->maxFrames == 0 || impl->maxFrames > kAUFrameCap)
		impl->maxFrames = requested; // 読み返しが取れない・大きすぎる時は、頼んだ値（4096 以下）で分ける
	impl->renderSampleTime = 0;
	impl->allocated = true;
	rmwLog ("allocate: 成功（sr=%.0f、求めた最大フレーム=%u、AU 側=%u、実時間でない=%d、MIDI ブロック=%s）", sampleRate,
	        maxFrames, impl->maxFrames, offline ? 1 : 0, impl->midiBlock ? "あり" : "なし");
	return true;
}

void AUHost::deallocate ()
{
	if (!impl->allocated)
		return;
	AUAudioUnit* au = impl->audioUnit;
	[au deallocateRenderResources];
	clearHostBlocks ();
	impl->renderBlock = nil;
	impl->midiBlock = nil;
	impl->allocated = false;
	rmwLog ("deallocate（AU がホストブロックを呼んだ回数: 再生状態=%llu 拍・テンポ=%llu）",
	        (unsigned long long)impl->transportCalls.load (), (unsigned long long)impl->musicalCalls.load ());
}

bool AUHost::scheduleMIDI (int64_t sampleOffset, const uint8_t* bytes, int length)
{
	// 強参照に取らない（ARC の retain/release を音声スレッドで起こさない）。
	// ブロックを外すのは deallocate だけで、ホストは process と同時には呼ばない
	__unsafe_unretained AUScheduleMIDIEventBlock block = impl->midiBlock;
	if (!block || !impl->allocated || length <= 0 || length > 3)
		return false;
	block (AUEventSampleTimeImmediate + sampleOffset, 0, length, bytes);
	return true;
}

bool AUHost::render (float* left, float* right, uint32_t frames)
{
	__unsafe_unretained AURenderBlock block = impl->renderBlock; // 強参照に取らない（scheduleMIDI と同じ理由）
	if (!block || !impl->allocated || frames == 0 || frames > impl->maxFrames)
	{
		if (left)
			memset (left, 0, frames * sizeof (float));
		if (right)
			memset (right, 0, frames * sizeof (float));
		return false;
	}

	// 2 チャンネル分の AudioBufferList（VST3 の出力バッファを直接指す）
	struct
	{
		AudioBufferList list;
		AudioBuffer second;
	} storage;
	AudioBufferList* abl = &storage.list;
	abl->mNumberBuffers = 2;
	abl->mBuffers[0].mNumberChannels = 1;
	abl->mBuffers[0].mDataByteSize = frames * sizeof (float);
	abl->mBuffers[0].mData = left;
	abl->mBuffers[1].mNumberChannels = 1;
	abl->mBuffers[1].mDataByteSize = frames * sizeof (float);
	abl->mBuffers[1].mData = right;

	AudioTimeStamp timestamp = {};
	timestamp.mSampleTime = impl->renderSampleTime;
	timestamp.mFlags = kAudioTimeStampSampleTimeValid;
	AudioUnitRenderActionFlags actionFlags = 0;

	OSStatus status = block (&actionFlags, &timestamp, frames, 0, abl, nil);
	impl->renderSampleTime += frames;
	if (status != noErr)
	{
		impl->lastRenderStatus = (int32_t)status;
		memset (left, 0, frames * sizeof (float));
		memset (right, 0, frames * sizeof (float));
		return false;
	}
	// AU が自分のバッファへ差し替えた場合は写す
	if (abl->mBuffers[0].mData != left && abl->mBuffers[0].mData)
		memcpy (left, abl->mBuffers[0].mData, frames * sizeof (float));
	if (abl->mBuffers[1].mData != right && abl->mBuffers[1].mData)
		memcpy (right, abl->mBuffers[1].mData, frames * sizeof (float));
	return true;
}

bool AUHost::copyState (std::vector<uint8_t>& out)
{
	AUAudioUnit* au = impl->audioUnit;
	if (!au)
		return false;
	NSDictionary* state = au.fullStateForDocument;
	if (!state)
		state = au.fullState;
	if (!state)
	{
		rmwLog ("getState: AU の状態が nil");
		return false;
	}

	uint32_t kind = kStateKindPlist;
	NSError* err = nil;
	NSData* body = [NSPropertyListSerialization dataWithPropertyList:state
	                                                          format:NSPropertyListBinaryFormat_v1_0
	                                                         options:0
	                                                           error:&err];
	if (!body)
	{
		rmwLog ("getState: plist にできない（%s）。NSKeyedArchiver に倒す",
		        err ? err.localizedDescription.UTF8String : "?");
		kind = kStateKindArchiver;
		err = nil;
		// 読む側は決まったクラスだけを受け付けるので、書く側も secure coding で書く
		body = [NSKeyedArchiver archivedDataWithRootObject:state requiringSecureCoding:YES error:&err];
		if (!body)
		{
			rmwLog ("getState: NSKeyedArchiver でも失敗（%s）", err ? err.localizedDescription.UTF8String : "?");
			return false;
		}
	}

	uint64_t length = body.length;
	out.resize (16 + 8 + length);
	uint8_t* p = out.data ();
	memcpy (p, kStateMagic, 4);
	memcpy (p + 4, &kStateVersion, 4);
	memcpy (p + 8, &kind, 4);
	memset (p + 12, 0, 4);
	memcpy (p + 16, &length, 8);
	memcpy (p + 24, body.bytes, length);
	return true;
}

bool AUHost::applyState (const uint8_t* data, size_t length)
{
	AUAudioUnit* au = impl->audioUnit;
	if (!au || !data || length < 24)
		return false;
	if (memcmp (data, kStateMagic, 4) != 0)
	{
		rmwLog ("setState: 印が違う");
		return false;
	}
	uint32_t version = 0, kind = 0;
	uint64_t bodyLength = 0;
	memcpy (&version, data + 4, 4);
	memcpy (&kind, data + 8, 4);
	memcpy (&bodyLength, data + 16, 8);
	if (version != kStateVersion || bodyLength > kStateMaxBytes || bodyLength > length - 24)
	{
		rmwLog ("setState: 版または長さが不正（版=%u 長さ=%llu 実際=%zu）", version,
		        (unsigned long long)bodyLength, length);
		return false;
	}
	NSData* body = [NSData dataWithBytes:data + 24 length:(NSUInteger)bodyLength];
	id object = nil;
	NSError* err = nil;
	if (kind == kStateKindPlist)
	{
		object = [NSPropertyListSerialization propertyListWithData:body
		                                                   options:NSPropertyListImmutable
		                                                    format:nil
		                                                     error:&err];
	}
	else if (kind == kStateKindArchiver)
	{
		// プロジェクトやプリセットのファイルは他人が作った物も開く。任意のクラスを復元させないよう、
		// 値だけのクラスに限って secure coding で読む
		NSSet<Class>* allowed = [NSSet setWithObjects:[NSDictionary class], [NSArray class], [NSString class],
		                                              [NSNumber class], [NSData class], [NSDate class],
		                                              [NSNull class], [NSURL class], nil];
		object = [NSKeyedUnarchiver unarchivedObjectOfClasses:allowed fromData:body error:&err];
	}
	if (![object isKindOfClass:[NSDictionary class]])
	{
		rmwLog ("setState: 辞書に戻せない（形式=%u、%s）", kind, err ? err.localizedDescription.UTF8String : "?");
		return false;
	}
	au.fullStateForDocument = (NSDictionary*)object;
	return true;
}

void AUHost::requestViewController (std::function<void (void* controller)> completion)
{
	AUAudioUnit* au = impl->audioUnit;
	if (!au)
	{
		if (completion)
			completion (nullptr);
		return;
	}
	if (impl->viewController)
	{
		if (completion)
			completion ((__bridge void*)impl->viewController);
		return;
	}
	Impl* implPtr = impl;
	std::weak_ptr<bool> weakAlive = impl->alive;
	auto handler = completion;
	[au requestViewControllerWithCompletionHandler:^(AUViewControllerBase* controller) {
		dispatch_async (dispatch_get_main_queue (), ^{
			// 主スレッドで控える。AUHost がもう無ければ何もしない
			if (weakAlive.expired ())
			{
				// AUHost の中身には触らず、呼び出し側へは「取れなかった」と知らせる（後始末を漏らさない）
				rmwLog ("画面: 結果が届いたが AUHost は破棄済み");
				if (handler)
					handler (nullptr);
				return;
			}
			if (controller)
				implPtr->viewController = controller;
			rmwLog ("画面: requestViewController の結果=%s（大きさ %.0fx%.0f）", controller ? "あり" : "nil",
			        controller ? controller.preferredContentSize.width : 0.0,
			        controller ? controller.preferredContentSize.height : 0.0);
			if (handler)
				handler (controller ? (__bridge void*)controller : nullptr);
		});
	}];
}

int32_t AUHost::lastRenderStatus () const { return impl->lastRenderStatus; }

void* AUHost::cachedViewController () const
{
	return impl->viewController ? (__bridge void*)impl->viewController : nullptr;
}

} // namespace RetroMIDIWrapper
