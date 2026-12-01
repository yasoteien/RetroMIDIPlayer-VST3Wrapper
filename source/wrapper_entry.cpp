// プラグインの入口（ファクトリ）。メールアドレスは空文字にしている（公開する前提のため）。
#include "wrapper_ids.h"
#include "wrapper_processor.h"

#include "public.sdk/source/main/pluginfactory.h"
#include "pluginterfaces/vst/ivstaudioprocessor.h"
#include "pluginterfaces/vst/ivstcomponent.h"

using namespace Steinberg;
using namespace Steinberg::Vst;

BEGIN_FACTORY_DEF (RMW_VENDOR_NAME, RMW_VENDOR_URL, RMW_VENDOR_EMAIL)

	// 処理と制御を1つにした楽器（SingleComponentEffect なので分配フラグは 0）
	DEF_CLASS2 (INLINE_UID_FROM_FUID (RetroMIDIWrapper::kProcessorUID),
	            PClassInfo::kManyInstances,
	            kVstAudioEffectClass,
	            RMW_PLUGIN_NAME,
	            0,
	            PlugType::kInstrumentSynth,
	            RMW_VERSION_STR,
	            kVstVersionString,
	            RetroMIDIWrapper::WrapperProcessor::createInstance)

END_FACTORY
