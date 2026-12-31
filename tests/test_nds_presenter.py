#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Unit test for cores/fes-nds/cpu/nds_presenter.c (layouts, FV56 reader, touch rect)."""

from __future__ import annotations

import ctypes
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
MISTEROSS = HERE.parent
NDS_PRESENTER_C = MISTEROSS / "cores/fes-nds/cpu/nds_presenter.c"


def _find_appcore_sdk() -> Path | None:
    env = os.environ.get("FES_APPCORE_INC")
    cands = ([Path(env)] if env else []) + [
        MISTEROSS.parents[1] / "sources/FogCast/appcore/include",  # assembled tree (.fes-assembled)
        MISTEROSS / "sources/FogCast/appcore/include",
        MISTEROSS.parents[1] / "de25-appcore-sdk-bench/sources/FogCast/appcore/include",
    ]
    for cand in cands:
        hdr = cand / "fes_appcore.h"
        if hdr.is_file() and "fes_presenter_publish_touch_rect" in hdr.read_text(encoding="utf-8"):
            return cand
    return None


HOST_TEST_C = r"""
#include "fes_appcore.h"
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern const fes_appcore_export_t _fes_appcore_exp_g_nds_presenter_vt;

static int g_presents = 0;
static uint32_t g_last_slot = 99;
static int mock_present(uint32_t slot, uint32_t crop) {
    (void)crop;
    g_last_slot = slot;
    g_presents++;
    return 0;
}

static void write_fv56(uint8_t *slot, uint32_t seq, uint16_t top_px, uint16_t bot_px) {
    uint32_t *words = (uint32_t *)slot;
    for (uint32_t y = 0; y < 192; ++y) {
        uint32_t *row = words + y * 400;
        for (uint32_t wx = 0; wx < 128; ++wx) {
            row[wx] = ((uint32_t)top_px << 16) | top_px;
        }
        for (uint32_t wx = 128; wx < 256; ++wx) {
            row[wx] = ((uint32_t)bot_px << 16) | bot_px;
        }
    }
    uint32_t *tr = (uint32_t *)(slot + (2u * 1024u * 1024u) - 64u);
    tr[0] = seq;
    tr[1] = (192u << 16) | 512u;
    tr[10] = seq;
    tr[11] = 0x36355646u;
}

static void check_touch(const uint8_t *shared, uint16_t x, uint16_t y, uint16_t w, uint16_t h) {
    const fes_presenter_touch_rect_t *r = (const fes_presenter_touch_rect_t *)(shared + FES_SHARED_TOUCH_RECT_OFFSET);
    assert(r->magic == FES_PRESENTER_TOUCH_MAGIC);
    assert((r->seq & 1u) == 0u && r->seq > 0u);
    assert(r->x == x && r->y == y && r->width == w && r->height == h);
}

int main(void) {
    uint8_t *cap0 = calloc(1, 2u * 1024u * 1024u);
    uint8_t *fb0 = calloc(1280 * 720, 4);
    uint8_t *fb1 = calloc(1280 * 720, 4);
    uint8_t shared[4096];
    memset(shared, 0, sizeof(shared));
    fes_input_snapshot_t in;
    memset(&in, 0, sizeof(in));
    fes_host_api_v1_t host = {sizeof(host), 1, &in, 0, 0, 0, 0, mock_present, 0};
    fes_routine_ctx_t ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.abi_version = 1;
    ctx.slot_id = FES_SLOT_PERF1;
    ctx.shared_mem = shared;
    ctx.shared_bytes = sizeof(shared);
    ctx.scanout_slots[0] = fb0;
    ctx.scanout_slots[1] = fb1;
    ctx.capture_slots[0] = cap0;
    ctx.host = &host;

    /* Pure red top (0xF800 -> 0xFFFF0000), pure blue bottom (0x001F -> 0xFF0000FF). */
    write_fv56(cap0, 1, 0xF800u, 0x001Fu);

    const fes_routine_vtable_t *vt = _fes_appcore_exp_g_nds_presenter_vt.vtable;
    assert(vt->init(&ctx) == 0);
    /* Layout 0: Stacked */
    check_touch(shared, 400, 360, 480, 360);
    /* Reject stale magic in tr[4] with zero tr[11]. */
    {
        uint32_t *tr = (uint32_t *)(cap0 + (2u * 1024u * 1024u) - 64u);
        tr[4] = 0x36355646u;
        tr[11] = 0u;
        vt->run(&ctx);
        assert(g_presents == 0);
        tr[4] = 0u;
        tr[11] = 0x36355646u;
        /* Reject mismatched mirrored trailer sequence tr[10] != tr[0]. */
        tr[10] = 2u;
        vt->run(&ctx);
        assert(g_presents == 0);
        tr[10] = 1u;
    }
    vt->run(&ctx);
    assert(g_presents == 1);
    uint32_t *p = (uint32_t *)fb0;
    assert(p[0] == 0xFF000000u);                  /* pillarbox black */
    assert(p[0 * 1280 + 400] == 0xFFFF0000u);     /* top LCD red */
    assert(p[360 * 1280 + 400] == 0xFF0000FFu);   /* bottom LCD blue */

    /* Press Tab -> Layout 1: Side-by-Side */
    in.kbd_hid[2] = 0x2Bu;
    vt->run(&ctx);
    check_touch(shared, 640, 180, 480, 360);
    assert(g_presents == 2);
    p = (uint32_t *)fb1;
    assert(p[180 * 1280 + 160] == 0xFFFF0000u);
    assert(p[180 * 1280 + 640] == 0xFF0000FFu);

    /* Release Tab, press L+R+Select -> Layout 2: Top-Focus */
    in.kbd_hid[2] = 0;
    vt->run(&ctx);
    in.pad_buttons[0] = (1u << 2) | (1u << 10) | (1u << 11);
    vt->run(&ctx);
    check_touch(shared, 864, 216, 384, 288);
    p = (uint32_t *)fb0;
    assert(p[72 * 1280 + 64] == 0xFFFF0000u);
    assert(p[216 * 1280 + 864] == 0xFF0000FFu);

    /* Release combo, press Tab -> Layout 3: Bottom-Focus */
    in.pad_buttons[0] = 0;
    in.kbd_hid[2] = 0x2Bu;
    vt->run(&ctx);
    check_touch(shared, 448, 72, 768, 576);
    p = (uint32_t *)fb1;
    assert(p[216 * 1280 + 64] == 0xFFFF0000u);
    assert(p[72 * 1280 + 448] == 0xFF0000FFu);

    free(cap0);
    free(fb0);
    free(fb1);
    puts("NDS_PRESENTER_TEST PASS");
    return 0;
}
"""

BACK_SLOT_TEST_C = r"""
#include "fes_appcore.h"
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern const fes_appcore_export_t _fes_appcore_exp_g_nds_presenter_vt;

static fes_viewport_hint_t g_vp;
static uint32_t g_last_slot = 99;
static int g_presents = 0;
static int mock_present(uint32_t slot, uint32_t crop) {
    (void)crop;
    assert(slot == g_vp.back_slot);
    g_last_slot = slot;
    g_vp.back_slot = slot ^ 1u;
    g_presents++;
    return 0;
}

static void write_fv56(uint8_t *slot, uint32_t seq, uint16_t top_px, uint16_t bot_px) {
    uint32_t *words = (uint32_t *)slot;
    for (uint32_t y = 0; y < 192; ++y) {
        uint32_t *row = words + y * 400;
        for (uint32_t wx = 0; wx < 128; ++wx) row[wx] = ((uint32_t)top_px << 16) | top_px;
        for (uint32_t wx = 128; wx < 256; ++wx) row[wx] = ((uint32_t)bot_px << 16) | bot_px;
    }
    uint32_t *tr = (uint32_t *)(slot + (2u * 1024u * 1024u) - 64u);
    tr[0] = seq;
    tr[1] = (192u << 16) | 512u;
    tr[10] = seq;
    tr[11] = 0x36355646u;
}

int main(void) {
    uint8_t *cap0 = calloc(1, 2u * 1024u * 1024u);
    uint8_t *fb0 = calloc(1280 * 720, 4);
    uint8_t *fb1 = calloc(1280 * 720, 4);
    uint8_t shared[4096];
    memset(shared, 0, sizeof(shared));
    memset(&g_vp, 0, sizeof(g_vp));
    g_vp.width = 1280;
    g_vp.height = 720;
    g_vp.back_slot = 1u;
    fes_input_snapshot_t in;
    memset(&in, 0, sizeof(in));
    fes_host_api_v1_t host = {sizeof(host), 1, &in, &g_vp, 0, 0, 0, mock_present, 0};
    fes_routine_ctx_t ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.abi_version = 1;
    ctx.slot_id = FES_SLOT_PERF1;
    ctx.shared_mem = shared;
    ctx.shared_bytes = sizeof(shared);
    ctx.scanout_slots[0] = fb0;
    ctx.scanout_slots[1] = fb1;
    ctx.capture_slots[0] = cap0;
    ctx.host = &host;

    write_fv56(cap0, 1, 0xF800u, 0x001Fu);
    const fes_routine_vtable_t *vt = _fes_appcore_exp_g_nds_presenter_vt.vtable;
    assert(vt->init(&ctx) == 0);
    vt->run(&ctx);
    assert(g_presents == 1 && g_last_slot == 1u && g_vp.back_slot == 0u);
    assert(((uint32_t *)fb0)[0] == 0u);
    assert(((uint32_t *)fb1)[400] == 0xFFFF0000u);

    in.kbd_hid[2] = 0x2Bu;
    vt->run(&ctx);
    assert(g_presents == 2 && g_last_slot == 0u && g_vp.back_slot == 1u);
    assert(((uint32_t *)fb0)[180 * 1280 + 160] == 0xFFFF0000u);

    free(cap0);
    free(fb0);
    free(fb1);
    puts("NDS_BACK_SLOT_TEST PASS");
    return 0;
}
"""

INPUT_RETRY_EDGE_TEST_C = r"""
#include "fes_appcore.h"
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern const fes_appcore_export_t _fes_appcore_exp_g_nds_presenter_vt;

static fes_viewport_hint_t g_vp;
static int mock_present(uint32_t slot, uint32_t crop) {
    (void)crop;
    g_vp.back_slot = slot ^ 1u;
    return 0;
}

static void write_fv56(uint8_t *slot, uint32_t seq, uint16_t top_px, uint16_t bot_px) {
    uint32_t *words = (uint32_t *)slot;
    for (uint32_t y = 0; y < 192; ++y) {
        uint32_t *row = words + y * 400;
        for (uint32_t wx = 0; wx < 128; ++wx) row[wx] = ((uint32_t)top_px << 16) | top_px;
        for (uint32_t wx = 128; wx < 256; ++wx) row[wx] = ((uint32_t)bot_px << 16) | bot_px;
    }
    uint32_t *tr = (uint32_t *)(slot + (2u * 1024u * 1024u) - 64u);
    tr[0] = seq;
    tr[1] = (192u << 16) | 512u;
    tr[10] = seq;
    tr[11] = 0x36355646u;
}

static void check_touch(const uint8_t *shared, uint16_t x, uint16_t y, uint16_t w, uint16_t h) {
    const fes_presenter_touch_rect_t *r = (const fes_presenter_touch_rect_t *)(shared + FES_SHARED_TOUCH_RECT_OFFSET);
    assert(r->magic == FES_PRESENTER_TOUCH_MAGIC);
    assert((r->seq & 1u) == 0u && r->seq > 0u);
    assert(r->x == x && r->y == y && r->width == w && r->height == h);
}

int main(void) {
    uint8_t *cap0 = calloc(1, 2u * 1024u * 1024u);
    uint8_t *fb0 = calloc(1280 * 720, 4);
    uint8_t *fb1 = calloc(1280 * 720, 4);
    uint8_t shared[4096];
    memset(shared, 0, sizeof(shared));
    memset(&g_vp, 0, sizeof(g_vp));
    g_vp.width = 1280;
    g_vp.height = 720;
    fes_input_snapshot_t in;
    memset(&in, 0, sizeof(in));
    fes_host_api_v1_t host = {sizeof(host), 1, &in, &g_vp, 0, 0, 0, mock_present, 0};
    fes_routine_ctx_t ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.abi_version = 1;
    ctx.slot_id = FES_SLOT_PERF1;
    ctx.shared_mem = shared;
    ctx.shared_bytes = sizeof(shared);
    ctx.scanout_slots[0] = fb0;
    ctx.scanout_slots[1] = fb1;
    ctx.capture_slots[0] = cap0;
    ctx.host = &host;

    write_fv56(cap0, 1, 0xF800u, 0x001Fu);
    const fes_routine_vtable_t *vt = _fes_appcore_exp_g_nds_presenter_vt.vtable;
    assert(vt->init(&ctx) == 0);
    /* Layout 0 initially; Tab held at seq=2 triggers switch to Layout 1. */
    in.seq = 2;
    in.kbd_hid[2] = 0x2Bu;
    vt->run(&ctx);
    check_touch(shared, 640, 180, 480, 360);

    /* Odd seq=3 exhausts retries while Tab stays held; edge state must be preserved. */
    in.seq = 3;
    vt->run(&ctx);
    check_touch(shared, 640, 180, 480, 360);

    /* Even seq=4 with Tab still held must NOT re-trigger Layout 2. */
    in.seq = 4;
    vt->run(&ctx);
    check_touch(shared, 640, 180, 480, 360);

    /* Release and press again -> Layout 2. */
    in.seq = 6;
    in.kbd_hid[2] = 0;
    vt->run(&ctx);
    in.seq = 8;
    in.kbd_hid[2] = 0x2Bu;
    vt->run(&ctx);
    check_touch(shared, 864, 216, 384, 288);

    free(cap0);
    free(fb0);
    free(fb1);
    puts("NDS_INPUT_RETRY_EDGE_TEST PASS");
    return 0;
}
"""


class NdsPresenterTests(unittest.TestCase):
    def test_host_behavior_all_four_layouts(self) -> None:
        inc = _find_appcore_sdk()
        cc = shutil.which("gcc") or shutil.which("cc")
        if inc is None or cc is None:
            self.skipTest("fes_appcore.h or gcc not available")
        with tempfile.TemporaryDirectory(prefix="fes-nds-pres-") as td:
            harness = Path(td) / "test.c"
            exe = Path(td) / "test"
            harness.write_text(HOST_TEST_C, encoding="utf-8")
            subprocess.run(
                [cc, "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror", f"-I{inc}",
                 str(NDS_PRESENTER_C), str(harness), "-o", str(exe)],
                check=True,
            )
            out = subprocess.run([str(exe)], capture_output=True, text=True, check=True)
            self.assertIn("NDS_PRESENTER_TEST PASS", out.stdout)

    def test_honors_viewport_initial_back_slot(self) -> None:
        inc = _find_appcore_sdk()
        cc = shutil.which("gcc") or shutil.which("cc")
        if inc is None or cc is None:
            self.skipTest("fes_appcore.h or gcc not available")
        with tempfile.TemporaryDirectory(prefix="fes-nds-slot-") as td:
            harness = Path(td) / "test_slot.c"
            exe = Path(td) / "test_slot"
            harness.write_text(BACK_SLOT_TEST_C, encoding="utf-8")
            subprocess.run(
                [cc, "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror", f"-I{inc}",
                 str(NDS_PRESENTER_C), str(harness), "-o", str(exe)],
                check=True,
            )
            out = subprocess.run([str(exe)], capture_output=True, text=True, check=True)
            self.assertIn("NDS_BACK_SLOT_TEST PASS", out.stdout)

    def test_preserves_edge_state_when_input_retries_exhaust(self) -> None:
        inc = _find_appcore_sdk()
        cc = shutil.which("gcc") or shutil.which("cc")
        if inc is None or cc is None:
            self.skipTest("fes_appcore.h or gcc not available")
        with tempfile.TemporaryDirectory(prefix="fes-nds-edge-") as td:
            harness = Path(td) / "test_edge.c"
            exe = Path(td) / "test_edge"
            harness.write_text(INPUT_RETRY_EDGE_TEST_C, encoding="utf-8")
            subprocess.run(
                [cc, "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror", f"-I{inc}",
                 str(NDS_PRESENTER_C), str(harness), "-o", str(exe)],
                check=True,
            )
            out = subprocess.run([str(exe)], capture_output=True, text=True, check=True)
            self.assertIn("NDS_INPUT_RETRY_EDGE_TEST PASS", out.stdout)


if __name__ == "__main__":
    unittest.main()
