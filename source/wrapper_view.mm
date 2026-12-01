// ラッパーの画面の実装。
// - attached で AU に画面を求め、届いたら親の NSView いっぱいに貼る（オートリサイズ）。
// - 届く前に removed が来たら貼らない（世代の番号で見分ける）。
// - AU の画面が望む大きさ（preferredContentSize）の変化を見張り、IPlugFrame::resizeView でホストへ伝える。
// - AU が無い時は「Retro MIDI Player（App Store 版）が必要です」と、App Store を開くボタンを出す。
#include "wrapper_view.h"
#include "wrapper_ids.h"
#include "wrapper_log.h"
#include "wrapper_processor.h"

#include "base/source/fobject.h"
#include "public.sdk/source/common/pluginview.h"

#import <AppKit/AppKit.h>

#include <functional>

using namespace Steinberg;

// App Store を開くボタンの受け手（ボタンの target は弱参照なので、画面側が強参照で持つ）
@interface RMWVST3AppStoreOpener : NSObject
- (void)openAppStore:(id)sender;
@end

@implementation RMWVST3AppStoreOpener
- (void)openAppStore:(id)sender
{
	(void)sender;
	NSURL* url = [NSURL URLWithString:@RMW_APP_STORE_URL];
	BOOL opened = url ? [[NSWorkspace sharedWorkspace] openURL:url] : NO;
	RetroMIDIWrapper::rmwLog ("画面: App Store を開く（%s、結果=%d）", RMW_APP_STORE_URL, opened ? 1 : 0);
}
@end

// AU の画面の preferredContentSize を見張る（KVO）。通知は主スレッドへ回し、外した後は何もしない
@interface RMWVST3SizeObserver : NSObject
- (instancetype)initWithController:(NSViewController*)controller
                          callback:(std::function<void (NSSize)>)callback;
- (void)invalidate;
@end

@implementation RMWVST3SizeObserver
{
	NSViewController* _controller;
	std::function<void (NSSize)> _callback;
	BOOL _valid;
}

- (instancetype)initWithController:(NSViewController*)controller callback:(std::function<void (NSSize)>)callback
{
	if ((self = [super init]))
	{
		_controller = controller;
		_callback = callback;
		_valid = YES;
		[controller addObserver:self forKeyPath:@"preferredContentSize" options:NSKeyValueObservingOptionNew context:nil];
	}
	return self;
}

- (void)invalidate
{
	// 主スレッドから呼ぶ
	if (!_valid)
		return;
	_valid = NO;
	[_controller removeObserver:self forKeyPath:@"preferredContentSize"];
	_controller = nil;
	_callback = nullptr;
}

- (void)observeValueForKeyPath:(NSString*)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id>*)change
                       context:(void*)context
{
	(void)keyPath;
	(void)change;
	(void)context;
	NSViewController* controller = (NSViewController*)object;
	auto deliver = ^{
		if (!self->_valid || !self->_callback)
			return;
		// 写しを呼ぶ。呼んだ先（resizeView）の中からホストが removed を呼ぶと invalidate が
		// _callback を空にするので、実行中の関数そのものを壊さないようにする
		std::function<void (NSSize)> callback = self->_callback;
		callback (controller.preferredContentSize);
	};
	if ([NSThread isMainThread])
		deliver ();
	else
		dispatch_async (dispatch_get_main_queue (), deliver);
}
@end

namespace RetroMIDIWrapper {

namespace {
// AU の preferredContentSize が 0 の時の大きさ。AU 側の既定（RetroMIDIAudioUnitViewController の
// defaultSize: 幅 900〜1180、高さ 640〜1060 を画面に合わせて決める）の範囲に収まる値にした。
constexpr int kFallbackWidth = 1180;
constexpr int kFallbackHeight = 800;
// ホストが窓を縮める時の下限。AU の上段（開く・新規・書き出し・時間軸・元に戻す・やり直し・曲名）が
// 並びきる幅と、低い窓でも数値入力のタブを詰めて見せられる高さ（AU が viewDidLayout で詰める）
constexpr int kMinWidth = 720;
constexpr int kMinHeight = 420;
// AU が無い時の案内の大きさ
constexpr int kMissingWidth = 560;
constexpr int kMissingHeight = 240;

NSTextField* makeLabel (NSString* text, CGFloat size, NSColor* color)
{
	NSTextField* label = [NSTextField wrappingLabelWithString:text];
	label.alignment = NSTextAlignmentCenter;
	label.font = [NSFont systemFontOfSize:size];
	label.textColor = color;
	label.selectable = NO;
	return label;
}
} // namespace

class WrapperView : public CPluginView
{
public:
	explicit WrapperView (WrapperProcessor* p) : CPluginView (nullptr), processor (p)
	{
		if (processor)
			processor->addRef ();
		ViewRect r (0, 0, kFallbackWidth, kFallbackHeight);
		AUHost* host = processor ? processor->auHost () : nullptr;
		if (!host || !host->isInstantiated ())
		{
			missingAU = true; // 貼る前に canResize・checkSizeConstraint を聞かれても案内の大きさで答える
			r = ViewRect (0, 0, kMissingWidth, kMissingHeight);
		}
		else if (void* cached = host->cachedViewController ())
		{
			// 一度取れていれば、その大きさから始める
			NSSize s = ((__bridge NSViewController*)cached).preferredContentSize;
			if (s.width > 0 && s.height > 0)
				r = ViewRect (0, 0, (int32)s.width, (int32)s.height);
		}
		setRect (r);
	}

	~WrapperView () override
	{
		detachContent ();
		if (processor)
			processor->release ();
	}

	tresult PLUGIN_API isPlatformTypeSupported (FIDString type) override
	{
		return (type && strcmp (type, kPlatformTypeNSView) == 0) ? kResultTrue : kResultFalse;
	}

	tresult PLUGIN_API attached (void* parent, FIDString type) override
	{
		if (isPlatformTypeSupported (type) != kResultTrue || !parent)
			return kResultFalse;
		CPluginView::attached (parent, type);
		parentView = (__bridge NSView*)parent;
		generation++;

		AUHost* host = processor ? processor->auHost () : nullptr;
		if (!host || !host->isInstantiated ())
		{
			showMissingAU (host ? host->lastError ().c_str () : "AU を呼び出す部品が無い");
			return kResultOk;
		}

		if (void* cached = host->cachedViewController ())
		{
			embed ((__bridge NSViewController*)cached);
			return kResultOk;
		}

		showMessage (@"Retro MIDI Player の画面を読み込み中…");
		const uint64_t myGeneration = generation;
		// 完了は主スレッドで来る。届いた時に自分がまだ同じ親に付いている時だけ貼る
		addRef ();
		host->requestViewController ([this, myGeneration] (void* controller) {
			if (generation == myGeneration && parentView)
			{
				if (controller)
					embed ((__bridge NSViewController*)controller);
				else
					showMessage (@"Retro MIDI Player の画面を取得できませんでした");
			}
			release ();
		});
		return kResultOk;
	}

	tresult PLUGIN_API removed () override
	{
		generation++;
		detachContent ();
		parentView = nil;
		return CPluginView::removed ();
	}

	// AU の画面は親いっぱいに伸び縮みする作り（root が幅・高さとも autoresizing、中身は制約で並ぶ）
	tresult PLUGIN_API canResize () override { return missingAU ? kResultFalse : kResultTrue; }

	tresult PLUGIN_API onSize (ViewRect* newSize) override
	{
		tresult r = CPluginView::onSize (newSize);
		if (parentView)
		{
			NSRect bounds = parentView.bounds;
			if (contentView)
				contentView.frame = bounds;
			if (messageView)
				messageView.frame = bounds;
		}
		return r;
	}

	tresult PLUGIN_API checkSizeConstraint (ViewRect* r) override
	{
		if (!r)
			return kInvalidArgument;
		if (missingAU)
		{
			r->right = r->left + kMissingWidth;
			r->bottom = r->top + kMissingHeight;
			return kResultTrue;
		}
		if (r->getWidth () < kMinWidth)
			r->right = r->left + kMinWidth;
		if (r->getHeight () < kMinHeight)
			r->bottom = r->top + kMinHeight;
		return kResultTrue;
	}

private:
	void detachContent ()
	{
		if (sizeObserver)
		{
			[sizeObserver invalidate];
			sizeObserver = nil;
		}
		if (contentView)
		{
			[contentView removeFromSuperview];
			contentView = nil;
		}
		if (messageView)
		{
			[messageView removeFromSuperview];
			messageView = nil;
		}
		appStoreOpener = nil;
	}

	// 縦に並べた部品を親いっぱいの箱の中央に置く（呼ぶ前に detachContent で前の中身を外しておく。
	// ここで外すと、案内のボタンの受け手 appStoreOpener まで手放してしまう）
	void showStack (NSArray<NSView*>* views)
	{
		if (!parentView)
			return;
		NSView* box = [[NSView alloc] initWithFrame:parentView.bounds];
		box.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
		NSStackView* stack = [NSStackView stackViewWithViews:views];
		stack.orientation = NSUserInterfaceLayoutOrientationVertical;
		stack.alignment = NSLayoutAttributeCenterX;
		stack.spacing = 12;
		stack.translatesAutoresizingMaskIntoConstraints = NO;
		[box addSubview:stack];
		[NSLayoutConstraint activateConstraints:@[
			[stack.centerXAnchor constraintEqualToAnchor:box.centerXAnchor],
			[stack.centerYAnchor constraintEqualToAnchor:box.centerYAnchor],
			[stack.widthAnchor constraintLessThanOrEqualToAnchor:box.widthAnchor constant:-40],
		]];
		for (NSView* v in views)
		{
			if ([v isKindOfClass:[NSTextField class]])
				[v.widthAnchor constraintLessThanOrEqualToConstant:kMissingWidth - 40].active = YES;
		}
		[parentView addSubview:box];
		messageView = box;
	}

	void showMessage (NSString* text)
	{
		detachContent ();
		showStack (@[makeLabel (text, 15, [NSColor secondaryLabelColor])]);
	}

	void showMissingAU (const char* reason)
	{
		detachContent ();
		missingAU = true;
		NSTextField* title = makeLabel (@"Retro MIDI Player（App Store 版）が必要です", 17, [NSColor labelColor]);
		title.font = [NSFont boldSystemFontOfSize:17];
		NSTextField* body = makeLabel (
		    @"このプラグインは、App Store 版 Retro MIDI Player に入っている音源（Audio Unit）を呼び出して鳴らします。"
		    @"単体では音が出ません。Retro MIDI Player を入れてから、DAW を開き直してください。",
		    13, [NSColor secondaryLabelColor]);
		appStoreOpener = [[RMWVST3AppStoreOpener alloc] init];
		NSButton* button = [NSButton buttonWithTitle:@"App Store で開く"
		                                      target:appStoreOpener
		                                      action:@selector (openAppStore:)];
		button.bezelStyle = NSBezelStyleRounded;
		showStack (@[title, body, button]);
		rmwLog ("画面: AU が無いので案内を出した（理由: %s）", reason ? reason : "?");
		if (rect.getWidth () != kMissingWidth || rect.getHeight () != kMissingHeight)
			requestHostSize (kMissingWidth, kMissingHeight);
	}

	void embed (NSViewController* controller)
	{
		if (!parentView || !controller)
			return;
		missingAU = false;
		detachContent ();
		NSView* view = controller.view;
		view.frame = parentView.bounds;
		view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
		[parentView addSubview:view];
		contentView = view;

		// AU が望む大きさが後から変わったらホストへ伝える
		const uint64_t myGeneration = generation;
		sizeObserver = [[RMWVST3SizeObserver alloc] initWithController:controller
		                                                      callback:[this, myGeneration] (NSSize s) {
			                                                      if (generation != myGeneration || !parentView)
				                                                      return;
			                                                      rmwLog ("画面: AU の望む大きさが変わった（%.0fx%.0f）",
			                                                              s.width, s.height);
			                                                      if (s.width > 0 && s.height > 0)
				                                                      requestHostSize ((int32)s.width, (int32)s.height);
		                                                      }];

		NSSize s = controller.preferredContentSize;
		rmwLog ("画面: 貼った（AU の望む大きさ %.0fx%.0f、親 %.0fx%.0f）", s.width, s.height,
		        parentView.bounds.size.width, parentView.bounds.size.height);
		if (s.width > 0 && s.height > 0)
			requestHostSize ((int32)s.width, (int32)s.height);
	}

	// ホストへ大きさの変更を頼む。resizeView の中から onSize が呼び返されても回らないようにする
	void requestHostSize (int32 width, int32 height)
	{
		if (resizing)
			return;
		if (width == rect.getWidth () && height == rect.getHeight ())
			return;
		ViewRect r (0, 0, width, height);
		if (!missingAU)
			checkSizeConstraint (&r);
		if (plugFrame)
		{
			// resizeView の中でホストがこの画面を手放しても、戻ってきた後の後始末まで生かしておく
			addRef ();
			resizing = true;
			tresult result = plugFrame->resizeView (this, &r);
			resizing = false;
			rmwLog ("画面: resizeView(%d x %d) の結果=%d", r.getWidth (), r.getHeight (), (int)result);
			release ();
		}
		else
		{
			setRect (r);
		}
	}

	WrapperProcessor* processor = nullptr;
	NSView* parentView = nil;
	NSView* contentView = nil;
	NSView* messageView = nil;
	RMWVST3AppStoreOpener* appStoreOpener = nil;
	RMWVST3SizeObserver* sizeObserver = nil;
	uint64_t generation = 0;
	bool missingAU = false;
	bool resizing = false;
};

IPlugView* createWrapperView (WrapperProcessor* processor)
{
	return new WrapperView (processor);
}

} // namespace RetroMIDIWrapper
