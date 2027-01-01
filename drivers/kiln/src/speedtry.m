// Kiln: the speed changes compared in one run (debugging only). IDM_SPEED_TRY=1 (or the frames a setting stays; 30 when
// 1) switches them in turn while the game runs: all on, all off, then each one off alone. For each setting it logs the
// GPU's busy time per real frame and the frame rate, over ten rounds, then starts anew. Stand still in a heavy place, V-Sync and
// frame limit off. The first 6 frames of a turn are left out.
// IDM_GUARD_TRY=1 (or the frames a setting stays) does the same with the guards that can be switched while the
// game runs: all on, without the indirect dispatch check, without ray tracing's full builds in a chain, without both.
// The shader guards and the math mode are compiled in: those take a start each (IDM_INDEX_GUARD=0 IDM_LOOP_CAP=0; IDM_MATH=2).
#import <Metal/Metal.h>
#include <os/lock.h>
#include <stdlib.h>
#include <string.h>
#include "idm.h"

#define SPEED_SETTINGS 7
typedef struct { const char *name; uint32_t off; } Setting;
static const Setting guard_set[4] = {
    {"all on", 0}, {"without the dispatch check", IDM_TRY_CLAMP}, {"without ray tracing's full builds", IDM_TRY_RTFULL},
    {"without both", IDM_TRY_CLAMP | IDM_TRY_RTFULL}};
static const Setting *set; static int SETTINGS = SPEED_SETTINGS;
static const Setting speed_set[SPEED_SETTINGS] = {
    {"all on", 0}, {"all off", IDM_TRY_OVERLAP | IDM_TRY_AHEAD | IDM_TRY_PASS | IDM_TRY_ASYNC | IDM_TRY_PREP}, {"without overlapping compute", IDM_TRY_OVERLAP},
    {"without count lists ahead", IDM_TRY_AHEAD}, {"without overlapping passes", IDM_TRY_PASS},
    {"compute queue in line", IDM_TRY_ASYNC}, {"ray tracing's step one by one", IDM_TRY_PREP}};
static int every = -1; static uint32_t now_at, in_turn, turns; static bool counting;
static struct { double gpu, wall; uint64_t frames, made; } sum[SPEED_SETTINGS];
static double last_end; static uint64_t last_present;
static os_unfair_lock mu = OS_UNFAIR_LOCK_INIT;
_Atomic uint32_t idm_try_off;   // the changes switched off now

static int on(void) {
    if (every < 0) { const char *e = getenv("IDM_SPEED_TRY"); int v = e ? atoi(e) : 0; set = speed_set;
        if (!v && (e = getenv("IDM_GUARD_TRY")) && (v = atoi(e)) > 0) { set = guard_set; SETTINGS = 4; }
        every = v == 1 ? 30 : v > 1 ? v : 0;
        if (every && rn_m4) { IDM_LOG("IDM_SPEED_TRY / IDM_GUARD_TRY: not on Metal 4\n"); every = 0; }   // (its GPU times are Metal 3's)
        if (every) IDM_LOG("%s try: %d settings in turn, %d frames each\n", set == guard_set ? "guard" : "speed", SETTINGS, every); }
    return every;
}
void idm_try_commit(void *cb) {   // a command buffer about to be committed (swap.m)
    static int each = -1; static uint32_t n;   // IDM_SPEED_TRY_COMMITS=1: another setting after every command buffer (the ordering test)
    if (each < 0) { const char *e = getenv("IDM_SPEED_TRY_COMMITS"); each = e && *e == '1'; }
    if (each) idm_try_off = speed_set[++n % SPEED_SETTINGS].off;
    if (!on()) return;
    uint32_t at = now_at; bool c = counting;
    [RN_OBJ(id<MTLCommandBuffer>, cb) addCompletedHandler:^(id<MTLCommandBuffer> b) {
        double s = b.GPUStartTime, e = b.GPUEndTime;
        os_unfair_lock_lock(&mu);
        if (e > last_end) { if (c) sum[at].gpu += e - MAX(s, last_end); last_end = e; }   // (the time at least one ran)
        os_unfair_lock_unlock(&mu);
    }];
}
void idm_try_made(void) { if (on() && counting) { os_unfair_lock_lock(&mu); sum[now_at].made++; os_unfair_lock_unlock(&mu); } }   // a frame made by frame generation
void idm_try_present(void) {
    if (!on()) return;
    uint64_t t = rn_now();
    os_unfair_lock_lock(&mu);
    if (counting) { sum[now_at].frames++; if (last_present) sum[now_at].wall += (t - last_present) / 1e9; }
    last_present = t;
    bool next = ++in_turn >= (uint32_t)every; counting = in_turn >= 6;
    if (next) { in_turn = 0; counting = false; now_at = (now_at + 1) % SETTINGS; idm_try_off = set[now_at].off; if (!now_at && turns++ == 0) memset(sum, 0, sizeof sum); }   // (the first round only warms up)
    os_unfair_lock_unlock(&mu);
    if (next && !now_at && turns > 1 && turns % 10 == 1) { os_unfair_lock_lock(&mu); for (int i = 0; i < SETTINGS; i++) {
        double real = (double)sum[i].frames - sum[i].made, a = (double)sum[0].frames - sum[0].made;
        if (real > 0 && a > 0) IDM_LOG("%s try, ten rounds to %u: %-34s GPU %6.2f ms a frame (%+.2f to all on), %5.1f frames a second (%llu of them made)\n", set == guard_set ? "guard" : "speed", turns - 1, set[i].name,
            sum[i].gpu * 1e3 / real, sum[i].gpu * 1e3 / real - sum[0].gpu * 1e3 / a, sum[i].wall > 0 ? sum[i].frames / sum[i].wall : 0, (unsigned long long)sum[i].made);
    }
    memset(sum, 0, sizeof sum); os_unfair_lock_unlock(&mu); }
}
