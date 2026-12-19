#ifndef AWEN_LIVEKIT_H
#define AWEN_LIVEKIT_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum AwenLkEventKind {
    AWEN_LK_CONNECTED           = 1,
    AWEN_LK_RECONNECTING        = 2,
    AWEN_LK_DISCONNECTED        = 3,
    AWEN_LK_PARTICIPANT_JOINED  = 4,
    AWEN_LK_PARTICIPANT_LEFT    = 5,
    AWEN_LK_SPEAKING_CHANGED    = 6,
    AWEN_LK_TRACK_STATE_CHANGED = 7,
    AWEN_LK_ERROR               = 8,
} AwenLkEventKind;

typedef struct AwenLkEvent {
    int32_t     kind;
    const char* identity;
    const char* name;
    const char* detail;
    bool        flag_a; /* mic_on or is_speaking */
    bool        flag_b; /* cam_on */
    bool        flag_c; /* screen_on */
} AwenLkEvent;

typedef void (*AwenLkEventFn)(void* userdata, const AwenLkEvent* ev);

const char* awen_lk_version(void);

void* awen_lk_connect(
    const char*   url,
    const char*   token,
    AwenLkEventFn on_event,
    void*         userdata
);

void awen_lk_disconnect(void* session);

bool awen_lk_set_mic_enabled(void* session, bool enabled);
bool awen_lk_push_mic_pcm(
    void*          session,
    const int16_t* samples,
    uint32_t       sample_rate,
    uint32_t       channels,
    uint32_t       frames
);

bool awen_lk_set_camera_enabled(void* session, bool enabled);
bool awen_lk_push_video_rgba(
    void*          session,
    const uint8_t* rgba,
    uint32_t       width,
    uint32_t       height
);

bool awen_lk_set_screen_enabled(void* session, bool enabled);
bool awen_lk_push_screen_rgba(
    void*          session,
    const uint8_t* rgba,
    uint32_t       width,
    uint32_t       height
);

/* Drains up to max_frames of mixed 48 kHz mono S16LE remote speaker PCM. */
uint32_t awen_lk_poll_audio_pcm(void* session, int16_t* out_samples, uint32_t max_frames);

/* Copies the latest decoded RGBA32 video/screen frame for a participant. */
bool awen_lk_copy_video_frame(
    void*       session,
    const char* identity,
    bool        is_screen,
    uint8_t*    out_rgba,
    uint32_t    max_bytes,
    uint32_t*   out_w,
    uint32_t*   out_h
);

#ifdef __cplusplus
}
#endif

#endif /* AWEN_LIVEKIT_H */
