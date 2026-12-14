/*
 * Seemless WP7.10c host bench: the bench_scenes.h workload on the Mac,
 * against a D3D12 library loaded the way Neptune loads it (dlopen + dlsym,
 * plain ABI), with no VM. The same scenes as the guest's d3d12bench.exe, so
 * guest minus host is the VM path's cost (Triton, Neptune, virtio-gpu).
 *
 * Usage: d3d12benchhost [--quick] [path/to/libd3d12.dylib]
 *        (default: $NPT_D3D12_LIBRARY_PATH)
 * Writes one JSON document to stdout. Normally run by
 * `seemlessctl bench d3d12 --target host`. Build: guest/tools/d3d12bench/build.sh.
 */
#define COBJMACROS
#define INITGUID
#define WIDL_C_INLINE_WRAPPERS
#include <vkd3d_windows.h>
#include <vkd3d_d3d12.h>
#include <directx-native/dxn_event.h>

#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

typedef HRESULT (*PFN_create_device)(IUnknown *, D3D_FEATURE_LEVEL, REFIID, void **);

static void bench_puts(const char *s) { fputs(s, stdout); }

static UINT64 bench_now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

/* Events come from this binary's own copy of directx-native, as Neptune's
 * come from DXMT's copy inside QEMU. */
static void *wait_event;

static int bench_wait(ID3D12Fence *fence, UINT64 value)
{
    if (ID3D12Fence_GetCompletedValue(fence) >= value)
        return 1;
    return SUCCEEDED(ID3D12Fence_SetEventOnCompletion(fence, value, wait_event))
            && dxn_event_wait(wait_event, 10ull * 1000000000ull) == DXN_WAIT_SIGNALED;
}

#include "bench_scenes.h"

int main(int argc, char **argv)
{
    const char *path = NULL, *base;
    PFN_create_device create_device;
    PFN_bench_serialize serialize;
    ID3D12Device *device = NULL;
    int quick = 0, i;
    UINT64 t0, t1;
    void *module;
    HRESULT hr;

    for (i = 1; i < argc; i++)
    {
        if (!strcmp(argv[i], "--quick")) quick = 1;
        else path = argv[i];
    }
    if (!path) path = getenv("NPT_D3D12_LIBRARY_PATH");
    if (!path)
    {
        fprintf(stderr, "usage: %s [--quick] <libd3d12.dylib> (or set NPT_D3D12_LIBRARY_PATH)\n", argv[0]);
        return 2;
    }
    if (!(module = dlopen(path, RTLD_NOW | RTLD_LOCAL)))
    {
        fprintf(stderr, "dlopen %s: %s\n", path, dlerror());
        return 2;
    }
    create_device = (PFN_create_device)dlsym(module, "D3D12CreateDevice");
    serialize = (PFN_bench_serialize)dlsym(module, "D3D12SerializeRootSignature");
    if (!create_device || !serialize)
    {
        fprintf(stderr, "%s does not export D3D12CreateDevice and D3D12SerializeRootSignature\n", path);
        return 2;
    }
    wait_event = dxn_event_create(0, 0); /* auto-reset, like the guest's */
    base = strrchr(path, '/');
    bench_begin("host", quick, base ? base + 1 : path, 0, 0);

    t0 = bench_now_ns();
    hr = create_device(NULL, D3D_FEATURE_LEVEL_11_0, &IID_ID3D12Device, (void **)&device);
    t1 = bench_now_ns();
    if (FAILED(hr) || !device)
        bench_device_failed(hr);
    else
    {
        bench_run(device, serialize, quick, t1 - t0);
        ID3D12Device_Release(device);
    }
    bench_end();
    fflush(stdout);
    dxn_event_close(wait_event);
    return bench_failures;
}
