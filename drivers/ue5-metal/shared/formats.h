/* DXGI formats: their Metal format, the bytes of one block, the block's width (1, or 4 for BC) and kind. The Windows
   half uses the sizes (footprints, allocation sizes); the Mac half the Metal format. Define FMT_MTL(name) before
   including: the Mac half as MTLPixelFormat##name, the Windows half as 0. A typeless format takes the Metal format of
   its usual typed one and is made viewable in the others; a depth format given as typeless (R32_TYPELESS with depth
   allowed) is chosen at texture creation (depth_format()). */
#pragma once
#include <stdint.h>

enum { FK_TYPELESS = 1, FK_DEPTH = 2, FK_STENCIL = 4, FK_BC = 8 };

struct format { uint32_t dxgi, mtl, bytes, block, kind; };

#define FORMATS(X) \
    X(1, RGBA32Float, 16, 1, FK_TYPELESS) X(2, RGBA32Float, 16, 1, 0) X(3, RGBA32Uint, 16, 1, 0) X(4, RGBA32Sint, 16, 1, 0) \
    X(5, Invalid, 12, 1, FK_TYPELESS) X(6, Invalid, 12, 1, 0) X(7, Invalid, 12, 1, 0) X(8, Invalid, 12, 1, 0) \
    X(9, RGBA16Float, 8, 1, FK_TYPELESS) X(10, RGBA16Float, 8, 1, 0) X(11, RGBA16Unorm, 8, 1, 0) X(12, RGBA16Uint, 8, 1, 0) \
    X(13, RGBA16Snorm, 8, 1, 0) X(14, RGBA16Sint, 8, 1, 0) \
    X(15, RG32Float, 8, 1, FK_TYPELESS) X(16, RG32Float, 8, 1, 0) X(17, RG32Uint, 8, 1, 0) X(18, RG32Sint, 8, 1, 0) \
    X(19, Depth32Float_Stencil8, 8, 1, FK_TYPELESS | FK_DEPTH | FK_STENCIL) X(20, Depth32Float_Stencil8, 8, 1, FK_DEPTH | FK_STENCIL) \
    X(21, Depth32Float_Stencil8, 8, 1, FK_DEPTH) X(22, X32_Stencil8, 8, 1, FK_STENCIL) \
    X(23, RGB10A2Unorm, 4, 1, FK_TYPELESS) X(24, RGB10A2Unorm, 4, 1, 0) X(25, RGB10A2Uint, 4, 1, 0) X(26, RG11B10Float, 4, 1, 0) \
    X(27, RGBA8Unorm, 4, 1, FK_TYPELESS) X(28, RGBA8Unorm, 4, 1, 0) X(29, RGBA8Unorm_sRGB, 4, 1, 0) X(30, RGBA8Uint, 4, 1, 0) \
    X(31, RGBA8Snorm, 4, 1, 0) X(32, RGBA8Sint, 4, 1, 0) \
    X(33, RG16Float, 4, 1, FK_TYPELESS) X(34, RG16Float, 4, 1, 0) X(35, RG16Unorm, 4, 1, 0) X(36, RG16Uint, 4, 1, 0) \
    X(37, RG16Snorm, 4, 1, 0) X(38, RG16Sint, 4, 1, 0) \
    X(39, R32Float, 4, 1, FK_TYPELESS) X(40, Depth32Float, 4, 1, FK_DEPTH) X(41, R32Float, 4, 1, 0) X(42, R32Uint, 4, 1, 0) \
    X(43, R32Sint, 4, 1, 0) \
    X(44, Depth32Float_Stencil8, 4, 1, FK_TYPELESS | FK_DEPTH | FK_STENCIL) X(45, Depth32Float_Stencil8, 4, 1, FK_DEPTH | FK_STENCIL) \
    X(46, Depth32Float_Stencil8, 4, 1, FK_DEPTH) X(47, X32_Stencil8, 4, 1, FK_STENCIL) \
    X(48, RG8Unorm, 2, 1, FK_TYPELESS) X(49, RG8Unorm, 2, 1, 0) X(50, RG8Uint, 2, 1, 0) X(51, RG8Snorm, 2, 1, 0) X(52, RG8Sint, 2, 1, 0) \
    X(53, R16Float, 2, 1, FK_TYPELESS) X(54, R16Float, 2, 1, 0) X(55, Depth16Unorm, 2, 1, FK_DEPTH) X(56, R16Unorm, 2, 1, 0) \
    X(57, R16Uint, 2, 1, 0) X(58, R16Snorm, 2, 1, 0) X(59, R16Sint, 2, 1, 0) \
    X(60, R8Unorm, 1, 1, FK_TYPELESS) X(61, R8Unorm, 1, 1, 0) X(62, R8Uint, 1, 1, 0) X(63, R8Snorm, 1, 1, 0) X(64, R8Sint, 1, 1, 0) \
    X(65, A8Unorm, 1, 1, 0) X(67, RGB9E5Float, 4, 1, 0) \
    X(70, BC1_RGBA, 8, 4, FK_TYPELESS | FK_BC) X(71, BC1_RGBA, 8, 4, FK_BC) X(72, BC1_RGBA_sRGB, 8, 4, FK_BC) \
    X(73, BC2_RGBA, 16, 4, FK_TYPELESS | FK_BC) X(74, BC2_RGBA, 16, 4, FK_BC) X(75, BC2_RGBA_sRGB, 16, 4, FK_BC) \
    X(76, BC3_RGBA, 16, 4, FK_TYPELESS | FK_BC) X(77, BC3_RGBA, 16, 4, FK_BC) X(78, BC3_RGBA_sRGB, 16, 4, FK_BC) \
    X(79, BC4_RUnorm, 8, 4, FK_TYPELESS | FK_BC) X(80, BC4_RUnorm, 8, 4, FK_BC) X(81, BC4_RSnorm, 8, 4, FK_BC) \
    X(82, BC5_RGUnorm, 16, 4, FK_TYPELESS | FK_BC) X(83, BC5_RGUnorm, 16, 4, FK_BC) X(84, BC5_RGSnorm, 16, 4, FK_BC) \
    X(85, B5G6R5Unorm, 2, 1, 0) X(86, BGR5A1Unorm, 2, 1, 0) \
    X(87, BGRA8Unorm, 4, 1, 0) X(88, BGRA8Unorm, 4, 1, 0) X(90, BGRA8Unorm, 4, 1, FK_TYPELESS) X(91, BGRA8Unorm_sRGB, 4, 1, 0) \
    X(92, BGRA8Unorm, 4, 1, FK_TYPELESS) X(93, BGRA8Unorm_sRGB, 4, 1, 0) \
    X(94, BC6H_RGBUfloat, 16, 4, FK_TYPELESS | FK_BC) X(95, BC6H_RGBUfloat, 16, 4, FK_BC) X(96, BC6H_RGBFloat, 16, 4, FK_BC) \
    X(97, BC7_RGBAUnorm, 16, 4, FK_TYPELESS | FK_BC) X(98, BC7_RGBAUnorm, 16, 4, FK_BC) X(99, BC7_RGBAUnorm_sRGB, 16, 4, FK_BC)

static inline const struct format *format_of(uint32_t dxgi) {
#define FMT_ENTRY(d, m, b, w, k) {d, (uint32_t)FMT_MTL(m), b, w, k},
    static const struct format table[] = {FORMATS(FMT_ENTRY)};
#undef FMT_ENTRY
    for (unsigned i = 0; i < sizeof table / sizeof table[0]; i++)
        if (table[i].dxgi == dxgi) return &table[i];
    return 0;
}

/* a typeless color format used as depth (the program allows depth-stencil on it) */
static inline uint32_t depth_dxgi(uint32_t dxgi) {
    switch (dxgi) {
    case 39: case 41: return 40;            /* R32 → D32_FLOAT */
    case 53: case 56: return 55;            /* R16 → D16_UNORM */
    case 44: return 45; case 19: return 20; /* R24G8, R32G8X24 → their depth-stencil */
    default: return dxgi;
    }
}
