// Maxwell's C interface to WebRTC's audio processing, which Swift calls through
// Sources/WebRTCAudio/include/maxwell_webrtc.h. It runs the echo canceller alone: the call's
// voice needs no gain control, and noise removal can come later on its own.
#include <maxwell_webrtc.h>

#include <memory>
#include <optional>

#include "modules/audio_processing/aec3/echo_canceller3.h"
#include "modules/audio_processing/include/audio_processing.h"

namespace {

// As WebRTC ships it, the canceller silenced a third of the owner's voice or more while both people
// talked, since speakers next to a webcam give an echo as loud as the owner (KFIRS-1102). These
// settings let it tell the owner's voice from the echo sooner, and leave more of it while both talk.
webrtc::EchoCanceller3Config doubleTalkConfig() {
    webrtc::EchoCanceller3Config config;
    // The most that it trusts itself to have subtracted, below and above 2 kHz, as a power ratio.
    config.erle.max_l = 8.f;
    config.erle.max_h = 4.f;
    auto &suppressor = config.suppressor;
    // It takes the owner to be talking when the echo is under this part of the sound, for this many blocks of 4 ms.
    suppressor.dominant_nearend_detection.enr_threshold = 0.5f;
    suppressor.dominant_nearend_detection.trigger_threshold = 4;
    // While the owner talks: the echo's part of a band up to which it passes whole, and from which it is silenced.
    suppressor.nearend_tuning.mask_lf.enr_transparent = 3.f;
    suppressor.nearend_tuning.mask_lf.enr_suppress = 3.03f;
    suppressor.nearend_tuning.mask_hf.enr_transparent = 1.f;
    suppressor.nearend_tuning.mask_hf.enr_suppress = 3.f;
    return config;
}

class DoubleTalkCancellerFactory : public webrtc::EchoControlFactory {
public:
    std::unique_ptr<webrtc::EchoControl> Create(int sample_rate, int render_channel_count, int capture_channel_count) override {
        return std::make_unique<webrtc::EchoCanceller3>(doubleTalkConfig(), std::nullopt, sample_rate, render_channel_count, capture_channel_count);
    }
};

}  // namespace

struct MaxwellWebRTC {
    rtc::scoped_refptr<webrtc::AudioProcessing> processing;
    webrtc::StreamConfig stream;
};

extern "C" MaxwellWebRTC *maxwell_webrtc_create(int sample_rate) {
    webrtc::AudioProcessing::Config config;
    config.echo_canceller.enabled = true;
    config.echo_canceller.mobile_mode = false;
    config.high_pass_filter.enabled = true;
    auto processing = webrtc::AudioProcessingBuilder().SetEchoControlFactory(std::make_unique<DoubleTalkCancellerFactory>()).Create();
    if (!processing) return nullptr;
    processing->ApplyConfig(config);
    return new MaxwellWebRTC{processing, webrtc::StreamConfig(sample_rate, 1)};
}

extern "C" void maxwell_webrtc_destroy(MaxwellWebRTC *state) { delete state; }

extern "C" int maxwell_webrtc_play(MaxwellWebRTC *state, int16_t *samples) {
    return state->processing->ProcessReverseStream(samples, state->stream, state->stream, samples);
}

extern "C" int maxwell_webrtc_capture(MaxwellWebRTC *state, int16_t *samples) {
    // The canceller finds the echo's delay itself: Maxwell knows only where its own queue ends.
    state->processing->set_stream_delay_ms(0);
    return state->processing->ProcessStream(samples, state->stream, state->stream, samples);
}
