#pragma once

#include <stdint.h>

/* Drives the in-memory PJSIP replacement used by CallTests. */
void fake_reset(void);
int32_t fake_add_incoming_call(void);
void fake_set_call(int32_t call_id, int32_t state, int32_t media_status, int32_t last_status);
void fake_complete_hold(int32_t call_id);
void fake_fail_calls(int32_t fail);
int32_t fake_call_count(void);
const char *fake_destination(int32_t call_id);
int32_t fake_is_connected(int32_t call_id);
int32_t fake_is_on_hold(int32_t call_id);
int32_t fake_hears_microphone(int32_t call_id);
int32_t fake_conference_connected(int32_t first, int32_t second);
int32_t fake_uses_null_device(void);
