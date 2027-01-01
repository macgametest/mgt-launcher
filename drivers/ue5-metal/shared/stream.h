/* A command list's recording: records of {op, size} and `size` bytes of arguments, 8-byte aligned. The Windows half
   writes them as the program records; the Mac half (and the replay tool) reads them at ExecuteCommandLists. Every
   argument a record needs is in it: descriptors that D3D12 reads at record time are copied in, never referred to. */
#pragma once
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

enum stream_op {
    OP_BEGIN,           /* a list starts */
    OP_END,             /* a list ends */
    OP_CLEAR_RTV,       /* struct op_clear */
    OP_CLEAR_DSV,       /* struct op_clear */
    OP_COPY_BUFFER,     /* struct op_copy_buffer */
    OP_COPY_TEXTURE,    /* struct op_copy_texture */
    OP_END_QUERY,       /* struct op_query */
    OP_RESOLVE_QUERY,   /* struct op_query */
    OP_SET_PIPELINE,    /* struct op_handle: a = 1 compute */
    OP_SET_ROOTSIG,     /* struct op_handle: handle = the root signature (Mac), a = 1 compute */
    OP_SET_HEAPS,       /* struct op_heaps */
    OP_ROOT_TABLE,      /* struct op_root: value = the GPU descriptor handle */
    OP_ROOT_CONSTANTS,  /* struct op_root + count 32-bit values */
    OP_ROOT_VIEW,       /* struct op_root: value = a GPU virtual address (CBV, SRV, UAV) */
    OP_VERTEX_BUFFERS,  /* struct op_vertex_buffers + count D3D12_VERTEX_BUFFER_VIEW */
    OP_INDEX_BUFFER,    /* struct op_index_buffer */
    OP_TOPOLOGY,        /* struct op_handle: a = D3D_PRIMITIVE_TOPOLOGY */
    OP_VIEWPORTS,       /* struct op_rects: count D3D12_VIEWPORT */
    OP_SCISSORS,        /* struct op_rects: count D3D12_RECT */
    OP_RENDER_TARGETS,  /* struct op_render_targets */
    OP_BLEND_FACTOR,    /* float[4] */
    OP_STENCIL_REF,     /* struct op_handle: a */
    OP_DRAW,            /* struct op_draw */
    OP_DRAW_INDEXED,    /* struct op_draw */
    OP_DISPATCH,        /* struct op_draw: count = x, instances = y, first = z */
    OP_EXECUTE_INDIRECT,/* struct op_indirect */
    OP_CLEAR_UAV,       /* struct op_clear_uav */
    OP_DEPTH_BOUNDS,    /* float[2] */
    OP_BARRIER,         /* none: UAV and aliasing barriers (transitions need nothing) */
    OP_COUNT
};

/* a render target or depth-stencil view: what an RTV/DSV heap entry holds (64 bytes, the increment) */
struct rt_view {
    uint64_t texture;           /* the texture handle */
    uint32_t format;            /* DXGI_FORMAT of the view */
    uint32_t mip, first_slice, slices;
    uint32_t kind;              /* 2 RTV, 3 DSV */
    uint32_t width, height;     /* of that mip */
    uint32_t depth_plane;       /* a 3D texture's first depth slice */
    uint32_t dsv_flags;         /* D3D12_DSV_FLAGS */
    uint32_t pad[5];
};

struct op_clear {
    struct rt_view view;
    float color[4];             /* RTV */
    uint32_t flags;             /* DSV: D3D12_CLEAR_FLAGS */
    float depth;
    uint32_t stencil, pad;
};

struct op_copy_buffer { uint64_t dst, dst_offset, src, src_offset, size; };

/* one side of a texture copy: a subresource of a texture, or a placed footprint in a buffer */
struct copy_place {
    uint64_t resource;
    uint32_t is_buffer;
    uint32_t mip, slice;        /* texture: from the subresource index */
    uint32_t format, width, height, depth, row_pitch;   /* buffer: the footprint */
    uint64_t offset;
};
struct op_copy_texture {
    struct copy_place dst, src;
    uint32_t x, y, z;           /* in dst */
    uint32_t box[6];            /* in src: left, top, front, right, bottom, back; all 0 xFFFFFFFF: whole */
    uint32_t has_box, pad;
};

struct op_query {
    uint64_t heap;              /* the heap's buffer (8 bytes a query) */
    uint32_t type, index, count, pad;
    uint64_t dst, dst_offset;   /* resolve */
};

struct op_handle { uint64_t handle, a; };
struct op_heaps { uint64_t views, samplers; };       /* the shader-visible heaps' buffer handles */
struct op_root { uint32_t compute, index, count, offset; uint64_t value; };
struct op_vertex_buffers { uint32_t first, count; };
struct op_index_buffer { uint64_t address; uint32_t size, format; };
struct op_rects { uint32_t count, pad; };
struct op_render_targets {
    uint32_t count, has_depth;
    struct rt_view color[8], depth;
};
struct op_draw { uint32_t count, instances, first, first_instance; int32_t base_vertex, pad; };
/* D3D12_INDIRECT_ARGUMENT_DESC's layout: a type, then up to three UINTs (slot / root index, offset, count) */
struct indirect_arg { uint32_t type, a, b, c; };
struct op_indirect {
    uint32_t stride, nargs, max_count, pad;
    uint64_t args, args_offset, count_buffer, count_offset;   /* buffer handles */
    struct indirect_arg arg[8];
};
struct op_clear_uav {
    uint64_t gpu_entry[3];      /* the shader-visible entry */
    uint64_t resource;
    uint32_t values[4];
    uint32_t is_float, pad;
};

struct record { uint32_t op, size; };

struct stream { uint8_t *data; size_t used, cap; };

static inline void *stream_put(struct stream *s, uint32_t op, uint32_t size) {
    size_t need = sizeof(struct record) + ((size + 7) & ~7u);
    if (s->used + need > s->cap) {
        size_t cap = s->cap ? s->cap * 2 : 4096;
        while (cap < s->used + need) cap *= 2;
        s->data = realloc(s->data, cap);
        s->cap = cap;
    }
    struct record *r = (struct record *)(s->data + s->used);
    r->op = op; r->size = size;
    s->used += need;
    return r + 1;
}

/* the next record at *at, or NULL at the end of the data */
static inline const struct record *stream_next(const uint8_t *data, size_t size, size_t *at) {
    if (*at + sizeof(struct record) > size) return NULL;
    const struct record *r = (const struct record *)(data + *at);
    *at += sizeof(struct record) + ((r->size + 7) & ~7u);
    return r;
}
