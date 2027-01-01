/* A pipeline as the Windows half hands it over (UC_PIPELINE_CREATE): this header, then the shaders' DXIL at the
   offsets it names. D3D12's enums keep their values; the Mac half maps them. */
#pragma once
#include <stdint.h>

enum { PS_VS, PS_PS, PS_DS, PS_HS, PS_GS, PS_CS, PS_AS, PS_MS, PS_STAGES };

struct pipe_blend {
    uint32_t enable, src, dst, op, src_alpha, dst_alpha, op_alpha, write_mask;
};
struct pipe_stencil_face { uint32_t fail, depth_fail, pass, func; };
struct pipe_element {
    char semantic[32];
    uint32_t index, format, slot, offset, per_instance, step_rate;
};

struct pipe_desc {
    uint32_t compute;
    uint32_t shader_offset[PS_STAGES], shader_size[PS_STAGES];   /* size 0: no such stage */
    /* output */
    uint32_t rt_count, rt_format[8], ds_format, samples, sample_mask;
    uint32_t topology_type;             /* D3D12_PRIMITIVE_TOPOLOGY_TYPE */
    uint32_t alpha_to_coverage, independent_blend, logic_op_enable;
    struct pipe_blend blend[8];
    /* rasterizer */
    uint32_t fill, cull, front_ccw, depth_clip;
    int32_t depth_bias;
    float depth_bias_clamp, slope_scaled_depth_bias;
    /* depth and stencil */
    uint32_t depth_enable, depth_write, depth_func, stencil_enable, stencil_read_mask, stencil_write_mask;
    struct pipe_stencil_face front, back;
    /* input layout */
    uint32_t element_count;
    struct pipe_element element[32];
};
