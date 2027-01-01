/* Fences, command queues, command allocators and command lists. A command list records into a stream of its own
   (../shared/stream.h); ExecuteCommandLists hands the streams of all its lists to the Mac half in one call. */
#include "ue5m.h"

/* ---- fences ---- */

static ID3D12Fence1Vtbl fence_vtbl;
static const IID *const fence_iids[] = {&IID_ID3D12Object, &IID_ID3D12DeviceChild, &IID_ID3D12Pageable,
                                        &IID_ID3D12Fence, &IID_ID3D12Fence1, NULL};

struct fence *fence_from(ID3D12Fence *f) { return (struct fence *)f; }

static UINT64 STDMETHODCALLTYPE fence_GetCompletedValue(ID3D12Fence1 *self) {
    struct uc_object a = {.handle = ((struct fence *)self)->handle};
    ue5m_call(UC_FENCE_VALUE, &a);
    return a.a;
}

static HRESULT STDMETHODCALLTYPE fence_Signal(ID3D12Fence1 *self, UINT64 value) {
    struct uc_object a = {.handle = ((struct fence *)self)->handle, .a = value};
    ue5m_call(UC_FENCE_SET, &a);
    return S_OK;
}

/* Events to set when a fence reaches a value: one thread of ours watches all of them. The Mac half counts every
   fence change in one generation number and wakes the watcher when it moves. */
struct waiter { struct waiter *next; struct fence *fence; UINT64 value; HANDLE event; };
static struct waiter *waiters;
static CRITICAL_SECTION waiters_lock;
static CONDITION_VARIABLE waiters_added;
static INIT_ONCE watcher_once = INIT_ONCE_STATIC_INIT;

static DWORD WINAPI watcher(void *arg) {
    uint64_t generation = 0;
    for (;;) {
        EnterCriticalSection(&waiters_lock);
        while (!waiters) SleepConditionVariableCS(&waiters_added, &waiters_lock, INFINITE);
        for (struct waiter **w = &waiters; *w;) {
            struct uc_object a = {.handle = (*w)->fence->handle};
            ue5m_call(UC_FENCE_VALUE, &a);
            if (a.a >= (*w)->value) {
                struct waiter *done = *w;
                *w = done->next;
                SetEvent(done->event);
                ID3D12Fence1_Release((ID3D12Fence1 *)done->fence);
                free(done);
            } else w = &(*w)->next;
        }
        int any = waiters != NULL;
        LeaveCriticalSection(&waiters_lock);
        if (any) {
            struct uc_object a = {.a = generation, .b = 100};
            ue5m_call(UC_FENCE_WATCH, &a);
            generation = a.a;
        }
    }
    return 0;
}

static BOOL CALLBACK watcher_start(INIT_ONCE *once, void *param, void **ctx) {
    InitializeCriticalSection(&waiters_lock);
    InitializeConditionVariable(&waiters_added);
    HANDLE t = CreateThread(NULL, 0, watcher, NULL, 0, NULL);
    if (t) CloseHandle(t);
    return TRUE;
}

static HRESULT STDMETHODCALLTYPE fence_SetEventOnCompletion(ID3D12Fence1 *self, UINT64 value, HANDLE event) {
    struct fence *f = (struct fence *)self;
    if (!event) {   /* no event: wait here */
        struct uc_object a = {.handle = f->handle, .a = value, .b = ~0ull};
        ue5m_call(UC_FENCE_WAIT, &a);
        return S_OK;
    }
    if (fence_GetCompletedValue(self) >= value) { SetEvent(event); return S_OK; }
    InitOnceExecuteOnce(&watcher_once, watcher_start, NULL, NULL);
    struct waiter *w = malloc(sizeof *w);
    w->fence = f; w->value = value; w->event = event;
    ID3D12Fence1_AddRef(self);
    EnterCriticalSection(&waiters_lock);
    w->next = waiters; waiters = w;
    WakeConditionVariable(&waiters_added);
    LeaveCriticalSection(&waiters_lock);
    return S_OK;
}

static D3D12_FENCE_FLAGS STDMETHODCALLTYPE fence_GetCreationFlags(ID3D12Fence1 *self) { return D3D12_FENCE_FLAG_NONE; }

static void fence_destroy(struct object *o) {
    struct uc_object a = {.handle = ((struct fence *)o)->handle};
    ue5m_call(UC_RELEASE, &a);
}

HRESULT fence_create(struct device *d, UINT64 initial, REFIID riid, void **out) {
    static LONG once;
    if (!InterlockedExchange(&once, 1)) {
        ue5m_fill_ID3D12Fence1Vtbl(&fence_vtbl);
        D3D12_CHILD_METHODS(&fence_vtbl);
        fence_vtbl.GetCompletedValue = fence_GetCompletedValue;
        fence_vtbl.Signal = fence_Signal;
        fence_vtbl.SetEventOnCompletion = fence_SetEventOnCompletion;
        fence_vtbl.GetCreationFlags = fence_GetCreationFlags;
    }
    struct uc_object a = {.a = initial};
    if (ue5m_call(UC_FENCE_CREATE, &a) || !a.handle) return ue5m_fail(E_OUTOFMEMORY);
    struct fence *f = calloc(1, sizeof *f);
    object_init(&f->o, &fence_vtbl, d, fence_iids, fence_destroy);
    f->handle = a.handle;
    HRESULT hr = object_QueryInterface(f, riid, out);
    object_Release(f);
    return hr;
}

/* ---- command allocators: the memory of a list's stream belongs to its list, so an allocator holds nothing ---- */

static ID3D12CommandAllocatorVtbl allocator_vtbl;
static const IID *const allocator_iids[] = {&IID_ID3D12Object, &IID_ID3D12DeviceChild, &IID_ID3D12Pageable,
                                            &IID_ID3D12CommandAllocator, NULL};
struct allocator { struct object o; D3D12_COMMAND_LIST_TYPE type; };

static HRESULT STDMETHODCALLTYPE allocator_Reset(ID3D12CommandAllocator *self) { return S_OK; }

HRESULT allocator_create(struct device *d, D3D12_COMMAND_LIST_TYPE type, REFIID riid, void **out) {
    static LONG once;
    if (!InterlockedExchange(&once, 1)) {
        ue5m_fill_ID3D12CommandAllocatorVtbl(&allocator_vtbl);
        D3D12_CHILD_METHODS(&allocator_vtbl);
        allocator_vtbl.Reset = allocator_Reset;
    }
    struct allocator *a = calloc(1, sizeof *a);
    object_init(&a->o, &allocator_vtbl, d, allocator_iids, NULL);
    a->type = type;
    HRESULT hr = object_QueryInterface(a, riid, out);
    object_Release(a);
    return hr;
}

/* ---- command lists ---- */

static ID3D12GraphicsCommandList7Vtbl list_vtbl;
static const IID *const list_iids[] = {
    &IID_ID3D12Object, &IID_ID3D12DeviceChild, &IID_ID3D12CommandList, &IID_ID3D12GraphicsCommandList,
    &IID_ID3D12GraphicsCommandList1, &IID_ID3D12GraphicsCommandList2, &IID_ID3D12GraphicsCommandList3,
    &IID_ID3D12GraphicsCommandList4, &IID_ID3D12GraphicsCommandList5, &IID_ID3D12GraphicsCommandList6,
    &IID_ID3D12GraphicsCommandList7, NULL};

void list_recording(ID3D12CommandList *l, const void **data, size_t *size) {
    struct list *list = (struct list *)l;
    *data = list->s.data; *size = list->s.used;
}

static D3D12_COMMAND_LIST_TYPE STDMETHODCALLTYPE list_GetType(ID3D12GraphicsCommandList7 *self) {
    return ((struct list *)self)->type;
}

static HRESULT STDMETHODCALLTYPE list_Close(ID3D12GraphicsCommandList7 *self) {
    struct list *l = (struct list *)self;
    if (!l->open) return ue5m_fail(E_FAIL);
    stream_put(&l->s, OP_END, 0);
    l->open = FALSE;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE list_Reset(ID3D12GraphicsCommandList7 *self, ID3D12CommandAllocator *alloc,
                                            ID3D12PipelineState *pso) {
    struct list *l = (struct list *)self;
    l->s.used = 0;
    l->open = TRUE;
    stream_put(&l->s, OP_BEGIN, 0);
    if (pso) self->lpVtbl->SetPipelineState(self, pso);   /* the initial pipeline */
    return S_OK;
}

static void list_destroy(struct object *o) { free(((struct list *)o)->s.data); }

HRESULT list_create(struct device *d, D3D12_COMMAND_LIST_TYPE type, ID3D12CommandAllocator *alloc,
                    ID3D12PipelineState *pso, BOOL closed, REFIID riid, void **out) {
    static LONG once;
    if (!InterlockedExchange(&once, 1)) {
        ue5m_fill_ID3D12GraphicsCommandList7Vtbl(&list_vtbl);
        D3D12_CHILD_METHODS(&list_vtbl);
        list_vtbl.GetType = list_GetType;
        list_vtbl.Close = list_Close;
        list_vtbl.Reset = list_Reset;
        cmd_methods(&list_vtbl);
    }
    struct list *l = calloc(1, sizeof *l);
    object_init(&l->o, &list_vtbl, d, list_iids, list_destroy);
    l->type = type;
    if (!closed) list_Reset((ID3D12GraphicsCommandList7 *)l, alloc, pso);
    HRESULT hr = object_QueryInterface(l, riid, out);
    object_Release(l);
    return hr;
}

/* ---- command queues ---- */

static ID3D12CommandQueueVtbl queue_vtbl;
static const IID *const queue_iids[] = {&IID_ID3D12Object, &IID_ID3D12DeviceChild, &IID_ID3D12Pageable,
                                        &IID_ID3D12CommandQueue, NULL};

struct queue *queue_from(IUnknown *u) {
    ID3D12CommandQueue *q = NULL;
    if (!u || FAILED(IUnknown_QueryInterface(u, &IID_ID3D12CommandQueue, (void **)&q))) return NULL;
    ID3D12CommandQueue_Release(q);
    return ((struct object *)q)->vtbl == &queue_vtbl ? (struct queue *)q : NULL;
}

static void STDMETHODCALLTYPE queue_ExecuteCommandLists(ID3D12CommandQueue *self, UINT n, ID3D12CommandList *const *lists) {
    struct queue *q = (struct queue *)self;
    /* the lists' streams one after the other: the Mac half reads them in order */
    size_t total = 0;
    for (UINT i = 0; i < n; i++) total += ((struct list *)lists[i])->s.used;
    void *buf = n == 1 ? ((struct list *)lists[0])->s.data : malloc(total ? total : 1);
    if (n != 1)
        for (UINT i = 0, at = 0; i < n; i++) {
            struct list *l = (struct list *)lists[i];
            memcpy((char *)buf + at, l->s.data, l->s.used); at += l->s.used;
        }
    struct uc_submit s = {.queue = q->handle, .data = buf, .size = total, .count = n};
    ue5m_call(UC_SUBMIT, &s);
    if (n != 1) free(buf);
}

static HRESULT STDMETHODCALLTYPE queue_Signal(ID3D12CommandQueue *self, ID3D12Fence *fence, UINT64 value) {
    struct uc_object a = {.handle = ((struct queue *)self)->handle, .a = fence_from(fence)->handle, .b = value};
    ue5m_call(UC_QUEUE_SIGNAL, &a);
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE queue_Wait(ID3D12CommandQueue *self, ID3D12Fence *fence, UINT64 value) {
    struct uc_object a = {.handle = ((struct queue *)self)->handle, .a = fence_from(fence)->handle, .b = value};
    ue5m_call(UC_QUEUE_WAIT, &a);
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE queue_GetClockCalibration(ID3D12CommandQueue *self, UINT64 *gpu, UINT64 *cpu) {
    struct uc_object c = {0};
    LARGE_INTEGER q;
    ue5m_call(UC_CLOCK, &c);
    QueryPerformanceCounter(&q);
    if (gpu) *gpu = c.a;
    if (cpu) *cpu = q.QuadPart;
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE queue_GetTimestampFrequency(ID3D12CommandQueue *self, UINT64 *f) {
    *f = 1000000000ull;   /* Metal's GPU timestamps on Apple silicon are nanoseconds */
    return S_OK;
}

static D3D12_COMMAND_QUEUE_DESC *STDMETHODCALLTYPE queue_GetDesc(ID3D12CommandQueue *self, D3D12_COMMAND_QUEUE_DESC *ret) {
    *ret = ((struct queue *)self)->desc;
    return ret;
}

static void STDMETHODCALLTYPE queue_BeginEvent(ID3D12CommandQueue *self, UINT meta, const void *data, UINT size) { }
static void STDMETHODCALLTYPE queue_EndEvent(ID3D12CommandQueue *self) { }
static void STDMETHODCALLTYPE queue_SetMarker(ID3D12CommandQueue *self, UINT meta, const void *data, UINT size) { }

static void queue_destroy(struct object *o) {
    struct uc_object a = {.handle = ((struct queue *)o)->handle};
    ue5m_call(UC_RELEASE, &a);
}

HRESULT queue_create(struct device *d, const D3D12_COMMAND_QUEUE_DESC *desc, REFIID riid, void **out) {
    static LONG once;
    if (!InterlockedExchange(&once, 1)) {
        ue5m_fill_ID3D12CommandQueueVtbl(&queue_vtbl);
        D3D12_CHILD_METHODS(&queue_vtbl);
        queue_vtbl.ExecuteCommandLists = queue_ExecuteCommandLists;
        queue_vtbl.Signal = queue_Signal;
        queue_vtbl.Wait = queue_Wait;
        queue_vtbl.GetTimestampFrequency = queue_GetTimestampFrequency;
        queue_vtbl.GetClockCalibration = queue_GetClockCalibration;
        queue_vtbl.GetDesc = queue_GetDesc;
        queue_vtbl.BeginEvent = queue_BeginEvent;
        queue_vtbl.EndEvent = queue_EndEvent;
        queue_vtbl.SetMarker = queue_SetMarker;
    }
    struct uc_object a = {.a = desc->Type};
    if (ue5m_call(UC_QUEUE_CREATE, &a) || !a.handle) return ue5m_fail(E_OUTOFMEMORY);
    struct queue *q = calloc(1, sizeof *q);
    object_init(&q->o, &queue_vtbl, d, queue_iids, queue_destroy);
    q->desc = *desc;
    q->handle = a.handle;
    HRESULT hr = object_QueryInterface(q, riid, out);
    object_Release(q);
    return hr;
}
