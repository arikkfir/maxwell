#ifndef MAXWELL_WEBRTC_H
#define MAXWELL_WEBRTC_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// One call's echo canceller, from WebRTC's audio processing: mac/webrtc/shim.cc.
typedef struct MaxwellWebRTC MaxwellWebRTC;

/// A canceller for mono audio at sample_rate, or NULL when WebRTC refuses.
MaxwellWebRTC *maxwell_webrtc_create(int sample_rate);
void maxwell_webrtc_destroy(MaxwellWebRTC *state);
/// Gives it 10 ms of the far end as the speakers play it. Returns WebRTC's error code, 0 when none.
int maxwell_webrtc_play(MaxwellWebRTC *state, int16_t *samples);
/// Takes the echo out of 10 ms of the microphone, in place. Returns WebRTC's error code, 0 when none.
int maxwell_webrtc_capture(MaxwellWebRTC *state, int16_t *samples);

#ifdef __cplusplus
}
#endif

#endif
