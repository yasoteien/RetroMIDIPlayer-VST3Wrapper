// ラッパーの画面。AU の画面（NSViewController の view）を親の NSView へ貼るだけ。
#pragma once

#include "pluginterfaces/gui/iplugview.h"

namespace RetroMIDIWrapper {

class WrapperProcessor;

// 画面を作る（中身は wrapper_view.mm。Objective-C の型はここへ出さない）
Steinberg::IPlugView* createWrapperView (WrapperProcessor* processor);

} // namespace RetroMIDIWrapper
