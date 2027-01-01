// What ksafx.m (MetalFX) and ksafg.m (frame generation) share.
#pragma once
#import <Metal/Metal.h>
#include "idm.h"
bool idm_ksa_is_tex(void *p, id<MTLTexture> t);             // p has t's size and format
void *idm_ksa_tex(MTLPixelFormat f, NSUInteger w, NSUInteger h, MTLTextureUsage usage);   // private, resident, retained
void idm_ksa_retire(void **p);
void idm_ksa_copy(RnCmd *cmd, id<MTLTexture> from, id<MTLTexture> to);
void idm_ksa_run(RnCmd *cmd, id<MTLComputePipelineState> p, id<MTLTexture> const *tex, int n, const void *bytes, uint32_t len, NSUInteger w, NSUInteger h);
id<MTL4Compiler> idm_ksa_compiler(void);
// ksafg.m
typedef struct KsaFgFrame { uint32_t in_w, in_h, cw, ch; float jitter_x, jitter_y, fov, near_plane, far_plane, delta; bool reset; } KsaFgFrame;
void idm_ksafg_take(RnCmd *cmd, id<MTLTexture> depth, id<MTLTexture> motion, id<MTLTexture> reactive, const KsaFgFrame *f);   // after each temporal upscale
