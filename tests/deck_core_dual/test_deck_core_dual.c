#include "deck_core.h"
#include "memory_cue_store.h"
#include "control_link.h"
#include "hot_cue_store.h"
#include "audio_engine.h"
#include "rekordbox_anlz.h"
#include <assert.h>
#include <stdio.h>

static int s_load_calls[DECK_CORE_DECK_COUNT];
static int s_browse_delta;
static int s_show_library_calls;
static int s_toggle_library_view_calls;
static bool s_ui_library_active;
static bool s_ui_overview_active;
static int s_overview_zoom_delta;
int audio_engine_stub_channel_volume[DECK_CORE_DECK_COUNT];
int audio_engine_stub_pregain[DECK_CORE_DECK_COUNT];
int audio_engine_stub_master_volume;
int audio_engine_stub_headphone_mix;
int audio_engine_stub_headphone_level;
int audio_engine_stub_master_cue_toggle_count;
bool audio_engine_stub_master_cue_enabled;
int audio_engine_stub_crossfader;
int audio_engine_stub_pfl_toggle_count[DECK_CORE_DECK_COUNT];
bool audio_engine_stub_pfl_enabled[DECK_CORE_DECK_COUNT];
int audio_engine_stub_eq_raw[DECK_CORE_DECK_COUNT][AUDIO_EQ_BAND_COUNT];
int audio_engine_stub_eq_set_count[DECK_CORE_DECK_COUNT][AUDIO_EQ_BAND_COUNT];
int audio_engine_stub_filter_raw[DECK_CORE_DECK_COUNT];
int audio_engine_stub_filter_set_count[DECK_CORE_DECK_COUNT];
int audio_engine_stub_beat_fx_filter_target;
int audio_engine_stub_beat_fx_filter_depth;
bool audio_engine_stub_beat_fx_filter_enabled;
int audio_engine_stub_beat_fx_filter_set_count;
int audio_engine_stub_beat_fx_echo_target;
int audio_engine_stub_beat_fx_echo_depth;
uint32_t audio_engine_stub_beat_fx_echo_delay_ms;
bool audio_engine_stub_beat_fx_echo_enabled;
int audio_engine_stub_beat_fx_echo_set_count;
int audio_engine_stub_beat_fx_delay_target;
int audio_engine_stub_beat_fx_delay_depth;
uint32_t audio_engine_stub_beat_fx_delay_delay_ms;
bool audio_engine_stub_beat_fx_delay_enabled;
int audio_engine_stub_beat_fx_delay_set_count;
int audio_engine_stub_beat_fx_flanger_target;
int audio_engine_stub_beat_fx_flanger_depth;
uint32_t audio_engine_stub_beat_fx_flanger_period_ms;
bool audio_engine_stub_beat_fx_flanger_enabled;
int audio_engine_stub_beat_fx_flanger_set_count;
int audio_engine_stub_pad_fx_deck;
int audio_engine_stub_pad_fx_mode;
int audio_engine_stub_pad_fx_pad;
bool audio_engine_stub_pad_fx_active;
int audio_engine_stub_pad_fx_set_count;
bool audio_engine_stub_smart_cfx_enabled;
bool audio_engine_stub_smart_fader_enabled;
esp_err_t audio_engine_stub_deck_play_result[DECK_CORE_DECK_COUNT];
bool audio_engine_stub_deck_playing[DECK_CORE_DECK_COUNT];
bool audio_engine_stub_deck_loaded[DECK_CORE_DECK_COUNT];
uint32_t audio_engine_stub_deck_position_ms[DECK_CORE_DECK_COUNT];
int audio_engine_stub_deck_seek_count[DECK_CORE_DECK_COUNT];
bool audio_engine_stub_loop_active[DECK_CORE_DECK_COUNT];
uint32_t audio_engine_stub_loop_start_ms[DECK_CORE_DECK_COUNT];
uint32_t audio_engine_stub_loop_end_ms[DECK_CORE_DECK_COUNT];
int audio_engine_stub_loop_set_count[DECK_CORE_DECK_COUNT];
int audio_engine_stub_loop_clear_count[DECK_CORE_DECK_COUNT];
float audio_engine_stub_pitch_percent[DECK_CORE_DECK_COUNT];
int audio_engine_stub_pitch_percent_set_count[DECK_CORE_DECK_COUNT];
int audio_engine_stub_jog_nudge_count[DECK_CORE_DECK_COUNT];
int audio_engine_stub_jog_nudge_last_delta[DECK_CORE_DECK_COUNT];
int audio_engine_stub_hold_set_count[DECK_CORE_DECK_COUNT];
bool audio_engine_stub_hold[DECK_CORE_DECK_COUNT];
int audio_engine_stub_scratch_begin_count[DECK_CORE_DECK_COUNT];
int audio_engine_stub_scratch_move_count[DECK_CORE_DECK_COUNT];
int audio_engine_stub_scratch_move_last_delta[DECK_CORE_DECK_COUNT];
int audio_engine_stub_scratch_end_count[DECK_CORE_DECK_COUNT];
bool audio_engine_stub_scratch_available[DECK_CORE_DECK_COUNT];
int audio_engine_stub_censor_begin_count[DECK_CORE_DECK_COUNT];
int audio_engine_stub_censor_end_count[DECK_CORE_DECK_COUNT];
bool audio_engine_stub_censor_available[DECK_CORE_DECK_COUNT];
extern int control_link_stub_led_count;
extern led_id_t control_link_stub_led[128];
extern uint8_t control_link_stub_state[128];
extern uint8_t control_link_stub_deck[128];
void control_link_stub_reset_leds(void);
int control_link_stub_last_led_state(led_id_t led, uint8_t deck);

static anlz_metadata_t beat_jump_meta(void);

static media_persistent_id_t persistent_id_for_key(uint32_t track_key)
{
    media_persistent_id_t id = {.valid = true};
    for (unsigned i = 0; i < sizeof(id.bytes); ++i) {
        id.bytes[i] = (uint8_t)((track_key >> ((i & 3u) * 8u)) ^ i);
    }
    return id;
}

static void publish_loaded_track_with_id(uint8_t deck,
                                         uint32_t track_key,
                                         const media_persistent_id_t *id,
                                         uint16_t bpm,
                                         const anlz_metadata_t *anlz)
{
    assert(deck_core_publish_loaded_track(deck,
                                          1u,
                                          track_key,
                                          id,
                                          bpm,
                                          300000u,
                                          anlz) == ESP_OK);
}

static void publish_loaded_track(uint8_t deck,
                                 uint32_t track_key,
                                 uint16_t bpm,
                                 const anlz_metadata_t *anlz)
{
    media_persistent_id_t id = persistent_id_for_key(track_key);
    publish_loaded_track_with_id(deck, track_key, &id, bpm, anlz);
}

static void publish_loaded_bpm(uint8_t deck, uint16_t bpm)
{
    publish_loaded_track(deck, 0xD0000000u + deck, bpm, NULL);
}

static void assert_last_led_flash(led_id_t led, uint8_t deck)
{
    int match_count = 0;
    uint8_t prev = 0;
    uint8_t last = 0;
    for (int i = 0; i < control_link_stub_led_count; i++) {
        if (control_link_stub_led[i] == led && control_link_stub_deck[i] == deck) {
            prev = last;
            last = control_link_stub_state[i];
            match_count++;
        }
    }
    if (match_count < 2) {
        fprintf(stderr, "missing LED flash led=%d deck=%u matches=%d total=%d\n",
                (int)led, (unsigned)deck, match_count, control_link_stub_led_count);
    }
    assert(match_count >= 2);
    assert(prev == 1);
    assert(last == 0);
}

static led_id_t test_beat_jump_pad_led(uint8_t pad)
{
    assert(pad < 8);
    return (led_id_t)(LED_BEAT_JUMP_PAD_1 + pad);
}

static led_id_t test_beat_jump_shift_helper_led(uint8_t pad)
{
    assert(pad == 6 || pad == 7);
    return pad == 6 ? LED_BEAT_JUMP_SHIFT_HELPER_7 : LED_BEAT_JUMP_SHIFT_HELPER_8;
}

esp_err_t ui_library_load_selected_for_deck(uint8_t deck)
{
    assert(deck < DECK_CORE_DECK_COUNT);
    s_load_calls[deck]++;
    return ESP_OK;
}

esp_err_t ui_library_select_delta(int delta)
{
    s_browse_delta += delta;
    return ESP_OK;
}

bool ui_is_library_active(void)
{
    return s_ui_library_active;
}

bool ui_is_overview_active(void)
{
    return s_ui_overview_active;
}

esp_err_t ui_overview_zoom_delta(int delta)
{
    s_overview_zoom_delta += delta;
    return ESP_OK;
}

esp_err_t ui_show_library(void)
{
    s_show_library_calls++;
    s_ui_library_active = true;
    return ESP_OK;
}

esp_err_t ui_toggle_library_view(void)
{
    s_toggle_library_view_calls++;
    return ESP_OK;
}

static ctrl_event_t deck_button(uint8_t id)
{
    return (ctrl_event_t) {
        .type = CTRL_EV_BUTTON,
        .id = id,
        .value = 1,
    };
}

static ctrl_event_t deck_ext_action(uint8_t deck, uint8_t action, bool pressed)
{
    return (ctrl_event_t) {
        .type = CTRL_EV_BUTTON,
        .id = deck == CTRL_DECK_1 ? CTRL_ID_DECK1_EXT_ACTION : CTRL_ID_DECK2_EXT_ACTION,
        .value = CTRL_DECK_EXT_VALUE(action, pressed),
    };
}

static ctrl_event_t browser_button(uint8_t id)
{
    return (ctrl_event_t) {
        .type = CTRL_EV_BUTTON,
        .id = id,
        .value = 1,
    };
}

static ctrl_event_t browse_delta(int16_t delta)
{
    return (ctrl_event_t) {
        .type = CTRL_EV_BROWSE,
        .id = CTRL_ID_BROWSE_DELTA,
        .value = delta,
    };
}

static ctrl_event_t browse_shift_delta(int16_t delta)
{
    return (ctrl_event_t) {
        .type = CTRL_EV_BROWSE,
        .id = CTRL_ID_BROWSE_SHIFT_DELTA,
        .value = delta,
    };
}

static ctrl_event_t deck_pitch(uint8_t id, int16_t value)
{
    return (ctrl_event_t) {
        .type = CTRL_EV_PITCH,
        .id = id,
        .value = value,
    };
}

static ctrl_event_t deck_encoder(uint8_t id, int16_t value)
{
    return (ctrl_event_t) {
        .type = CTRL_EV_JOG,
        .id = id,
        .value = value,
    };
}

static ctrl_event_t mixer_value(uint8_t id, int16_t value)
{
    return (ctrl_event_t) {
        .type = CTRL_EV_PITCH,
        .id = id,
        .value = value,
    };
}

static ctrl_event_t mixer_button(uint8_t id, int16_t value)
{
    return (ctrl_event_t) {
        .type = CTRL_EV_BUTTON,
        .id = id,
        .value = value,
    };
}

static ctrl_event_t flx4_connection_state(int16_t value)
{
    return (ctrl_event_t) {
        .type = CTRL_EV_STATE,
        .id = CTRL_ID_FLX4_CONNECTION,
        .value = value,
    };
}

static ctrl_event_t beat_fx_button(uint8_t id, int16_t value)
{
    return (ctrl_event_t) {
        .type = CTRL_EV_BUTTON,
        .id = id,
        .value = value,
    };
}

static ctrl_event_t beat_fx_depth(int16_t value)
{
    return (ctrl_event_t) {
        .type = CTRL_EV_PITCH,
        .id = CTRL_ID_BEAT_FX_DEPTH,
        .value = value,
    };
}

static void reset_audio_engine_stub(void)
{
    audio_engine_stub_pfl_enabled[0] = false;
    audio_engine_stub_pfl_enabled[1] = false;
    for (uint8_t deck = 0; deck < DECK_CORE_DECK_COUNT; deck++) {
        audio_engine_stub_deck_play_result[deck] = ESP_OK;
        audio_engine_stub_deck_playing[deck] = false;
        audio_engine_stub_deck_loaded[deck] = false;
        audio_engine_stub_deck_position_ms[deck] = 0;
        audio_engine_stub_duration_ms[deck] = 0;
        audio_engine_stub_session_generation[deck] = 0;
        audio_engine_stub_deck_seek_count[deck] = 0;
        audio_engine_stub_loop_active[deck] = false;
        audio_engine_stub_loop_start_ms[deck] = 0;
        audio_engine_stub_loop_end_ms[deck] = 0;
        audio_engine_stub_loop_set_count[deck] = 0;
        audio_engine_stub_loop_clear_count[deck] = 0;
        audio_engine_stub_pitch_percent[deck] = 0.0f;
        audio_engine_stub_pitch_percent_set_count[deck] = 0;
        audio_engine_stub_jog_nudge_count[deck] = 0;
        audio_engine_stub_jog_nudge_last_delta[deck] = 0;
        audio_engine_stub_hold_set_count[deck] = 0;
        audio_engine_stub_hold[deck] = false;
        audio_engine_stub_scratch_begin_count[deck] = 0;
        audio_engine_stub_scratch_move_count[deck] = 0;
        audio_engine_stub_scratch_move_last_delta[deck] = 0;
        audio_engine_stub_scratch_end_count[deck] = 0;
        audio_engine_stub_scratch_available[deck] = true;
        audio_engine_stub_censor_begin_count[deck] = 0;
        audio_engine_stub_censor_end_count[deck] = 0;
        audio_engine_stub_censor_available[deck] = true;
        audio_engine_stub_pregain[deck] = -1;
        audio_engine_stub_filter_raw[deck] = -1;
        audio_engine_stub_filter_set_count[deck] = 0;
    }
    audio_engine_stub_master_volume = -1;
    audio_engine_stub_headphone_mix = -1;
    audio_engine_stub_headphone_level = -1;
    audio_engine_stub_master_cue_toggle_count = 0;
    audio_engine_stub_master_cue_enabled = true;
    audio_engine_stub_beat_fx_filter_target = -1;
    audio_engine_stub_beat_fx_filter_depth = -1;
    audio_engine_stub_beat_fx_filter_enabled = false;
    audio_engine_stub_beat_fx_filter_set_count = 0;
    audio_engine_stub_beat_fx_echo_target = -1;
    audio_engine_stub_beat_fx_echo_depth = -1;
    audio_engine_stub_beat_fx_echo_delay_ms = 0;
    audio_engine_stub_beat_fx_echo_enabled = false;
    audio_engine_stub_beat_fx_echo_set_count = 0;
    audio_engine_stub_beat_fx_delay_target = -1;
    audio_engine_stub_beat_fx_delay_depth = -1;
    audio_engine_stub_beat_fx_delay_delay_ms = 0;
    audio_engine_stub_beat_fx_delay_enabled = false;
    audio_engine_stub_beat_fx_delay_set_count = 0;
    audio_engine_stub_beat_fx_flanger_target = -1;
    audio_engine_stub_beat_fx_flanger_depth = -1;
    audio_engine_stub_beat_fx_flanger_period_ms = 0;
    audio_engine_stub_beat_fx_flanger_enabled = false;
    audio_engine_stub_beat_fx_flanger_set_count = 0;
    audio_engine_stub_pad_fx_deck = -1;
    audio_engine_stub_pad_fx_mode = -1;
    audio_engine_stub_pad_fx_pad = -1;
    audio_engine_stub_pad_fx_active = false;
    audio_engine_stub_pad_fx_set_count = 0;
    audio_engine_stub_smart_cfx_enabled = false;
    audio_engine_stub_smart_fader_enabled = false;
}

static void clear_test_hot_cues(void)
{
    media_persistent_id_t id1 = persistent_id_for_key(1001u);
    media_persistent_id_t id2 = persistent_id_for_key(2002u);
    media_persistent_id_t id3 = persistent_id_for_key(3003u);
    (void)hot_cue_store_clear(&id1);
    (void)hot_cue_store_clear(&id2);
    (void)hot_cue_store_clear(&id3);
}

static void test_decks_track_transport_independently(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t deck1_play = deck_button(CTRL_ID_DECK1_PLAY);
    ctrl_event_t deck2_play = deck_button(CTRL_ID_DECK2_PLAY);
    ctrl_event_t deck2_cue = deck_button(CTRL_ID_DECK2_CUE);

    deck_core_test_apply_event(&deck1_play);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).playing);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_2).playing);

    deck_core_test_apply_event(&deck2_play);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).playing);
    assert(deck_core_test_get_deck_state(CTRL_DECK_2).playing);

    deck_core_test_apply_event(&deck2_cue);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).playing);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_2).playing);
}

static void test_cdj_cue_hold_release_and_play_commit(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    publish_loaded_track(CTRL_DECK_1, 1001u, 120u, NULL);
    ctrl_event_t cue = deck_button(CTRL_ID_DECK1_CUE);
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 1234u;
    deck_core_test_apply_event(&cue);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).cue_point_ms == 1234u);
    assert(!audio_engine_stub_deck_playing[CTRL_DECK_1]);
    cue.value = 0;
    deck_core_test_apply_event(&cue);
    cue.value = 1;
    deck_core_test_apply_event(&cue);
    assert(audio_engine_stub_deck_playing[CTRL_DECK_1]);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).cue_preview);
    int seek_count = audio_engine_stub_deck_seek_count[CTRL_DECK_1];
    deck_core_test_apply_event(&cue); /* repeated note cannot toggle preview */
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == seek_count);
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 2200u;
    cue.value = 0;
    deck_core_test_apply_event(&cue);
    assert(!audio_engine_stub_deck_playing[CTRL_DECK_1]);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_1] == 1234u);
    cue.value = 1;
    deck_core_test_apply_event(&cue);
    ctrl_event_t play = deck_button(CTRL_ID_DECK1_PLAY);
    deck_core_test_apply_event(&play);
    cue.value = 0;
    deck_core_test_apply_event(&cue);
    assert(audio_engine_stub_deck_playing[CTRL_DECK_1]);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_1).cue_preview);
    cue.value = 1;
    deck_core_test_apply_event(&cue);
    assert(!audio_engine_stub_deck_playing[CTRL_DECK_1]);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_1] == 1234u);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_2] == 0);
    cue.value = 0;
    deck_core_test_apply_event(&cue);
    cue.value = 1;
    deck_core_test_apply_event(&cue);
    assert(audio_engine_stub_deck_playing[CTRL_DECK_1]);
    ctrl_event_t disconnected = flx4_connection_state(CTRL_FLX4_DISCONNECTED);
    deck_core_test_apply_event(&disconnected);
    assert(!audio_engine_stub_deck_playing[CTRL_DECK_1]);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_1).cue_preview);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_1).cue_held);
}

static void test_deck2_snapshot_follows_audio_engine_position(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t deck2_play = deck_button(CTRL_ID_DECK2_PLAY);
    deck_core_test_apply_event(&deck2_play);
    audio_engine_stub_deck_position_ms[CTRL_DECK_2] = 4321;

    deck_state_t deck2 = deck_core_test_get_deck_state(CTRL_DECK_2);

    assert(deck2.playing);
    assert(deck2.position_ms == 4321);
}

static void test_failed_deck_play_does_not_mark_deck_playing(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    audio_engine_stub_deck_play_result[CTRL_DECK_2] = ESP_ERR_NOT_SUPPORTED;

    ctrl_event_t deck2_play = deck_button(CTRL_ID_DECK2_PLAY);

    deck_core_test_apply_event(&deck2_play);

    assert(!deck_core_test_get_deck_state(CTRL_DECK_2).playing);
}

static void test_decks_track_pitch_independently(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t deck1_pitch = deck_pitch(CTRL_ID_DECK1_TEMPO, 7000);
    ctrl_event_t deck2_pitch = deck_pitch(CTRL_ID_DECK2_TEMPO, 9600);

    deck_core_test_apply_event(&deck1_pitch);
    deck_core_test_apply_event(&deck2_pitch);

    assert(deck_core_test_get_deck_state(CTRL_DECK_1).pitch == 7000);
    assert(deck_core_test_get_deck_state(CTRL_DECK_2).pitch == 9600);
}

static void test_tempo_range_defaults_to_ten_percent(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    deck_state_t deck1 = deck_core_test_get_deck_state(CTRL_DECK_1);
    deck_state_t deck2 = deck_core_test_get_deck_state(CTRL_DECK_2);

    assert(deck1.tempo_range_percent == 10);
    assert(deck2.tempo_range_percent == 10);
    assert(deck1.pitch_centipercent == 0);
    assert(deck2.pitch_centipercent == 0);
}

static void test_tempo_range_button_cycles_requested_deck_only(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t deck1_range = deck_button(CTRL_ID_DECK1_TEMPO_RANGE);
    ctrl_event_t deck2_range = deck_button(CTRL_ID_DECK2_TEMPO_RANGE);

    deck_core_test_apply_event(&deck1_range);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).tempo_range_percent == 16);
    assert(deck_core_test_get_deck_state(CTRL_DECK_2).tempo_range_percent == 10);

    deck_core_test_apply_event(&deck1_range);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).tempo_range_percent == 6);

    deck_core_test_apply_event(&deck1_range);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).tempo_range_percent == 10);

    deck_core_test_apply_event(&deck2_range);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).tempo_range_percent == 10);
    assert(deck_core_test_get_deck_state(CTRL_DECK_2).tempo_range_percent == 16);
}

static void test_tempo_range_release_does_not_cycle(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t release = deck_button(CTRL_ID_DECK1_TEMPO_RANGE);
    release.value = 0;
    deck_core_test_apply_event(&release);

    assert(deck_core_test_get_deck_state(CTRL_DECK_1).tempo_range_percent == 10);
    assert(audio_engine_stub_pitch_percent_set_count[CTRL_DECK_1] == 0);
}

static void test_pitch_mapping_uses_selected_tempo_range(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t deck1_min = deck_pitch(CTRL_ID_DECK1_TEMPO, 0);
    ctrl_event_t deck2_max = deck_pitch(CTRL_ID_DECK2_TEMPO, 16383);

    deck_core_test_apply_event(&deck1_min);
    deck_core_test_apply_event(&deck2_max);

    assert(deck_core_test_get_deck_state(CTRL_DECK_1).pitch_centipercent == 1000);
    assert(deck_core_test_get_deck_state(CTRL_DECK_2).pitch_centipercent == -999);
    assert(audio_engine_stub_pitch_percent[CTRL_DECK_1] > 9.99f);
    assert(audio_engine_stub_pitch_percent[CTRL_DECK_1] < 10.01f);
    assert(audio_engine_stub_pitch_percent[CTRL_DECK_2] < -9.98f);
    assert(audio_engine_stub_pitch_percent[CTRL_DECK_2] > -10.01f);

    ctrl_event_t range = deck_button(CTRL_ID_DECK1_TEMPO_RANGE);
    deck_core_test_apply_event(&range);

    assert(deck_core_test_get_deck_state(CTRL_DECK_1).tempo_range_percent == 16);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).pitch_centipercent == 1600);
    assert(audio_engine_stub_pitch_percent[CTRL_DECK_1] > 15.99f);
    assert(audio_engine_stub_pitch_percent[CTRL_DECK_1] < 16.01f);
}

static void test_tempo_range_change_reapplies_current_pitch(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t pitch = deck_pitch(CTRL_ID_DECK1_TEMPO, 4096);
    ctrl_event_t range = deck_button(CTRL_ID_DECK1_TEMPO_RANGE);

    deck_core_test_apply_event(&pitch);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).pitch_centipercent == 500);
    assert(audio_engine_stub_pitch_percent_set_count[CTRL_DECK_1] == 1);

    deck_core_test_apply_event(&range);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).tempo_range_percent == 16);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).pitch_centipercent == 800);
    assert(audio_engine_stub_pitch_percent_set_count[CTRL_DECK_1] == 2);
    assert(audio_engine_stub_pitch_percent[CTRL_DECK_1] > 7.99f);
    assert(audio_engine_stub_pitch_percent[CTRL_DECK_1] < 8.01f);
}

static void test_browser_namespace_routes_load_to_requested_deck(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    s_load_calls[CTRL_DECK_1] = 0;
    s_load_calls[CTRL_DECK_2] = 0;

    ctrl_event_t load_deck1 = browser_button(CTRL_ID_LOAD_DECK1);
    ctrl_event_t load_deck2 = browser_button(CTRL_ID_LOAD_DECK2);

    deck_core_test_apply_event(&load_deck1);
    deck_core_test_apply_event(&load_deck2);
    deck_core_test_apply_event(&load_deck2);
    deck_core_test_flush_ui_commands();

    assert(s_load_calls[CTRL_DECK_1] == 1);
    assert(s_load_calls[CTRL_DECK_2] == 2);
}

static void test_browser_load_is_deferred_to_ui_command_sink(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    s_load_calls[CTRL_DECK_1] = 0;

    ctrl_event_t load_deck1 = browser_button(CTRL_ID_LOAD_DECK1);
    deck_core_test_apply_event(&load_deck1);

    assert(s_load_calls[CTRL_DECK_1] == 0);
    deck_core_test_flush_ui_commands();
    assert(s_load_calls[CTRL_DECK_1] == 1);
}

static void test_track_load_led_follows_audio_loaded_state_after_load_command(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    control_link_stub_reset_leds();

    audio_engine_stub_deck_loaded[CTRL_DECK_1] = true;
    audio_engine_stub_deck_loaded[CTRL_DECK_2] = false;

    ctrl_event_t load_deck1 = browser_button(CTRL_ID_LOAD_DECK1);
    deck_core_test_apply_event(&load_deck1);
    deck_core_test_flush_ui_commands();

    assert(control_link_stub_last_led_state(LED_TRACK_LOAD_DECK1, CTRL_DECK_1) == 1);
    assert(control_link_stub_last_led_state(LED_TRACK_LOAD_DECK2, CTRL_DECK_2) == 0);

    audio_engine_stub_deck_loaded[CTRL_DECK_1] = false;
    audio_engine_stub_deck_loaded[CTRL_DECK_2] = true;
    control_link_stub_reset_leds();

    ctrl_event_t load_deck2 = browser_button(CTRL_ID_LOAD_DECK2);
    deck_core_test_apply_event(&load_deck2);
    deck_core_test_flush_ui_commands();

    assert(control_link_stub_last_led_state(LED_TRACK_LOAD_DECK1, CTRL_DECK_1) == 0);
    assert(control_link_stub_last_led_state(LED_TRACK_LOAD_DECK2, CTRL_DECK_2) == 1);
    for (int i = 0; i < control_link_stub_led_count; i++) {
        assert(control_link_stub_led[i] < LED_PAD_FX1_PAD_1 ||
               control_link_stub_led[i] > LED_PAD_FX2_PAD_8);
        if (control_link_stub_deck[i] == CTRL_DECK_1) {
            assert(control_link_stub_led[i] < LED_BEAT_LOOP_PAD_1 ||
                   control_link_stub_led[i] > LED_BEAT_LOOP_PAD_8);
            assert(control_link_stub_led[i] < LED_HOT_CUE_PAD_1 ||
                   control_link_stub_led[i] > LED_HOT_CUE_PAD_8);
            assert(control_link_stub_led[i] < LED_BEAT_JUMP_PAD_1 ||
                   control_link_stub_led[i] > LED_BEAT_JUMP_SHIFT_HELPER_8);
        }
        if (control_link_stub_led[i] >= LED_HOT_CUE_PAD_1 &&
            control_link_stub_led[i] <= LED_HOT_CUE_PAD_8) {
            assert(0 && "first load with an empty hot-cue mask must not emit pad OFF sweep");
        }
    }
}

static void test_browser_namespace_routes_shift_load_to_requested_deck_on_press_only(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    s_load_calls[CTRL_DECK_1] = 0;
    s_load_calls[CTRL_DECK_2] = 0;

    ctrl_event_t load_deck1 = browser_button(CTRL_ID_SHIFT_LOAD_DECK1);
    ctrl_event_t release_deck1 = load_deck1;
    ctrl_event_t load_deck2 = browser_button(CTRL_ID_SHIFT_LOAD_DECK2);
    ctrl_event_t release_deck2 = load_deck2;
    release_deck1.value = 0;
    release_deck2.value = 0;

    deck_core_test_apply_event(&load_deck1);
    deck_core_test_apply_event(&release_deck1);
    deck_core_test_apply_event(&load_deck2);
    deck_core_test_apply_event(&release_deck2);
    deck_core_test_flush_ui_commands();

    assert(s_load_calls[CTRL_DECK_1] == 1);
    assert(s_load_calls[CTRL_DECK_2] == 1);
}

static void test_browser_namespace_routes_browse_delta(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    s_browse_delta = 0;
    s_overview_zoom_delta = 0;
    s_ui_library_active = true;

    ctrl_event_t browse = browse_delta(3);
    deck_core_test_apply_event(&browse);
    deck_core_test_flush_ui_commands();

    assert(s_browse_delta == 3);
    assert(s_overview_zoom_delta == 0);
}

static void test_browse_delta_zooms_overview_when_library_is_not_active(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    s_browse_delta = 0;
    s_overview_zoom_delta = 0;
    s_ui_library_active = false;
    s_ui_overview_active = true;

    ctrl_event_t browse = browse_delta(-2);
    deck_core_test_apply_event(&browse);
    deck_core_test_flush_ui_commands();

    assert(s_browse_delta == 0);
    assert(s_overview_zoom_delta == -2);
}

static void test_browse_delta_ignores_non_library_non_overview_tabs(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    s_browse_delta = 0;
    s_overview_zoom_delta = 0;
    s_ui_library_active = false;
    s_ui_overview_active = false;

    ctrl_event_t browse = browse_delta(1);
    deck_core_test_apply_event(&browse);
    deck_core_test_flush_ui_commands();

    assert(s_browse_delta == 0);
    assert(s_overview_zoom_delta == 0);
}

static void test_shift_browse_delta_accelerates_library_navigation(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    s_browse_delta = 0;
    s_overview_zoom_delta = 0;
    s_ui_library_active = true;

    ctrl_event_t browse = browse_shift_delta(2);
    deck_core_test_apply_event(&browse);
    deck_core_test_flush_ui_commands();

    assert(s_browse_delta == 20);
    assert(s_overview_zoom_delta == 0);
}

static void test_shift_browse_delta_accelerates_overview_zoom(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    s_browse_delta = 0;
    s_overview_zoom_delta = 0;
    s_ui_library_active = false;
    s_ui_overview_active = true;

    ctrl_event_t browse = browse_shift_delta(-2);
    deck_core_test_apply_event(&browse);
    deck_core_test_flush_ui_commands();

    assert(s_browse_delta == 0);
    assert(s_overview_zoom_delta == -8);
}

static void test_cue_shift_jumps_requested_deck_to_track_start(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    audio_engine_stub_deck_playing[CTRL_DECK_1] = true;
    audio_engine_stub_deck_playing[CTRL_DECK_2] = true;
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 12345;
    audio_engine_stub_deck_position_ms[CTRL_DECK_2] = 67890;

    ctrl_event_t deck1_to_start = deck_button(CTRL_ID_DECK1_TO_START);
    ctrl_event_t deck2_to_start = deck_button(CTRL_ID_DECK2_TO_START);

    deck_core_test_apply_event(&deck1_to_start);
    deck_core_test_apply_event(&deck2_to_start);

    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 1);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_2] == 1);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_1] == 0);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_2] == 0);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_1).playing);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_2).playing);
}

static void test_cue_shift_track_start_flashes_led(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    control_link_stub_reset_leds();

    ctrl_event_t deck1_to_start = deck_button(CTRL_ID_DECK1_TO_START);
    deck_core_test_apply_event(&deck1_to_start);

    assert_last_led_flash(LED_CUE_SHIFT, CTRL_DECK_1);
}

static void test_browser_press_toggles_library_view_without_loading_deck(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    s_load_calls[CTRL_DECK_1] = 0;
    s_load_calls[CTRL_DECK_2] = 0;
    s_toggle_library_view_calls = 0;

    ctrl_event_t browse_press = browser_button(CTRL_ID_BROWSE_PRESS);
    ctrl_event_t browse_release = browse_press;
    browse_release.value = 0;

    deck_core_test_apply_event(&browse_press);
    deck_core_test_apply_event(&browse_release);
    deck_core_test_flush_ui_commands();

    assert(s_toggle_library_view_calls == 1);
    assert(s_load_calls[CTRL_DECK_1] == 0);
    assert(s_load_calls[CTRL_DECK_2] == 0);
}

static void test_shift_browse_press_forces_library_view(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    s_show_library_calls = 0;
    s_toggle_library_view_calls = 0;
    s_ui_library_active = false;

    ctrl_event_t press = browser_button(CTRL_ID_BROWSE_SHIFT_PRESS);
    ctrl_event_t release = press;
    release.value = 0;
    deck_core_test_apply_event(&press);
    deck_core_test_apply_event(&release);
    deck_core_test_flush_ui_commands();

    assert(s_show_library_calls == 1);
    assert(s_toggle_library_view_calls == 0);
    assert(s_ui_library_active);
}

static void test_mixer_namespace_routes_volume_and_crossfader(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    audio_engine_stub_channel_volume[CTRL_DECK_1] = -1;
    audio_engine_stub_channel_volume[CTRL_DECK_2] = -1;
    audio_engine_stub_crossfader = -1;

    ctrl_event_t ch1 = mixer_value(CTRL_ID_CH1_VOLUME, 7000);
    ctrl_event_t ch2 = mixer_value(CTRL_ID_CH2_VOLUME, 9000);
    ctrl_event_t crossfader = mixer_value(CTRL_ID_CROSSFADER, 8192);

    deck_core_test_apply_event(&ch1);
    deck_core_test_apply_event(&ch2);
    deck_core_test_apply_event(&crossfader);

    assert(audio_engine_stub_channel_volume[CTRL_DECK_1] == 7000);
    assert(audio_engine_stub_channel_volume[CTRL_DECK_2] == 9000);
    assert(audio_engine_stub_crossfader == 8192);
}

static void test_mixer_namespace_routes_trim_to_pregain(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t trim1 = mixer_value(CTRL_ID_CH1_TRIM, 6000);
    ctrl_event_t trim2 = mixer_value(CTRL_ID_CH2_TRIM, 12000);

    deck_core_test_apply_event(&trim1);
    deck_core_test_apply_event(&trim2);

    assert(audio_engine_stub_pregain[CTRL_DECK_1] == 6000);
    assert(audio_engine_stub_pregain[CTRL_DECK_2] == 12000);
}

static void test_mixer_namespace_routes_master_volume(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t master = mixer_value(CTRL_ID_MASTER_VOLUME, 10000);

    deck_core_test_apply_event(&master);

    assert(audio_engine_stub_master_volume == 10000);
}

static void test_mixer_namespace_routes_headphone_mix(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t headphone_mix = mixer_value(CTRL_ID_HEADPHONE_MIX, 4096);

    deck_core_test_apply_event(&headphone_mix);

    assert(audio_engine_stub_headphone_mix == 4096);
    assert(!deck_core_test_should_log_deferred_mixer_value(CTRL_ID_HEADPHONE_MIX, 4096));
}

static void test_system_namespace_routes_headphone_level(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t headphone_level = {
        .type = CTRL_EV_PITCH,
        .id = CTRL_ID_HEADPHONE_LEVEL,
        .value = 6144,
    };
    deck_core_test_apply_event(&headphone_level);

    assert(audio_engine_stub_headphone_level == 6144);
    assert(audio_engine_stub_pitch_percent_set_count[CTRL_DECK_1] == 0);
    assert(audio_engine_stub_pitch_percent_set_count[CTRL_DECK_2] == 0);
}

static void test_system_namespace_routes_master_cue_toggle_on_press(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t press = mixer_button(CTRL_ID_MASTER_CUE, 1);
    ctrl_event_t release = mixer_button(CTRL_ID_MASTER_CUE, 0);

    deck_core_test_apply_event(&press);
    deck_core_test_apply_event(&release);

    assert(audio_engine_stub_master_cue_toggle_count == 1);
    assert(!audio_engine_stub_master_cue_enabled);
    assert(control_link_stub_last_led_state(LED_MASTER_CUE, CTRL_DECK_1) == 0);
}

static void test_jog_search_encoder_seeks_relative_to_deck_position(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 10000;

    ctrl_event_t forward = deck_encoder(CTRL_ID_DECK1_JOG_SEARCH, 2);
    ctrl_event_t back = deck_encoder(CTRL_ID_DECK1_JOG_SEARCH, -1);

    deck_core_test_apply_event(&forward);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 1);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_1] == 12000);

    deck_core_test_apply_event(&back);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 2);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_1] == 11000);
}

static void test_jog_search_encoder_clamps_at_track_start(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    audio_engine_stub_deck_position_ms[CTRL_DECK_2] = 500;

    ctrl_event_t back = deck_encoder(CTRL_ID_DECK2_JOG_SEARCH, -4);

    deck_core_test_apply_event(&back);

    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_2] == 1);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_2] == 0);
}

static void test_jog_search_exits_loop_and_clamps_before_track_end(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    publish_loaded_track(CTRL_DECK_2, 2002u, 120u, NULL);
    audio_engine_stub_deck_position_ms[CTRL_DECK_2] = 299500u;
    audio_engine_stub_loop_active[CTRL_DECK_2] = true;
    audio_engine_stub_loop_start_ms[CTRL_DECK_2] = 1000u;
    audio_engine_stub_loop_end_ms[CTRL_DECK_2] = 3000u;

    ctrl_event_t forward = deck_encoder(CTRL_ID_DECK2_JOG_SEARCH, 2);
    deck_core_test_apply_event(&forward);

    assert(audio_engine_stub_loop_clear_count[CTRL_DECK_2] == 1);
    assert(!audio_engine_stub_loop_active[CTRL_DECK_2]);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_2] == 1);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_2] == 299999u);
}

static void test_search_and_beat_jump_use_only_bound_audio_duration(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    uint8_t deck = CTRL_DECK_2;
    assert(deck_core_publish_loaded_track_session(2u, 1u, 2002u,
        NULL, 120u, 1000u, NULL, 7u) == ESP_ERR_INVALID_ARG);
    audio_engine_stub_deck_loaded[deck] = true;
    audio_engine_stub_session_generation[deck] = 7u;
    audio_engine_stub_duration_ms[deck] = 2000u;
    assert(deck_core_publish_loaded_track_session(deck, 1u, 2002u,
        NULL, 120u, 1000u, NULL, 7u) == ESP_OK);
    ctrl_event_t search = deck_encoder(CTRL_ID_DECK2_JOG_SEARCH, 2);
    audio_engine_stub_deck_position_ms[deck] = 1500u;
    deck_core_test_apply_event(&search);
    assert(audio_engine_stub_deck_position_ms[deck] == 1999u);
    ctrl_event_t jump = deck_button(CTRL_ID_DECK2_BEAT_JUMP_FORWARD);
    audio_engine_stub_deck_position_ms[deck] = 1500u;
    deck_core_test_apply_event(&jump);
    assert(audio_engine_stub_deck_position_ms[deck] == 1999u);
    audio_engine_stub_duration_ms[deck] = 100u; /* shorter file than metadata */
    deck_core_test_apply_event(&jump);
    assert(audio_engine_stub_deck_position_ms[deck] == 99u);
    audio_engine_stub_session_generation[deck] = 8u; /* replacement audio */
    audio_engine_stub_duration_ms[deck] = 9000u;
    audio_engine_stub_deck_position_ms[deck] = 1500u;
    deck_core_test_apply_event(&search);
    assert(audio_engine_stub_deck_position_ms[deck] == 999u);
    assert(deck_core_publish_loaded_track_session(deck, 1u, 9999u,
        NULL, 120u, 9000u, NULL, 7u) == ESP_ERR_INVALID_STATE);
    deck_loaded_track_summary_t loaded = {0};
    assert(deck_core_get_loaded_track(deck, &loaded));
    assert(loaded.track_key == 2002u && loaded.audio_session_generation == 7u);
    audio_engine_stub_deck_loaded[deck] = false;
    assert(deck_core_publish_loaded_track_session(deck, 1u, 9999u,
        NULL, 120u, 9000u, NULL, 8u) == ESP_ERR_INVALID_STATE);
    audio_engine_stub_deck_loaded[deck] = true;
    assert(deck_core_publish_loaded_track(deck, 1u, 2003u, NULL,
        120u, 1000u, NULL) == ESP_OK); /* old API stays metadata-only */
    audio_engine_stub_deck_position_ms[deck] = 1500u;
    deck_core_test_apply_event(&jump);
    assert(audio_engine_stub_deck_position_ms[deck] == 999u);
    ctrl_event_t back = deck_button(CTRL_ID_DECK2_BEAT_JUMP_BACK);
    audio_engine_stub_deck_position_ms[deck] = 100u;
    deck_core_test_apply_event(&back);
    assert(audio_engine_stub_deck_position_ms[deck] == 0u);
    audio_engine_stub_duration_ms[deck] = 1u;
    assert(deck_core_publish_loaded_track_session(deck, 1u, 2004u,
        NULL, 120u, 0u, NULL, 8u) == ESP_OK);
    deck_core_test_apply_event(&jump);
    assert(audio_engine_stub_deck_position_ms[deck] == 0u);
    audio_engine_stub_duration_ms[deck] = 0u; /* no known upper bound */
    audio_engine_stub_deck_position_ms[deck] = 1000u;
    deck_core_test_apply_event(&jump);
    assert(audio_engine_stub_deck_position_ms[deck] == 1500u);
    audio_engine_stub_deck_position_ms[deck] = UINT32_MAX - 10u;
    deck_core_test_apply_event(&search);
    assert(audio_engine_stub_deck_position_ms[deck] == UINT32_MAX);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 0);
    assert(deck_core_clear_loaded_track(deck, 1u) == ESP_OK);
    assert(deck_core_get_loaded_track(deck, &loaded));
    assert(!loaded.valid && loaded.audio_session_generation == 0u);
}

static void test_cdj_mode_releases_vinyl_owner_and_survives_track_reset(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    assert(!deck_core_test_get_deck_state(CTRL_DECK_1).jog_cdj_mode);
    ctrl_event_t play = deck_button(CTRL_ID_DECK1_PLAY);
    ctrl_event_t touch = deck_button(CTRL_ID_DECK1_JOG_TOUCH);
    ctrl_event_t cdj = deck_ext_action(CTRL_DECK_1,
        CTRL_DECK_EXT_ACTION_JOG_CDJ, true);
    ctrl_event_t vinyl = deck_ext_action(CTRL_DECK_1,
        CTRL_DECK_EXT_ACTION_JOG_VINYL, true);
    ctrl_event_t jog = deck_encoder(CTRL_ID_DECK1_JOG_SCRATCH, 4);
    deck_core_test_apply_event(&play);
    deck_core_test_apply_event(&touch);
    deck_core_test_apply_event(&cdj);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).jog_cdj_mode);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_2).jog_cdj_mode);
#if CONFIG_AUDIO_SCRATCH_ENABLED
    assert(audio_engine_stub_scratch_end_count[CTRL_DECK_1] == 1);
#else
    assert(!audio_engine_stub_hold[CTRL_DECK_1]);
    assert(audio_engine_stub_hold_set_count[CTRL_DECK_1] == 2);
#endif
    deck_core_test_apply_event(&cdj); /* idempotent, not a toggle */
    cdj.value = CTRL_DECK_EXT_VALUE(CTRL_DECK_EXT_ACTION_JOG_CDJ, false);
    deck_core_test_apply_event(&cdj);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).jog_cdj_mode);
    int begins = audio_engine_stub_scratch_begin_count[CTRL_DECK_1];
    int holds = audio_engine_stub_hold_set_count[CTRL_DECK_1];
    int seeks = audio_engine_stub_deck_seek_count[CTRL_DECK_1];
    deck_core_test_apply_event(&touch);
    deck_core_test_apply_event(&jog);
    touch.value = 0;
    deck_core_test_apply_event(&touch);
    assert(audio_engine_stub_scratch_begin_count[CTRL_DECK_1] == begins);
    assert(audio_engine_stub_hold_set_count[CTRL_DECK_1] == holds);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == seeks);
    assert(audio_engine_stub_jog_nudge_count[CTRL_DECK_1] == 1);
    deck_core_test_apply_event(&play); /* pause */
    deck_core_test_apply_event(&jog);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == seeks + 1);
    deck_core_reset_deck(CTRL_DECK_1);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).jog_cdj_mode);
    deck_core_test_apply_event(&vinyl);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_1).jog_cdj_mode);
    touch.value = 1;
    deck_core_test_apply_event(&play);
    deck_core_test_apply_event(&touch);
#if CONFIG_AUDIO_SCRATCH_ENABLED
    assert(audio_engine_stub_scratch_begin_count[CTRL_DECK_1] == begins + 1);
#else
    assert(audio_engine_stub_hold_set_count[CTRL_DECK_1] == holds + 1);
#endif
    touch.value = 0;
    deck_core_test_apply_event(&touch);
}

static void test_jog_toggle_flips_mode_led_and_ignores_release(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    control_link_stub_reset_leds();

    ctrl_event_t play = deck_button(CTRL_ID_DECK1_PLAY);
    ctrl_event_t touch = deck_button(CTRL_ID_DECK1_JOG_TOUCH);
    ctrl_event_t toggle = deck_ext_action(CTRL_DECK_1,
        CTRL_DECK_EXT_ACTION_JOG_TOGGLE, true);
    ctrl_event_t release = deck_ext_action(CTRL_DECK_1,
        CTRL_DECK_EXT_ACTION_JOG_TOGGLE, false);
    ctrl_event_t connected = flx4_connection_state(CTRL_FLX4_CONNECTED);

    deck_core_test_apply_event(&connected);
    assert(control_link_stub_last_led_state(LED_VINYL, CTRL_DECK_1) == 1);
    assert(control_link_stub_last_led_state(LED_VINYL, CTRL_DECK_2) == 1);

    deck_core_test_apply_event(&play);
    deck_core_test_apply_event(&touch);
    deck_core_test_apply_event(&toggle);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).jog_cdj_mode);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_2).jog_cdj_mode);
    assert(control_link_stub_last_led_state(LED_VINYL, CTRL_DECK_1) == 0);
    assert(control_link_stub_last_led_state(LED_VINYL, CTRL_DECK_2) == 1);
#if CONFIG_AUDIO_SCRATCH_ENABLED
    assert(audio_engine_stub_scratch_end_count[CTRL_DECK_1] == 1);
#else
    assert(!audio_engine_stub_hold[CTRL_DECK_1]);
#endif

    deck_core_test_apply_event(&release);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).jog_cdj_mode);

    int begins = audio_engine_stub_scratch_begin_count[CTRL_DECK_1];
    int holds = audio_engine_stub_hold_set_count[CTRL_DECK_1];
    deck_core_test_apply_event(&touch);
    touch.value = 0;
    deck_core_test_apply_event(&touch);
    assert(audio_engine_stub_scratch_begin_count[CTRL_DECK_1] == begins);
    assert(audio_engine_stub_hold_set_count[CTRL_DECK_1] == holds);

    deck_core_test_apply_event(&toggle);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_1).jog_cdj_mode);
    assert(control_link_stub_last_led_state(LED_VINYL, CTRL_DECK_1) == 1);
    touch.value = 1;
    deck_core_test_apply_event(&touch);
#if CONFIG_AUDIO_SCRATCH_ENABLED
    assert(audio_engine_stub_scratch_begin_count[CTRL_DECK_1] == begins + 1);
#else
    assert(audio_engine_stub_hold_set_count[CTRL_DECK_1] == holds + 1);
#endif
}

static void test_jog_nudges_while_playing_scrubs_while_paused(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    // Paused (default): a jog scrubs the position and does not pitch-nudge.
    ctrl_event_t jog = deck_encoder(CTRL_ID_DECK1_JOG_SCRATCH, 4);
    deck_core_test_apply_event(&jog);
    assert(audio_engine_stub_jog_nudge_count[CTRL_DECK_1] == 0);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 1);

    // Start playing; a jog now pitch-nudges with the delta and does not seek.
    ctrl_event_t play = deck_button(CTRL_ID_DECK1_PLAY);
    deck_core_test_apply_event(&play);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).playing);
    int seeks_after_play = audio_engine_stub_deck_seek_count[CTRL_DECK_1];

    deck_core_test_apply_event(&jog);
    assert(audio_engine_stub_jog_nudge_count[CTRL_DECK_1] == 1);
    assert(audio_engine_stub_jog_nudge_last_delta[CTRL_DECK_1] == 4);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == seeks_after_play);

    // The bend ring behaves the same as the platter while playing.
    ctrl_event_t bend = deck_encoder(CTRL_ID_DECK1_JOG_BEND, -2);
    deck_core_test_apply_event(&bend);
    assert(audio_engine_stub_jog_nudge_count[CTRL_DECK_1] == 2);
    assert(audio_engine_stub_jog_nudge_last_delta[CTRL_DECK_1] == -2);
}

/* Vinyl mode Phase 1: touching the platter during playback holds (mutes+freezes)
 * the deck; jogs then scrub the position; releasing resumes. The bend ring (no
 * touch) still nudges. */
static void test_platter_touch_holds_and_scrubs_while_playing(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t touch_down = {
        .type = CTRL_EV_BUTTON, .id = CTRL_ID_DECK1_JOG_TOUCH, .value = 1 };
    ctrl_event_t touch_up = {
        .type = CTRL_EV_BUTTON, .id = CTRL_ID_DECK1_JOG_TOUCH, .value = 0 };
    ctrl_event_t jog = deck_encoder(CTRL_ID_DECK1_JOG_SCRATCH, 10);

    // Start playing at a live playhead of 5000 ms.
    ctrl_event_t play = deck_button(CTRL_ID_DECK1_PLAY);
    deck_core_test_apply_event(&play);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).playing);
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 5000;

    // Touch-down enters audible scratch when enabled, otherwise Phase-1 hold.
    deck_core_test_apply_event(&touch_down);
#if CONFIG_AUDIO_SCRATCH_ENABLED
    assert(audio_engine_stub_scratch_begin_count[CTRL_DECK_1] == 1);
    assert(audio_engine_stub_hold_set_count[CTRL_DECK_1] == 0);
    deck_core_test_apply_event(&touch_down); /* repeated MIDI level, not an edge */
    assert(audio_engine_stub_scratch_begin_count[CTRL_DECK_1] == 1);
    assert(audio_engine_stub_hold_set_count[CTRL_DECK_1] == 0);

    int nudges_before = audio_engine_stub_jog_nudge_count[CTRL_DECK_1];
    deck_core_test_apply_event(&jog);
    assert(audio_engine_stub_scratch_move_count[CTRL_DECK_1] == 1);
    assert(audio_engine_stub_scratch_move_last_delta[CTRL_DECK_1] == 10);
    assert(audio_engine_stub_jog_nudge_count[CTRL_DECK_1] == nudges_before);

    // The side ring remains bend even while the platter top is touched.
    ctrl_event_t bend = deck_encoder(CTRL_ID_DECK1_JOG_BEND, -2);
    deck_core_test_apply_event(&bend);
    assert(audio_engine_stub_jog_nudge_count[CTRL_DECK_1] == nudges_before + 1);
    assert(audio_engine_stub_jog_nudge_last_delta[CTRL_DECK_1] == -2);

    deck_core_test_apply_event(&touch_up);
    assert(audio_engine_stub_scratch_end_count[CTRL_DECK_1] == 1);
    assert(audio_engine_stub_hold_set_count[CTRL_DECK_1] == 0);
    deck_core_test_apply_event(&touch_up);
    assert(audio_engine_stub_scratch_end_count[CTRL_DECK_1] == 1);
#else
    assert(audio_engine_stub_hold_set_count[CTRL_DECK_1] == 1);
    assert(audio_engine_stub_hold[CTRL_DECK_1]);
    deck_core_test_apply_event(&touch_down);
    assert(audio_engine_stub_hold_set_count[CTRL_DECK_1] == 1);

    // Jog while touched scrubs (seek), does NOT pitch-nudge, even though playing.
    int nudges_before = audio_engine_stub_jog_nudge_count[CTRL_DECK_1];
    deck_core_test_apply_event(&jog);
    assert(audio_engine_stub_jog_nudge_count[CTRL_DECK_1] == nudges_before);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 1);
    // Seeded from 5000, scrubbed by delta*3 = 30 -> 5030.
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_1] == 5030);

    // Touch-up releases the hold so forward playback resumes.
    deck_core_test_apply_event(&touch_up);
    assert(audio_engine_stub_hold_set_count[CTRL_DECK_1] == 2);
    assert(!audio_engine_stub_hold[CTRL_DECK_1]);
    deck_core_test_apply_event(&touch_up);
    assert(audio_engine_stub_hold_set_count[CTRL_DECK_1] == 2);
#endif

    // With the platter released, a jog while playing nudges again (no scrub).
    int seeks_after_release = audio_engine_stub_deck_seek_count[CTRL_DECK_1];
    int nudges_after_release = audio_engine_stub_jog_nudge_count[CTRL_DECK_1];
    deck_core_test_apply_event(&jog);
    assert(audio_engine_stub_jog_nudge_count[CTRL_DECK_1] == nudges_after_release + 1);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == seeks_after_release);
}

/* Scratch builds render the frozen PCM window while paused and return to cue on
 * release. Phase-1 builds retain the older silent seek-scrub behavior. */
static void test_platter_touch_while_paused_does_not_hold(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t touch_down = {
        .type = CTRL_EV_BUTTON, .id = CTRL_ID_DECK2_JOG_TOUCH, .value = 1 };
    ctrl_event_t touch_up = {
        .type = CTRL_EV_BUTTON, .id = CTRL_ID_DECK2_JOG_TOUCH, .value = 0 };

    ctrl_event_t jog = deck_encoder(CTRL_ID_DECK2_JOG_SCRATCH, 4);
    deck_core_test_apply_event(&touch_down);
#if CONFIG_AUDIO_SCRATCH_ENABLED
    assert(audio_engine_stub_scratch_begin_count[CTRL_DECK_2] == 1);
    deck_core_test_apply_event(&jog);
    assert(audio_engine_stub_scratch_move_count[CTRL_DECK_2] == 1);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_2] == 0);
    deck_core_test_apply_event(&touch_up);
    assert(audio_engine_stub_scratch_end_count[CTRL_DECK_2] == 1);
#else
    deck_core_test_apply_event(&touch_up);
    assert(audio_engine_stub_hold_set_count[CTRL_DECK_2] == 0);
    assert(!audio_engine_stub_hold[CTRL_DECK_2]);

    // A jog while (still) paused scrubs as before.
    deck_core_test_apply_event(&jog);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_2] == 1);
    assert(audio_engine_stub_jog_nudge_count[CTRL_DECK_2] == 0);
#endif
}

#if CONFIG_AUDIO_SCRATCH_ENABLED
static void test_missing_scratch_backend_falls_back_to_platter_hold(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t play = deck_button(CTRL_ID_DECK1_PLAY);
    ctrl_event_t touch_down = {
        .type = CTRL_EV_BUTTON, .id = CTRL_ID_DECK1_JOG_TOUCH, .value = 1 };
    ctrl_event_t touch_up = {
        .type = CTRL_EV_BUTTON, .id = CTRL_ID_DECK1_JOG_TOUCH, .value = 0 };
    ctrl_event_t jog = deck_encoder(CTRL_ID_DECK1_JOG_SCRATCH, -10);

    deck_core_test_apply_event(&play);
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 5000;
    audio_engine_stub_scratch_available[CTRL_DECK_1] = false;

    deck_core_test_apply_event(&touch_down);
    assert(audio_engine_stub_scratch_begin_count[CTRL_DECK_1] == 1);
    assert(audio_engine_stub_hold_set_count[CTRL_DECK_1] == 1);
    assert(audio_engine_stub_hold[CTRL_DECK_1]);

    deck_core_test_apply_event(&jog);
    assert(audio_engine_stub_scratch_move_count[CTRL_DECK_1] == 0);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 1);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_1] == 4970);

    deck_core_test_apply_event(&touch_up);
    assert(audio_engine_stub_scratch_end_count[CTRL_DECK_1] == 0);
    assert(audio_engine_stub_hold_set_count[CTRL_DECK_1] == 2);
    assert(!audio_engine_stub_hold[CTRL_DECK_1]);
}
#endif

static void test_mixer_namespace_routes_eq_controls(void)
{
    for (int deck = 0; deck < DECK_CORE_DECK_COUNT; deck++) {
        for (int band = 0; band < AUDIO_EQ_BAND_COUNT; band++) {
            audio_engine_stub_eq_raw[deck][band] = -1;
            audio_engine_stub_eq_set_count[deck][band] = 0;
        }
    }

    ctrl_event_t ch1_low = mixer_value(CTRL_ID_CH1_EQ_LOW, 1000);
    ctrl_event_t ch1_mid = mixer_value(CTRL_ID_CH1_EQ_MID, 2000);
    ctrl_event_t ch1_high = mixer_value(CTRL_ID_CH1_EQ_HIGH, 3000);
    ctrl_event_t ch2_low = mixer_value(CTRL_ID_CH2_EQ_LOW, 4000);
    ctrl_event_t ch2_mid = mixer_value(CTRL_ID_CH2_EQ_MID, 5000);
    ctrl_event_t ch2_high = mixer_value(CTRL_ID_CH2_EQ_HIGH, 6000);

    deck_core_test_apply_event(&ch1_low);
    deck_core_test_apply_event(&ch1_mid);
    deck_core_test_apply_event(&ch1_high);
    deck_core_test_apply_event(&ch2_low);
    deck_core_test_apply_event(&ch2_mid);
    deck_core_test_apply_event(&ch2_high);

    assert(audio_engine_stub_eq_raw[CTRL_DECK_1][AUDIO_EQ_BAND_LOW] == 1000);
    assert(audio_engine_stub_eq_raw[CTRL_DECK_1][AUDIO_EQ_BAND_MID] == 2000);
    assert(audio_engine_stub_eq_raw[CTRL_DECK_1][AUDIO_EQ_BAND_HIGH] == 3000);
    assert(audio_engine_stub_eq_raw[CTRL_DECK_2][AUDIO_EQ_BAND_LOW] == 4000);
    assert(audio_engine_stub_eq_raw[CTRL_DECK_2][AUDIO_EQ_BAND_MID] == 5000);
    assert(audio_engine_stub_eq_raw[CTRL_DECK_2][AUDIO_EQ_BAND_HIGH] == 6000);
    assert(audio_engine_stub_eq_set_count[CTRL_DECK_1][AUDIO_EQ_BAND_LOW] == 1);
    assert(audio_engine_stub_eq_set_count[CTRL_DECK_2][AUDIO_EQ_BAND_HIGH] == 1);
}

static void test_mixer_namespace_routes_filter_controls(void)
{
    reset_audio_engine_stub();

    ctrl_event_t ch1_filter = mixer_value(CTRL_ID_CH1_FILTER, 1234);
    ctrl_event_t ch2_filter = mixer_value(CTRL_ID_CH2_FILTER, 5678);

    deck_core_test_apply_event(&ch1_filter);
    deck_core_test_apply_event(&ch2_filter);

    assert(audio_engine_stub_filter_raw[CTRL_DECK_1] == 1234);
    assert(audio_engine_stub_filter_raw[CTRL_DECK_2] == 5678);
    assert(audio_engine_stub_filter_set_count[CTRL_DECK_1] == 1);
    assert(audio_engine_stub_filter_set_count[CTRL_DECK_2] == 1);
}

static void test_mixer_namespace_routes_pfl_toggle_on_press(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    audio_engine_stub_pfl_toggle_count[CTRL_DECK_1] = 0;
    audio_engine_stub_pfl_toggle_count[CTRL_DECK_2] = 0;

    ctrl_event_t pfl1_press = mixer_button(CTRL_ID_DECK1_PFL, 1);
    ctrl_event_t pfl1_release = mixer_button(CTRL_ID_DECK1_PFL, 0);
    ctrl_event_t pfl2_press = mixer_button(CTRL_ID_DECK2_PFL, 1);

    deck_core_test_apply_event(&pfl1_press);
    deck_core_test_apply_event(&pfl1_release);
    deck_core_test_apply_event(&pfl2_press);

    assert(audio_engine_stub_pfl_toggle_count[CTRL_DECK_1] == 1);
    assert(audio_engine_stub_pfl_toggle_count[CTRL_DECK_2] == 1);
}

static void test_latching_pfl_sets_each_deck_without_toggling_duplicates(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    audio_engine_stub_pfl_toggle_count[0] = 0;
    audio_engine_stub_pfl_toggle_count[1] = 0;
    for (uint8_t deck = 0; deck < 2; ++deck) {
        const uint8_t id = deck ? CTRL_ID_DECK2_PFL_SET : CTRL_ID_DECK1_PFL_SET;
        const int16_t levels[] = {1, 1, 0, 0, 1, 0};
        for (unsigned i = 0; i < sizeof(levels) / sizeof(levels[0]); ++i) {
            ctrl_event_t event = mixer_button(id, levels[i]);
            deck_core_test_apply_event(&event);
            assert(audio_engine_get_pfl_enabled(deck) == (levels[i] != 0));
            assert(!audio_engine_get_pfl_enabled((uint8_t)(1u - deck)));
        }
        ctrl_event_t on = mixer_button(id, 1);
        deck_core_test_apply_event(&on);
        ctrl_event_t unplug = flx4_connection_state(CTRL_FLX4_DISCONNECTED);
        deck_core_test_apply_event(&unplug);
        assert(!audio_engine_get_pfl_enabled(deck));
    }
    /* Legacy momentary PFL is a persistent software toggle, unchanged by an
     * unplug. Only absolute controller-owned levels receive this cleanup. */
    ctrl_event_t toggle = mixer_button(CTRL_ID_DECK1_PFL, 1);
    deck_core_test_apply_event(&toggle);
    ctrl_event_t unplug = flx4_connection_state(CTRL_FLX4_DISCONNECTED);
    deck_core_test_apply_event(&unplug);
    assert(audio_engine_get_pfl_enabled(CTRL_DECK_1));
}

static void test_sync_button_toggles_requested_deck_sync_led_state(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    publish_loaded_bpm(CTRL_DECK_1, 120);
    publish_loaded_bpm(CTRL_DECK_2, 120);

    ctrl_event_t deck1_sync = deck_button(CTRL_ID_DECK1_SYNC);
    ctrl_event_t deck2_sync = deck_button(CTRL_ID_DECK2_SYNC);

    deck_core_test_apply_event(&deck1_sync);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).sync_enabled);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_2).sync_enabled);

    deck_core_test_apply_event(&deck2_sync);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).sync_enabled);
    assert(deck_core_test_get_deck_state(CTRL_DECK_2).sync_enabled);

    deck_core_test_apply_event(&deck1_sync);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_1).sync_enabled);
    assert(deck_core_test_get_deck_state(CTRL_DECK_2).sync_enabled);
}

static void test_sync_master_marks_requested_deck_as_reference(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t master = deck_ext_action(CTRL_DECK_1, CTRL_DECK_EXT_ACTION_SYNC_MASTER, true);
    deck_core_test_apply_event(&master);

    assert(deck_core_test_get_deck_state(CTRL_DECK_1).sync_master);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_2).sync_master);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_1).sync_enabled);
}

static void test_sync_uses_selected_master_deck_as_reference(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    publish_loaded_bpm(CTRL_DECK_1, 100);
    publish_loaded_bpm(CTRL_DECK_2, 125);
    audio_engine_stub_pitch_percent[CTRL_DECK_1] = 0.0f;

    ctrl_event_t master = deck_ext_action(CTRL_DECK_1, CTRL_DECK_EXT_ACTION_SYNC_MASTER, true);
    ctrl_event_t deck2_sync = deck_button(CTRL_ID_DECK2_SYNC);
    deck_core_test_apply_event(&master);
    deck_core_test_apply_event(&deck2_sync);

    assert(deck_core_test_get_deck_state(CTRL_DECK_2).sync_enabled);
    assert(audio_engine_stub_pitch_percent[CTRL_DECK_2] < -19.99f);
    assert(audio_engine_stub_pitch_percent[CTRL_DECK_2] > -20.01f);
}

static void test_sync_matches_requested_deck_to_other_deck_bpm(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    publish_loaded_bpm(CTRL_DECK_1, 120);
    publish_loaded_bpm(CTRL_DECK_2, 128);

    ctrl_event_t deck1_sync = deck_button(CTRL_ID_DECK1_SYNC);
    deck_core_test_apply_event(&deck1_sync);

    deck_state_t deck1 = deck_core_test_get_deck_state(CTRL_DECK_1);
    assert(deck1.sync_enabled);
    assert(deck1.pitch_centipercent == 667);
    assert(audio_engine_stub_pitch_percent_set_count[CTRL_DECK_1] == 1);
    assert(audio_engine_stub_pitch_percent[CTRL_DECK_1] > 6.66f);
    assert(audio_engine_stub_pitch_percent[CTRL_DECK_1] < 6.68f);
}

static void test_sync_uses_other_deck_effective_bpm(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    publish_loaded_bpm(CTRL_DECK_1, 120);
    publish_loaded_bpm(CTRL_DECK_2, 100);

    ctrl_event_t deck2_pitch = deck_pitch(CTRL_ID_DECK2_TEMPO, 0);
    deck_core_test_apply_event(&deck2_pitch);
    assert(deck_core_test_get_deck_state(CTRL_DECK_2).pitch_centipercent == 1000);

    ctrl_event_t deck1_sync = deck_button(CTRL_ID_DECK1_SYNC);
    deck_core_test_apply_event(&deck1_sync);

    deck_state_t deck1 = deck_core_test_get_deck_state(CTRL_DECK_1);
    assert(deck1.sync_enabled);
    assert(deck1.pitch_centipercent == -833);
    assert(audio_engine_stub_pitch_percent[CTRL_DECK_1] < -8.32f);
    assert(audio_engine_stub_pitch_percent[CTRL_DECK_1] > -8.34f);
}

static void test_sync_can_exceed_selected_tempo_range_up_to_safe_limit(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    publish_loaded_bpm(CTRL_DECK_1, 100);
    publish_loaded_bpm(CTRL_DECK_2, 117);

    ctrl_event_t deck1_sync = deck_button(CTRL_ID_DECK1_SYNC);
    deck_core_test_apply_event(&deck1_sync);

    deck_state_t deck1 = deck_core_test_get_deck_state(CTRL_DECK_1);
    assert(deck1.sync_enabled);
    assert(deck1.tempo_range_percent == 10);
    assert(deck1.pitch_centipercent == 1700);
    assert(audio_engine_stub_pitch_percent[CTRL_DECK_1] > 16.99f);
    assert(audio_engine_stub_pitch_percent[CTRL_DECK_1] < 17.01f);
}

static void test_sync_clamps_to_internal_safe_limit(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    publish_loaded_bpm(CTRL_DECK_1, 100);
    publish_loaded_bpm(CTRL_DECK_2, 130);

    ctrl_event_t deck1_sync = deck_button(CTRL_ID_DECK1_SYNC);
    deck_core_test_apply_event(&deck1_sync);

    deck_state_t deck1 = deck_core_test_get_deck_state(CTRL_DECK_1);
    assert(deck1.sync_enabled);
    assert(deck1.pitch_centipercent == 2000);
    assert(audio_engine_stub_pitch_percent[CTRL_DECK_1] > 19.99f);
    assert(audio_engine_stub_pitch_percent[CTRL_DECK_1] < 20.01f);
}

static void test_sync_toggle_off_does_not_reapply_pitch(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    publish_loaded_bpm(CTRL_DECK_1, 120);
    publish_loaded_bpm(CTRL_DECK_2, 128);

    ctrl_event_t deck1_sync = deck_button(CTRL_ID_DECK1_SYNC);
    deck_core_test_apply_event(&deck1_sync);
    assert(audio_engine_stub_pitch_percent_set_count[CTRL_DECK_1] == 1);

    deck_core_test_apply_event(&deck1_sync);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_1).sync_enabled);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).pitch_centipercent == 667);
    assert(audio_engine_stub_pitch_percent_set_count[CTRL_DECK_1] == 1);
}

static void test_sync_off_action_is_idempotent(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    publish_loaded_bpm(CTRL_DECK_1, 120);
    publish_loaded_bpm(CTRL_DECK_2, 128);

    ctrl_event_t sync = deck_button(CTRL_ID_DECK1_SYNC);
    ctrl_event_t sync_off = deck_ext_action(CTRL_DECK_1,
                                            CTRL_DECK_EXT_ACTION_SYNC_OFF,
                                            true);
    deck_core_test_apply_event(&sync);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).sync_enabled);

    deck_core_test_apply_event(&sync_off);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_1).sync_enabled);
    deck_core_test_apply_event(&sync_off);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_1).sync_enabled);
}

static void test_manual_pitch_disables_sync_state(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    publish_loaded_bpm(CTRL_DECK_1, 120);
    publish_loaded_bpm(CTRL_DECK_2, 128);

    ctrl_event_t deck1_sync = deck_button(CTRL_ID_DECK1_SYNC);
    ctrl_event_t deck1_pitch = deck_pitch(CTRL_ID_DECK1_TEMPO, 8192);

    deck_core_test_apply_event(&deck1_sync);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).sync_enabled);

    deck_core_test_apply_event(&deck1_pitch);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_1).sync_enabled);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).pitch_centipercent == 0);
}

static anlz_beat_t s_sync_target_beats[] = {
    {.time_ms = 1000, .beat_phase = 0, .bpm_x100 = 12000},
    {.time_ms = 1500, .beat_phase = 1, .bpm_x100 = 12000},
    {.time_ms = 2000, .beat_phase = 2, .bpm_x100 = 12000},
    {.time_ms = 2500, .beat_phase = 3, .bpm_x100 = 12000},
    {.time_ms = 3000, .beat_phase = 0, .bpm_x100 = 12000},
    {.time_ms = 3500, .beat_phase = 1, .bpm_x100 = 12000},
};

static anlz_beat_t s_sync_reference_beats[] = {
    {.time_ms = 8000, .beat_phase = 0, .bpm_x100 = 12800},
    {.time_ms = 8469, .beat_phase = 1, .bpm_x100 = 12800},
    {.time_ms = 8938, .beat_phase = 2, .bpm_x100 = 12800},
    {.time_ms = 9407, .beat_phase = 3, .bpm_x100 = 12800},
};

static void test_sync_phase_aligns_to_matching_reference_beat_phase(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    static anlz_metadata_t target_meta;
    static anlz_metadata_t reference_meta;
    target_meta = (anlz_metadata_t) {
        .beats = s_sync_target_beats,
        .beat_count = (uint16_t)(sizeof(s_sync_target_beats) / sizeof(s_sync_target_beats[0])),
        .bpm = 120,
    };
    reference_meta = (anlz_metadata_t) {
        .beats = s_sync_reference_beats,
        .beat_count = (uint16_t)(sizeof(s_sync_reference_beats) / sizeof(s_sync_reference_beats[0])),
        .bpm = 128,
    };
    publish_loaded_track(CTRL_DECK_1, 1001u, 120u, &target_meta);
    publish_loaded_track(CTRL_DECK_2, 2002u, 128u, &reference_meta);
    audio_engine_stub_deck_playing[CTRL_DECK_1] = false;
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 2600;
    audio_engine_stub_deck_position_ms[CTRL_DECK_2] = 8900;

    ctrl_event_t deck1_sync = deck_button(CTRL_ID_DECK1_SYNC);
    deck_core_test_apply_event(&deck1_sync);

    deck_state_t deck1 = deck_core_test_get_deck_state(CTRL_DECK_1);
    assert(deck1.sync_enabled);
    assert(deck1.pitch_centipercent == 667);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 1);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_1] == 1962);
    assert(deck1.position_ms == 1962);
}

static void test_sync_phase_aligns_while_target_deck_is_playing(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    static anlz_metadata_t target_meta;
    static anlz_metadata_t reference_meta;
    target_meta = (anlz_metadata_t) {
        .beats = s_sync_target_beats,
        .beat_count = (uint16_t)(sizeof(s_sync_target_beats) / sizeof(s_sync_target_beats[0])),
        .bpm = 120,
    };
    reference_meta = (anlz_metadata_t) {
        .beats = s_sync_reference_beats,
        .beat_count = (uint16_t)(sizeof(s_sync_reference_beats) / sizeof(s_sync_reference_beats[0])),
        .bpm = 128,
    };
    publish_loaded_track(CTRL_DECK_1, 1001u, 120u, &target_meta);
    publish_loaded_track(CTRL_DECK_2, 2002u, 128u, &reference_meta);
    audio_engine_stub_deck_playing[CTRL_DECK_1] = true;
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 2600;
    audio_engine_stub_deck_position_ms[CTRL_DECK_2] = 8900;

    ctrl_event_t deck1_sync = deck_button(CTRL_ID_DECK1_SYNC);
    deck_core_test_apply_event(&deck1_sync);

    deck_state_t deck1 = deck_core_test_get_deck_state(CTRL_DECK_1);
    assert(deck1.sync_enabled);
    assert(deck1.pitch_centipercent == 667);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 1);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_1] == 1962);
    assert(deck1.position_ms == 1962);
}

static void test_sync_without_beatgrid_keeps_phase_position_unchanged(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    publish_loaded_bpm(CTRL_DECK_1, 120);
    publish_loaded_bpm(CTRL_DECK_2, 128);
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 2600;
    audio_engine_stub_deck_position_ms[CTRL_DECK_2] = 8900;

    ctrl_event_t deck1_sync = deck_button(CTRL_ID_DECK1_SYNC);
    deck_core_test_apply_event(&deck1_sync);

    deck_state_t deck1 = deck_core_test_get_deck_state(CTRL_DECK_1);
    assert(deck1.sync_enabled);
    assert(deck1.pitch_centipercent == 667);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 0);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_1] == 2600);
}

static void test_loop_in_out_sets_requested_deck_loop_from_audio_position(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    audio_engine_stub_deck_position_ms[CTRL_DECK_2] = 1000;

    ctrl_event_t loop_in = deck_button(CTRL_ID_DECK2_LOOP_IN);
    ctrl_event_t loop_out = deck_button(CTRL_ID_DECK2_LOOP_OUT);

    deck_core_test_apply_event(&loop_in);
    deck_core_loop_display_t observed = deck_core_get_loop_display_observed(
        CTRL_DECK_2, false, 0, 0);
    assert(observed.armed && !observed.active && observed.start_ms == 1000);
    /* The display must consume its supplied observation even if the decoder
     * fake currently disagrees. It must not query that backend again. */
    observed = deck_core_get_loop_display_observed(CTRL_DECK_2, true, 800, 1800);
    assert(observed.active && !observed.armed && observed.start_ms == 800 && observed.end_ms == 1800);
    audio_engine_stub_deck_position_ms[CTRL_DECK_2] = 2600;
    deck_core_test_apply_event(&loop_out);

    assert(!audio_engine_stub_loop_active[CTRL_DECK_1]);
    assert(audio_engine_stub_loop_active[CTRL_DECK_2]);
    assert(audio_engine_stub_loop_start_ms[CTRL_DECK_2] == 1000);
    assert(audio_engine_stub_loop_end_ms[CTRL_DECK_2] == 2600);
    assert(audio_engine_stub_loop_set_count[CTRL_DECK_2] == 1);
}

static void test_quantize_toggle_updates_requested_deck_only(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t quantize = deck_ext_action(CTRL_DECK_2, CTRL_DECK_EXT_ACTION_QUANTIZE, true);
    ctrl_event_t release = deck_ext_action(CTRL_DECK_2, CTRL_DECK_EXT_ACTION_QUANTIZE, false);
    deck_core_test_apply_event(&quantize);
    deck_core_test_apply_event(&release);

    assert(!deck_core_test_get_deck_state(CTRL_DECK_1).quantize_enabled);
    assert(deck_core_test_get_deck_state(CTRL_DECK_2).quantize_enabled);
}

static void test_reloop_shift_stop_clears_active_and_remembered_loop(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 1000;

    ctrl_event_t loop_in = deck_button(CTRL_ID_DECK1_LOOP_IN);
    ctrl_event_t loop_out = deck_button(CTRL_ID_DECK1_LOOP_OUT);
    ctrl_event_t stop = deck_ext_action(CTRL_DECK_1, CTRL_DECK_EXT_ACTION_RELOOP_STOP, true);
    ctrl_event_t reloop = deck_button(CTRL_ID_DECK1_RELOOP_EXIT);

    deck_core_test_apply_event(&loop_in);
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 4000;
    deck_core_test_apply_event(&loop_out);
    assert(audio_engine_stub_loop_active[CTRL_DECK_1]);

    deck_core_test_apply_event(&stop);
    assert(!audio_engine_stub_loop_active[CTRL_DECK_1]);
    assert(audio_engine_stub_loop_clear_count[CTRL_DECK_1] == 1);

    deck_core_test_apply_event(&reloop);
    assert(!audio_engine_stub_loop_active[CTRL_DECK_1]);
}

static void test_loop_adjust_modes_edit_boundaries_with_jog(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    control_link_stub_reset_leds();
    audio_engine_stub_loop_active[CTRL_DECK_2] = true;
    audio_engine_stub_loop_start_ms[CTRL_DECK_2] = 1000;
    audio_engine_stub_loop_end_ms[CTRL_DECK_2] = 5000;

    audio_engine_stub_deck_position_ms[CTRL_DECK_2] = 2000;
    ctrl_event_t adjust_in = deck_ext_action(CTRL_DECK_2, CTRL_DECK_EXT_ACTION_LOOP_ADJUST_IN, true);
    deck_core_test_apply_event(&adjust_in);
    assert(deck_core_test_get_deck_state(CTRL_DECK_2).loop_adjust_mode ==
           DECK_CORE_LOOP_ADJUST_IN);
    assert(audio_engine_stub_loop_start_ms[CTRL_DECK_2] == 1000);
    assert(audio_engine_stub_loop_end_ms[CTRL_DECK_2] == 5000);
    assert(control_link_stub_last_led_state(LED_LOOP_ADJUST_IN, CTRL_DECK_2) == 1);
    assert(control_link_stub_last_led_state(LED_LOOP_ADJUST_OUT, CTRL_DECK_2) == 0);

    ctrl_event_t jog_scratch = deck_encoder(CTRL_ID_DECK2_JOG_SCRATCH, 4);
    deck_core_test_apply_event(&jog_scratch);
    assert(audio_engine_stub_loop_start_ms[CTRL_DECK_2] == 1004);
    assert(audio_engine_stub_loop_end_ms[CTRL_DECK_2] == 5000);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_2] == 0);
    assert(audio_engine_stub_jog_nudge_count[CTRL_DECK_2] == 0);

    control_link_stub_reset_leds();
    ctrl_event_t adjust_out = deck_ext_action(CTRL_DECK_2, CTRL_DECK_EXT_ACTION_LOOP_ADJUST_OUT, true);
    deck_core_test_apply_event(&adjust_out);
    assert(deck_core_test_get_deck_state(CTRL_DECK_2).loop_adjust_mode ==
           DECK_CORE_LOOP_ADJUST_OUT);
    assert(control_link_stub_last_led_state(LED_LOOP_ADJUST_IN, CTRL_DECK_2) == 0);
    assert(control_link_stub_last_led_state(LED_LOOP_ADJUST_OUT, CTRL_DECK_2) == 1);

    ctrl_event_t jog_bend = deck_encoder(CTRL_ID_DECK2_JOG_BEND, -3);
    deck_core_test_apply_event(&jog_bend);
    assert(audio_engine_stub_loop_start_ms[CTRL_DECK_2] == 1004);
    assert(audio_engine_stub_loop_end_ms[CTRL_DECK_2] == 4997);

    deck_core_test_apply_event(&adjust_out);
    assert(deck_core_test_get_deck_state(CTRL_DECK_2).loop_adjust_mode ==
           DECK_CORE_LOOP_ADJUST_NONE);
    assert(control_link_stub_last_led_state(LED_LOOP_ADJUST_IN, CTRL_DECK_2) == 0);
    assert(control_link_stub_last_led_state(LED_LOOP_ADJUST_OUT, CTRL_DECK_2) == 0);

    deck_core_test_apply_event(&jog_scratch);
    assert(audio_engine_stub_loop_start_ms[CTRL_DECK_2] == 1004);
    assert(audio_engine_stub_loop_end_ms[CTRL_DECK_2] == 4997);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_2] == 1);
}

static void test_loop_adjust_requires_active_loop_and_ignores_touch(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    control_link_stub_reset_leds();

    ctrl_event_t adjust_in = deck_ext_action(CTRL_DECK_1, CTRL_DECK_EXT_ACTION_LOOP_ADJUST_IN, true);
    deck_core_test_apply_event(&adjust_in);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).loop_adjust_mode ==
           DECK_CORE_LOOP_ADJUST_NONE);
    assert(control_link_stub_last_led_state(LED_LOOP_ADJUST_IN, CTRL_DECK_1) == 0);

    audio_engine_stub_loop_active[CTRL_DECK_1] = true;
    audio_engine_stub_loop_start_ms[CTRL_DECK_1] = 1000;
    audio_engine_stub_loop_end_ms[CTRL_DECK_1] = 5000;
    deck_core_test_apply_event(&adjust_in);

    ctrl_event_t play = deck_button(CTRL_ID_DECK1_PLAY);
    ctrl_event_t touch = deck_button(CTRL_ID_DECK1_JOG_TOUCH);
    deck_core_test_apply_event(&play);
    deck_core_test_apply_event(&touch);
    assert(audio_engine_stub_scratch_begin_count[CTRL_DECK_1] == 0);
    assert(audio_engine_stub_hold_set_count[CTRL_DECK_1] == 0);

    ctrl_event_t jog = deck_encoder(CTRL_ID_DECK1_JOG_SCRATCH, 2);
    deck_core_test_apply_event(&jog);
    assert(audio_engine_stub_loop_start_ms[CTRL_DECK_1] == 1002);
    assert(audio_engine_stub_scratch_move_count[CTRL_DECK_1] == 0);
    assert(audio_engine_stub_jog_nudge_count[CTRL_DECK_1] == 0);
}

static void test_loop_adjust_clamps_boundaries_and_loop_clear_exits_mode(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    control_link_stub_reset_leds();
    audio_engine_stub_loop_active[CTRL_DECK_1] = true;
    audio_engine_stub_loop_start_ms[CTRL_DECK_1] = 1000;
    audio_engine_stub_loop_end_ms[CTRL_DECK_1] = 1005;

    ctrl_event_t adjust_in = deck_ext_action(CTRL_DECK_1, CTRL_DECK_EXT_ACTION_LOOP_ADJUST_IN, true);
    deck_core_test_apply_event(&adjust_in);
    ctrl_event_t forward = deck_encoder(CTRL_ID_DECK1_JOG_SCRATCH, 20);
    deck_core_test_apply_event(&forward);
    assert(audio_engine_stub_loop_start_ms[CTRL_DECK_1] == 1004);
    assert(audio_engine_stub_loop_end_ms[CTRL_DECK_1] == 1005);

    ctrl_event_t stop = deck_ext_action(CTRL_DECK_1, CTRL_DECK_EXT_ACTION_RELOOP_STOP, true);
    deck_core_test_apply_event(&stop);
    assert(!audio_engine_stub_loop_active[CTRL_DECK_1]);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).loop_adjust_mode ==
           DECK_CORE_LOOP_ADJUST_NONE);
    assert(control_link_stub_last_led_state(LED_LOOP_ADJUST_IN, CTRL_DECK_1) == 0);
    assert(control_link_stub_last_led_state(LED_LOOP_ADJUST_OUT, CTRL_DECK_1) == 0);
}

static void test_quantized_loop_in_out_snaps_to_nearest_beat(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    static anlz_metadata_t meta;
    meta = beat_jump_meta();
    publish_loaded_track(CTRL_DECK_1, 1001u, 120u, &meta);

    ctrl_event_t quantize = deck_ext_action(CTRL_DECK_1, CTRL_DECK_EXT_ACTION_QUANTIZE, true);
    deck_core_test_apply_event(&quantize);

    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 1850;
    ctrl_event_t loop_in = deck_button(CTRL_ID_DECK1_LOOP_IN);
    deck_core_test_apply_event(&loop_in);

    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 4230;
    ctrl_event_t loop_out = deck_button(CTRL_ID_DECK1_LOOP_OUT);
    deck_core_test_apply_event(&loop_out);

    assert(audio_engine_stub_loop_start_ms[CTRL_DECK_1] == 2000);
    assert(audio_engine_stub_loop_end_ms[CTRL_DECK_1] == 4000);
}

static void test_censor_press_and_release_use_gapless_audio_path(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    control_link_stub_reset_leds();
    audio_engine_stub_deck_playing[CTRL_DECK_1] = true;
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 5000;

    ctrl_event_t press = deck_ext_action(CTRL_DECK_1, CTRL_DECK_EXT_ACTION_CENSOR, true);
    deck_core_test_apply_event(&press);

    assert(deck_core_test_get_deck_state(CTRL_DECK_1).censor_active);
    assert(audio_engine_stub_censor_begin_count[CTRL_DECK_1] == 1);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 0);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_1] == 5000);
    assert(control_link_stub_last_led_state(LED_CENSOR, CTRL_DECK_1) == 1);

    ctrl_event_t release = deck_ext_action(CTRL_DECK_1, CTRL_DECK_EXT_ACTION_CENSOR, false);
    deck_core_test_apply_event(&release);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_1).censor_active);
    assert(audio_engine_stub_censor_end_count[CTRL_DECK_1] == 1);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 0);
    assert(control_link_stub_last_led_state(LED_CENSOR, CTRL_DECK_1) == 0);
}

static void test_censor_is_rejected_for_paused_deck(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    control_link_stub_reset_leds();
    audio_engine_stub_deck_playing[CTRL_DECK_2] = false;
    audio_engine_stub_deck_position_ms[CTRL_DECK_2] = 3000;

    ctrl_event_t press = deck_ext_action(CTRL_DECK_2, CTRL_DECK_EXT_ACTION_CENSOR, true);
    deck_core_test_apply_event(&press);

    assert(!deck_core_test_get_deck_state(CTRL_DECK_2).censor_active);
    assert(audio_engine_stub_censor_begin_count[CTRL_DECK_2] == 1);
    assert(audio_engine_stub_censor_end_count[CTRL_DECK_2] == 0);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_2] == 0);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_2] == 3000);
    assert(control_link_stub_last_led_state(LED_CENSOR, CTRL_DECK_2) != 1);
}

static void test_smart_buttons_toggle_audio_state_and_leds(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    control_link_stub_reset_leds();

    ctrl_event_t smart_cfx_press = {
        .type = CTRL_EV_BUTTON,
        .id = CTRL_ID_SMART_CFX,
        .value = 1,
    };
    ctrl_event_t smart_cfx_release = smart_cfx_press;
    smart_cfx_release.value = 0;
    ctrl_event_t smart_fader_press = {
        .type = CTRL_EV_BUTTON,
        .id = CTRL_ID_SMART_FADER,
        .value = 1,
    };

    deck_core_test_apply_event(&smart_cfx_press);
    assert(audio_engine_stub_smart_cfx_enabled);
    assert(control_link_stub_last_led_state(LED_SMART_CFX, CTRL_DECK_1) == 1);

    deck_core_test_apply_event(&smart_cfx_release);
    assert(audio_engine_stub_smart_cfx_enabled);
    assert(control_link_stub_last_led_state(LED_SMART_CFX, CTRL_DECK_1) == 1);

    deck_core_test_apply_event(&smart_cfx_press);
    assert(!audio_engine_stub_smart_cfx_enabled);
    assert(control_link_stub_last_led_state(LED_SMART_CFX, CTRL_DECK_1) == 0);

    deck_core_test_apply_event(&smart_fader_press);
    assert(audio_engine_stub_smart_fader_enabled);
    assert(control_link_stub_last_led_state(LED_SMART_FADER, CTRL_DECK_1) == 1);
}

static void test_shifted_smart_buttons_are_noop_placeholders(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    control_link_stub_reset_leds();

    audio_engine_stub_smart_cfx_enabled = true;
    audio_engine_stub_smart_fader_enabled = true;

    ctrl_event_t smart_cfx_shift_press = {
        .type = CTRL_EV_BUTTON,
        .id = CTRL_ID_SMART_CFX_SHIFT,
        .value = 1,
    };
    ctrl_event_t smart_cfx_shift_release = smart_cfx_shift_press;
    smart_cfx_shift_release.value = 0;
    ctrl_event_t smart_fader_shift_press = {
        .type = CTRL_EV_BUTTON,
        .id = CTRL_ID_SMART_FADER_SHIFT,
        .value = 1,
    };
    ctrl_event_t smart_fader_shift_release = smart_fader_shift_press;
    smart_fader_shift_release.value = 0;

    deck_core_test_apply_event(&smart_cfx_shift_press);
    deck_core_test_apply_event(&smart_cfx_shift_release);
    deck_core_test_apply_event(&smart_fader_shift_press);
    deck_core_test_apply_event(&smart_fader_shift_release);

    assert(audio_engine_stub_smart_cfx_enabled);
    assert(audio_engine_stub_smart_fader_enabled);
    assert(control_link_stub_led_count == 0);
    assert(s_load_calls[CTRL_DECK_1] == 0);
    assert(s_load_calls[CTRL_DECK_2] == 0);
    assert(s_toggle_library_view_calls == 0);
}

static void test_beat_fx_defaults_and_state_controls(void)
{
    deck_core_test_reset();

    deck_core_beat_fx_state_t state = deck_core_test_get_beat_fx_state();
    assert(state.effect == DECK_CORE_BEAT_FX_FILTER);
    assert(state.beat == DECK_CORE_BEAT_FX_BEAT_1);
    assert(state.target == CTRL_BEAT_FX_TARGET_BOTH);
    assert(state.depth == 64);
    assert(!state.enabled);

    ctrl_event_t next = beat_fx_button(CTRL_ID_BEAT_FX_SELECT_NEXT, 1);
    deck_core_test_apply_event(&next);
    state = deck_core_test_get_beat_fx_state();
    assert(state.effect == DECK_CORE_BEAT_FX_ECHO);

    ctrl_event_t prev = beat_fx_button(CTRL_ID_BEAT_FX_SELECT_PREV, 1);
    deck_core_test_apply_event(&prev);
    state = deck_core_test_get_beat_fx_state();
    assert(state.effect == DECK_CORE_BEAT_FX_FILTER);

    ctrl_event_t inc = beat_fx_button(CTRL_ID_BEAT_FX_BEAT_INC, 1);
    deck_core_test_apply_event(&inc);
    state = deck_core_test_get_beat_fx_state();
    assert(state.beat == DECK_CORE_BEAT_FX_BEAT_2);

    ctrl_event_t dec = beat_fx_button(CTRL_ID_BEAT_FX_BEAT_DEC, 1);
    deck_core_test_apply_event(&dec);
    deck_core_test_apply_event(&dec);
    state = deck_core_test_get_beat_fx_state();
    assert(state.beat == DECK_CORE_BEAT_FX_BEAT_1_2);

    ctrl_event_t target = beat_fx_button(CTRL_ID_BEAT_FX_TARGET, CTRL_BEAT_FX_TARGET_CH2);
    deck_core_test_apply_event(&target);
    state = deck_core_test_get_beat_fx_state();
    assert(state.target == CTRL_BEAT_FX_TARGET_CH2);

    ctrl_event_t depth = beat_fx_depth(127);
    deck_core_test_apply_event(&depth);
    state = deck_core_test_get_beat_fx_state();
    assert(state.depth == 127);
}

static void test_beat_fx_flanger_cycles_and_syncs_to_audio_engine(void)
{
    deck_core_test_reset();

    /* FILTER -> ECHO -> FLANGER on the select-next cycle. */
    ctrl_event_t next = beat_fx_button(CTRL_ID_BEAT_FX_SELECT_NEXT, 1);
    deck_core_test_apply_event(&next);
    deck_core_test_apply_event(&next);
    deck_core_beat_fx_state_t state = deck_core_test_get_beat_fx_state();
    assert(state.effect == DECK_CORE_BEAT_FX_FLANGER);

    ctrl_event_t on = beat_fx_button(CTRL_ID_BEAT_FX_ON, 1);
    deck_core_test_apply_event(&on);

    assert(audio_engine_stub_beat_fx_flanger_enabled);
    assert(audio_engine_stub_beat_fx_flanger_target == (int)CTRL_BEAT_FX_TARGET_BOTH);
    assert(audio_engine_stub_beat_fx_flanger_depth == 64);
    /* 1 beat at the 120 BPM fallback = 500 ms LFO period. */
    assert(audio_engine_stub_beat_fx_flanger_period_ms == 500u);
    /* The other effects stay off while the flanger is selected. */
    assert(!audio_engine_stub_beat_fx_filter_enabled);
    assert(!audio_engine_stub_beat_fx_echo_enabled);
    assert(!audio_engine_stub_beat_fx_delay_enabled);

    ctrl_event_t off = beat_fx_button(CTRL_ID_BEAT_FX_ON, 1);
    deck_core_test_apply_event(&off);
    assert(!audio_engine_stub_beat_fx_flanger_enabled);
}

static void test_beat_fx_selector_cycles_through_delay_without_none(void)
{
    deck_core_test_reset();

    ctrl_event_t next = beat_fx_button(CTRL_ID_BEAT_FX_SELECT_NEXT, 1);
    ctrl_event_t prev = beat_fx_button(CTRL_ID_BEAT_FX_SELECT_PREV, 1);

    deck_core_test_apply_event(&next);
    assert(deck_core_test_get_beat_fx_state().effect == DECK_CORE_BEAT_FX_ECHO);
    deck_core_test_apply_event(&next);
    assert(deck_core_test_get_beat_fx_state().effect == DECK_CORE_BEAT_FX_FLANGER);
    deck_core_test_apply_event(&next);
    assert(deck_core_test_get_beat_fx_state().effect == DECK_CORE_BEAT_FX_DELAY);
    deck_core_test_apply_event(&next);
    assert(deck_core_test_get_beat_fx_state().effect == DECK_CORE_BEAT_FX_FILTER);

    deck_core_test_apply_event(&prev);
    assert(deck_core_test_get_beat_fx_state().effect == DECK_CORE_BEAT_FX_DELAY);
    deck_core_test_apply_event(&prev);
    assert(deck_core_test_get_beat_fx_state().effect == DECK_CORE_BEAT_FX_FLANGER);
    deck_core_test_apply_event(&prev);
    assert(deck_core_test_get_beat_fx_state().effect == DECK_CORE_BEAT_FX_ECHO);
    deck_core_test_apply_event(&prev);
    assert(deck_core_test_get_beat_fx_state().effect == DECK_CORE_BEAT_FX_FILTER);
}

static void test_beat_fx_public_snapshot_matches_state_controls(void)
{
    deck_core_test_reset();

    ctrl_event_t target = beat_fx_button(CTRL_ID_BEAT_FX_TARGET, CTRL_BEAT_FX_TARGET_CH1);
    ctrl_event_t depth = beat_fx_depth(42);
    ctrl_event_t on = beat_fx_button(CTRL_ID_BEAT_FX_ON, 1);
    deck_core_test_apply_event(&target);
    deck_core_test_apply_event(&depth);
    deck_core_test_apply_event(&on);

    deck_core_beat_fx_state_t state = deck_core_get_beat_fx_state();
    assert(state.effect == DECK_CORE_BEAT_FX_FILTER);
    assert(state.beat == DECK_CORE_BEAT_FX_BEAT_1);
    assert(state.target == CTRL_BEAT_FX_TARGET_CH1);
    assert(state.depth == 42);
    assert(state.enabled);
}

static void test_shifted_beat_fx_beat_buttons_step_by_two_and_saturate(void)
{
    deck_core_test_reset();

    ctrl_event_t inc_shift = beat_fx_button(CTRL_ID_BEAT_FX_BEAT_INC_SHIFT, 1);
    deck_core_test_apply_event(&inc_shift);
    assert(deck_core_test_get_beat_fx_state().beat == DECK_CORE_BEAT_FX_BEAT_4);
    deck_core_test_apply_event(&inc_shift);
    assert(deck_core_test_get_beat_fx_state().beat == DECK_CORE_BEAT_FX_BEAT_4);

    ctrl_event_t dec_shift = beat_fx_button(CTRL_ID_BEAT_FX_BEAT_DEC_SHIFT, 1);
    deck_core_test_apply_event(&dec_shift);
    assert(deck_core_test_get_beat_fx_state().beat == DECK_CORE_BEAT_FX_BEAT_1);
    deck_core_test_apply_event(&dec_shift);
    assert(deck_core_test_get_beat_fx_state().beat == DECK_CORE_BEAT_FX_BEAT_1_4);
    deck_core_test_apply_event(&dec_shift);
    assert(deck_core_test_get_beat_fx_state().beat == DECK_CORE_BEAT_FX_BEAT_1_4);
}

static void test_shifted_beat_fx_beat_button_release_does_not_change_state(void)
{
    deck_core_test_reset();

    ctrl_event_t release_inc = beat_fx_button(CTRL_ID_BEAT_FX_BEAT_INC_SHIFT, 0);
    deck_core_test_apply_event(&release_inc);
    assert(deck_core_test_get_beat_fx_state().beat == DECK_CORE_BEAT_FX_BEAT_1);

    ctrl_event_t inc_shift = beat_fx_button(CTRL_ID_BEAT_FX_BEAT_INC_SHIFT, 1);
    ctrl_event_t release_dec = beat_fx_button(CTRL_ID_BEAT_FX_BEAT_DEC_SHIFT, 0);
    deck_core_test_apply_event(&inc_shift);
    deck_core_test_apply_event(&release_dec);
    assert(deck_core_test_get_beat_fx_state().beat == DECK_CORE_BEAT_FX_BEAT_4);
}

static void test_beat_fx_on_toggles_on_press_only_and_clear_resets(void)
{
    deck_core_test_reset();
    control_link_stub_reset_leds();

    ctrl_event_t on = beat_fx_button(CTRL_ID_BEAT_FX_ON, 1);
    ctrl_event_t release = beat_fx_button(CTRL_ID_BEAT_FX_ON, 0);
    deck_core_test_apply_event(&on);
    assert(deck_core_test_get_beat_fx_state().enabled);
    assert(control_link_stub_last_led_state(LED_BEAT_FX_ON, CTRL_DECK_1) == 1);
    deck_core_test_apply_event(&release);
    assert(deck_core_test_get_beat_fx_state().enabled);
    assert(control_link_stub_last_led_state(LED_BEAT_FX_ON, CTRL_DECK_1) == 1);
    deck_core_test_apply_event(&on);
    assert(!deck_core_test_get_beat_fx_state().enabled);
    assert(control_link_stub_last_led_state(LED_BEAT_FX_ON, CTRL_DECK_1) == 0);

    ctrl_event_t next = beat_fx_button(CTRL_ID_BEAT_FX_SELECT_NEXT, 1);
    ctrl_event_t depth = beat_fx_depth(12);
    ctrl_event_t target = beat_fx_button(CTRL_ID_BEAT_FX_TARGET, CTRL_BEAT_FX_TARGET_CH1);
    ctrl_event_t clear = beat_fx_button(CTRL_ID_BEAT_FX_CLEAR, 1);
    deck_core_test_apply_event(&next);
    deck_core_test_apply_event(&depth);
    deck_core_test_apply_event(&target);
    deck_core_test_apply_event(&on);
    deck_core_test_apply_event(&clear);

    deck_core_beat_fx_state_t state = deck_core_test_get_beat_fx_state();
    assert(state.effect == DECK_CORE_BEAT_FX_FILTER);
    assert(state.beat == DECK_CORE_BEAT_FX_BEAT_1);
    assert(state.target == CTRL_BEAT_FX_TARGET_BOTH);
    assert(state.depth == 64);
    assert(!state.enabled);
    assert(control_link_stub_last_led_state(LED_BEAT_FX_ON, CTRL_DECK_1) == 0);
}

static void test_beat_fx_filter_state_updates_audio_engine(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t target = beat_fx_button(CTRL_ID_BEAT_FX_TARGET, CTRL_BEAT_FX_TARGET_CH2);
    ctrl_event_t depth = beat_fx_depth(127);
    ctrl_event_t on = beat_fx_button(CTRL_ID_BEAT_FX_ON, 1);
    deck_core_test_apply_event(&target);
    deck_core_test_apply_event(&depth);
    deck_core_test_apply_event(&on);

    assert(audio_engine_stub_beat_fx_filter_set_count > 0);
    assert(audio_engine_stub_beat_fx_filter_target == AUDIO_ENGINE_BEAT_FX_TARGET_CH2);
    assert(audio_engine_stub_beat_fx_filter_depth == 127);
    assert(audio_engine_stub_beat_fx_filter_enabled);

    ctrl_event_t clear = beat_fx_button(CTRL_ID_BEAT_FX_CLEAR, 1);
    deck_core_test_apply_event(&clear);
    assert(audio_engine_stub_beat_fx_filter_target == AUDIO_ENGINE_BEAT_FX_TARGET_BOTH);
    assert(audio_engine_stub_beat_fx_filter_depth == 64);
    assert(!audio_engine_stub_beat_fx_filter_enabled);
}

static void test_beat_fx_echo_state_updates_audio_engine(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t next = beat_fx_button(CTRL_ID_BEAT_FX_SELECT_NEXT, 1);
    ctrl_event_t target = beat_fx_button(CTRL_ID_BEAT_FX_TARGET, CTRL_BEAT_FX_TARGET_CH1);
    ctrl_event_t beat_inc = beat_fx_button(CTRL_ID_BEAT_FX_BEAT_INC, 1);
    ctrl_event_t depth = beat_fx_depth(96);
    ctrl_event_t on = beat_fx_button(CTRL_ID_BEAT_FX_ON, 1);

    deck_core_test_apply_event(&next);
    deck_core_test_apply_event(&target);
    deck_core_test_apply_event(&beat_inc);
    deck_core_test_apply_event(&depth);
    deck_core_test_apply_event(&on);

    assert(audio_engine_stub_beat_fx_echo_set_count > 0);
    assert(audio_engine_stub_beat_fx_echo_target == AUDIO_ENGINE_BEAT_FX_TARGET_CH1);
    assert(audio_engine_stub_beat_fx_echo_depth == 96);
    assert(audio_engine_stub_beat_fx_echo_delay_ms == 1000);
    assert(audio_engine_stub_beat_fx_echo_enabled);
    assert(!audio_engine_stub_beat_fx_filter_enabled);
    assert(!audio_engine_stub_beat_fx_delay_enabled);
    assert(!audio_engine_stub_beat_fx_flanger_enabled);

    ctrl_event_t clear = beat_fx_button(CTRL_ID_BEAT_FX_CLEAR, 1);
    deck_core_test_apply_event(&clear);
    assert(!audio_engine_stub_beat_fx_echo_enabled);
}

static void test_beat_fx_delay_state_updates_audio_engine(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t next = beat_fx_button(CTRL_ID_BEAT_FX_SELECT_NEXT, 1);
    ctrl_event_t target = beat_fx_button(CTRL_ID_BEAT_FX_TARGET, CTRL_BEAT_FX_TARGET_CH2);
    ctrl_event_t beat_inc = beat_fx_button(CTRL_ID_BEAT_FX_BEAT_INC, 1);
    ctrl_event_t depth = beat_fx_depth(101);
    ctrl_event_t on = beat_fx_button(CTRL_ID_BEAT_FX_ON, 1);

    /* FILTER -> ECHO -> FLANGER -> DELAY. */
    deck_core_test_apply_event(&next);
    deck_core_test_apply_event(&next);
    deck_core_test_apply_event(&next);
    deck_core_test_apply_event(&target);
    deck_core_test_apply_event(&beat_inc);
    deck_core_test_apply_event(&depth);
    deck_core_test_apply_event(&on);

    assert(deck_core_test_get_beat_fx_state().effect == DECK_CORE_BEAT_FX_DELAY);
    assert(audio_engine_stub_beat_fx_delay_set_count > 0);
    assert(audio_engine_stub_beat_fx_delay_target == AUDIO_ENGINE_BEAT_FX_TARGET_CH2);
    assert(audio_engine_stub_beat_fx_delay_depth == 101);
    /* 2 beats at the 120 BPM fallback = 1000 ms. */
    assert(audio_engine_stub_beat_fx_delay_delay_ms == 1000u);
    assert(audio_engine_stub_beat_fx_delay_enabled);
    assert(!audio_engine_stub_beat_fx_filter_enabled);
    assert(!audio_engine_stub_beat_fx_echo_enabled);
    assert(!audio_engine_stub_beat_fx_flanger_enabled);

    /* Switching to FILTER keeps Beat FX on, but disables the DELAY path. */
    deck_core_test_apply_event(&next);
    assert(deck_core_test_get_beat_fx_state().effect == DECK_CORE_BEAT_FX_FILTER);
    assert(audio_engine_stub_beat_fx_filter_enabled);
    assert(!audio_engine_stub_beat_fx_echo_enabled);
    assert(!audio_engine_stub_beat_fx_flanger_enabled);
    assert(!audio_engine_stub_beat_fx_delay_enabled);
}

static void test_beat_fx_echo_delay_uses_target_deck_bpm(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    publish_loaded_bpm(CTRL_DECK_1, 100);

    ctrl_event_t next = beat_fx_button(CTRL_ID_BEAT_FX_SELECT_NEXT, 1);
    ctrl_event_t target = beat_fx_button(CTRL_ID_BEAT_FX_TARGET, CTRL_BEAT_FX_TARGET_CH1);
    ctrl_event_t depth = beat_fx_depth(96);
    ctrl_event_t on = beat_fx_button(CTRL_ID_BEAT_FX_ON, 1);

    deck_core_test_apply_event(&next);
    deck_core_test_apply_event(&target);
    deck_core_test_apply_event(&depth);
    deck_core_test_apply_event(&on);

    assert(audio_engine_stub_beat_fx_echo_set_count > 0);
    assert(audio_engine_stub_beat_fx_echo_target == AUDIO_ENGINE_BEAT_FX_TARGET_CH1);
    assert(audio_engine_stub_beat_fx_echo_delay_ms == 600);
    assert(audio_engine_stub_beat_fx_echo_enabled);
}

static void test_active_beat_fx_echo_resyncs_on_normal_beat_buttons(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t next = beat_fx_button(CTRL_ID_BEAT_FX_SELECT_NEXT, 1);
    ctrl_event_t target = beat_fx_button(CTRL_ID_BEAT_FX_TARGET, CTRL_BEAT_FX_TARGET_CH1);
    ctrl_event_t on = beat_fx_button(CTRL_ID_BEAT_FX_ON, 1);
    ctrl_event_t beat_inc = beat_fx_button(CTRL_ID_BEAT_FX_BEAT_INC, 1);
    ctrl_event_t beat_dec = beat_fx_button(CTRL_ID_BEAT_FX_BEAT_DEC, 1);

    deck_core_test_apply_event(&next);
    deck_core_test_apply_event(&target);
    deck_core_test_apply_event(&on);

    assert(audio_engine_stub_beat_fx_echo_enabled);
    assert(audio_engine_stub_beat_fx_echo_delay_ms == 500);
    int set_count_after_on = audio_engine_stub_beat_fx_echo_set_count;

    deck_core_test_apply_event(&beat_inc);
    assert(audio_engine_stub_beat_fx_echo_set_count > set_count_after_on);
    assert(audio_engine_stub_beat_fx_echo_delay_ms == 1000);
    int set_count_after_inc = audio_engine_stub_beat_fx_echo_set_count;

    deck_core_test_apply_event(&beat_dec);
    assert(audio_engine_stub_beat_fx_echo_set_count > set_count_after_inc);
    assert(audio_engine_stub_beat_fx_echo_delay_ms == 500);
}

static void test_duplicate_flx4_connected_state_does_not_resend_forced_snapshot(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    control_link_stub_reset_leds();

    ctrl_event_t connected = flx4_connection_state(CTRL_FLX4_CONNECTED);

    deck_core_test_apply_event(&connected);
    int first_snapshot_led_count = control_link_stub_led_count;
    assert(first_snapshot_led_count > 0);

    deck_core_test_apply_event(&connected);
    assert(control_link_stub_led_count == first_snapshot_led_count);
}

static void test_flx4_disconnect_forces_platter_release(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t play = deck_button(CTRL_ID_DECK1_PLAY);
    ctrl_event_t touch_down = {
        .type = CTRL_EV_BUTTON, .id = CTRL_ID_DECK1_JOG_TOUCH, .value = 1 };
    ctrl_event_t disconnected = flx4_connection_state(CTRL_FLX4_DISCONNECTED);
    deck_core_test_apply_event(&play);
    deck_core_test_apply_event(&touch_down);
    deck_core_test_apply_event(&disconnected);

#if CONFIG_AUDIO_SCRATCH_ENABLED
    assert(audio_engine_stub_scratch_begin_count[CTRL_DECK_1] == 1);
    assert(audio_engine_stub_scratch_end_count[CTRL_DECK_1] == 1);
#else
    assert(audio_engine_stub_hold_set_count[CTRL_DECK_1] == 2);
    assert(!audio_engine_stub_hold[CTRL_DECK_1]);
#endif
}

static void test_loop_in_marker_publishes_loop_in_led_before_loop_out(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    control_link_stub_reset_leds();
    audio_engine_stub_deck_position_ms[CTRL_DECK_2] = 1000;

    ctrl_event_t loop_in = deck_button(CTRL_ID_DECK2_LOOP_IN);
    deck_core_test_apply_event(&loop_in);

    assert(control_link_stub_led_count > 0);
    assert(!audio_engine_stub_loop_active[CTRL_DECK_2]);
    assert(audio_engine_stub_loop_set_count[CTRL_DECK_2] == 0);
    assert(control_link_stub_last_led_state(LED_LOOP_IN, CTRL_DECK_2) == 1);
    assert(control_link_stub_last_led_state(LED_LOOP_OUT, CTRL_DECK_2) == 0);
}

static void test_reloop_exit_clears_and_restores_last_requested_deck_loop(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 500;

    ctrl_event_t loop_in = deck_button(CTRL_ID_DECK1_LOOP_IN);
    ctrl_event_t loop_out = deck_button(CTRL_ID_DECK1_LOOP_OUT);
    ctrl_event_t reloop_exit = deck_button(CTRL_ID_DECK1_RELOOP_EXIT);

    deck_core_test_apply_event(&loop_in);
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 2500;
    deck_core_test_apply_event(&loop_out);
    deck_core_test_apply_event(&reloop_exit);

    assert(!audio_engine_stub_loop_active[CTRL_DECK_1]);
    assert(audio_engine_stub_loop_clear_count[CTRL_DECK_1] == 1);

    deck_core_test_apply_event(&reloop_exit);

    assert(audio_engine_stub_loop_active[CTRL_DECK_1]);
    assert(audio_engine_stub_loop_start_ms[CTRL_DECK_1] == 500);
    assert(audio_engine_stub_loop_end_ms[CTRL_DECK_1] == 2500);
    assert(audio_engine_stub_loop_set_count[CTRL_DECK_1] == 2);
}

static void test_loop_halve_and_double_resize_active_loop(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    audio_engine_stub_loop_active[CTRL_DECK_2] = true;
    audio_engine_stub_loop_start_ms[CTRL_DECK_2] = 1000;
    audio_engine_stub_loop_end_ms[CTRL_DECK_2] = 5000;

    ctrl_event_t halve = deck_button(CTRL_ID_DECK2_LOOP_HALVE);
    ctrl_event_t double_loop = deck_button(CTRL_ID_DECK2_LOOP_DOUBLE);

    deck_core_test_apply_event(&halve);

    assert(audio_engine_stub_loop_start_ms[CTRL_DECK_2] == 1000);
    assert(audio_engine_stub_loop_end_ms[CTRL_DECK_2] == 3000);
    assert(audio_engine_stub_loop_set_count[CTRL_DECK_2] == 1);

    deck_core_test_apply_event(&double_loop);

    assert(audio_engine_stub_loop_start_ms[CTRL_DECK_2] == 1000);
    assert(audio_engine_stub_loop_end_ms[CTRL_DECK_2] == 5000);
    assert(audio_engine_stub_loop_set_count[CTRL_DECK_2] == 2);
}

static void test_loop_size_encoder_resizes_active_loop(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    audio_engine_stub_loop_active[CTRL_DECK_1] = true;
    audio_engine_stub_loop_start_ms[CTRL_DECK_1] = 1000;
    audio_engine_stub_loop_end_ms[CTRL_DECK_1] = 5000;

    ctrl_event_t halve = deck_encoder(CTRL_ID_DECK1_LOOP_SIZE, -1);
    ctrl_event_t double_loop = deck_encoder(CTRL_ID_DECK1_LOOP_SIZE, 2);
    ctrl_event_t idle = deck_encoder(CTRL_ID_DECK1_LOOP_SIZE, 0);

    deck_core_test_apply_event(&halve);
    assert(audio_engine_stub_loop_end_ms[CTRL_DECK_1] == 3000);
    assert(audio_engine_stub_loop_set_count[CTRL_DECK_1] == 1);
    deck_core_test_apply_event(&idle);
    assert(audio_engine_stub_loop_set_count[CTRL_DECK_1] == 1);
    deck_core_test_apply_event(&double_loop);
    assert(audio_engine_stub_loop_end_ms[CTRL_DECK_1] == 9000);
    assert(audio_engine_stub_loop_set_count[CTRL_DECK_1] == 3);
}

static void test_beat_loop_pad_sets_loop_on_requested_deck(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    publish_loaded_bpm(CTRL_DECK_2, 120);
    audio_engine_stub_deck_position_ms[CTRL_DECK_2] = 10000;

    ctrl_event_t pad6 = deck_button(CTRL_ID_DECK2_PAD_ACTION);
    pad6.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_BEAT_LOOP, 5, false, true);
    deck_core_test_apply_event(&pad6);

    assert(!audio_engine_stub_loop_active[CTRL_DECK_1]);
    assert(audio_engine_stub_loop_active[CTRL_DECK_2]);
    assert(audio_engine_stub_loop_start_ms[CTRL_DECK_2] == 10000);
    assert(audio_engine_stub_loop_end_ms[CTRL_DECK_2] == 10500);
    assert(audio_engine_stub_loop_set_count[CTRL_DECK_2] == 1);
}

static void test_beat_loop_pad_maps_pad_index_to_loop_length(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    publish_loaded_bpm(CTRL_DECK_1, 120);
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 20000;

    ctrl_event_t pad5 = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    pad5.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_BEAT_LOOP, 4, false, true);
    deck_core_test_apply_event(&pad5);
    assert(audio_engine_stub_loop_start_ms[CTRL_DECK_1] == 20000);
    assert(audio_engine_stub_loop_end_ms[CTRL_DECK_1] == 20250);

    ctrl_event_t pad8 = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    pad8.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_BEAT_LOOP, 7, false, true);
    deck_core_test_apply_event(&pad8);
    assert(audio_engine_stub_loop_start_ms[CTRL_DECK_1] == 20000);
    assert(audio_engine_stub_loop_end_ms[CTRL_DECK_1] == 22000);
    assert(audio_engine_stub_loop_set_count[CTRL_DECK_1] == 2);
}

static void test_beat_loop_pad_led_tracks_pad_at_non_120_bpm(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    control_link_stub_reset_leds();
    publish_loaded_bpm(CTRL_DECK_1, 100);
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 20000;

    ctrl_event_t mode = deck_button(CTRL_ID_DECK1_PAD_MODE_BEAT_LOOP);
    deck_core_test_apply_event(&mode);
    control_link_stub_reset_leds();

    ctrl_event_t pad6 = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    pad6.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_BEAT_LOOP, 5, false, true);
    deck_core_test_apply_event(&pad6);

    assert(audio_engine_stub_loop_start_ms[CTRL_DECK_1] == 20000);
    assert(audio_engine_stub_loop_end_ms[CTRL_DECK_1] == 20600);
    assert(control_link_stub_last_led_state(LED_BEAT_LOOP_PAD_6, CTRL_DECK_1) == 1);
}

static void test_beat_loop_release_event_does_not_set_loop(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    publish_loaded_bpm(CTRL_DECK_1, 120);
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 20000;

    ctrl_event_t release = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    release.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_BEAT_LOOP, 5, false, false);
    deck_core_test_apply_event(&release);

    assert(audio_engine_stub_loop_set_count[CTRL_DECK_1] == 0);
    assert(!audio_engine_stub_loop_active[CTRL_DECK_1]);
}

static void test_shifted_beat_loop_release_restores_previous_loop(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    publish_loaded_bpm(CTRL_DECK_2, 120);
    audio_engine_stub_deck_position_ms[CTRL_DECK_2] = 10000;
    audio_engine_stub_loop_active[CTRL_DECK_2] = true;
    audio_engine_stub_loop_start_ms[CTRL_DECK_2] = 2000;
    audio_engine_stub_loop_end_ms[CTRL_DECK_2] = 4000;

    ctrl_event_t press = deck_button(CTRL_ID_DECK2_PAD_ACTION);
    press.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_BEAT_LOOP, 5, true, true);
    deck_core_test_apply_event(&press);

    assert(audio_engine_stub_loop_active[CTRL_DECK_2]);
    assert(audio_engine_stub_loop_start_ms[CTRL_DECK_2] == 10000);
    assert(audio_engine_stub_loop_end_ms[CTRL_DECK_2] == 10500);

    ctrl_event_t release = deck_button(CTRL_ID_DECK2_PAD_ACTION);
    release.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_BEAT_LOOP, 5, true, false);
    deck_core_test_apply_event(&release);

    assert(audio_engine_stub_loop_active[CTRL_DECK_2]);
    assert(audio_engine_stub_loop_start_ms[CTRL_DECK_2] == 2000);
    assert(audio_engine_stub_loop_end_ms[CTRL_DECK_2] == 4000);
}

static void test_shifted_beat_loop_release_clears_when_no_previous_loop(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    publish_loaded_bpm(CTRL_DECK_1, 120);
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 30000;

    ctrl_event_t press = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    press.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_BEAT_LOOP, 7, true, true);
    deck_core_test_apply_event(&press);

    assert(audio_engine_stub_loop_active[CTRL_DECK_1]);
    assert(audio_engine_stub_loop_start_ms[CTRL_DECK_1] == 30000);
    assert(audio_engine_stub_loop_end_ms[CTRL_DECK_1] == 32000);

    ctrl_event_t release = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    release.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_BEAT_LOOP, 7, true, false);
    deck_core_test_apply_event(&release);

    assert(!audio_engine_stub_loop_active[CTRL_DECK_1]);
    assert(audio_engine_stub_loop_clear_count[CTRL_DECK_1] == 1);
}

static void test_pad_mode_buttons_update_requested_deck_mode(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t deck1_mode = deck_button(CTRL_ID_DECK1_PAD_MODE_BEAT_LOOP);
    ctrl_event_t deck2_mode = deck_button(CTRL_ID_DECK2_PAD_MODE_BEAT_JUMP);
    deck_core_test_apply_event(&deck1_mode);
    deck_core_test_apply_event(&deck2_mode);

    assert(deck_core_test_get_deck_state(CTRL_DECK_1).perf_mode == PERF_MODE_BEAT_LOOP);
    assert(deck_core_test_get_deck_state(CTRL_DECK_2).perf_mode == PERF_MODE_BEAT_JUMP);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).pad_mode == CTRL_PAD_MODE_BEAT_LOOP);
    assert(deck_core_test_get_deck_state(CTRL_DECK_2).pad_mode == CTRL_PAD_MODE_BEAT_JUMP);
}

static void test_out_of_scope_pad_mode_buttons_are_ignored(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t deck1_pad_fx = deck_button(CTRL_ID_DECK1_PAD_MODE_PAD_FX1);
    ctrl_event_t deck2_sampler = deck_button(CTRL_ID_DECK2_PAD_MODE_SAMPLER);
    ctrl_event_t deck1_keyboard = deck_button(CTRL_ID_DECK1_PAD_MODE_KEYBOARD);
    ctrl_event_t deck2_key_shift = deck_button(CTRL_ID_DECK2_PAD_MODE_KEY_SHIFT);

    deck_core_test_apply_event(&deck1_pad_fx);
    deck_core_test_apply_event(&deck2_sampler);
    deck_core_test_apply_event(&deck1_keyboard);
    deck_core_test_apply_event(&deck2_key_shift);

    assert(deck_core_test_get_deck_state(CTRL_DECK_1).perf_mode == PERF_MODE_HOT_CUE);
    assert(deck_core_test_get_deck_state(CTRL_DECK_2).perf_mode == PERF_MODE_HOT_CUE);
    assert(deck_core_test_get_deck_state(CTRL_DECK_1).pad_mode == CTRL_PAD_MODE_PAD_FX1);
    assert(deck_core_test_get_deck_state(CTRL_DECK_2).pad_mode == CTRL_PAD_MODE_HOT_CUE);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_1).playing);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_2).playing);
    assert(!audio_engine_stub_deck_playing[CTRL_DECK_1]);
    assert(!audio_engine_stub_deck_playing[CTRL_DECK_2]);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 0);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_2] == 0);
}

static void test_pad_action_is_consumed_without_transport_side_effects(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t pad = deck_button(CTRL_ID_DECK2_PAD_ACTION);
    pad.value = CTRL_PAD_ACTION_VALUE(PERF_MODE_HOT_CUE, 2, true, true);

    deck_core_test_apply_event(&pad);

    assert(!deck_core_test_get_deck_state(CTRL_DECK_2).playing);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_2] == 0);

    pad.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_SAMPLER, 4, false, true);
    assert(CTRL_PAD_ACTION_MODE(pad.value) == CTRL_PAD_MODE_SAMPLER);
    assert(CTRL_PAD_ACTION_PAD(pad.value) == 4);
    assert(CTRL_PAD_ACTION_PRESSED(pad.value));
    assert(!CTRL_PAD_ACTION_SHIFTED(pad.value));
}

static void test_pad_fx1_pad_action_routes_to_audio_engine(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t mode = deck_button(CTRL_ID_DECK1_PAD_MODE_PAD_FX1);
    deck_core_test_apply_event(&mode);

    ctrl_event_t press = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    press.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_PAD_FX1, 2, false, true);
    deck_core_test_apply_event(&press);

    assert(audio_engine_stub_pad_fx_set_count == 1);
    assert(audio_engine_stub_pad_fx_deck == CTRL_DECK_1);
    assert(audio_engine_stub_pad_fx_mode == AUDIO_PAD_FX_MODE_PAD_FX1);
    assert(audio_engine_stub_pad_fx_pad == 2);
    assert(audio_engine_stub_pad_fx_active);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_1).playing);

    ctrl_event_t release = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    release.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_PAD_FX1, 2, false, false);
    deck_core_test_apply_event(&release);

    assert(audio_engine_stub_pad_fx_set_count == 2);
    assert(audio_engine_stub_pad_fx_deck == CTRL_DECK_1);
    assert(audio_engine_stub_pad_fx_mode == AUDIO_PAD_FX_MODE_PAD_FX1);
    assert(audio_engine_stub_pad_fx_pad == 2);
    assert(!audio_engine_stub_pad_fx_active);
}

static void test_pad_fx2_pad_action_routes_to_audio_engine(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    ctrl_event_t mode = deck_button(CTRL_ID_DECK2_PAD_MODE_PAD_FX2);
    deck_core_test_apply_event(&mode);

    ctrl_event_t press = deck_button(CTRL_ID_DECK2_PAD_ACTION);
    press.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_PAD_FX2, 3, true, true);
    deck_core_test_apply_event(&press);

    assert(audio_engine_stub_pad_fx_set_count == 1);
    assert(audio_engine_stub_pad_fx_deck == CTRL_DECK_2);
    assert(audio_engine_stub_pad_fx_mode == AUDIO_PAD_FX_MODE_PAD_FX2);
    assert(audio_engine_stub_pad_fx_pad == 3);
    assert(audio_engine_stub_pad_fx_active);
    assert(!deck_core_test_get_deck_state(CTRL_DECK_2).playing);
}

static void test_pad_fx_pad_action_updates_momentary_pad_led(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    control_link_stub_reset_leds();

    ctrl_event_t mode = deck_button(CTRL_ID_DECK1_PAD_MODE_PAD_FX1);
    deck_core_test_apply_event(&mode);
    control_link_stub_reset_leds();

    ctrl_event_t press = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    press.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_PAD_FX1, 2, false, true);
    deck_core_test_apply_event(&press);
    assert(control_link_stub_last_led_state(LED_PAD_FX1_PAD_3, CTRL_DECK_1) == 1);

    ctrl_event_t release = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    release.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_PAD_FX1, 2, false, false);
    deck_core_test_apply_event(&release);
    assert(control_link_stub_last_led_state(LED_PAD_FX1_PAD_3, CTRL_DECK_1) == 0);
}

static void test_hot_cue_pad_stores_empty_slot_at_requested_deck_position(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    clear_test_hot_cues();
    publish_loaded_track(CTRL_DECK_1, 1001u, 120u, NULL);
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 12345;

    ctrl_event_t pad = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    pad.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_HOT_CUE, 2, false, true);

    deck_core_test_apply_event(&pad);

    hot_cue_store_blob_t blob = {0};
    media_persistent_id_t id = persistent_id_for_key(1001u);
    assert(hot_cue_store_load(&id, &blob) == ESP_OK);
    assert((blob.valid_mask & (1u << 2)) != 0);
    assert(blob.slots[2].pos_ms == 12345);
    assert(blob.slots[2].end_ms == 0);
    assert(blob.slots[2].type == HOT_CUE_STORE_TYPE_SINGLE);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 0);
}

static void test_hot_cue_during_track_replace_cannot_use_previous_key(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    clear_test_hot_cues();
    publish_loaded_track(CTRL_DECK_1, 1001u, 120u, NULL);
    assert(deck_core_clear_loaded_track(CTRL_DECK_1, 1u) == ESP_OK);
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 23456u;

    ctrl_event_t pad = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    pad.value = CTRL_PAD_ACTION_VALUE(
        CTRL_PAD_MODE_HOT_CUE, 3, false, true);
    deck_core_test_apply_event(&pad);

    hot_cue_store_blob_t blob = {0};
    media_persistent_id_t id = persistent_id_for_key(1001u);
    assert(hot_cue_store_load(&id, &blob) == ESP_ERR_NOT_FOUND);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 0);
}

static void test_same_raw_track_key_on_two_media_keeps_hot_cues_isolated(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();

    const uint32_t shared_track_key = 4242u;
    media_persistent_id_t media_a = persistent_id_for_key(shared_track_key);
    media_persistent_id_t media_b = media_a;
    media_b.bytes[0] ^= 0x80u;
    assert(!media_persistent_id_equal(&media_a, &media_b));
    (void)hot_cue_store_clear(&media_a);
    (void)hot_cue_store_clear(&media_b);

    ctrl_event_t pad = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    pad.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_HOT_CUE, 0, false, true);

    publish_loaded_track_with_id(CTRL_DECK_1, shared_track_key,
                                 &media_a, 120u, NULL);
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 11111u;
    deck_core_test_apply_event(&pad);

    assert(deck_core_clear_loaded_track(CTRL_DECK_1, 1u) == ESP_OK);
    publish_loaded_track_with_id(CTRL_DECK_1, shared_track_key,
                                 &media_b, 120u, NULL);
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 22222u;
    deck_core_test_apply_event(&pad);

    hot_cue_store_blob_t blob_a = {0};
    hot_cue_store_blob_t blob_b = {0};
    assert(hot_cue_store_load(&media_a, &blob_a) == ESP_OK);
    assert(hot_cue_store_load(&media_b, &blob_b) == ESP_OK);
    assert(blob_a.valid_mask == 1u);
    assert(blob_b.valid_mask == 1u);
    assert(blob_a.slots[0].pos_ms == 11111u);
    assert(blob_b.slots[0].pos_ms == 22222u);
}

static void test_hot_cue_pad_set_and_clear_updates_pad_led(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    clear_test_hot_cues();
    control_link_stub_reset_leds();
    publish_loaded_track(CTRL_DECK_1, 1001u, 120u, NULL);
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 12345;

    ctrl_event_t set_pad = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    set_pad.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_HOT_CUE, 2, false, true);
    deck_core_test_apply_event(&set_pad);
    assert(control_link_stub_last_led_state(LED_HOT_CUE_PAD_3, CTRL_DECK_1) == 1);

    ctrl_event_t clear_pad = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    clear_pad.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_HOT_CUE, 2, true, true);
    deck_core_test_apply_event(&clear_pad);
    assert(control_link_stub_last_led_state(LED_HOT_CUE_PAD_3, CTRL_DECK_1) == 0);
}

static void test_hot_cue_pad_recalls_existing_slot_on_requested_deck(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    clear_test_hot_cues();
    publish_loaded_track(CTRL_DECK_2, 2002u, 120u, NULL);
    audio_engine_stub_deck_position_ms[CTRL_DECK_2] = 30000;

    hot_cue_store_blob_t blob = {0};
    blob.valid_mask = (1u << 4);
    blob.override_mask = (1u << 4);
    blob.slots[4].pos_ms = 5555;
    blob.slots[4].type = HOT_CUE_STORE_TYPE_SINGLE;
    media_persistent_id_t id = persistent_id_for_key(2002u);
    assert(hot_cue_store_save(&id, &blob) == ESP_OK);

    ctrl_event_t pad = deck_button(CTRL_ID_DECK2_PAD_ACTION);
    pad.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_HOT_CUE, 4, false, true);

    deck_core_test_apply_event(&pad);

    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 0);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_2] == 1);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_2] == 5555);
    assert(deck_core_test_get_deck_state(CTRL_DECK_2).position_ms == 5555);
}

static void test_shift_hot_cue_pad_clears_requested_slot(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    clear_test_hot_cues();
    publish_loaded_track(CTRL_DECK_1, 3003u, 120u, NULL);

    hot_cue_store_blob_t blob = {0};
    blob.valid_mask = (1u << 1) | (1u << 6);
    blob.override_mask = blob.valid_mask;
    blob.slots[1].pos_ms = 1111;
    blob.slots[1].type = HOT_CUE_STORE_TYPE_SINGLE;
    blob.slots[6].pos_ms = 6666;
    blob.slots[6].type = HOT_CUE_STORE_TYPE_SINGLE;
    media_persistent_id_t id = persistent_id_for_key(3003u);
    assert(hot_cue_store_save(&id, &blob) == ESP_OK);

    ctrl_event_t pad = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    pad.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_HOT_CUE, 1, true, true);

    deck_core_test_apply_event(&pad);

    hot_cue_store_blob_t loaded = {0};
    assert(hot_cue_store_load(&id, &loaded) == ESP_OK);
    assert((loaded.valid_mask & (1u << 1)) == 0);
    assert((loaded.valid_mask & (1u << 6)) != 0);
    assert(loaded.slots[1].pos_ms == 0);
    assert(loaded.slots[1].type == 0);
    assert(loaded.slots[6].pos_ms == 6666);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 0);
}

static anlz_beat_t s_beat_jump_beats[] = {
    {.time_ms = 1000, .beat_phase = 0, .bpm_x100 = 12000},
    {.time_ms = 2000, .beat_phase = 1, .bpm_x100 = 12000},
    {.time_ms = 3000, .beat_phase = 2, .bpm_x100 = 12000},
    {.time_ms = 4000, .beat_phase = 3, .bpm_x100 = 12000},
    {.time_ms = 5000, .beat_phase = 0, .bpm_x100 = 12000},
    {.time_ms = 6000, .beat_phase = 1, .bpm_x100 = 12000},
    {.time_ms = 7000, .beat_phase = 2, .bpm_x100 = 12000},
    {.time_ms = 8000, .beat_phase = 3, .bpm_x100 = 12000},
    {.time_ms = 9000, .beat_phase = 0, .bpm_x100 = 12000},
    {.time_ms = 10000, .beat_phase = 1, .bpm_x100 = 12000},
};

static anlz_metadata_t beat_jump_meta(void)
{
    return (anlz_metadata_t) {
        .beats = s_beat_jump_beats,
        .beat_count = (uint16_t)(sizeof(s_beat_jump_beats) / sizeof(s_beat_jump_beats[0])),
        .bpm = 120,
    };
}

static void test_beat_jump_buttons_seek_by_one_beat_on_requested_deck(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    static anlz_metadata_t meta;
    meta = beat_jump_meta();
    publish_loaded_track(CTRL_DECK_2, 2002u, 120u, &meta);
    audio_engine_stub_deck_position_ms[CTRL_DECK_2] = 4200;
    audio_engine_stub_deck_playing[CTRL_DECK_2] = true;

    ctrl_event_t back = deck_button(CTRL_ID_DECK2_BEAT_JUMP_BACK);
    ctrl_event_t forward = deck_button(CTRL_ID_DECK2_BEAT_JUMP_FORWARD);

    deck_core_test_apply_event(&back);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 0);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_2] == 1);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_2] == 3000);
    assert(deck_core_test_get_deck_state(CTRL_DECK_2).playing);

    deck_core_test_apply_event(&forward);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_2] == 2);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_2] == 4000);
    assert(deck_core_test_get_deck_state(CTRL_DECK_2).playing);
}

static void test_beat_jump_pad_maps_pad_index_to_jump_size(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    publish_loaded_bpm(CTRL_DECK_1, 120);
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 20000;

    ctrl_event_t pad4 = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    pad4.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_BEAT_JUMP, 3, false, true);
    deck_core_test_apply_event(&pad4);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 1);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_1] == 21000);

    ctrl_event_t pad5 = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    pad5.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_BEAT_JUMP, 4, false, true);
    deck_core_test_apply_event(&pad5);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 2);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_1] == 19000);
}

static void test_shifted_beat_jump_changes_global_size_page(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    publish_loaded_bpm(CTRL_DECK_1, 120);
    publish_loaded_bpm(CTRL_DECK_2, 120);
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 10000;
    audio_engine_stub_deck_position_ms[CTRL_DECK_2] = 20000;

    assert(deck_core_get_beat_jump_page() == DECK_CORE_BEAT_JUMP_PAGE_DEFAULT);

    ctrl_event_t normal_pad2 = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    normal_pad2.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_BEAT_JUMP, 1, false, true);
    deck_core_test_apply_event(&normal_pad2);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_1] == 10500);

    ctrl_event_t increase_page = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    increase_page.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_BEAT_JUMP, 7, true, true);
    deck_core_test_apply_event(&increase_page);
    deck_core_test_apply_event(&increase_page);
    assert(deck_core_get_beat_jump_page() == DECK_CORE_BEAT_JUMP_PAGE_LARGE);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 1);

    normal_pad2 = deck_button(CTRL_ID_DECK2_PAD_ACTION);
    normal_pad2.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_BEAT_JUMP, 1, false, true);
    deck_core_test_apply_event(&normal_pad2);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_2] == 28000);

    ctrl_event_t decrease_page = deck_button(CTRL_ID_DECK2_PAD_ACTION);
    decrease_page.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_BEAT_JUMP, 6, true, true);
    deck_core_test_apply_event(&decrease_page);
    deck_core_test_apply_event(&decrease_page);
    assert(deck_core_get_beat_jump_page() == DECK_CORE_BEAT_JUMP_PAGE_FRACTIONAL);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_2] == 1);

    normal_pad2 = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    normal_pad2.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_BEAT_JUMP, 1, false, true);
    deck_core_test_apply_event(&normal_pad2);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_1] == 10532);
}

static void test_beat_jump_mode_lights_pad_leds_when_track_loaded(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    control_link_stub_reset_leds();

    audio_engine_stub_deck_loaded[CTRL_DECK_2] = true;

    ctrl_event_t mode = deck_button(CTRL_ID_DECK2_PAD_MODE_BEAT_JUMP);
    deck_core_test_apply_event(&mode);

    for (uint8_t pad = 0; pad < 8; pad++) {
        assert(control_link_stub_last_led_state(test_beat_jump_pad_led(pad),
                                                CTRL_DECK_2) == 1);
    }

    control_link_stub_reset_leds();
    audio_engine_stub_deck_loaded[CTRL_DECK_2] = false;
    deck_core_test_apply_event(&mode);

    for (uint8_t pad = 0; pad < 8; pad++) {
        assert(control_link_stub_last_led_state(test_beat_jump_pad_led(pad),
                                                CTRL_DECK_2) == 0);
    }
}

static void test_beat_jump_shift_lights_helper_leds_when_track_loaded(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    control_link_stub_reset_leds();

    audio_engine_stub_deck_loaded[CTRL_DECK_1] = true;
    ctrl_event_t mode = deck_button(CTRL_ID_DECK1_PAD_MODE_BEAT_JUMP);
    deck_core_test_apply_event(&mode);
    control_link_stub_reset_leds();

    ctrl_event_t shift = deck_button(CTRL_ID_DECK1_SHIFT);
    deck_core_test_apply_event(&shift);

    assert(control_link_stub_last_led_state(test_beat_jump_shift_helper_led(6),
                                            CTRL_DECK_1) == 1);
    assert(control_link_stub_last_led_state(test_beat_jump_shift_helper_led(7),
                                            CTRL_DECK_1) == 1);

    ctrl_event_t increase_page = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    increase_page.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_BEAT_JUMP, 7, true, true);
    deck_core_test_apply_event(&increase_page);
    assert(deck_core_get_beat_jump_page() == DECK_CORE_BEAT_JUMP_PAGE_LARGE);
    assert(control_link_stub_last_led_state(test_beat_jump_shift_helper_led(6),
                                            CTRL_DECK_1) == 1);
    assert(control_link_stub_last_led_state(test_beat_jump_shift_helper_led(7),
                                            CTRL_DECK_1) == 0);

    ctrl_event_t decrease_page = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    decrease_page.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_BEAT_JUMP, 6, true, true);
    deck_core_test_apply_event(&decrease_page);
    deck_core_test_apply_event(&decrease_page);
    assert(deck_core_get_beat_jump_page() == DECK_CORE_BEAT_JUMP_PAGE_FRACTIONAL);
    assert(control_link_stub_last_led_state(test_beat_jump_shift_helper_led(6),
                                            CTRL_DECK_1) == 0);
    assert(control_link_stub_last_led_state(test_beat_jump_shift_helper_led(7),
                                            CTRL_DECK_1) == 1);

    shift.value = 0;
    deck_core_test_apply_event(&shift);

    assert(control_link_stub_last_led_state(test_beat_jump_shift_helper_led(6),
                                            CTRL_DECK_1) == 0);
    assert(control_link_stub_last_led_state(test_beat_jump_shift_helper_led(7),
                                            CTRL_DECK_1) == 0);
}

static void test_beat_jump_release_event_does_not_seek(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    publish_loaded_bpm(CTRL_DECK_1, 120);
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 20000;

    ctrl_event_t release = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    release.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_BEAT_JUMP, 4, false, false);
    deck_core_test_apply_event(&release);

    ctrl_event_t shifted_release = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    shifted_release.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_BEAT_JUMP, 7, true, false);
    deck_core_test_apply_event(&shifted_release);

    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 0);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_1] == 20000);
    assert(deck_core_get_beat_jump_page() == DECK_CORE_BEAT_JUMP_PAGE_DEFAULT);
}

static void test_beat_jump_clamps_to_beatgrid_edges(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    static anlz_metadata_t meta;
    meta = beat_jump_meta();
    publish_loaded_track(CTRL_DECK_1, 1001u, 120u, &meta);
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 1200;

    ctrl_event_t pad1 = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    pad1.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_BEAT_JUMP, 0, false, true);
    deck_core_test_apply_event(&pad1);

    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 1);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_1] == 1000);
}

static void test_smoke_log_policy_rates_limits_deferred_analog_controls(void)
{
    deck_core_test_reset();

    assert(!deck_core_test_should_log_deferred_mixer_value(CTRL_ID_HEADPHONE_MIX, 0));
    assert(!deck_core_test_should_log_deferred_mixer_value(CTRL_ID_HEADPHONE_MIX, 100));
    assert(!deck_core_test_should_log_deferred_mixer_value(CTRL_ID_HEADPHONE_MIX, 512));
    assert(!deck_core_test_should_log_deferred_mixer_value(CTRL_ID_HEADPHONE_MIX, 1024));
    assert(!deck_core_test_should_log_deferred_mixer_value(CTRL_ID_HEADPHONE_MIX, 2048));
    assert(!deck_core_test_should_log_deferred_mixer_value(CTRL_ID_HEADPHONE_MIX, 3000));
    assert(!deck_core_test_should_log_deferred_mixer_value(CTRL_ID_HEADPHONE_MIX, 4096));

    assert(!deck_core_test_should_log_deferred_mixer_value(CTRL_ID_CH1_VOLUME, 2048));
    assert(!deck_core_test_should_log_deferred_mixer_value(CTRL_ID_CH1_TRIM, 0));
    assert(!deck_core_test_should_log_deferred_mixer_value(CTRL_ID_CH2_TRIM, 0));
}

static void test_smoke_log_policy_logs_deferred_buttons_only_on_press(void)
{
    assert(deck_core_test_should_log_deferred_button(CTRL_ID_DECK1_SYNC, 1));
    assert(!deck_core_test_should_log_deferred_button(CTRL_ID_DECK1_SYNC, 0));
    assert(deck_core_test_should_log_deferred_button(CTRL_ID_DECK2_PAD_ACTION,
                                                     CTRL_PAD_ACTION_VALUE(PERF_MODE_HOT_CUE, 3, false, true)));
    assert(!deck_core_test_should_log_deferred_button(CTRL_ID_DECK2_PAD_ACTION,
                                                      CTRL_PAD_ACTION_VALUE(PERF_MODE_HOT_CUE, 3, false, false)));
}

static void test_load_lock_uses_actual_target_deck_transport(void)
{
    deck_core_test_reset();
    audio_engine_stub_deck_playing[CTRL_DECK_1] = false;
    audio_engine_stub_deck_playing[CTRL_DECK_2] = true;
    assert(deck_core_get_load_lock());
    assert(deck_core_load_allowed(CTRL_DECK_1));
    assert(!deck_core_load_allowed(CTRL_DECK_2));
    assert(!deck_core_load_allowed(DECK_CORE_DECK_COUNT));
    deck_core_set_load_lock(false);
    assert(deck_core_load_allowed(CTRL_DECK_2));
    deck_core_set_load_lock(true);
    audio_engine_stub_deck_playing[CTRL_DECK_2] = false;
    assert(deck_core_load_allowed(CTRL_DECK_2));
}

void deck_core_test_replacement_contention(void);
static void check_load_play_race_for_deck(uint8_t target)
{
    const uint8_t other = (uint8_t)(1u - target);
    deck_core_test_reset();
    reset_audio_engine_stub();
    deck_core_test_replacement_contention();
    ctrl_event_t play1 = deck_button(target == 0 ? CTRL_ID_DECK1_PLAY : CTRL_ID_DECK2_PLAY);
    ctrl_event_t play2 = deck_button(other == 0 ? CTRL_ID_DECK1_PLAY : CTRL_ID_DECK2_PLAY);
    ctrl_event_t cue1 = deck_button(target == 0 ? CTRL_ID_DECK1_CUE : CTRL_ID_DECK2_CUE);
    // PLAY wins: replacement must preserve the already-playing target.
    deck_core_test_apply_event(&play1);
    assert(deck_core_test_get_deck_state(target).playing);
    assert(deck_core_begin_track_replacement(target) == 0);
    assert(deck_core_test_get_deck_state(target).playing);
    deck_core_test_apply_event(&play1);
    assert(!deck_core_test_get_deck_state(target).playing);
    // LOAD wins: transport events cannot start the old/new track before publish.
    uint32_t token = deck_core_begin_track_replacement(target);
    assert(token >= 2 && deck_core_track_replacement_active(target));
    assert(!deck_core_load_allowed(target) && deck_core_begin_track_replacement(target) == 0);
    deck_core_test_apply_event(&play1);
    deck_core_test_apply_event(&cue1);
    assert(!deck_core_test_get_deck_state(target).playing);
    deck_core_test_apply_event(&play2);
    assert(deck_core_test_get_deck_state(other).playing);
    assert(!deck_core_test_get_deck_state(target).playing);
    deck_core_end_track_replacement(target, token + 100);
    assert(deck_core_track_replacement_active(target));
    deck_core_end_track_replacement(target, token);
    assert(!deck_core_track_replacement_active(target));
    uint32_t next = deck_core_begin_track_replacement(target);
    assert(next >= 2 && next != token);
    deck_core_end_track_replacement(target, token); // stale completion cannot release next
    assert(deck_core_track_replacement_active(target));
    deck_core_end_track_replacement(target, next);
    deck_core_test_apply_event(&play1);
    assert(deck_core_test_get_deck_state(target).playing);
    // Explicit LOAD LOCK off still allows replacement of playback.
    deck_core_set_load_lock(false);
    token = deck_core_begin_track_replacement(target);
    assert(token >= 2);
    deck_core_end_track_replacement(target, token);
    assert(deck_core_begin_track_replacement(2) == 0);
    deck_core_test_reset();
    reset_audio_engine_stub();
}

static void test_load_play_race_reserves_actual_semantic_transport(void)
{
    for (uint8_t target = 0; target < DECK_CORE_DECK_COUNT; ++target) {
        check_load_play_race_for_deck(target);
    }
}

static void test_imported_hot_cues_recall_and_local_deletion_survive_reload(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    const uint32_t key = 7070u;
    media_persistent_id_t id = persistent_id_for_key(key);
    (void)hot_cue_store_clear(&id);
    anlz_metadata_t meta = {0};
    meta.cue_count = 2;
    meta.cues[0] = (anlz_cue_t) {
        .type = ANLZ_CUE_SINGLE, .index = 0, .start_ms = 1250u,
    };
    meta.cues[1] = (anlz_cue_t) {
        .type = ANLZ_CUE_SINGLE, .index = 1, .start_ms = 2450u,
    };
    publish_loaded_track(CTRL_DECK_1, key, 120u, &meta);
    ctrl_event_t pad = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    pad.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_HOT_CUE, 0, false, true);
    deck_core_test_apply_event(&pad);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_1] == 1250u);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 1);

    pad.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_HOT_CUE, 0, true, true);
    deck_core_test_apply_event(&pad);
    hot_cue_store_blob_t local = {0};
    assert(hot_cue_store_load(&id, &local) == ESP_OK);
    assert((local.override_mask & 1u) != 0u);
    assert((local.valid_mask & 1u) == 0u);

    assert(deck_core_clear_loaded_track(CTRL_DECK_1, 1u) == ESP_OK);
    publish_loaded_track(CTRL_DECK_1, key, 120u, &meta);
    pad.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_HOT_CUE, 1, false, true);
    deck_core_test_apply_event(&pad);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_1] == 2450u);
    pad.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_HOT_CUE, 0, false, true);
    audio_engine_stub_deck_position_ms[CTRL_DECK_1] = 3500u;
    deck_core_test_apply_event(&pad);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_1] == 2);
    assert(hot_cue_store_load(&id, &local) == ESP_OK);
    assert((local.valid_mask & 1u) != 0u);
    assert(local.slots[0].pos_ms == 3500u);
}

static void test_restore_source_cues_event_clears_local_tombstone(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    const uint32_t key = 7171u;
    media_persistent_id_t id = persistent_id_for_key(key);
    (void)hot_cue_store_clear(&id);
    anlz_metadata_t meta = {0};
    meta.cue_count = 1;
    meta.cues[0] = (anlz_cue_t) {
        .type = ANLZ_CUE_SINGLE, .index = 0, .start_ms = 1250u,
    };
    publish_loaded_track(CTRL_DECK_1, key, 120u, &meta);
    ctrl_event_t pad = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    pad.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_HOT_CUE, 0, true, true);
    uint32_t revision = deck_core_hot_cue_revision();
    deck_core_test_apply_event(&pad);
    assert(deck_core_hot_cue_revision() == revision + 1u);

    ctrl_event_t restore = deck_button(CTRL_ID_DECK1_EXT_ACTION);
    restore.value = CTRL_DECK_EXT_VALUE(
        CTRL_DECK_EXT_ACTION_RESTORE_SOURCE_CUES, false);
    deck_core_test_apply_event(&restore);
    assert(deck_core_hot_cue_revision() == revision + 1u);
    restore.value = CTRL_DECK_EXT_VALUE(
        CTRL_DECK_EXT_ACTION_RESTORE_SOURCE_CUES, true);
    deck_core_test_apply_event(&restore);
    assert(deck_core_hot_cue_revision() == revision + 2u);
    hot_cue_store_blob_t local = {0};
    assert(hot_cue_store_load(&id, &local) == ESP_OK);
    assert(local.override_mask == 0u);
    pad.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_HOT_CUE, 0, false, true);
    deck_core_test_apply_event(&pad);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_1] == 1250u);
}

static void test_imported_hot_loop_recalls_bounds_and_single_cue_exits_loop(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    const uint32_t key = 7272u;
    media_persistent_id_t id = persistent_id_for_key(key);
    (void)hot_cue_store_clear(&id);
    anlz_metadata_t meta = {0};
    meta.cue_count = 2;
    meta.cues[0] = (anlz_cue_t) {
        .type = ANLZ_CUE_LOOP, .index = 0, .start_ms = 1250u, .end_ms = 3250u,
    };
    meta.cues[1] = (anlz_cue_t) {
        .type = ANLZ_CUE_SINGLE, .index = 1, .start_ms = 5000u,
    };
    publish_loaded_track(CTRL_DECK_1, key, 120u, &meta);
    ctrl_event_t pad = deck_button(CTRL_ID_DECK1_PAD_ACTION);
    pad.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_HOT_CUE, 0, false, true);
    deck_core_test_apply_event(&pad);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_1] == 1250u);
    assert(audio_engine_stub_loop_active[CTRL_DECK_1]);
    assert(audio_engine_stub_loop_start_ms[CTRL_DECK_1] == 1250u);
    assert(audio_engine_stub_loop_end_ms[CTRL_DECK_1] == 3250u);
    assert(!audio_engine_stub_deck_playing[CTRL_DECK_1]);
    pad.value = CTRL_PAD_ACTION_VALUE(CTRL_PAD_MODE_HOT_CUE, 1, false, true);
    deck_core_test_apply_event(&pad);
    assert(audio_engine_stub_deck_position_ms[CTRL_DECK_1] == 5000u);
    assert(!audio_engine_stub_loop_active[CTRL_DECK_1]);
    assert(!audio_engine_stub_loop_active[CTRL_DECK_2]);
    assert(audio_engine_stub_deck_seek_count[CTRL_DECK_2] == 0);
}

uint32_t audio_engine_stub_duration_ms[2];
uint32_t audio_engine_stub_session_generation[2];

static deck_net_clock_t network_clock;
static deck_sink_latency_t network_latency;
static deck_net_local_snapshot_t network_local[2];
static int8_t network_master=-1;
static unsigned network_follow_calls,network_master_calls;
static bool network_on;
static bool network_read(deck_net_clock_t *c,int8_t *m,deck_sink_latency_t *l)
{*c=network_clock;*m=network_master;*l=network_latency;return network_on;}
static void network_publish(const deck_net_local_snapshot_t local[2])
{network_local[0]=local[0];network_local[1]=local[1];}
static void network_follow(void) {++network_follow_calls;}
static void network_request_master(uint8_t deck) {assert(deck==0);++network_master_calls;}
static void test_network_sync_semantic_path_and_replacement(void)
{
    deck_core_test_reset();reset_audio_engine_stub();
    anlz_beat_t beats[4]={{.time_ms=0,.beat_phase=1,.bpm_x100=12000},
        {.time_ms=500,.beat_phase=2,.bpm_x100=12000},
        {.time_ms=1000,.beat_phase=3,.bpm_x100=12000},
        {.time_ms=1500,.beat_phase=4,.bpm_x100=12000}};
    anlz_metadata_t meta={.beats=beats,.beat_count=4,.bpm=120};
    audio_engine_stub_deck_loaded[0]=true;audio_engine_stub_session_generation[0]=42;
    media_persistent_id_t id=persistent_id_for_key(101);
    assert(deck_core_publish_loaded_track_session(0,1,101,&id,120,300000,&meta,42)==ESP_OK);
    static const deck_core_network_ops_t ops={network_read,network_publish,network_follow,network_request_master};
    network_clock=(deck_net_clock_t){.valid=true,.anchor_ms=1000,.period_us=500000,
        .beat_in_bar=1,.player=3,.source_epoch=300,.master_epoch=1};
    network_latency=(deck_sink_latency_t){.sink=1,.sample_rate=48000,.latency_us=20000,.measured=true};
    network_follow_calls=network_master_calls=0;network_master=-1;network_on=true;
    deck_core_set_network_ops(&ops);
    deck_core_network_tick(1000,1,48000);
    ctrl_event_t sync=deck_button(CTRL_ID_DECK1_SYNC);
    deck_core_test_apply_event(&sync);assert(network_follow_calls==1);
    deck_core_network_tick(1000,1,48000);
    assert(audio_engine_stub_deck_seek_count[0]==0);
    assert(deck_core_get_deck_state(0).network_sync==DECK_NET_SYNC_WAIT);
    ctrl_event_t play=deck_button(CTRL_ID_DECK1_PLAY);deck_core_test_apply_event(&play);
    deck_core_set_load_lock(false);
    uint32_t replacement=deck_core_begin_track_replacement(0);
    assert(replacement);
    audio_engine_stub_deck_position_ms[0]=100;
    deck_state_t held=deck_core_get_deck_state(0);
    deck_core_network_tick(1000,1,48000);
    assert(audio_engine_stub_deck_seek_count[0]==0 && audio_engine_stub_deck_position_ms[0]==100);
    assert(!network_local[0].loaded);
    assert(deck_core_get_deck_state(0).network_sync==held.network_sync);
    assert(deck_core_track_replacement_active(0));
    deck_core_end_track_replacement(0,replacement);
    deck_core_set_load_lock(true);
    audio_engine_stub_deck_position_ms[0]=100;
    deck_core_network_tick(1000,1,48000);
    assert(audio_engine_stub_deck_seek_count[0]==1 && audio_engine_stub_deck_position_ms[0]==20);
    assert(network_local[0].loaded && network_local[0].session==42 && network_local[0].calibrated);
    /* A new alignment near EOF must not seek to/past the decoder boundary. */
    audio_engine_stub_duration_ms[0]=1000;
    audio_engine_stub_deck_position_ms[0]=900;
    network_clock.beat_in_bar=4;
    deck_core_test_apply_event(&sync);
    deck_core_test_apply_event(&sync);
    deck_core_network_tick(1000,1,48000);
    assert(audio_engine_stub_deck_position_ms[0]==999);
    audio_engine_stub_duration_ms[0]=0;
    network_clock.beat_in_bar=1;
    network_clock.valid=false;float pitch=audio_engine_stub_pitch_percent[0];
    deck_core_network_tick(1400,0,44100);
    assert(audio_engine_stub_pitch_percent[0]==pitch && !network_local[0].calibrated);
    assert(deck_core_get_deck_state(0).network_sync==DECK_NET_SYNC_WAIT);
    ctrl_event_t master=deck_ext_action(CTRL_DECK_1,CTRL_DECK_EXT_ACTION_SYNC_MASTER,true);deck_core_test_apply_event(&master);
    assert(network_master_calls==1 && !deck_core_get_deck_state(0).sync_master);
    network_master=0;deck_core_network_tick(1440,1,48000);
    assert(deck_core_get_deck_state(0).sync_master);
    network_master=-1;audio_engine_stub_session_generation[0]=43;
    network_clock.valid=true;deck_core_network_tick(1480,1,48000);
    assert(!network_local[0].loaded && audio_engine_stub_deck_seek_count[0]==2);
    assert(deck_core_publish_loaded_track_session(0,1,102,&id,120,300000,&meta,43)==ESP_OK);
    deck_core_network_tick(1520,1,48000);
    assert(!deck_core_get_deck_state(0).sync_enabled);
    network_master=0;deck_core_network_tick(1560,1,48000);
    assert(deck_core_get_deck_state(0).sync_master);
    network_on=false;deck_core_network_tick(1600,1,48000);
    assert(!deck_core_get_deck_state(0).sync_master &&
        deck_core_get_deck_state(0).network_sync==DECK_NET_SYNC_OFF);
    assert(deck_core_publish_loaded_track_session(0,1,103,&id,120,300000,&meta,0)==ESP_OK);
    network_on=true;deck_core_network_tick(1640,1,48000);
    assert(!network_local[0].loaded); /* unbound metadata cannot publish a clock */
    deck_core_set_network_ops(NULL);
}

void deck_core_test_prepare_input_queue(void);
int deck_core_test_input_queue_sends(void);
ctrl_event_t deck_core_test_last_queued_event(void);
static bool s_test_screensaver_shown;
static unsigned s_test_activity_calls;
static bool test_activity_notice(void)
{
    ++s_test_activity_calls;
    return s_test_screensaver_shown;
}

static void test_physical_controller_input_uses_wake_policy(void)
{
    deck_core_test_reset();
    reset_audio_engine_stub();
    deck_core_test_prepare_input_queue();
    deck_core_set_activity_cb(test_activity_notice);
    assert(control_link_init(NULL) == ESP_ERR_INVALID_ARG);
    assert(control_link_init(deck_core_queue_event) == ESP_OK);
    s_test_activity_calls = 0;
    s_test_screensaver_shown = true;
    /* Execute the real local adapter and production deck queue policy, not a
     * fake USB path. Every operator event wakes; none executes while covered. */
    assert(control_link_inject_semantic(CTRL_TYPE_BUTTON, CTRL_ID_DECK1_PLAY, 1) == ESP_OK);
    assert(control_link_inject_semantic(CTRL_TYPE_ENCODER, CTRL_ID_DECK2_JOG_BEND, 1) == ESP_OK);
    assert(control_link_inject_semantic(CTRL_TYPE_ENCODER, CTRL_ID_BROWSE_DELTA, 1) == ESP_OK);
    assert(control_link_inject_semantic(CTRL_TYPE_PITCH, CTRL_ID_DECK2_TEMPO, 100) == ESP_OK);
    assert(s_test_activity_calls == 4);
    assert(deck_core_test_input_queue_sends() == 0);
    assert(!audio_engine_stub_deck_playing[CTRL_DECK_1]);
    /* A USB disconnect must reach held-state cleanup without waking the UI. */
    assert(control_link_inject_semantic(CTRL_TYPE_STATE, CTRL_ID_FLX4_CONNECTION,
                                       CTRL_FLX4_DISCONNECTED) == ESP_OK);
    assert(deck_core_test_input_queue_sends() == 1);
    assert(s_test_activity_calls == 4);
    /* Once the UI dismisses the overlay, a subsequent PLAY reaches transport. */
    s_test_screensaver_shown = false;
    assert(control_link_inject_semantic(CTRL_TYPE_BUTTON, CTRL_ID_DECK1_PLAY, 1) == ESP_OK);
    assert(deck_core_test_input_queue_sends() == 2);
    ctrl_event_t event = deck_core_test_last_queued_event();
    assert(event.id == CTRL_ID_DECK1_PLAY && event.deck == CTRL_DECK_1);
    deck_core_test_apply_event(&event);
    assert(audio_engine_stub_deck_playing[CTRL_DECK_1]);
    /* Authenticated remote actions still wake and execute as before. */
    s_test_screensaver_shown = true;
    assert(deck_core_queue_remote_event(&event) == ESP_OK);
    assert(deck_core_test_input_queue_sends() == 3);
    assert(control_link_inject_semantic(0xff, 0, 0) == ESP_ERR_INVALID_ARG);
    assert(s_test_activity_calls == 6);
    deck_core_wake_diagnostics_t wake;
    deck_core_get_wake_diagnostics(&wake);
    assert(wake.physical_events == 5 && wake.wake_consumed == 4);
    assert(wake.last_consumed_id == CTRL_ID_DECK2_TEMPO);
    assert(wake.last_forwarded_id == CTRL_ID_DECK1_PLAY);
    deck_core_set_activity_cb(NULL);
}

void deck_core_test_input_queue_free(int slots);
static void test_remote_cue_tap_is_one_admission(void)
{
    for (uint8_t d = 0; d < DECK_CORE_DECK_COUNT; ++d) {
        deck_core_test_reset(); reset_audio_engine_stub();
        deck_core_test_prepare_input_queue();
        deck_core_test_input_queue_free(0);
        assert(deck_core_queue_remote_cue_tap(d) == ESP_FAIL);
        assert(deck_core_test_input_queue_sends() == 0);
        assert(!deck_core_get_deck_state(d).cue_held);
        deck_core_test_input_queue_free(1);
        assert(deck_core_queue_remote_cue_tap(d) == ESP_OK);
        assert(deck_core_test_input_queue_sends() == 1);
        ctrl_event_t tap = deck_core_test_last_queued_event();
        assert(tap.type == CTRL_EV_CUE_TAP && tap.deck == d);
        assert(deck_core_queue_remote_cue_tap(d) == ESP_FAIL);
        deck_core_test_apply_event(&tap);
        assert(!deck_core_get_deck_state(d).playing);
        assert(!deck_core_get_deck_state(d).cue_held);
        ctrl_event_t play = deck_button(d ? CTRL_ID_DECK2_PLAY : CTRL_ID_DECK1_PLAY);
        deck_core_test_apply_event(&play);
        assert(audio_engine_stub_deck_playing[d]);
        deck_core_test_apply_event(&tap);
        assert(!audio_engine_stub_deck_playing[d]);
        assert(!deck_core_get_deck_state(d).cue_held);
        assert(!deck_core_get_deck_state(d).cue_preview);
        /* A web tap cannot terminate a physically held CUE preview. */
        ctrl_event_t cue = deck_button(d ? CTRL_ID_DECK2_CUE : CTRL_ID_DECK1_CUE);
        deck_core_test_apply_event(&cue);
        assert(deck_core_get_deck_state(d).cue_held);
        assert(deck_core_get_deck_state(d).cue_preview);
        deck_core_test_apply_event(&tap);
        assert(deck_core_get_deck_state(d).cue_held && audio_engine_stub_deck_playing[d]);
        cue.value = 0; deck_core_test_apply_event(&cue);
        assert(!deck_core_get_deck_state(d).cue_held && !audio_engine_stub_deck_playing[d]);
    }
    assert(deck_core_queue_remote_cue_tap(2u) == ESP_ERR_INVALID_ARG);
}

static void test_loop_resize_refuses_past_track_end(void)
{
    for (uint8_t d = 0; d < DECK_CORE_DECK_COUNT; ++d) {
        deck_core_test_reset(); reset_audio_engine_stub(); publish_loaded_bpm(d, 120);
        audio_engine_stub_loop_active[d] = true;
        audio_engine_stub_loop_start_ms[d] = 100000u;
        audio_engine_stub_loop_end_ms[d] = 250000u;
        ctrl_event_t twice = deck_button(d ? CTRL_ID_DECK2_LOOP_DOUBLE : CTRL_ID_DECK1_LOOP_DOUBLE);
        deck_core_test_apply_event(&twice);
        assert(audio_engine_stub_loop_end_ms[d] == 250000u && !audio_engine_stub_loop_set_count[d]);
        ctrl_event_t encoder = deck_encoder(d ? CTRL_ID_DECK2_LOOP_SIZE : CTRL_ID_DECK1_LOOP_SIZE, 4);
        deck_core_test_apply_event(&encoder);
        assert(audio_engine_stub_loop_end_ms[d] == 250000u && !audio_engine_stub_loop_set_count[d]);
        audio_engine_stub_loop_start_ms[d] = 100000u;
        audio_engine_stub_loop_end_ms[d] = 200000u;
        deck_core_test_apply_event(&twice);
        assert(audio_engine_stub_loop_end_ms[d] == 300000u); /* exact exclusive EOF allowed */
        audio_engine_stub_deck_loaded[d] = true;
        audio_engine_stub_session_generation[d] = 7u;
        audio_engine_stub_duration_ms[d] = 105000u;
        assert(deck_core_publish_loaded_track_session(d, 1u, 2002u, NULL, 120u,
            300000u, NULL, 7u) == ESP_OK);
        audio_engine_stub_loop_start_ms[d] = 50000u;
        audio_engine_stub_loop_end_ms[d] = 100000u;
        int calls = audio_engine_stub_loop_set_count[d];
        deck_core_test_apply_event(&twice);
        assert(audio_engine_stub_loop_end_ms[d] == 100000u && audio_engine_stub_loop_set_count[d] == calls);
        audio_engine_stub_duration_ms[d] = 0u;
        deck_core_test_apply_event(&twice);
        assert(audio_engine_stub_loop_end_ms[d] == 150000u); /* metadata fallback */
    }
}

static void test_memory_actions_preserve_transport_source_and_identity(void)
{
    deck_core_test_reset(); reset_audio_engine_stub();
    anlz_metadata_t meta = {0};
    meta.memory_cue_count=2;
    meta.memory_cues[0]=(anlz_cue_t){.type=ANLZ_CUE_SINGLE,.start_ms=1000};
    meta.memory_cues[1]=(anlz_cue_t){.type=ANLZ_CUE_LOOP,.start_ms=3000,.end_ms=4000};
    media_persistent_id_t id = persistent_id_for_key(0xabcddc01u);
    audio_engine_stub_deck_loaded[0] = true;
    audio_engine_stub_session_generation[0] = 7u;
    assert(deck_core_publish_loaded_track_session(0, 1, 0xabcddc01u, &id,
           120, 300000, &meta, 7) == ESP_OK);
    publish_loaded_track(1,0xabcddc02u,120,&meta);
    memory_cue_bank_t bank={0};
    assert(deck_core_get_memory_cues(0,&bank)==ESP_OK && bank.count==2);
    ctrl_event_t action=deck_ext_action(0,CTRL_DECK_EXT_ACTION_MEMORY_NEXT,true);
    action.control = 0; /* Web producer dispatches by semantic ID. */
    audio_engine_stub_deck_position_ms[0]=0;
    audio_engine_stub_loop_active[0] = true;
    audio_engine_stub_loop_start_ms[0] = 2000;
    audio_engine_stub_loop_end_ms[0] = 4000;
    ctrl_event_t adjust = deck_ext_action(0, CTRL_DECK_EXT_ACTION_LOOP_ADJUST_IN, true);
    deck_core_test_apply_event(&adjust);
    assert(deck_core_get_deck_state(0).loop_adjust_mode == DECK_CORE_LOOP_ADJUST_IN);
    audio_engine_stub_session_generation[0] = 8u;
    deck_core_test_apply_event(&action);
    assert(audio_engine_stub_deck_position_ms[0] == 0);
    assert(audio_engine_stub_loop_active[0]);
    assert(deck_core_get_deck_state(0).loop_adjust_mode == DECK_CORE_LOOP_ADJUST_IN);
    assert(deck_core_get_deck_state(0).cue_point_ms == 0);
    assert(deck_core_get_deck_state(0).memory_cue_error == ESP_ERR_INVALID_STATE);
    audio_engine_stub_session_generation[0] = 7u;
    deck_core_test_apply_event(&action);
    assert(audio_engine_stub_deck_position_ms[0]==1000 && !audio_engine_stub_deck_playing[0]);
    assert(deck_core_get_deck_state(0).cue_point_ms==1000);
    assert(!audio_engine_stub_loop_active[0]);
    assert(deck_core_get_deck_state(0).loop_adjust_mode == DECK_CORE_LOOP_ADJUST_NONE);
    assert(control_link_stub_last_led_state(LED_LOOP_ADJUST_IN, 0) == 0);
    action=deck_ext_action(0,CTRL_DECK_EXT_ACTION_MEMORY_DELETE,false);
    action.control = 0;
    deck_core_test_apply_event(&action);
    assert(deck_core_get_memory_cues(0,&bank)==ESP_OK && bank.count==2);
    action.value=CTRL_DECK_EXT_VALUE(CTRL_DECK_EXT_ACTION_MEMORY_DELETE,true);
    deck_core_test_apply_event(&action);
    assert(deck_core_get_memory_cues(0,&bank)==ESP_OK && bank.count==1 && bank.cues[0].pos_ms==3000);
    assert(deck_core_get_memory_cues(1,&bank)==ESP_OK && bank.count==2);
    deck_loaded_track_summary_t before_reload;
    assert(deck_core_get_loaded_track(0, &before_reload));
    action = deck_ext_action(0, CTRL_DECK_EXT_ACTION_MEMORY_RESTORE_SOURCE, true);
    action.control = 0;
    action.expected_track_generation = before_reload.generation;
    assert(deck_core_publish_loaded_track_session(0, 1, 0xabcddc01u, &id,
           120, 300000, &meta, 7) == ESP_OK);
    deck_core_test_apply_event(&action);
    assert(deck_core_get_memory_cues(0,&bank)==ESP_OK && bank.count==1);
    action=deck_ext_action(0,CTRL_DECK_EXT_ACTION_MEMORY_STORE,true);
    action.control = 0;
    deck_core_test_apply_event(&action);
    assert(deck_core_get_memory_cues(0,&bank)==ESP_OK && bank.count==2 && bank.cues[0].pos_ms==1000);
    action=deck_ext_action(0,CTRL_DECK_EXT_ACTION_MEMORY_NEXT,true);
    deck_core_test_apply_event(&action);
    assert(audio_engine_stub_deck_position_ms[0]==3000 && audio_engine_stub_loop_active[0]);
    assert(audio_engine_stub_loop_start_ms[0]==3000 && audio_engine_stub_loop_end_ms[0]==4000);
    ctrl_event_t play=deck_button(CTRL_ID_DECK1_PLAY);
    deck_core_test_apply_event(&play);
    int seeks=audio_engine_stub_deck_seek_count[0];
    action=deck_ext_action(0,CTRL_DECK_EXT_ACTION_MEMORY_PREV,true);
    action.control = 0;
    deck_core_test_apply_event(&action);
    assert(audio_engine_stub_deck_seek_count[0]==seeks && deck_core_get_deck_state(0).memory_cue_error==ESP_ERR_INVALID_STATE);
    assert(deck_core_test_get_deck_state(0).playing);
    audio_engine_stub_deck_playing[0] = false; /* Audio output drains EOF before the actor sees it. */
    deck_core_test_apply_event(&action);
    assert(audio_engine_stub_deck_seek_count[0] == seeks + 1);
    assert(audio_engine_stub_deck_position_ms[0] == 1000 && !audio_engine_stub_deck_playing[0]);
    /* The test getter refreshes playing from audio, so prove the actor's own
     * flag first: a stopped deck scrubs, a stale playing deck would nudge. */
    const int nudges = audio_engine_stub_jog_nudge_count[0];
    ctrl_event_t jog = deck_encoder(CTRL_ID_DECK1_JOG_SCRATCH, 4);
    deck_core_test_apply_event(&jog);
    assert(audio_engine_stub_jog_nudge_count[0] == nudges);
    assert(audio_engine_stub_deck_seek_count[0] == seeks + 2);
    assert(!deck_core_test_get_deck_state(0).playing);
    deck_core_reset_deck(0); /* Local edits survive deck reset/reload. */
    publish_loaded_track(0,0xabcddc01u,120,&meta);
    assert(deck_core_get_memory_cues(0,&bank)==ESP_OK && bank.count==2);
    action=deck_ext_action(0,CTRL_DECK_EXT_ACTION_MEMORY_RESTORE_SOURCE,true);
    deck_core_test_apply_event(&action);
    assert(deck_core_get_memory_cues(0,&bank)==ESP_OK && bank.count==2);
    assert(meta.memory_cue_count==2 && meta.memory_cues[0].start_ms==1000);
    assert(deck_core_get_memory_cues(2,&bank)==ESP_ERR_INVALID_ARG);
}

int main(void)
{
    test_memory_actions_preserve_transport_source_and_identity();
    test_remote_cue_tap_is_one_admission();
    test_loop_resize_refuses_past_track_end();
    test_physical_controller_input_uses_wake_policy();
    test_load_lock_uses_actual_target_deck_transport();
    test_load_play_race_reserves_actual_semantic_transport();
    test_decks_track_transport_independently();
    test_cdj_cue_hold_release_and_play_commit();
    test_cdj_mode_releases_vinyl_owner_and_survives_track_reset();
    test_jog_toggle_flips_mode_led_and_ignores_release();
    test_search_and_beat_jump_use_only_bound_audio_duration();
    test_deck2_snapshot_follows_audio_engine_position();
    test_failed_deck_play_does_not_mark_deck_playing();
    test_decks_track_pitch_independently();
    test_tempo_range_defaults_to_ten_percent();
    test_tempo_range_button_cycles_requested_deck_only();
    test_tempo_range_release_does_not_cycle();
    test_pitch_mapping_uses_selected_tempo_range();
    test_tempo_range_change_reapplies_current_pitch();
    test_cue_shift_jumps_requested_deck_to_track_start();
    test_cue_shift_track_start_flashes_led();
    test_browser_namespace_routes_load_to_requested_deck();
    test_browser_load_is_deferred_to_ui_command_sink();
    test_track_load_led_follows_audio_loaded_state_after_load_command();
    test_browser_namespace_routes_shift_load_to_requested_deck_on_press_only();
    test_browser_namespace_routes_browse_delta();
    test_browse_delta_zooms_overview_when_library_is_not_active();
    test_browse_delta_ignores_non_library_non_overview_tabs();
    test_shift_browse_delta_accelerates_library_navigation();
    test_shift_browse_delta_accelerates_overview_zoom();
    test_browser_press_toggles_library_view_without_loading_deck();
    test_shift_browse_press_forces_library_view();
    test_mixer_namespace_routes_volume_and_crossfader();
    test_mixer_namespace_routes_trim_to_pregain();
    test_mixer_namespace_routes_master_volume();
    test_mixer_namespace_routes_headphone_mix();
    test_system_namespace_routes_headphone_level();
    test_system_namespace_routes_master_cue_toggle_on_press();
    test_jog_search_encoder_seeks_relative_to_deck_position();
    test_jog_search_encoder_clamps_at_track_start();
    test_jog_search_exits_loop_and_clamps_before_track_end();
    test_jog_nudges_while_playing_scrubs_while_paused();
    test_platter_touch_holds_and_scrubs_while_playing();
    test_platter_touch_while_paused_does_not_hold();
#if CONFIG_AUDIO_SCRATCH_ENABLED
    test_missing_scratch_backend_falls_back_to_platter_hold();
#endif
    test_mixer_namespace_routes_eq_controls();
    test_mixer_namespace_routes_filter_controls();
    test_mixer_namespace_routes_pfl_toggle_on_press();
    test_latching_pfl_sets_each_deck_without_toggling_duplicates();
    test_smart_buttons_toggle_audio_state_and_leds();
    test_shifted_smart_buttons_are_noop_placeholders();
    test_beat_fx_defaults_and_state_controls();
    test_beat_fx_flanger_cycles_and_syncs_to_audio_engine();
    test_beat_fx_selector_cycles_through_delay_without_none();
    test_beat_fx_public_snapshot_matches_state_controls();
    test_shifted_beat_fx_beat_buttons_step_by_two_and_saturate();
    test_shifted_beat_fx_beat_button_release_does_not_change_state();
    test_beat_fx_on_toggles_on_press_only_and_clear_resets();
    test_beat_fx_filter_state_updates_audio_engine();
    test_beat_fx_echo_state_updates_audio_engine();
    test_beat_fx_delay_state_updates_audio_engine();
    test_beat_fx_echo_delay_uses_target_deck_bpm();
    test_active_beat_fx_echo_resyncs_on_normal_beat_buttons();
    test_duplicate_flx4_connected_state_does_not_resend_forced_snapshot();
    test_flx4_disconnect_forces_platter_release();
    test_sync_button_toggles_requested_deck_sync_led_state();
    test_sync_master_marks_requested_deck_as_reference();
    test_sync_uses_selected_master_deck_as_reference();
    test_sync_matches_requested_deck_to_other_deck_bpm();
    test_sync_uses_other_deck_effective_bpm();
    test_sync_can_exceed_selected_tempo_range_up_to_safe_limit();
    test_sync_clamps_to_internal_safe_limit();
    test_sync_toggle_off_does_not_reapply_pitch();
    test_sync_off_action_is_idempotent();
    test_manual_pitch_disables_sync_state();
    test_sync_phase_aligns_to_matching_reference_beat_phase();
    test_sync_phase_aligns_while_target_deck_is_playing();
    test_sync_without_beatgrid_keeps_phase_position_unchanged();
    test_loop_in_out_sets_requested_deck_loop_from_audio_position();
    test_quantize_toggle_updates_requested_deck_only();
    test_reloop_shift_stop_clears_active_and_remembered_loop();
    test_loop_adjust_modes_edit_boundaries_with_jog();
    test_loop_adjust_requires_active_loop_and_ignores_touch();
    test_loop_adjust_clamps_boundaries_and_loop_clear_exits_mode();
    test_quantized_loop_in_out_snaps_to_nearest_beat();
    test_censor_press_and_release_use_gapless_audio_path();
    test_censor_is_rejected_for_paused_deck();
    test_loop_in_marker_publishes_loop_in_led_before_loop_out();
    test_reloop_exit_clears_and_restores_last_requested_deck_loop();
    test_loop_halve_and_double_resize_active_loop();
    test_loop_size_encoder_resizes_active_loop();
    test_beat_loop_pad_sets_loop_on_requested_deck();
    test_beat_loop_pad_maps_pad_index_to_loop_length();
    test_beat_loop_pad_led_tracks_pad_at_non_120_bpm();
    test_beat_loop_release_event_does_not_set_loop();
    test_shifted_beat_loop_release_restores_previous_loop();
    test_shifted_beat_loop_release_clears_when_no_previous_loop();
    test_pad_mode_buttons_update_requested_deck_mode();
    test_out_of_scope_pad_mode_buttons_are_ignored();
    test_pad_action_is_consumed_without_transport_side_effects();
    test_pad_fx1_pad_action_routes_to_audio_engine();
    test_pad_fx2_pad_action_routes_to_audio_engine();
    test_pad_fx_pad_action_updates_momentary_pad_led();
    test_hot_cue_pad_stores_empty_slot_at_requested_deck_position();
    test_hot_cue_during_track_replace_cannot_use_previous_key();
    test_same_raw_track_key_on_two_media_keeps_hot_cues_isolated();
    test_hot_cue_pad_set_and_clear_updates_pad_led();
    test_hot_cue_pad_recalls_existing_slot_on_requested_deck();
    test_shift_hot_cue_pad_clears_requested_slot();
    test_imported_hot_cues_recall_and_local_deletion_survive_reload();
    test_restore_source_cues_event_clears_local_tombstone();
    test_imported_hot_loop_recalls_bounds_and_single_cue_exits_loop();
    test_beat_jump_buttons_seek_by_one_beat_on_requested_deck();
    test_beat_jump_pad_maps_pad_index_to_jump_size();
    test_shifted_beat_jump_changes_global_size_page();
    test_beat_jump_mode_lights_pad_leds_when_track_loaded();
    test_beat_jump_shift_lights_helper_leds_when_track_loaded();
    test_beat_jump_release_event_does_not_seek();
    test_beat_jump_clamps_to_beatgrid_edges();
    test_smoke_log_policy_rates_limits_deferred_analog_controls();
    test_smoke_log_policy_logs_deferred_buttons_only_on_press();
    puts("deck_core_dual tests passed");
    test_network_sync_semantic_path_and_replacement();
    return 0;
}
