/* The one crossing between the Windows half (d3d12core.dll) and the Mac half (d3d12core.so): the calls and their
   arguments. Both halves are 64-bit and share one address space, so pointers pass as they are. Objects of the Mac
   half are opaque 64-bit handles on the Windows side. */
#pragma once
#include <stdint.h>

enum ue5m_call {
    UC_INIT,            /* struct uc_init */
    UC_QUEUE_CREATE,    /* struct uc_object: in a = list type; out handle */
    UC_SUBMIT,          /* struct uc_submit */
    UC_FENCE_CREATE,    /* struct uc_object: in a = initial value; out handle */
    UC_FENCE_VALUE,     /* struct uc_object: handle; out a = completed value */
    UC_FENCE_SET,       /* struct uc_object: handle, a = value (signalled by the CPU) */
    UC_FENCE_WAIT,      /* struct uc_object: handle, a = value, b = timeout in ms (~0: none); out a = 1 when reached */
    UC_FENCE_WATCH,     /* struct uc_object: in a = generation seen, b = timeout in ms; out a = generation now */
    UC_QUEUE_SIGNAL,    /* struct uc_object: handle = queue, a = fence, b = value */
    UC_QUEUE_WAIT,      /* struct uc_object: handle = queue, a = fence, b = value */
    UC_RELEASE,         /* struct uc_object: handle */
    UC_BUFFER_CREATE,   /* struct uc_buffer */
    UC_TEXTURE_CREATE,  /* struct uc_texture */
    UC_VIEW_CREATE,     /* struct uc_view */
    UC_SWAPCHAIN_CREATE,/* struct uc_swapchain */
    UC_PRESENT,         /* struct uc_object: handle = swap chain, a = queue, b = buffer index, c = sync interval */
    UC_SWAPCHAIN_RESIZE,/* struct uc_swapchain: handle, width, height, format, count; out buffers */
    UC_PIPELINE_CREATE, /* struct uc_pipeline */
    UC_ROOTSIG_CREATE,  /* struct uc_rootsig */
    UC_CLOCK,           /* struct uc_object: a = the clock timestamps use, in ns */
    UC_SAMPLER_CREATE,  /* struct uc_sampler */
    UC_HEAP_CREATE,     /* struct uc_heap */
    UC_COUNT
};

struct uc_init {
    char name[128];
    uint64_t registry_id, working_set, max_buffer;
    uint32_t apple_family;      /* 7, 8, 9, 10: the highest MTLGPUFamilyApple<n> */
    uint32_t simd_width;        /* 32 */
    uint32_t converter;         /* 1 when Apple's Metal Shader Converter was loaded */
};

struct uc_object {
    uint64_t handle, a, b, c;
};

/* A command list's recording, handed over by ExecuteCommandLists: the records of `count` lists, one after the other
   (stream.h). */
struct uc_submit {
    uint64_t queue;
    const void *data;
    uint64_t size;
    uint32_t count;
};

struct uc_buffer {
    uint64_t size;
    uint32_t cpu;               /* 0: GPU only, 1: upload (write-combined), 2: readback */
    uint32_t uav;
    uint64_t heap, offset;      /* placed: the heap's handle and the offset in it (0: memory of its own) */
    /* out */
    uint64_t handle, gpu_address;
    void *cpu_address;
};

struct uc_texture {
    uint32_t dimension;         /* D3D12_RESOURCE_DIMENSION */
    uint32_t format;            /* DXGI_FORMAT */
    uint32_t width, height, depth_or_array, mips, samples;
    uint32_t flags;             /* D3D12_RESOURCE_FLAGS */
    uint32_t size_only;         /* 1: make nothing, say its size and alignment in a heap */
    uint64_t heap, offset;      /* placed: the heap's handle and the offset in it (0: memory of its own) */
    /* out */
    uint64_t handle, resource_id;
    uint32_t mtl_format, pad;
    uint64_t size, align;
};

/* a D3D12 heap: a Metal placement heap */
struct uc_heap {
    uint64_t size;
    uint32_t cpu;               /* as uc_buffer: 0 GPU only (private), 1 upload, 2 readback (shared) */
    uint32_t pad;
    /* out */
    uint64_t handle;
};

/* A view of a texture (a format, mips and slices of its own) or of a buffer, as an entry of a shader-visible
   descriptor heap: the converter's IRDescriptorTableEntry (gpu address, texture id, metadata). */
struct uc_view {
    uint64_t resource;          /* a texture or buffer handle */
    uint32_t kind;              /* 0 SRV, 1 UAV, 2 RTV, 3 DSV */
    uint32_t format;            /* DXGI_FORMAT, 0: the resource's */
    uint32_t dimension;         /* the view's D3D12_*_DIMENSION */
    uint32_t first_mip, mips, first_slice, slices, plane;
    uint64_t first_element, elements, stride;
    /* out */
    uint64_t handle;            /* the view texture (0 for buffers: their address is the entry) */
    float min_lod;              /* textures: ResourceMinLODClamp */
    uint32_t pad;
    uint64_t entry[3];          /* IRDescriptorTableEntry */
};

struct uc_swapchain {
    uint64_t hwnd;
    uint32_t width, height, format, count;
    /* in/out */
    uint64_t handle;
    /* out */
    uint64_t buffers[16];       /* texture handles */
    uint64_t resource_ids[16];
};

/* D3D12_SAMPLER_DESC's fields; the sampler is kept for the process (samplers are few and shared) */
struct uc_sampler {
    uint32_t filter, address[3];
    float lod_bias;
    uint32_t max_anisotropy, compare;
    float border[4], min_lod, max_lod;
    /* out */
    uint64_t id;                /* gpuResourceID, for the descriptor's gpuVA */
};

struct uc_rootsig {
    const void *blob;           /* the serialized root signature */
    uint64_t size;
    /* out */
    uint64_t handle;
    char error[256];
};

struct uc_pipeline {
    uint64_t rootsig;
    const void *desc;           /* the Windows half's flattened description (pipeline.h) */
    uint64_t size;
    /* out */
    uint64_t handle;
    char error[256];
};
