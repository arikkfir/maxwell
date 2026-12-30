// cancel: runs one echo canceller over a recording of the microphone, with the voice that
// played as its reference, and writes what it would have sent. Both files are raw 32-bit
// float samples at 16 kHz, mono. The reference must already lead the echo.
// Usage: cancel speex|webrtc <microphone.f32> <reference.f32> <output.f32>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include <speex/speex_echo.h>
#include <speex/speex_preprocess.h>
#include <modules/audio_processing/include/audio_processing.h>

static std::vector<float> readSamples(const char *path) {
    FILE *file = std::fopen(path, "rb");
    if (!file) { std::perror(path); std::exit(1); }
    std::vector<float> samples;
    float sample;
    while (std::fread(&sample, sizeof sample, 1, file) == 1) samples.push_back(sample);
    std::fclose(file);
    return samples;
}

static void runSpeex(const std::vector<float> &mic, const std::vector<float> &ref, std::vector<float> &out) {
    // As Maxwell runs it: 20 ms frames, a 500 ms tail, the preprocessor's echo suppression on, its noise suppression at 0 dB.
    const int frame = 320, rate = 16000;
    SpeexEchoState *echo = speex_echo_state_init(frame, rate / 2);
    int sampleRate = rate;
    speex_echo_ctl(echo, SPEEX_ECHO_SET_SAMPLING_RATE, &sampleRate);
    SpeexPreprocessState *pre = speex_preprocess_state_init(frame, rate);
    int zero = 0, off = 0;
    speex_preprocess_ctl(pre, SPEEX_PREPROCESS_SET_NOISE_SUPPRESS, &zero);
    speex_preprocess_ctl(pre, SPEEX_PREPROCESS_SET_AGC, &off);
    speex_preprocess_ctl(pre, SPEEX_PREPROCESS_SET_DEREVERB, &off);
    speex_preprocess_ctl(pre, SPEEX_PREPROCESS_SET_ECHO_STATE, echo);
    std::vector<spx_int16_t> m(frame), r(frame), o(frame);
    for (size_t start = 0; start + frame <= mic.size(); start += frame) {
        for (int i = 0; i < frame; i++) {
            m[i] = (spx_int16_t)std::max(-32768.f, std::min(32767.f, mic[start + i] * 32768));
            r[i] = (spx_int16_t)std::max(-32768.f, std::min(32767.f, ref[start + i] * 32768));
        }
        speex_echo_cancellation(echo, m.data(), r.data(), o.data());
        speex_preprocess_run(pre, o.data());
        for (int i = 0; i < frame; i++) out[start + i] = o[i] / 32768.f;
    }
}

static void runWebrtc(const std::vector<float> &mic, const std::vector<float> &ref, std::vector<float> &out) {
    // AEC3 alone, without its noise suppression or gain control, so the comparison is of the echo only.
    auto apm = webrtc::AudioProcessingBuilder().Create();
    webrtc::AudioProcessing::Config config;
    config.echo_canceller.enabled = true;
    config.echo_canceller.mobile_mode = false;
    config.high_pass_filter.enabled = true;
    apm->ApplyConfig(config);
    const int frame = 160;
    webrtc::StreamConfig stream(16000, 1);
    std::vector<float> m(frame), r(frame), o(frame);
    for (size_t start = 0; start + frame <= mic.size(); start += frame) {
        std::memcpy(r.data(), &ref[start], frame * sizeof(float));
        std::memcpy(m.data(), &mic[start], frame * sizeof(float));
        float *rp = r.data(), *mp = m.data(), *op = o.data();
        apm->ProcessReverseStream(&rp, stream, stream, &rp);
        apm->set_stream_delay_ms(0);
        apm->ProcessStream(&mp, stream, stream, &op);
        std::memcpy(&out[start], o.data(), frame * sizeof(float));
    }
}

int main(int argc, char **argv) {
    if (argc != 5) { std::fprintf(stderr, "usage: cancel speex|webrtc <mic.f32> <ref.f32> <out.f32>\n"); return 2; }
    std::vector<float> mic = readSamples(argv[2]), ref = readSamples(argv[3]);
    ref.resize(mic.size(), 0);
    std::vector<float> out(mic.size(), 0);
    if (std::string(argv[1]) == "speex") runSpeex(mic, ref, out);
    else if (std::string(argv[1]) == "webrtc") runWebrtc(mic, ref, out);
    else { std::fprintf(stderr, "unknown canceller %s\n", argv[1]); return 2; }
    FILE *file = std::fopen(argv[4], "wb");
    std::fwrite(out.data(), sizeof(float), out.size(), file);
    std::fclose(file);
    return 0;
}
