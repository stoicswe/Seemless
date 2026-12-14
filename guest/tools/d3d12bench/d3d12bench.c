/*
 * Seemless WP7.10c guest bench: the bench_scenes.h workload inside Windows.
 *
 * A freestanding Windows ARM64 console program (no CRT, no Microsoft SDK),
 * built on the Mac like d3d12guesttest (guest/tools/d3d12bench/build.sh).
 * Writes one JSON document to stdout; `seemlessctl bench d3d12` runs it
 * through run.cmd on a FAT test disk and reads the JSON back.
 *
 *   d3d12bench.exe          full run (~1 min on the WP7.5 VM)
 *   d3d12bench.exe quick    fewer samples, for smoke tests
 *
 * Exit code: the number of failed tests.
 */
#define COBJMACROS
#define INITGUID
#define WIDL_C_INLINE_WRAPPERS
#include <vkd3d_windows.h>
#include <vkd3d_d3d12.h>
#include <vkd3d_dxgi1_4.h>

_Static_assert(sizeof(SIZE_T) == 8 && sizeof(LONG) == 4 && sizeof(UINT64) == 8, "LLP64 types");
_Static_assert(sizeof(DXGI_ADAPTER_DESC) == 304, "DXGI_ADAPTER_DESC");
_Static_assert(sizeof(D3D12_RESOURCE_DESC) == 56, "D3D12_RESOURCE_DESC");
_Static_assert(sizeof(D3D12_PLACED_SUBRESOURCE_FOOTPRINT) == 32, "footprint");

#define STD_OUTPUT_HANDLE ((unsigned int)-11)
__declspec(dllimport) HANDLE __stdcall GetStdHandle(unsigned int);
__declspec(dllimport) int __stdcall WriteFile(HANDLE, const void *, unsigned int, unsigned int *, void *);
__declspec(dllimport) void __stdcall ExitProcess(unsigned int);
__declspec(dllimport) HANDLE __stdcall CreateEventA(void *, int, int, const char *);
__declspec(dllimport) unsigned int __stdcall WaitForSingleObject(HANDLE, unsigned int);
__declspec(dllimport) int __stdcall CloseHandle(HANDLE);
__declspec(dllimport) int __stdcall QueryPerformanceCounter(long long *);
__declspec(dllimport) int __stdcall QueryPerformanceFrequency(long long *);
__declspec(dllimport) const char *__stdcall GetCommandLineA(void);

void *memset(void *d, int c, size_t n) { unsigned char *p = d; while (n--) *p++ = (unsigned char)c; return d; }
void *memcpy(void *d, const void *s, size_t n) { unsigned char *p = d; const unsigned char *q = s; while (n--) *p++ = *q++; return d; }
int memcmp(const void *a, const void *b, size_t n)
{
    const unsigned char *p = a, *q = b;
    for (; n; n--, p++, q++) if (*p != *q) return *p - *q;
    return 0;
}

static HANDLE out;
static unsigned long long qpc_freq;

static void bench_puts(const char *s)
{
    unsigned int n = 0, w;
    while (s[n]) n++;
    WriteFile(out, s, n, &w, NULL);
}

static UINT64 bench_now_ns(void)
{
    long long t;
    unsigned long long c;
    QueryPerformanceCounter(&t);
    c = (unsigned long long)t;
    return (c / qpc_freq) * 1000000000ull + (c % qpc_freq) * 1000000000ull / qpc_freq;
}

static HANDLE wait_event;

static int bench_wait(ID3D12Fence *fence, UINT64 value)
{
    if (ID3D12Fence_GetCompletedValue(fence) >= value)
        return 1;
    return SUCCEEDED(ID3D12Fence_SetEventOnCompletion(fence, value, wait_event))
            && WaitForSingleObject(wait_event, 10000) == 0;
}

#include "bench_scenes.h"

static int has_word(const char *s, const char *word)
{
    unsigned int i;
    for (; *s; s++)
    {
        for (i = 0; word[i] && s[i] == word[i]; i++) {}
        if (!word[i] && (s[i] == 0 || s[i] == ' ')) return 1;
    }
    return 0;
}

/* First adapter that is not Microsoft's Basic Render Driver (0x1414:0x8c). */
static IDXGIAdapter *pick_adapter(DXGI_ADAPTER_DESC *chosen_desc)
{
    IDXGIAdapter *adapter, *chosen = NULL;
    IDXGIFactory1 *factory;
    DXGI_ADAPTER_DESC desc;
    unsigned int i;

    if (FAILED(CreateDXGIFactory1(&IID_IDXGIFactory1, (void **)&factory)))
        return NULL;
    for (i = 0; IDXGIFactory1_EnumAdapters(factory, i, &adapter) == S_OK; i++)
    {
        IDXGIAdapter_GetDesc(adapter, &desc);
        if (!chosen && !(desc.VendorId == 0x1414 && desc.DeviceId == 0x8c))
        {
            chosen = adapter;
            *chosen_desc = desc;
        }
        else
            IDXGIAdapter_Release(adapter);
    }
    IDXGIFactory1_Release(factory);
    return chosen;
}

void start(void)
{
    DXGI_ADAPTER_DESC desc;
    ID3D12Device *device = NULL;
    IDXGIAdapter *adapter;
    char name[129];
    long long freq;
    UINT64 t0, t1;
    int quick, i;
    HRESULT hr;

    out = GetStdHandle(STD_OUTPUT_HANDLE);
    QueryPerformanceFrequency(&freq);
    qpc_freq = freq > 0 ? (unsigned long long)freq : 1;
    wait_event = CreateEventA(NULL, FALSE, FALSE, NULL);
    quick = has_word(GetCommandLineA(), "quick");

    memset(&desc, 0, sizeof(desc));
    adapter = pick_adapter(&desc);
    for (i = 0; i < 128 && desc.Description[i]; i++)
        name[i] = desc.Description[i] < 128 ? (char)desc.Description[i] : '?';
    name[i] = 0;
    bench_begin("guest", quick, adapter ? name : "none", desc.VendorId, desc.DeviceId);

    t0 = bench_now_ns();
    hr = D3D12CreateDevice((IUnknown *)adapter, D3D_FEATURE_LEVEL_11_0, &IID_ID3D12Device, (void **)&device);
    t1 = bench_now_ns();
    if (FAILED(hr) || !device)
        bench_device_failed(hr);
    else
    {
        bench_run(device, (PFN_bench_serialize)D3D12SerializeRootSignature, quick, t1 - t0);
        ID3D12Device_Release(device);
    }
    if (adapter) IDXGIAdapter_Release(adapter);
    bench_end();
    ExitProcess((unsigned int)bench_failures);
}
