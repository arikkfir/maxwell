// Maxwell's C interface to WebRTC's audio processing, which Swift calls through
// Sources/WebRTCAudio/include/maxwell_webrtc.h. It runs the echo canceller alone: the call's
// voice needs no gain control, and noise removal can come later on its own.
#include <maxwell_webrtc.h>

#include "modules/audio_processing/include/audio_processing.h"

struct MaxwellWebRTC {
    rtc::scoped_refptr<webrtc::AudioProcessing> processing;
    webrtc::StreamConfig stream;
};

extern "C" MaxwellWebRTC *maxwell_webrtc_create(int sample_rate) {
    webrtc::AudioProcessing::Config config;
    config.echo_canceller.enabled = true;
    config.echo_canceller.mobile_mode = false;
    config.high_pass_filter.enabled = true;
    auto processing = webrtc::AudioProcessingBuilder().Create();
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
