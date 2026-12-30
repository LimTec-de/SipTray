#include "FakePJSIP.h"
#include <CPJSIP/CPJSIP.h>
#include <string.h>

#define MAX_CALLS 32

typedef struct {
    int32_t state, media, last_status, on_hold, hold_pending, microphone;
    char destination[256];
} fake_call;

static fake_call calls[MAX_CALLS];
static int32_t call_count, capture_open, null_device, calls_fail, conference[2];

static int32_t valid(int32_t id) { return id >= 0 && id < call_count; }

static int32_t add_call(int32_t state, const char *destination) {
    fake_call *call = &calls[call_count];
    memset(call, 0, sizeof(*call));
    call->state = state;
    strncpy(call->destination, destination, sizeof(call->destination) - 1);
    return call_count++;
}

void fake_reset(void) {
    memset(calls, 0, sizeof(calls));
    call_count = capture_open = null_device = calls_fail = 0;
    conference[0] = conference[1] = SP_INVALID_ID;
}
int32_t fake_add_incoming_call(void) { return add_call(SP_CALL_STATE_INCOMING, "sip:caller@example.test"); }
void fake_set_call(int32_t id, int32_t state, int32_t media, int32_t last_status) {
    calls[id].state = state;
    calls[id].media = media;
    calls[id].last_status = last_status;
}
void fake_complete_hold(int32_t id) {
    calls[id].hold_pending = 0;
    calls[id].media = SP_MEDIA_STATUS_LOCAL_HOLD;
}
void fake_fail_calls(int32_t fail) { calls_fail = fail; }
int32_t fake_call_count(void) { return call_count; }
const char *fake_destination(int32_t id) { return calls[id].destination; }
int32_t fake_is_connected(int32_t id) { return calls[id].state != SP_CALL_STATE_DISCONNECTED; }
int32_t fake_is_on_hold(int32_t id) { return calls[id].on_hold; }
int32_t fake_hears_microphone(int32_t id) { return capture_open && !null_device && calls[id].microphone; }
int32_t fake_conference_connected(int32_t a, int32_t b) {
    return (conference[0] == a && conference[1] == b) || (conference[0] == b && conference[1] == a);
}
int32_t fake_uses_null_device(void) { return null_device; }

int32_t sp_pjsip_make_call(int32_t account_id, const char *destination, int32_t *call_id) {
    if (calls_fail) return 1;
    *call_id = add_call(SP_CALL_STATE_CONNECTING, destination);
    return 0;
}
int32_t sp_pjsip_answer(int32_t id, uint32_t code) {
    calls[id].state = SP_CALL_STATE_CONFIRMED;
    calls[id].media = SP_MEDIA_STATUS_ACTIVE;
    return 0;
}
/* As in pjsua: a call cancelled before it was answered ends with 487, and hanging up resets its media. */
int32_t sp_pjsip_hangup(int32_t id, uint32_t code) {
    if (!valid(id) || !fake_is_connected(id)) return 1;
    calls[id].last_status = calls[id].state == SP_CALL_STATE_CONFIRMED ? 200 : 487;
    calls[id].state = SP_CALL_STATE_DISCONNECTED;
    calls[id].media = SP_MEDIA_STATUS_NONE;
    return 0;
}
int32_t sp_pjsip_hold(int32_t id) {
    if (calls[id].state != SP_CALL_STATE_CONFIRMED) return 1;
    calls[id].on_hold = calls[id].hold_pending = 1;
    return 0;
}
/* As in pjsua: refused while the previous re-INVITE is still pending. */
int32_t sp_pjsip_unhold(int32_t id) {
    if (calls[id].hold_pending) return 1;
    calls[id].on_hold = 0;
    calls[id].media = SP_MEDIA_STATUS_ACTIVE;
    return 0;
}
int32_t sp_pjsip_attach_audio(int32_t id) { calls[id].microphone = 1; return 0; }
int32_t sp_pjsip_detach_audio(int32_t id) { calls[id].microphone = 0; return 0; }
int32_t sp_pjsip_conference_connect(int32_t a, int32_t b) { conference[0] = a; conference[1] = b; return 0; }
int32_t sp_pjsip_set_extra_capture_device(int32_t id) { capture_open = 1; return 0; }
int32_t sp_pjsip_clear_extra_capture_device(void) { capture_open = 0; return 0; }
int32_t sp_pjsip_set_null_sound_device(void) { null_device = 1; return 0; }
int32_t sp_pjsip_set_sound_devices_with_mode(int32_t c, int32_t p, uint32_t mode) { null_device = 0; return 0; }
int32_t sp_pjsip_set_sound_devices(int32_t c, int32_t p) { null_device = 0; return 0; }
int32_t sp_pjsip_get_call_info(int32_t id, sp_call_info *info) {
    if (!valid(id)) return 1;
    memset(info, 0, sizeof(*info));
    info->state = calls[id].state;
    info->media_status = calls[id].media;
    info->last_status = calls[id].last_status;
    strncpy(info->remote_info, calls[id].destination, sizeof(info->remote_info) - 1);
    return 0;
}
int32_t sp_pjsip_get_account_info(int32_t id, sp_account_info *info) {
    memset(info, 0, sizeof(*info));
    info->status = 200;
    return 0;
}

/* Not relevant to call handling. */
void sipphone_pj_register_thread_if_needed(const char *name) {}
int32_t sp_pjsip_create(const sp_callbacks *callbacks) { return 0; }
int32_t sp_pjsip_start(void) { return 0; }
void sp_pjsip_destroy(void) {}
int32_t sp_pjsip_create_transport(int32_t type, uint16_t port, int32_t *id) { *id = type; return 0; }
int32_t sp_pjsip_add_account(const char *i, const char *r, const char *u, const char *p, int32_t t, int32_t *id) { *id = 0; return 0; }
int32_t sp_pjsip_delete_account(int32_t id) { return 0; }
int32_t sp_pjsip_set_registration(int32_t id, int32_t renew) { return 0; }
int32_t sp_pjsip_handle_ip_change(void) { return 0; }
int32_t sp_pjsip_transfer_replaces(int32_t a, int32_t b) { return 0; }
int32_t sp_pjsip_set_microphone_muted(int32_t muted) { return 0; }
int32_t sp_pjsip_set_microphone_volume(float volume) { return 0; }
int32_t sp_pjsip_set_speaker_volume(int32_t id, float volume) { return 0; }
int32_t sp_pjsip_start_call_remote_recording(int32_t id, const char *path, int32_t *recorder) { return 1; }
int32_t sp_pjsip_start_call_local_recording(int32_t id, const char *path, int32_t *recorder) { return 1; }
int32_t sp_pjsip_stop_call_recording(int32_t id, int32_t recorder) { return 0; }
int32_t sp_pjsip_refresh_call_recording(int32_t id, int32_t local, int32_t remote) { return 0; }
int32_t sp_pjsip_pause_call_recording(int32_t local, int32_t remote) { return 0; }
int32_t sp_pjsip_refresh_audio_devices(void) { return 0; }
int32_t sp_pjsip_get_sound_devices(int32_t *capture, int32_t *playback) { return 0; }
int32_t sp_pjsip_get_capture_signal_levels(uint32_t *tx, uint32_t *rx) { return 0; }
int32_t sp_pjsip_get_call_signal_levels(int32_t id, uint32_t *tx, uint32_t *rx) { return 0; }
int32_t sp_pjsip_play_wav_file(const char *path, int32_t *player) { *player = 0; return 0; }
int32_t sp_pjsip_destroy_player(int32_t player) { return 0; }
uint32_t sp_pjsip_enum_audio_devices(sp_audio_device_info *info, uint32_t capacity) { return 0; }
int32_t sp_pjsip_status_text(int32_t status, char *buffer, uint32_t capacity) { strncpy(buffer, "failed", capacity); return 0; }
int32_t sp_pjsip_add_buddy(const char *uri, int32_t account, int32_t *id) { return 1; }
int32_t sp_pjsip_delete_buddy(int32_t id) { return 0; }
int32_t sp_pjsip_get_buddy_info(int32_t id, sp_buddy_info *info) { return 1; }
