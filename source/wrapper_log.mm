// 診断用のログの実装。仕組みは wrapper_log.h を参照。
#include "wrapper_log.h"

#include "public.sdk/source/main/moduleinit.h"

#import <Foundation/Foundation.h>
#include <algorithm>
#include <atomic>
#include <string>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

namespace RetroMIDIWrapper {
namespace {

// 音声スレッド用の輪。1行 240 文字・256 行。
constexpr int kSlotCount = 256;
constexpr int kSlotLength = 240;

struct Slot
{
	std::atomic<bool> ready {false};
	uint64_t sequence = 0; // 書いた順の番号（読み手が並べ直すのに使う）
	char text[kSlotLength];
};

Slot gSlots[kSlotCount];
std::atomic<uint64_t> gWriteIndex {0}; // 次に書く位置（複数の音声スレッドからでも取り合える）
std::atomic<uint64_t> gDropped {0};

dispatch_queue_t gQueue = nullptr;
dispatch_source_t gTimer = nullptr;
FILE* gFile = nullptr; // 直列キューの上でだけ触る

// 時刻の文字列（直列キューの上で使う）
void formatNow (char* out, size_t size)
{
	struct timeval tv;
	gettimeofday (&tv, nullptr);
	struct tm tmv;
	localtime_r (&tv.tv_sec, &tmv);
	snprintf (out, size, "%04d-%02d-%02d %02d:%02d:%02d.%03d", tmv.tm_year + 1900, tmv.tm_mon + 1,
	          tmv.tm_mday, tmv.tm_hour, tmv.tm_min, tmv.tm_sec, (int)(tv.tv_usec / 1000));
}

std::string gPath; // ログの場所（直列キューの上でだけ触る）
std::string gOldPath; // 上限を超えた時に回す先
constexpr long long kMaxLogBytes = 1024 * 1024; // 1MB を超えたら .old へ回す

// ログの場所を決める（直列キューの上で呼ぶ）
void resolvePathIfNeeded ()
{
	if (gPath.empty ())
	{
		NSString* dir = [NSHomeDirectory () stringByAppendingPathComponent:@"Library/Logs"];
		[[NSFileManager defaultManager] createDirectoryAtPath:dir
		                          withIntermediateDirectories:YES
		                                           attributes:nil
		                                                error:nil];
		NSString* path = [dir stringByAppendingPathComponent:@"RetroMIDIVST3Wrapper.log"];
		gPath = path.fileSystemRepresentation;
		gOldPath = gPath + ".old";
	}
}

// ファイルを開く（直列キューの上で呼ぶ）
void openFileIfNeeded ()
{
	if (gFile)
		return;
	resolvePathIfNeeded ();
	gFile = fopen (gPath.c_str (), "a");
}

// 大きさの上限を見る（直列キューの上で、書く前に呼ぶ）。
// Cubase・スキャナ・validator など複数のプロセスが同じファイルへ追記するので、開いている手元の
// ファイルではなく、場所（パス）の側の大きさと実体を見る。ほかのプロセスが回した後なら開き直す。
void rotateIfNeeded ()
{
	resolvePathIfNeeded ();
	struct stat onPath;
	if (stat (gPath.c_str (), &onPath) != 0)
	{
		// 消された・回された後で、まだ新しいファイルが無い
		if (gFile)
		{
			fclose (gFile);
			gFile = nullptr;
		}
		return;
	}
	if (onPath.st_size > kMaxLogBytes)
	{
		if (gFile)
		{
			fclose (gFile);
			gFile = nullptr;
		}
		rename (gPath.c_str (), gOldPath.c_str ()); // 前の .old は上書きされる
		return;
	}
	struct stat mine;
	if (gFile && fstat (fileno (gFile), &mine) == 0 && mine.st_ino != onPath.st_ino)
	{
		// ほかのプロセスが回した後。手元は .old を指しているので開き直す
		fclose (gFile);
		gFile = nullptr;
	}
}

// 1行書く（直列キューの上で呼ぶ）
void writeLine (const char* tag, const char* text)
{
	rotateIfNeeded ();
	openFileIfNeeded ();
	if (!gFile)
		return;
	char now[40];
	formatNow (now, sizeof (now));
	fprintf (gFile, "%s [pid %d]%s %s\n", now, (int)getpid (), tag, text);
}

// 音声スレッドの輪を吐き出す（直列キューの上で呼ぶ）。
// 書き手が読み手を一周追い越した時に止まらないよう、毎回すべての区画を見て、書いた順に並べ直して出す。
void drainRing ()
{
	bool wrote = false;
	int readyIndices[kSlotCount];
	int count = 0;
	for (int i = 0; i < kSlotCount; i++)
	{
		if (gSlots[i].ready.load (std::memory_order_acquire))
			readyIndices[count++] = i;
	}
	std::sort (readyIndices, readyIndices + count,
	           [] (int a, int b) { return gSlots[a].sequence < gSlots[b].sequence; });
	for (int k = 0; k < count; k++)
	{
		Slot& slot = gSlots[readyIndices[k]];
		writeLine (" [rt]", slot.text);
		slot.ready.store (false, std::memory_order_release);
		wrote = true;
	}
	uint64_t dropped = gDropped.exchange (0);
	if (dropped > 0)
	{
		char buf[80];
		snprintf (buf, sizeof (buf), "（音声スレッドのログを %llu 行捨てた）", (unsigned long long)dropped);
		writeLine (" [rt]", buf);
		wrote = true;
	}
	if (wrote && gFile)
		fflush (gFile);
}

std::mutex gSetupMutex;

// キュー（初回だけ）とタイマー（止めた後なら作り直す）を用意する
void setupOnce ()
{
	std::lock_guard<std::mutex> lock (gSetupMutex);
	if (!gQueue)
		gQueue = dispatch_queue_create ("jp.retromidi.vst3wrapper.log", DISPATCH_QUEUE_SERIAL);
	if (!gTimer)
	{
		gTimer = dispatch_source_create (DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQueue);
		dispatch_source_set_timer (gTimer, dispatch_time (DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC),
		                           500 * NSEC_PER_MSEC, 100 * NSEC_PER_MSEC);
		dispatch_source_set_event_handler (gTimer, ^{ drainRing (); });
		dispatch_resume (gTimer);
	}
}

// モジュールが外される時に、タイマーを止めて書き切り、ファイルを閉じる。
// タイマーの処理はこのバンドルのコードなので、外された後に発火させない。
void shutdownLog ()
{
	std::lock_guard<std::mutex> lock (gSetupMutex);
	if (!gQueue)
		return;
	if (gTimer)
	{
		dispatch_source_cancel (gTimer);
		gTimer = nullptr;
	}
	// 直列キューなので、ここを通れば実行中・積まれた処理はすべて終わっている
	dispatch_sync (gQueue, ^{
		drainRing ();
		writeLine ("", "モジュールの終了（ログを閉じる）");
		if (gFile)
		{
			fclose (gFile);
			gFile = nullptr;
		}
	});
}

// bundleExit（DeinitModule）から呼ばれる
Steinberg::ModuleTerminator gLogTerminator ([] () { shutdownLog (); });

} // namespace

void rmwLog (const char* format, ...)
{
	setupOnce ();
	char buf[1024];
	va_list args;
	va_start (args, format);
	vsnprintf (buf, sizeof (buf), format, args);
	va_end (args);
	std::string line (buf);
	dispatch_async (gQueue, ^{
		drainRing (); // 順序を保つため、先に音声スレッドの分を出す
		writeLine ("", line.c_str ());
		if (gFile)
			fflush (gFile);
	});
}

void rmwLogRT (const char* format, ...)
{
	// 輪は静的領域なので、ここでは確保しない（キューの用意は他の呼び出しで済んでいる前提）
	uint64_t index = gWriteIndex.fetch_add (1, std::memory_order_relaxed);
	Slot& slot = gSlots[index % kSlotCount];
	if (slot.ready.load (std::memory_order_acquire))
	{
		gDropped.fetch_add (1, std::memory_order_relaxed);
		return;
	}
	va_list args;
	va_start (args, format);
	vsnprintf (slot.text, kSlotLength, format, args);
	va_end (args);
	slot.sequence = index;
	slot.ready.store (true, std::memory_order_release);
}

void rmwLogFlush ()
{
	setupOnce ();
	dispatch_sync (gQueue, ^{ drainRing (); if (gFile) fflush (gFile); });
}

} // namespace RetroMIDIWrapper
