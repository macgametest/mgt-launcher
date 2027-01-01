// Kiln: what the renderer's files expect from the recompilation framework's rt.h, for a driver that is called
// natively. Their Vulkan functions take a CPU (the Win64 argument registers and stack); here a CPU is filled from a
// native call's arguments (idm_call in idm.h) and memory is the process's own.
#pragma once
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef union { float f[4]; double d[2]; uint64_t q[2]; } IdmXmm;
typedef struct CPU {
    uint64_t rax, rcx, rdx, r8, r9, rsp;
    IdmXmm xmm[4];
    uint64_t stack[16];   // rsp points here: stack[1 + n] is argument n (n >= 4)
} CPU;

#define A0 (c->rcx)
#define A1 (c->rdx)
#define A2 (c->r8)
#define A3 (c->r9)
#define AN(n) rd64(c->rsp + 8 + 8 * (n))
#define AF(n) (c->xmm[n].f[0])
#define AD(n) (c->xmm[n].d[0])
#define RET(v) (c->rax = (uint64_t)(v))
#define RETF(v) (c->xmm[0].f[0] = (float)(v))
#define RETD(v) (c->xmm[0].d[0] = (double)(v))
#define PTR(a) ((void *)(uintptr_t)(a))
#define G(p) ((uint64_t)(uintptr_t)(p))

static inline uint64_t rd64(uint64_t a) { uint64_t v; memcpy(&v, (const void *)(uintptr_t)a, 8); return v; }
static inline uint32_t rd32(uint64_t a) { uint32_t v; memcpy(&v, (const void *)(uintptr_t)a, 4); return v; }
static inline uint16_t rd16(uint64_t a) { uint16_t v; memcpy(&v, (const void *)(uintptr_t)a, 2); return v; }
static inline uint8_t rd8(uint64_t a) { return *(const uint8_t *)(uintptr_t)a; }
static inline void wr64(uint64_t a, uint64_t v) { memcpy((void *)(uintptr_t)a, &v, 8); }
static inline void wr32(uint64_t a, uint32_t v) { memcpy((void *)(uintptr_t)a, &v, 4); }
static inline void wr16(uint64_t a, uint16_t v) { memcpy((void *)(uintptr_t)a, &v, 2); }
static inline void wr8(uint64_t a, uint8_t v) { *(uint8_t *)(uintptr_t)a = v; }

void rt_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
// never called in the driver (the engine-side natives that call back into the game are not built)
uint64_t guest_call(CPU *c, uint64_t addr, int nargs, const uint64_t *args);
