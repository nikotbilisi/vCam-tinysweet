#include <assert.h>
#include <stdio.h>
#include <stdlib.h>

#include "vcam_abi.h"

static void test_diag_bit_packing(void) {
    vcam_diag1_t in1 = {
        .hook_state  = VCAM_HOOK_INSTALLED,
        .attempts    = 61,
        .enabled     = true,
        .shm_mapped  = true,
        .frame_fresh = false,
        .last_errno  = 13,
        .media_state = VCAM_MEDIA_ACTIVE_VIDEO,
        .cam_width   = 1920,
        .cam_height  = 1080,
    };
    uint64_t raw1 = vcam_pack_diag1(&in1);
    vcam_diag1_t out1 = vcam_unpack_diag1(raw1);
    assert(out1.hook_state == VCAM_HOOK_INSTALLED);
    assert(out1.attempts == 61);
    assert(out1.enabled == true);
    assert(out1.shm_mapped == true);
    assert(out1.frame_fresh == false);
    assert(out1.last_errno == 13);
    assert(out1.media_state == VCAM_MEDIA_ACTIVE_VIDEO);
    assert(out1.cam_width == 1920);
    assert(out1.cam_height == 1080);

    vcam_diag2_t in2 = {
        .all_samples   = 0x200000u,
        .video_samples = 123456u,
        .rendered_ok   = 123450u,
        .render_errors = 99u,
    };
    vcam_diag2_t out2 = vcam_unpack_diag2(vcam_pack_diag2(&in2));
    assert(out2.all_samples == 0xFFFFFu);
    assert(out2.video_samples == 123456u);
    assert(out2.rendered_ok == 123450u);
    assert(out2.render_errors == 0xFu);
}

static void test_pts_vfr_selector(void) {
    const double pts[5] = { 0.00, 0.03, 0.11, 0.45, 0.80 };
    assert(vcam_pts_select_index(pts, 5, 1.0, 0.00, true) == 0);
    assert(vcam_pts_select_index(pts, 5, 1.0, 0.029, true) == 0);
    assert(vcam_pts_select_index(pts, 5, 1.0, 0.03, true) == 1);
    assert(vcam_pts_select_index(pts, 5, 1.0, 0.30, true) == 2);
    assert(vcam_pts_select_index(pts, 5, 1.0, 0.99, true) == 4);
    assert(vcam_pts_select_index(pts, 5, 1.0, 2.12, true) == 2);
    assert(vcam_pts_select_index(pts, 5, 1.0, 9.50, false) == 4);
}

static void test_nv12_and_p010_seqlock_arena(void) {
    assert(vcam_u8_to_p010(0x00) == 0x0000u);
    assert(vcam_u8_to_p010(0xFF) == 0xFFC0u);
    assert(vcam_u8_to_p010(0x80) == 0x8080u);

    vcam_shm_arena_t *arena = (vcam_shm_arena_t *)calloc(1, sizeof(vcam_shm_arena_t));
    assert(arena != NULL);
    arena->magic = VCAM_SHM_MAGIC;

    vcam_shm_slot_t *slot = &arena->slots[1];
    slot->width = 4;
    slot->height = 4;
    slot->y_stride = 4;
    slot->uv_stride = 4;
    memset(slot->y_plane, 0xFF, 16);
    memset(slot->uv_plane, 0x80, 8);

    /* Odd seq (writer in progress) must be rejected for both 8-bit & 10-bit */
    atomic_store_explicit(&slot->seq, 1ULL, memory_order_release);
    atomic_store_explicit(&arena->active_slot, 1u, memory_order_release);

    uint8_t dst_y[16] = {0};
    uint8_t dst_uv[8] = {0};
    uint16_t p010_y[16] = {0};
    uint16_t p010_uv[8] = {0};
    assert(vcam_shm_copy_nv12_to_planes(arena, dst_y, 4, dst_uv, 4, 4, 4) == false);
    assert(vcam_shm_copy_nv12_to_p010_planes(arena, (uint8_t *)p010_y, 8, (uint8_t *)p010_uv, 8, 4, 4) == false);

    /* Even seq (writer finished) must copy cleanly */
    atomic_store_explicit(&slot->seq, 2ULL, memory_order_release);
    assert(vcam_shm_copy_nv12_to_planes(arena, dst_y, 4, dst_uv, 4, 4, 4) == true);
    assert(dst_y[0] == 0xFF && dst_y[15] == 0xFF);
    assert(dst_uv[0] == 0x80 && dst_uv[7] == 0x80);

    assert(vcam_shm_copy_nv12_to_p010_planes(arena, (uint8_t *)p010_y, 8, (uint8_t *)p010_uv, 8, 4, 4) == true);
    assert(p010_y[0] == 0xFFC0u && p010_y[15] == 0xFFC0u);
    assert(p010_uv[0] == 0x8080u && p010_uv[7] == 0x8080u);

    /* Invalid strides & unaligned P010 strides must be rejected safely */
    assert(vcam_shm_copy_nv12_to_planes(arena, dst_y, 2, dst_uv, 4, 4, 4) == false);
    assert(vcam_shm_copy_nv12_to_planes(arena, dst_y, 4, dst_uv, 2, 4, 4) == false);
    assert(vcam_shm_copy_nv12_to_p010_planes(arena, (uint8_t *)p010_y, 6, (uint8_t *)p010_uv, 8, 4, 4) == false);
    assert(vcam_shm_copy_nv12_to_p010_planes(arena, (uint8_t *)p010_y, 9, (uint8_t *)p010_uv, 8, 4, 4) == false);

    /* Dimension transition fallback (4x4 -> 6x6 nearest-neighbor) for both 8-bit & 10-bit */
    uint8_t scaled_y[36] = {0};
    uint8_t scaled_uv[18] = {0};
    uint16_t scaled_p010_y[36] = {0};
    uint16_t scaled_p010_uv[18] = {0};
    assert(vcam_shm_copy_nv12_to_planes(arena, scaled_y, 6, scaled_uv, 6, 6, 6) == true);
    assert(scaled_y[0] == 0xFF && scaled_y[35] == 0xFF);
    assert(scaled_uv[0] == 0x80 && scaled_uv[17] == 0x80);

    assert(vcam_shm_copy_nv12_to_p010_planes(arena, (uint8_t *)scaled_p010_y, 12, (uint8_t *)scaled_p010_uv, 12, 6, 6) == true);
    assert(scaled_p010_y[0] == 0xFFC0u && scaled_p010_y[35] == 0xFFC0u);
    assert(scaled_p010_uv[0] == 0x8080u && scaled_p010_uv[17] == 0x8080u);

    free(arena);
}

static void test_monotonic_heartbeat(void) {
    assert(vcam_heartbeat_is_fresh(0, 1000, 3000) == false);
    assert(vcam_heartbeat_is_fresh(1000, 1000, 3000) == true);
    assert(vcam_heartbeat_is_fresh(1000, 4000, 3000) == true);
    assert(vcam_heartbeat_is_fresh(1000, 4001, 3000) == false);
    assert(vcam_heartbeat_is_fresh(5000, 4000, 3000) == false);
}

static void test_headless_publishers(void) {
    vcam_shm_arena_t *arena = (vcam_shm_arena_t *)calloc(1, sizeof(vcam_shm_arena_t));
    assert(arena != NULL);
    arena->magic = VCAM_SHM_MAGIC;

    /* 1. Pure white 4x4 BGRA -> NV12 (Y=255, Cb=128, Cr=128) */
    uint8_t bgra[4 * 4 * 4];
    memset(bgra, 0xFF, sizeof(bgra));
    vcam_publish_bgra_to_shm(arena, bgra, 16, 4, 4, 1234ULL);
    uint8_t out_y[16] = {0};
    uint8_t out_uv[8] = {0};
    assert(vcam_shm_copy_nv12_to_planes(arena, out_y, 4, out_uv, 4, 4, 4) == true);
    assert(out_y[0] == 255 && out_y[15] == 255);
    assert(out_uv[0] == 128 && out_uv[1] == 128);

    /* 2. NV12 90-degree CW rotation + mirror on 4x2 -> 4x4, plus odd-dimension 5x3 guard */
    uint8_t src_y[8]  = { 10, 20, 30, 40,
                          50, 60, 70, 80 };
    uint8_t src_uv[4] = { 100, 110, 120, 130 };
    for (int rot = 0; rot < 360; rot += 90) {
        vcam_publish_nv12_transformed_to_shm(arena, src_y, 4, src_uv, 4, 4, 2, 4, 4, rot, true, 5678ULL);
        assert(vcam_shm_copy_nv12_to_planes(arena, out_y, 4, out_uv, 4, 4, 4) == true);
    }

    uint8_t odd_y[5 * 3];
    uint8_t odd_uv[6 * 1];
    memset(odd_y, 90, sizeof(odd_y));
    memset(odd_uv, 128, sizeof(odd_uv));
    for (int rot = 0; rot < 360; rot += 90) {
        vcam_publish_nv12_transformed_to_shm(arena, odd_y, 5, odd_uv, 6, 5, 3, 4, 4, rot, false, 9999ULL);
        assert(vcam_shm_copy_nv12_to_planes(arena, out_y, 4, out_uv, 4, 4, 4) == true);
        assert(out_y[0] == 90 && out_uv[0] == 128);
    }

    /* 3. High-resolution camera sensors (>1920px, e.g. iPhone 2544x1432 & 4032x3024) must fit proportionally */
    uint32_t fw = 0, fh = 0;
    vcam_fit_shm_dims(2544, 1432, &fw, &fh);
    assert(fw == 1920 && fh == 1080);
    vcam_fit_shm_dims(4032, 3024, &fw, &fh);
    assert(fw == 1920 && fh == 1440);
    vcam_fit_shm_dims(3024, 4032, &fw, &fh);
    assert(fw == 1440 && fh == 1920);
    vcam_fit_shm_dims(1280, 720, &fw, &fh);
    assert(fw == 1280 && fh == 720);
    vcam_fit_shm_dims(0, 0, &fw, &fh);
    assert(fw == 1080 && fh == 1920);

    /* Ensure publishing with dst_w=2544, dst_h=1432 succeeds instead of dropping the frame */
    vcam_publish_nv12_transformed_to_shm(arena, src_y, 4, src_uv, 4, 4, 2, 2544, 1432, 0, false, 7777ULL);
    assert(vcam_shm_copy_nv12_to_planes(arena, out_y, 4, out_uv, 4, 4, 4) == true);

    /* 4. Control rotation bitfield & VCM container validation + VFR frame selector */
    assert(vcam_ctrl_rotation_deg(0ULL) == 0);
    assert(vcam_ctrl_rotation_deg(1ULL << VCAM_CTRL_ROT_SHIFT) == 90);
    assert(vcam_ctrl_rotation_deg(2ULL << VCAM_CTRL_ROT_SHIFT) == 180);
    assert(vcam_ctrl_rotation_deg(3ULL << VCAM_CTRL_ROT_SHIFT) == 270);

    /* Build a valid 3-frame 4x4 VCM container in memory */
    const uint32_t vw = 4, vh = 4, nframes = 3;
    const uint64_t fbytes = vw * vh + vw * (vh / 2u); /* 24 bytes */
    const uint64_t pts_off = (sizeof(vcam_vcm_header_t) + nframes * fbytes + 7ULL) & ~7ULL;
    const size_t total_sz = (size_t)(pts_off + nframes * sizeof(uint64_t));
    uint8_t *vcm = (uint8_t *)calloc(1, total_sz);
    assert(vcm != NULL);
    vcam_vcm_header_t *hdr = (vcam_vcm_header_t *)vcm;
    hdr->magic = VCAM_VCM_MAGIC;
    hdr->width = vw;
    hdr->height = vh;
    hdr->frame_count = nframes;
    hdr->is_video = 1;
    hdr->duration_ns = 300000000ULL; /* 300ms */
    hdr->frame_byte_size = fbytes;
    hdr->pts_offset = pts_off;
    uint64_t *pts = (uint64_t *)(void *)(vcm + pts_off);
    pts[0] = 0ULL;
    pts[1] = 100000000ULL;
    pts[2] = 200000000ULL;
    assert(vcam_vcm_validate(vcm, total_sz) == true);
    assert(vcam_vcm_validate(vcm, total_sz - 1) == false);
    assert(vcam_vcm_select_frame(hdr, pts, 0ULL) == 0u);
    assert(vcam_vcm_select_frame(hdr, pts, 99999999ULL) == 0u);
    assert(vcam_vcm_select_frame(hdr, pts, 100000000ULL) == 1u);
    assert(vcam_vcm_select_frame(hdr, pts, 250000000ULL) == 2u);
    assert(vcam_vcm_select_frame(hdr, pts, 410000000ULL) == 1u); /* wraps mod 300ms -> 110ms */
    free(vcm);

    /* 5. Aspect-Fill and Aspect-Fit (letterbox) on mismatched aspect ratios (portrait 4x8 -> landscape 8x4) */
    uint8_t p_y[32];
    uint8_t p_uv[16];
    memset(p_y, 200, sizeof(p_y));
    memset(p_uv, 128, sizeof(p_uv));
    vcam_publish_nv12_transformed_to_shm(arena, p_y, 4, p_uv, 4, 4, 8, 4, 8, 0, false, 1111ULL);
    uint8_t land_y[32] = {0};
    uint8_t land_uv[16] = {0};
    uint16_t land_p010_y[32] = {0};
    uint16_t land_p010_uv[16] = {0};
    /* Fill: entire 8x4 frame is filled with luma 200 */
    assert(vcam_shm_copy_nv12_to_planes_ex(arena, land_y, 8, land_uv, 8, 8, 4, false) == true);
    assert(land_y[0] == 200 && land_y[31] == 200);
    /* Fit (letterbox): 4x8 into 8x4 -> centered 2x4 box at x=2..3, left/right borders are black (0) */
    assert(vcam_shm_copy_nv12_to_planes_ex(arena, land_y, 8, land_uv, 8, 8, 4, true) == true);
    assert(land_y[0] == 0 && land_y[3] == 200 && land_y[7] == 0);
    assert(vcam_shm_copy_nv12_to_p010_planes_ex(arena, (uint8_t *)land_p010_y, 16, (uint8_t *)land_p010_uv, 16, 8, 4, true) == true);
    assert(land_p010_y[0] == 0 && land_p010_y[3] == vcam_u8_to_p010(200) && land_p010_y[7] == 0);

    free(arena);
}

int main(void) {
    test_diag_bit_packing();
    test_pts_vfr_selector();
    test_nv12_and_p010_seqlock_arena();
    test_monotonic_heartbeat();
    test_headless_publishers();
    puts("All VCam ABI, VFR PTS, NV12/P010 seqlock, publisher, and heartbeat tests passed.");
    return 0;
}
