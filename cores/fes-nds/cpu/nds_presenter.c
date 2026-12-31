/* SPDX-License-Identifier: GPL-3.0-or-later */
/*
 * fes.nds custom perf1 dual-screen presenter (fes.appcore.v1).
 *
 * Reads tear-free 512x192 FV56 (packed RGB565: top LCD x=0..255, bottom LCD
 * x=256..511) frames from the FPGA capture slots and presents four
 * live-switchable 1280x720 BGRX8888 layouts on perf1 without rebuilding RTL:
 *   0: Stacked      top (400,   0, 480x360)  bottom (400, 360, 480x360)
 *   1: Side-by-Side top (160, 180, 480x360)  bottom (640, 180, 480x360)
 *   2: Top-Focus    top ( 64,  72, 768x576)  bottom (864, 216, 384x288)
 *   3: Bottom-Focus top ( 64, 216, 384x288)  bottom (448,  72, 768x576)
 *
 * Cycles layout on rising edge of L+R+Select (gamepad) or Tab (HID 0x2B).
 * Publishes the active bottom-LCD touch hitbox via fes_presenter_publish_touch_rect()
 * at shared_mem + 0x400 so both Linux and FesOS map stylus taps accurately.
 */
#include "fes_appcore.h"

#include <stdint.h>

#define NDS_WIDTH          256u
#define NDS_HEIGHT         192u
#define NDS_CAP_WIDTH      512u
#define NDS_CAP_MAGIC_FV56 0x36355646u /* "FV56" */
#define NDS_CAP_SLOT_BYTES (2u * 1024u * 1024u)
#define NDS_CAP_TRAILER_OFF (NDS_CAP_SLOT_BYTES - 64u)
#define NDS_CAP_STRIDE_WORDS 400u /* CpuHdmiScaler::kCaptureRgb565StrideWords */

#define OUT_WIDTH  1280u
#define OUT_HEIGHT 720u

/* Standard gamepad bit positions matching fes_input_snapshot_t.pad_buttons[0]. */
#define PAD_BTN_SELECT (1u << 2)
#define PAD_BTN_L      (1u << 10)
#define PAD_BTN_R      (1u << 11)
#define PAD_COMBO_MASK (PAD_BTN_L | PAD_BTN_R | PAD_BTN_SELECT)
#define HID_KEY_TAB    0x2Bu

typedef struct nds_rect {
    uint16_t x;
    uint16_t y;
    uint16_t w;
    uint16_t h;
} nds_rect_t;

typedef struct nds_layout {
    nds_rect_t top;
    nds_rect_t bottom;
} nds_layout_t;

#define NDS_LAYOUT_COUNT 4u

static const nds_layout_t g_layouts[NDS_LAYOUT_COUNT] = {
    /* 0: Stacked (matches kNdsStacked) */
    { {400u,   0u, 480u, 360u}, {400u, 360u, 480u, 360u} },
    /* 1: Side-by-Side (matches kNdsSideBySide) */
    { {160u, 180u, 480u, 360u}, {640u, 180u, 480u, 360u} },
    /* 2: Top-Focus */
    { { 64u,  72u, 768u, 576u}, {864u, 216u, 384u, 288u} },
    /* 3: Bottom-Focus */
    { { 64u, 216u, 384u, 288u}, {448u,  72u, 768u, 576u} },
};

static uint32_t g_layout_idx = 0u;
static uint32_t g_last_seq = 0u;
static uint32_t g_prev_combo = 0u;
static uint32_t g_prev_tab = 0u;
static uint32_t g_active_slot = 0u;
static int g_have_frame = 0;

/* Persistent scratch-free BGRX8888 lookup helper for RGB565. */
static inline uint32_t rgb565_to_bgrx(uint16_t v) {
    uint32_t r5 = (v >> 11) & 0x1Fu;
    uint32_t g6 = (v >> 5)  & 0x3Fu;
    uint32_t b5 = v & 0x1Fu;
    uint32_t r = (r5 << 3) | (r5 >> 2);
    uint32_t g = (g6 << 2) | (g6 >> 4);
    uint32_t b = (b5 << 3) | (b5 >> 2);
    return 0xFF000000u | (r << 16) | (g << 8) | b;
}

static inline int is_newer_seq(uint32_t a, uint32_t b) {
    return (a != b) && ((int32_t)(a - b) > 0);
}

static int read_cycle_trigger(const fes_input_snapshot_t *in) {
    if (!in) {
        return 0;
    }
    uint32_t pad0 = 0u;
    uint8_t kbd[8] = {0};
    int got_snapshot = 0;
    for (int attempt = 0; attempt < 4; ++attempt) {
        uint64_t s1 = __atomic_load_n(&in->seq, __ATOMIC_ACQUIRE);
        if (s1 & 1ULL) {
            continue;
        }
        pad0 = in->pad_buttons[0];
        for (int i = 0; i < 8; ++i) {
            kbd[i] = in->kbd_hid[i];
        }
        __atomic_thread_fence(__ATOMIC_ACQUIRE);
        uint64_t s2 = __atomic_load_n(&in->seq, __ATOMIC_RELAXED);
        if (s1 == s2) {
            got_snapshot = 1;
            break;
        }
    }
    if (!got_snapshot) {
        return 0;
    }
    uint32_t combo = ((pad0 & PAD_COMBO_MASK) == PAD_COMBO_MASK) ? 1u : 0u;
    uint32_t tab = 0u;
    for (int i = 2; i < 8; ++i) {
        if (kbd[i] == HID_KEY_TAB) {
            tab = 1u;
            break;
        }
    }
    int trig = (combo && !g_prev_combo) || (tab && !g_prev_tab);
    g_prev_combo = combo;
    g_prev_tab = tab;
    return trig;
}

static void clear_frame(uint32_t *fb) {
    for (uint32_t i = 0u; i < OUT_WIDTH * OUT_HEIGHT; ++i) {
        fb[i] = 0xFF000000u;
    }
}

static void blit_panel_nn(uint32_t *fb, const uint32_t *src_bgrx, uint32_t src_x_off,
                          nds_rect_t dst) {
    /* Nearest-neighbor blit with precomputed X offsets (no division in inner loop). */
    uint16_t x_map[768];
    for (uint32_t dx = 0u; dx < dst.w; ++dx) {
        x_map[dx] = (uint16_t)(src_x_off + (dx * NDS_WIDTH) / dst.w);
    }
    for (uint32_t dy = 0u; dy < dst.h; ++dy) {
        uint32_t sy = (dy * NDS_HEIGHT) / dst.h;
        const uint32_t *srow = src_bgrx + sy * NDS_CAP_WIDTH;
        uint32_t *drow = fb + ((uint32_t)dst.y + dy) * OUT_WIDTH + dst.x;
        for (uint32_t dx = 0u; dx < dst.w; ++dx) {
            drow[dx] = srow[x_map[dx]];
        }
    }
}

static int find_newest_fv56(const fes_routine_ctx_t *ctx, uint32_t *out_slot, uint32_t *out_seq) {
    int found = 0;
    uint32_t best_slot = 0u;
    uint32_t best_seq = 0u;
    const uint32_t want_dims = (NDS_HEIGHT << 16) | NDS_CAP_WIDTH;
    for (uint32_t i = 0u; i < 3u; ++i) {
        const volatile uint8_t *base = (const volatile uint8_t *)ctx->capture_slots[i];
        if (!base) {
            continue;
        }
        const volatile uint32_t *tr = (const volatile uint32_t *)(base + NDS_CAP_TRAILER_OFF);
        uint32_t seq = __atomic_load_n(&tr[0], __ATOMIC_ACQUIRE);
        if (seq == 0u) {
            continue;
        }
        uint32_t dims = tr[1] & 0x03FF03FFu;
        uint32_t seq_tail = tr[10];
        uint32_t magic = tr[11];
        if (magic != NDS_CAP_MAGIC_FV56 || seq_tail != seq || dims != want_dims) {
            continue;
        }
        if (!found || is_newer_seq(seq, best_seq)) {
            found = 1;
            best_slot = i;
            best_seq = seq;
        }
    }
    if (found) {
        *out_slot = best_slot;
        *out_seq = best_seq;
    }
    return found;
}

static int snapshot_fv56_to_bgrx(const fes_routine_ctx_t *ctx, uint32_t cap_slot,
                                 uint32_t seq, uint32_t *tmp_bgrx) {
    const volatile uint8_t *base = (const volatile uint8_t *)ctx->capture_slots[cap_slot];
    const volatile uint32_t *words = (const volatile uint32_t *)base;
    const volatile uint32_t *tr = (const volatile uint32_t *)(base + NDS_CAP_TRAILER_OFF);
    if (__atomic_load_n(&tr[0], __ATOMIC_ACQUIRE) != seq || tr[10] != seq || tr[11] != NDS_CAP_MAGIC_FV56) {
        return 0;
    }
    for (uint32_t y = 0u; y < NDS_HEIGHT; ++y) {
        const volatile uint32_t *srow = words + y * NDS_CAP_STRIDE_WORDS;
        uint32_t *drow = tmp_bgrx + y * NDS_CAP_WIDTH;
        for (uint32_t wx = 0u; wx < (NDS_CAP_WIDTH / 2u); ++wx) {
            uint32_t pair = srow[wx];
            drow[wx * 2u]      = rgb565_to_bgrx((uint16_t)(pair & 0xFFFFu));
            drow[wx * 2u + 1u] = rgb565_to_bgrx((uint16_t)(pair >> 16));
        }
    }
    __atomic_thread_fence(__ATOMIC_ACQUIRE);
    if (__atomic_load_n(&tr[0], __ATOMIC_RELAXED) != seq || tr[10] != seq || tr[11] != NDS_CAP_MAGIC_FV56) {
        return 0;
    }
    return 1;
}

static int nds_presenter_init(fes_routine_ctx_t *ctx) {
    if (!ctx) {
        return -1;
    }
    g_layout_idx = 0u;
    g_last_seq = 0u;
    g_prev_combo = 0u;
    g_prev_tab = 0u;
    g_active_slot = fes_presenter_back_slot(ctx, 0u);
    g_have_frame = 0;
    const nds_rect_t b = g_layouts[g_layout_idx].bottom;
    fes_presenter_publish_touch_rect(ctx, b.x, b.y, b.w, b.h);
    return 0;
}

static void render_current(fes_routine_ctx_t *ctx, const uint32_t *bgrx_frame) {
    g_active_slot = fes_presenter_back_slot(ctx, g_active_slot);
    uint32_t *fb = (uint32_t *)ctx->scanout_slots[g_active_slot & 1u];
    if (!fb || !ctx->host || !ctx->host->scanout_present) {
        return;
    }
    const nds_layout_t lay = g_layouts[g_layout_idx];
    clear_frame(fb);
    blit_panel_nn(fb, bgrx_frame, 0u, lay.top);
    blit_panel_nn(fb, bgrx_frame, NDS_WIDTH, lay.bottom);
    if (ctx->host->scanout_present(g_active_slot & 1u, 0u) == 0) {
        g_active_slot = fes_presenter_back_slot(ctx, g_active_slot ^ 1u);
    }
}

static void nds_presenter_run(fes_routine_ctx_t *ctx) {
    /* Double-buffered 512 * 192 * 4 = 393,216 B BSS buffers so a rejected
     * snapshot never overwrites the last validated frame. */
    static uint32_t s_frame_bgrx[2][NDS_CAP_WIDTH * NDS_HEIGHT];
    static uint32_t s_front_buf = 0u;

    while (!ctx->stop_req || __atomic_load_n(ctx->stop_req, __ATOMIC_ACQUIRE) == 0u) {
        int dirty = 0;
        if (ctx->host && read_cycle_trigger(ctx->host->input)) {
            g_layout_idx = (g_layout_idx + 1u) % NDS_LAYOUT_COUNT;
            const nds_rect_t b = g_layouts[g_layout_idx].bottom;
            fes_presenter_publish_touch_rect(ctx, b.x, b.y, b.w, b.h);
            dirty = 1;
        }
        uint32_t cap_slot = 0u, cap_seq = 0u;
        if (find_newest_fv56(ctx, &cap_slot, &cap_seq) &&
            (!g_have_frame || is_newer_seq(cap_seq, g_last_seq))) {
            uint32_t back = s_front_buf ^ 1u;
            if (snapshot_fv56_to_bgrx(ctx, cap_slot, cap_seq, s_frame_bgrx[back])) {
                s_front_buf = back;
                g_last_seq = cap_seq;
                g_have_frame = 1;
                dirty = 1;
            }
        }
        if (dirty && g_have_frame) {
            render_current(ctx, s_frame_bgrx[s_front_buf]);
        }
#if defined(__aarch64__)
        if (!dirty) {
            __asm__ volatile("yield" ::: "memory");
        }
#else
        break;
#endif
    }
}

static void nds_presenter_quiesce(fes_routine_ctx_t *ctx) {
    (void)ctx;
}

static const fes_routine_vtable_t g_nds_presenter_vt = {
    FES_APPCORE_ABI_VERSION,
    0u,
    nds_presenter_init,
    nds_presenter_run,
    0,
    nds_presenter_quiesce,
    0,
};

FES_APPCORE_EXPORT("nds_presenter", g_nds_presenter_vt);
