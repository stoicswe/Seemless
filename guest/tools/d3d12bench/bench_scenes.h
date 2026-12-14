/*
 * Seemless WP7.10c: the D3D12 bench workload, shared by the guest program
 * (d3d12bench.c, Windows ARM64, freestanding) and the host program
 * (d3d12benchhost.c, macOS, dlopens the backend as Neptune does), so both
 * time exactly the same work and VM overhead separates from backend cost.
 *
 * The output is one JSON document ("seemless.d3d12bench.raw/1") of raw
 * samples in nanoseconds; SeemlessKit (D3D12Bench.swift) validates it and
 * computes the statistics. Nothing here does floating-point maths.
 *
 * Tests, each once with DXBC and once with signed DXIL shaders compiled from
 * the same HLSL (bench_shaders.h, extracted by extract-shaders.py), except
 * the shader-independent ones:
 *
 *   device_create          D3D12CreateDevice (timed by the includer)
 *   pso_create_first       the first graphics PSO with these shaders
 *   pso_create_variant     new render-target format / blend state, same shaders
 *   pso_create_repeat      the base PSO again (backend caches)
 *   frame_record           CPU time to record one frame of the scene
 *   frame_time             steady-state frame interval with two frames in
 *                          flight, as a game runs (no present: rung 4 does
 *                          not work yet, so this is submit-bound, not vsync)
 *   batch_record           CPU time to record batch_draws tiny draws
 *   batch_time             the same batch: record, execute, fence wait
 *   submit_latency         execute an empty list + signal -> fence seen
 *   upload_cpu_write       write upload_bytes into a mapped upload heap
 *   upload_gpu_copy        copy upload_bytes upload -> default, fence wait
 *
 * The scene: a 1280x720 RGBA8 target, cleared, then frame_draws draws of a
 * full-screen triangle, each into its own viewport tile with a root-constant
 * change (the pixel shader picks one of six colours from it). frame_time's
 * test also carries the fnv1a of the last frame, so guest and host frames
 * can be compared.
 *
 * The includer provides: memset/memcpy, bench_now_ns() (monotonic ns),
 * bench_wait(fence, value) (nonzero when the fence reached value within
 * 10 s), bench_puts(s) (output), and the D3D12SerializeRootSignature
 * function pointer.
 */
#ifndef SEEMLESS_BENCH_SCENES_H
#define SEEMLESS_BENCH_SCENES_H

#include "bench_shaders.h"

#define BENCH_SCHEMA "seemless.d3d12bench.raw/1"
#define BENCH_MAX_SAMPLES 1024
#define BENCH_WARMUP_NS 1000000000ull

typedef HRESULT (__stdcall *PFN_bench_serialize)(const D3D12_ROOT_SIGNATURE_DESC *,
        D3D_ROOT_SIGNATURE_VERSION, ID3DBlob **, ID3DBlob **);

static UINT64 bench_now_ns(void);
static int bench_wait(ID3D12Fence *fence, UINT64 value);
static void bench_puts(const char *s);

struct bench_config
{
    unsigned int width, height;
    unsigned int frame_draws, frame_warmup, frames;
    unsigned int batch_draws, batch_warmup, batches;
    unsigned int pso_repeats;
    unsigned int latency_warmup, latency_iters;
    unsigned int upload_bytes, upload_warmup, upload_iters;
};

static const struct bench_config bench_full =
{
    1280, 720,
    256, 30, 1000,
    10000, 2, 50,
    16,
    20, 300,
    32u << 20, 1, 10,
};

static const struct bench_config bench_quick =
{
    1280, 720,
    256, 5, 30,
    10000, 1, 3,
    4,
    5, 30,
    8u << 20, 1, 3,
};

struct bench_ctx
{
    ID3D12Device *device;
    PFN_bench_serialize serialize;
    const struct bench_config *cfg;
    ID3D12CommandQueue *queue;
    ID3D12CommandAllocator *allocator;
    ID3D12GraphicsCommandList *list;
    ID3D12CommandAllocator *frame_allocator[2];   /* frames in flight */
    ID3D12GraphicsCommandList *frame_list[2];
    ID3D12Fence *fence;
    UINT64 fence_value;
    ID3D12RootSignature *root_signature;
    ID3D12Resource *rt, *readback;
    ID3D12DescriptorHeap *rtv_heap;
    D3D12_CPU_DESCRIPTOR_HANDLE rtv;
    D3D12_PLACED_SUBRESOURCE_FOOTPRINT footprint;
    int first_test;
};

static int bench_failures;
static UINT64 bench_record[BENCH_MAX_SAMPLES], bench_total[BENCH_MAX_SAMPLES];

/* ---- output ---- */

static void bench_putu(UINT64 v)
{
    char buf[24];
    int i = sizeof(buf) - 1;
    buf[i] = 0;
    do { buf[--i] = (char)('0' + v % 10); v /= 10; } while (v && i);
    bench_puts(buf + i);
}

static void bench_puthex(unsigned int v)
{
    char buf[11];
    int i;
    buf[0] = '0';
    buf[1] = 'x';
    for (i = 0; i < 8; i++) buf[2 + i] = "0123456789abcdef"[(v >> (28 - 4 * i)) & 0xf];
    buf[10] = 0;
    bench_puts(buf);
}

/* A JSON string; anything outside printable ASCII, quotes and backslashes
 * become '?', so the output never needs escapes. */
static void bench_json_str(const char *s)
{
    char buf[130];
    int i;
    for (i = 0; i < 128 && s[i]; i++)
        buf[i] = (s[i] >= 0x20 && s[i] < 0x7f && s[i] != '"' && s[i] != '\\') ? s[i] : '?';
    buf[i] = 0;
    bench_puts("\"");
    bench_puts(buf);
    bench_puts("\"");
}

static void bench_test(struct bench_ctx *c, const char *name, const char *variant, UINT64 per_sample,
        const UINT64 *samples, unsigned int n, const char *failed_step, HRESULT hr, int has_hash, unsigned int hash)
{
    unsigned int i;

    bench_puts(c->first_test ? "\n" : ",\n");
    c->first_test = 0;
    bench_puts("{\"name\":");
    bench_json_str(name);
    bench_puts(",\"variant\":");
    bench_json_str(variant);
    bench_puts(",\"unit\":\"ns\",\"per_sample\":");
    bench_putu(per_sample);
    if (has_hash)
    {
        bench_puts(",\"fnv1a\":\"");
        bench_puthex(hash);
        bench_puts("\"");
    }
    if (failed_step)
    {
        bench_failures++;
        bench_puts(",\"error\":");
        bench_json_str(failed_step);
        bench_puts(",\"hr\":\"");
        bench_puthex((unsigned int)hr);
        bench_puts("\"");
    }
    bench_puts(",\"samples\":[");
    for (i = 0; i < n; i++)
    {
        if (i) bench_puts(",");
        bench_putu(samples[i]);
    }
    bench_puts("]}");
}

static const char *bench_fl_name(D3D_FEATURE_LEVEL fl)
{
    switch (fl)
    {
        case D3D_FEATURE_LEVEL_11_0: return "11_0";
        case D3D_FEATURE_LEVEL_11_1: return "11_1";
        case D3D_FEATURE_LEVEL_12_0: return "12_0";
        case D3D_FEATURE_LEVEL_12_1: return "12_1";
        case D3D_FEATURE_LEVEL_12_2: return "12_2";
        default: return "?";
    }
}

/* ---- document frame ---- */

static void bench_begin(const char *target, int quick, const char *adapter, unsigned int vendor, unsigned int device_id)
{
    bench_puts("{\"schema\":\"" BENCH_SCHEMA "\",\"target\":");
    bench_json_str(target);
    bench_puts(",\"quick\":");
    bench_puts(quick ? "true" : "false");
    bench_puts(",\n\"adapter\":{\"name\":");
    bench_json_str(adapter);
    bench_puts(",\"vendor\":");
    bench_putu(vendor);
    bench_puts(",\"device\":");
    bench_putu(device_id);
    bench_puts("}");
}

static void bench_device_failed(HRESULT hr)
{
    bench_failures++;
    bench_puts(",\n\"device\":{\"hr\":\"");
    bench_puthex((unsigned int)hr);
    bench_puts("\"},\n\"tests\":[]");
}

static void bench_end(void)
{
    bench_puts(",\n\"failures\":");
    bench_putu((UINT64)bench_failures);
    bench_puts(",\"status\":\"done\"}\n");
}

/* ---- helpers ---- */

static HRESULT bench_submit_wait(struct bench_ctx *c)
{
    HRESULT hr;
    ID3D12CommandQueue_ExecuteCommandLists(c->queue, 1, (ID3D12CommandList **)&c->list);
    if (FAILED(hr = ID3D12CommandQueue_Signal(c->queue, c->fence, ++c->fence_value)))
        return hr;
    return bench_wait(c->fence, c->fence_value) ? S_OK : E_FAIL;
}

static HRESULT bench_reset(struct bench_ctx *c, ID3D12PipelineState *pso)
{
    HRESULT hr;
    if (FAILED(hr = ID3D12CommandAllocator_Reset(c->allocator)))
        return hr;
    return ID3D12GraphicsCommandList_Reset(c->list, c->allocator, pso);
}

static void bench_transition(ID3D12GraphicsCommandList *list, ID3D12Resource *res,
        D3D12_RESOURCE_STATES before, D3D12_RESOURCE_STATES after)
{
    D3D12_RESOURCE_BARRIER barrier;
    memset(&barrier, 0, sizeof(barrier));
    barrier.Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
    barrier.Transition.pResource = res;
    barrier.Transition.Subresource = D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES;
    barrier.Transition.StateBefore = before;
    barrier.Transition.StateAfter = after;
    ID3D12GraphicsCommandList_ResourceBarrier(list, 1, &barrier);
}

static HRESULT bench_buffer(struct bench_ctx *c, D3D12_HEAP_TYPE type, UINT64 size,
        D3D12_RESOURCE_STATES state, ID3D12Resource **out)
{
    D3D12_HEAP_PROPERTIES heap_props;
    D3D12_RESOURCE_DESC desc;
    memset(&heap_props, 0, sizeof(heap_props));
    heap_props.Type = type;
    memset(&desc, 0, sizeof(desc));
    desc.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
    desc.Width = size;
    desc.Height = 1;
    desc.DepthOrArraySize = 1;
    desc.MipLevels = 1;
    desc.SampleDesc.Count = 1;
    desc.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
    return ID3D12Device_CreateCommittedResource(c->device, &heap_props, D3D12_HEAP_FLAG_NONE, &desc,
            state, NULL, &IID_ID3D12Resource, (void **)out);
}

static const DXGI_FORMAT bench_formats[8] =
{
    DXGI_FORMAT_R8G8B8A8_UNORM, DXGI_FORMAT_B8G8R8A8_UNORM, DXGI_FORMAT_R16G16B16A16_FLOAT,
    DXGI_FORMAT_R10G10B10A2_UNORM, DXGI_FORMAT_R8G8B8A8_UNORM_SRGB, DXGI_FORMAT_R16G16B16A16_UNORM,
    DXGI_FORMAT_R32G32B32A32_FLOAT, DXGI_FORMAT_R11G11B10_FLOAT,
};

static HRESULT bench_create_pso(struct bench_ctx *c, int use_dxil, DXGI_FORMAT format, int blend,
        ID3D12PipelineState **pso)
{
    D3D12_GRAPHICS_PIPELINE_STATE_DESC d;
    memset(&d, 0, sizeof(d));
    d.pRootSignature = c->root_signature;
    d.VS.pShaderBytecode = use_dxil ? bench_vs_dxil : bench_vs_dxbc;
    d.VS.BytecodeLength = use_dxil ? sizeof(bench_vs_dxil) : sizeof(bench_vs_dxbc);
    d.PS.pShaderBytecode = use_dxil ? bench_ps_dxil : bench_ps_dxbc;
    d.PS.BytecodeLength = use_dxil ? sizeof(bench_ps_dxil) : sizeof(bench_ps_dxbc);
    d.BlendState.RenderTarget[0].RenderTargetWriteMask = D3D12_COLOR_WRITE_ENABLE_ALL;
    if (blend)
    {
        d.BlendState.RenderTarget[0].BlendEnable = TRUE;
        d.BlendState.RenderTarget[0].SrcBlend = D3D12_BLEND_SRC_ALPHA;
        d.BlendState.RenderTarget[0].DestBlend = D3D12_BLEND_INV_SRC_ALPHA;
        d.BlendState.RenderTarget[0].BlendOp = D3D12_BLEND_OP_ADD;
        d.BlendState.RenderTarget[0].SrcBlendAlpha = D3D12_BLEND_ONE;
        d.BlendState.RenderTarget[0].DestBlendAlpha = D3D12_BLEND_ZERO;
        d.BlendState.RenderTarget[0].BlendOpAlpha = D3D12_BLEND_OP_ADD;
    }
    d.SampleMask = 0xffffffffu;
    d.RasterizerState.FillMode = D3D12_FILL_MODE_SOLID;
    d.RasterizerState.CullMode = D3D12_CULL_MODE_NONE;
    d.RasterizerState.DepthClipEnable = TRUE;
    d.PrimitiveTopologyType = D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;
    d.NumRenderTargets = 1;
    d.RTVFormats[0] = format;
    d.SampleDesc.Count = 1;
    return ID3D12Device_CreateGraphicsPipelineState(c->device, &d, &IID_ID3D12PipelineState, (void **)pso);
}

/* Records `draws` full-screen triangles, each into a tile_w x tile_h
 * viewport (row-major over the target) with root constant i % 6. */
static void bench_record_draws(struct bench_ctx *c, ID3D12GraphicsCommandList *list, unsigned int draws,
        unsigned int tile_w, unsigned int tile_h, int clear)
{
    static const float clear_color[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
    unsigned int cols = c->cfg->width / tile_w, rows = c->cfg->height / tile_h, i;
    D3D12_VIEWPORT vp;
    D3D12_RECT scissor;

    scissor.left = 0;
    scissor.top = 0;
    scissor.right = (LONG)c->cfg->width;
    scissor.bottom = (LONG)c->cfg->height;
    vp.Width = (float)tile_w;
    vp.Height = (float)tile_h;
    vp.MinDepth = 0.0f;
    vp.MaxDepth = 1.0f;
    ID3D12GraphicsCommandList_SetGraphicsRootSignature(list, c->root_signature);
    ID3D12GraphicsCommandList_OMSetRenderTargets(list, 1, &c->rtv, FALSE, NULL);
    if (clear)
        ID3D12GraphicsCommandList_ClearRenderTargetView(list, c->rtv, clear_color, 0, NULL);
    ID3D12GraphicsCommandList_IASetPrimitiveTopology(list, D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    ID3D12GraphicsCommandList_RSSetScissorRects(list, 1, &scissor);
    for (i = 0; i < draws; i++)
    {
        vp.TopLeftX = (float)((i % cols) * tile_w);
        vp.TopLeftY = (float)(((i / cols) % rows) * tile_h);
        ID3D12GraphicsCommandList_RSSetViewports(list, 1, &vp);
        ID3D12GraphicsCommandList_SetGraphicsRoot32BitConstant(list, 0, i % 6, 0);
        ID3D12GraphicsCommandList_DrawInstanced(list, 3, 1, 0, 0);
    }
}

/* fnv1a over the target's rows, tightly packed. */
static HRESULT bench_hash_target(struct bench_ctx *c, unsigned int *hash)
{
    D3D12_TEXTURE_COPY_LOCATION dst, src;
    unsigned int x, y, h = 2166136261u;
    unsigned char *data;
    HRESULT hr;

    if (FAILED(hr = bench_reset(c, NULL)))
        return hr;
    bench_transition(c->list, c->rt, D3D12_RESOURCE_STATE_RENDER_TARGET, D3D12_RESOURCE_STATE_COPY_SOURCE);
    dst.pResource = c->readback;
    dst.Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT;
    dst.PlacedFootprint = c->footprint;
    src.pResource = c->rt;
    src.Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX;
    src.SubresourceIndex = 0;
    ID3D12GraphicsCommandList_CopyTextureRegion(c->list, &dst, 0, 0, 0, &src, NULL);
    bench_transition(c->list, c->rt, D3D12_RESOURCE_STATE_COPY_SOURCE, D3D12_RESOURCE_STATE_RENDER_TARGET);
    if (FAILED(hr = ID3D12GraphicsCommandList_Close(c->list)) || FAILED(hr = bench_submit_wait(c)))
        return hr;
    if (FAILED(hr = ID3D12Resource_Map(c->readback, 0, NULL, (void **)&data)))
        return hr;
    data += c->footprint.Offset;
    for (y = 0; y < c->cfg->height; y++)
        for (x = 0; x < c->cfg->width * 4; x++)
            h = (h ^ data[y * c->footprint.Footprint.RowPitch + x]) * 16777619u;
    ID3D12Resource_Unmap(c->readback, 0, NULL);
    *hash = h;
    return S_OK;
}

/* ---- the shader-dependent tests ---- */

static void bench_variant(struct bench_ctx *c, int use_dxil)
{
    const struct bench_config *cfg = c->cfg;
    const char *v = use_dxil ? "dxil" : "dxbc";
    ID3D12PipelineState *pso = NULL, *other;
    const char *step = NULL;
    unsigned int i, n, hash = 0;
    UINT64 t0, t1, t2, warm_start, prev, in_flight[2];
    HRESULT hr = S_OK;

    /* First PSO with these shaders: includes the shader translation. */
    t0 = bench_now_ns();
    hr = bench_create_pso(c, use_dxil, DXGI_FORMAT_R8G8B8A8_UNORM, 0, &pso);
    t1 = bench_now_ns();
    bench_total[0] = t1 - t0;
    bench_test(c, "pso_create_first", v, 1, bench_total, SUCCEEDED(hr) ? 1 : 0,
            SUCCEEDED(hr) ? NULL : "CreateGraphicsPipelineState", hr, 0, 0);
    if (FAILED(hr))
        return;

    /* Every other format/blend combination: new pipelines, same shaders. */
    for (i = 1, n = 0; i < 16; i++)
    {
        t0 = bench_now_ns();
        hr = bench_create_pso(c, use_dxil, bench_formats[i % 8], i >= 8, &other);
        t1 = bench_now_ns();
        if (FAILED(hr)) { step = "CreateGraphicsPipelineState"; break; }
        ID3D12PipelineState_Release(other);
        bench_total[n++] = t1 - t0;
    }
    bench_test(c, "pso_create_variant", v, 1, bench_total, n, step, hr, 0, 0);

    for (i = 0, n = 0, step = NULL; i < cfg->pso_repeats && i < BENCH_MAX_SAMPLES; i++)
    {
        t0 = bench_now_ns();
        hr = bench_create_pso(c, use_dxil, DXGI_FORMAT_R8G8B8A8_UNORM, 0, &other);
        t1 = bench_now_ns();
        if (FAILED(hr)) { step = "CreateGraphicsPipelineState"; break; }
        ID3D12PipelineState_Release(other);
        bench_total[n++] = t1 - t0;
    }
    bench_test(c, "pso_create_repeat", v, 1, bench_total, n, step, hr, 0, 0);

    /* The frame scene, two frames in flight: frame i is recorded once frame
     * i-2 has completed, and a sample is the interval between frame starts.
     * Warm-up: frame_warmup frames and at least BENCH_WARMUP_NS, so clocks
     * have settled. */
    warm_start = bench_now_ns();
    in_flight[0] = in_flight[1] = 0;
    prev = 0;
    for (i = 0, n = 0, step = NULL; n < cfg->frames && n < BENCH_MAX_SAMPLES; i++)
    {
        unsigned int slot = i & 1;
        ID3D12GraphicsCommandList *list = c->frame_list[slot];

        if (in_flight[slot] && !bench_wait(c->fence, in_flight[slot])) { hr = E_FAIL; step = "frame fence wait"; break; }
        t0 = bench_now_ns();
        if (FAILED(hr = ID3D12CommandAllocator_Reset(c->frame_allocator[slot]))
                || FAILED(hr = ID3D12GraphicsCommandList_Reset(list, c->frame_allocator[slot], pso))) { step = "Reset"; break; }
        bench_record_draws(c, list, cfg->frame_draws, 80, 45, 1);
        if (FAILED(hr = ID3D12GraphicsCommandList_Close(list))) { step = "Close"; break; }
        t1 = bench_now_ns();
        ID3D12CommandQueue_ExecuteCommandLists(c->queue, 1, (ID3D12CommandList **)&list);
        if (FAILED(hr = ID3D12CommandQueue_Signal(c->queue, c->fence, ++c->fence_value))) { step = "Signal"; break; }
        in_flight[slot] = c->fence_value;
        if (prev && i >= cfg->frame_warmup && prev - warm_start >= BENCH_WARMUP_NS)
        {
            bench_record[n] = t1 - t0;
            bench_total[n++] = t0 - prev;
        }
        prev = t0;
    }
    if (!step && !bench_wait(c->fence, c->fence_value)) { hr = E_FAIL; step = "frame fence wait"; }
    if (!step && FAILED(hr = bench_hash_target(c, &hash)))
        step = "frame readback";
    bench_test(c, "frame_record", v, cfg->frame_draws, bench_record, n, step, hr, 0, 0);
    bench_test(c, "frame_time", v, cfg->frame_draws, bench_total, n, step, hr, !step, hash);
    if (step) { bench_failures--; goto done; } /* one failure, reported twice */

    /* Draw-call throughput: many tiny draws in one list. */
    for (i = 0, n = 0; i < cfg->batch_warmup + cfg->batches && n < BENCH_MAX_SAMPLES; i++)
    {
        t0 = bench_now_ns();
        if (FAILED(hr = bench_reset(c, pso))) { step = "Reset"; break; }
        bench_record_draws(c, c->list, cfg->batch_draws, 8, 8, 0);
        if (FAILED(hr = ID3D12GraphicsCommandList_Close(c->list))) { step = "Close"; break; }
        t1 = bench_now_ns();
        if (FAILED(hr = bench_submit_wait(c))) { step = "batch fence wait"; break; }
        t2 = bench_now_ns();
        if (i >= cfg->batch_warmup)
        {
            bench_record[n] = t1 - t0;
            bench_total[n++] = t2 - t0;
        }
    }
    bench_test(c, "batch_record", v, cfg->batch_draws, bench_record, n, step, hr, 0, 0);
    bench_test(c, "batch_time", v, cfg->batch_draws, bench_total, n, step, hr, 0, 0);
    if (step) bench_failures--;

done:
    ID3D12PipelineState_Release(pso);
}

/* ---- shader-independent tests ---- */

static void bench_latency(struct bench_ctx *c)
{
    const struct bench_config *cfg = c->cfg;
    const char *step = NULL;
    unsigned int i, n = 0;
    UINT64 t0, t1;
    HRESULT hr;

    /* One empty, closed list, executed again and again. */
    if (FAILED(hr = bench_reset(c, NULL)) || FAILED(hr = ID3D12GraphicsCommandList_Close(c->list)))
        step = "Reset";
    for (i = 0; !step && i < cfg->latency_warmup + cfg->latency_iters && n < BENCH_MAX_SAMPLES; i++)
    {
        t0 = bench_now_ns();
        if (FAILED(hr = bench_submit_wait(c))) { step = "fence wait"; break; }
        t1 = bench_now_ns();
        if (i >= cfg->latency_warmup)
            bench_total[n++] = t1 - t0;
    }
    bench_test(c, "submit_latency", "", 1, bench_total, n, step, hr, 0, 0);
}

static void bench_upload(struct bench_ctx *c)
{
    const struct bench_config *cfg = c->cfg;
    ID3D12Resource *upload = NULL, *dst = NULL;
    const char *step = NULL;
    unsigned int i, n = 0;
    UINT64 t0, t1, t2, *p, words = cfg->upload_bytes / 8, w;
    D3D12_RANGE none = { 0, 0 };
    HRESULT hr;

    if (FAILED(hr = bench_buffer(c, D3D12_HEAP_TYPE_UPLOAD, cfg->upload_bytes, D3D12_RESOURCE_STATE_GENERIC_READ, &upload)))
        step = "CreateCommittedResource(upload)";
    else if (FAILED(hr = bench_buffer(c, D3D12_HEAP_TYPE_DEFAULT, cfg->upload_bytes, D3D12_RESOURCE_STATE_COPY_DEST, &dst)))
        step = "CreateCommittedResource(default)";
    else if (FAILED(hr = ID3D12Resource_Map(upload, 0, &none, (void **)&p)))
        step = "Map(upload)";
    for (i = 0; !step && i < cfg->upload_warmup + cfg->upload_iters && n < BENCH_MAX_SAMPLES; i++)
    {
        t0 = bench_now_ns();
        for (w = 0; w < words; w++)
            p[w] = w * 0x9e3779b97f4a7c15ull + i;
        t1 = bench_now_ns();
        if (FAILED(hr = bench_reset(c, NULL))) { step = "Reset"; break; }
        ID3D12GraphicsCommandList_CopyBufferRegion(c->list, dst, 0, upload, 0, cfg->upload_bytes);
        if (FAILED(hr = ID3D12GraphicsCommandList_Close(c->list))) { step = "Close"; break; }
        if (FAILED(hr = bench_submit_wait(c))) { step = "copy fence wait"; break; }
        t2 = bench_now_ns();
        if (i >= cfg->upload_warmup)
        {
            bench_record[n] = t1 - t0;
            bench_total[n++] = t2 - t1;
        }
    }
    bench_test(c, "upload_cpu_write", "", cfg->upload_bytes, bench_record, n, step, hr, 0, 0);
    bench_test(c, "upload_gpu_copy", "", cfg->upload_bytes, bench_total, n, step, hr, 0, 0);
    if (step) bench_failures--;
    if (upload) ID3D12Resource_Release(upload);
    if (dst) ID3D12Resource_Release(dst);
}

/* ---- setup and the whole run ---- */

static void bench_caps(ID3D12Device *device, HRESULT create_hr)
{
    static const D3D_FEATURE_LEVEL levels[] = {
        D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_12_0,
        D3D_FEATURE_LEVEL_12_1, D3D_FEATURE_LEVEL_12_2,
    };
    D3D12_FEATURE_DATA_FEATURE_LEVELS fl;
    D3D12_FEATURE_DATA_SHADER_MODEL sm;
    D3D12_FEATURE_DATA_D3D12_OPTIONS opts;

    fl.NumFeatureLevels = sizeof(levels) / sizeof(levels[0]);
    fl.pFeatureLevelsRequested = levels;
    fl.MaxSupportedFeatureLevel = 0;
    ID3D12Device_CheckFeatureSupport(device, D3D12_FEATURE_FEATURE_LEVELS, &fl, sizeof(fl));
    sm.HighestShaderModel = D3D_SHADER_MODEL_6_7;
    if (FAILED(ID3D12Device_CheckFeatureSupport(device, D3D12_FEATURE_SHADER_MODEL, &sm, sizeof(sm))))
        sm.HighestShaderModel = 0;
    memset(&opts, 0, sizeof(opts));
    ID3D12Device_CheckFeatureSupport(device, D3D12_FEATURE_D3D12_OPTIONS, &opts, sizeof(opts));

    bench_puts(",\n\"device\":{\"hr\":\"");
    bench_puthex((unsigned int)create_hr);
    bench_puts("\",\"feature_level\":\"");
    bench_puts(bench_fl_name(fl.MaxSupportedFeatureLevel));
    bench_puts("\",\"shader_model\":\"");
    bench_putu(sm.HighestShaderModel >> 4);
    bench_puts(".");
    bench_putu(sm.HighestShaderModel & 0xf);
    bench_puts("\",\"binding_tier\":");
    bench_putu(opts.ResourceBindingTier);
    bench_puts(",\"tiled_tier\":");
    bench_putu(opts.TiledResourcesTier);
    bench_puts("}");
}

static void bench_print_config(const struct bench_config *cfg)
{
    bench_puts(",\n\"config\":{\"width\":"); bench_putu(cfg->width);
    bench_puts(",\"height\":"); bench_putu(cfg->height);
    bench_puts(",\"frame_draws\":"); bench_putu(cfg->frame_draws);
    bench_puts(",\"frame_warmup\":"); bench_putu(cfg->frame_warmup);
    bench_puts(",\"frames\":"); bench_putu(cfg->frames);
    bench_puts(",\"batch_draws\":"); bench_putu(cfg->batch_draws);
    bench_puts(",\"batch_warmup\":"); bench_putu(cfg->batch_warmup);
    bench_puts(",\"batches\":"); bench_putu(cfg->batches);
    bench_puts(",\"pso_repeats\":"); bench_putu(cfg->pso_repeats);
    bench_puts(",\"latency_warmup\":"); bench_putu(cfg->latency_warmup);
    bench_puts(",\"latency_iters\":"); bench_putu(cfg->latency_iters);
    bench_puts(",\"upload_bytes\":"); bench_putu(cfg->upload_bytes);
    bench_puts(",\"upload_warmup\":"); bench_putu(cfg->upload_warmup);
    bench_puts(",\"upload_iters\":"); bench_putu(cfg->upload_iters);
    bench_puts(",\"frame_warmup_ns\":"); bench_putu(BENCH_WARMUP_NS);
    bench_puts(",\"frames_in_flight\":2");
    bench_puts("}");
}

static const char *bench_setup(struct bench_ctx *c, HRESULT *out_hr)
{
    D3D12_ROOT_PARAMETER param;
    D3D12_ROOT_SIGNATURE_DESC rs_desc;
    D3D12_DESCRIPTOR_HEAP_DESC heap_desc;
    D3D12_COMMAND_QUEUE_DESC queue_desc;
    D3D12_HEAP_PROPERTIES heap_props;
    D3D12_RESOURCE_DESC desc;
    ID3DBlob *blob = NULL, *error = NULL;
    unsigned int i;
    UINT64 total;
    HRESULT hr;

#define BENCH_SETUP(call, name) do { if (FAILED(hr = (call))) { *out_hr = hr; return name; } } while (0)
    memset(&queue_desc, 0, sizeof(queue_desc));
    queue_desc.Type = D3D12_COMMAND_LIST_TYPE_DIRECT;
    BENCH_SETUP(ID3D12Device_CreateCommandQueue(c->device, &queue_desc, &IID_ID3D12CommandQueue, (void **)&c->queue),
            "CreateCommandQueue");
    BENCH_SETUP(ID3D12Device_CreateCommandAllocator(c->device, D3D12_COMMAND_LIST_TYPE_DIRECT,
            &IID_ID3D12CommandAllocator, (void **)&c->allocator), "CreateCommandAllocator");
    BENCH_SETUP(ID3D12Device_CreateCommandList(c->device, 0, D3D12_COMMAND_LIST_TYPE_DIRECT, c->allocator, NULL,
            &IID_ID3D12GraphicsCommandList, (void **)&c->list), "CreateCommandList");
    BENCH_SETUP(ID3D12GraphicsCommandList_Close(c->list), "Close");
    for (i = 0; i < 2; i++)
    {
        BENCH_SETUP(ID3D12Device_CreateCommandAllocator(c->device, D3D12_COMMAND_LIST_TYPE_DIRECT,
                &IID_ID3D12CommandAllocator, (void **)&c->frame_allocator[i]), "CreateCommandAllocator");
        BENCH_SETUP(ID3D12Device_CreateCommandList(c->device, 0, D3D12_COMMAND_LIST_TYPE_DIRECT, c->frame_allocator[i],
                NULL, &IID_ID3D12GraphicsCommandList, (void **)&c->frame_list[i]), "CreateCommandList");
        BENCH_SETUP(ID3D12GraphicsCommandList_Close(c->frame_list[i]), "Close");
    }
    BENCH_SETUP(ID3D12Device_CreateFence(c->device, 0, D3D12_FENCE_FLAG_NONE, &IID_ID3D12Fence, (void **)&c->fence),
            "CreateFence");

    /* Root signature: one 32-bit constant at b0 for the pixel shader. */
    memset(&param, 0, sizeof(param));
    param.ParameterType = D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS;
    param.Constants.ShaderRegister = 0;
    param.Constants.RegisterSpace = 0;
    param.Constants.Num32BitValues = 1;
    param.ShaderVisibility = D3D12_SHADER_VISIBILITY_PIXEL;
    memset(&rs_desc, 0, sizeof(rs_desc));
    rs_desc.NumParameters = 1;
    rs_desc.pParameters = &param;
    BENCH_SETUP(c->serialize(&rs_desc, D3D_ROOT_SIGNATURE_VERSION_1, &blob, &error), "D3D12SerializeRootSignature");
    hr = ID3D12Device_CreateRootSignature(c->device, 0, ID3D10Blob_GetBufferPointer(blob),
            ID3D10Blob_GetBufferSize(blob), &IID_ID3D12RootSignature, (void **)&c->root_signature);
    ID3D10Blob_Release(blob);
    if (error) ID3D10Blob_Release(error);
    BENCH_SETUP(hr, "CreateRootSignature");

    memset(&heap_props, 0, sizeof(heap_props));
    heap_props.Type = D3D12_HEAP_TYPE_DEFAULT;
    memset(&desc, 0, sizeof(desc));
    desc.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
    desc.Width = c->cfg->width;
    desc.Height = c->cfg->height;
    desc.DepthOrArraySize = 1;
    desc.MipLevels = 1;
    desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.Flags = D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET;
    BENCH_SETUP(ID3D12Device_CreateCommittedResource(c->device, &heap_props, D3D12_HEAP_FLAG_NONE, &desc,
            D3D12_RESOURCE_STATE_RENDER_TARGET, NULL, &IID_ID3D12Resource, (void **)&c->rt), "CreateCommittedResource(rt)");
    ID3D12Device_GetCopyableFootprints(c->device, &desc, 0, 1, 0, &c->footprint, NULL, NULL, &total);
    BENCH_SETUP(bench_buffer(c, D3D12_HEAP_TYPE_READBACK, total, D3D12_RESOURCE_STATE_COPY_DEST, &c->readback),
            "CreateCommittedResource(readback)");

    memset(&heap_desc, 0, sizeof(heap_desc));
    heap_desc.Type = D3D12_DESCRIPTOR_HEAP_TYPE_RTV;
    heap_desc.NumDescriptors = 1;
    BENCH_SETUP(ID3D12Device_CreateDescriptorHeap(c->device, &heap_desc, &IID_ID3D12DescriptorHeap,
            (void **)&c->rtv_heap), "CreateDescriptorHeap");
    c->rtv = ID3D12DescriptorHeap_GetCPUDescriptorHandleForHeapStart(c->rtv_heap);
    ID3D12Device_CreateRenderTargetView(c->device, c->rt, NULL, c->rtv);
#undef BENCH_SETUP
    return NULL;
}

static void bench_teardown(struct bench_ctx *c)
{
    if (c->rtv_heap) ID3D12DescriptorHeap_Release(c->rtv_heap);
    if (c->readback) ID3D12Resource_Release(c->readback);
    if (c->rt) ID3D12Resource_Release(c->rt);
    if (c->root_signature) ID3D12RootSignature_Release(c->root_signature);
    if (c->fence) ID3D12Fence_Release(c->fence);
    if (c->list) ID3D12GraphicsCommandList_Release(c->list);
    if (c->frame_list[0]) ID3D12GraphicsCommandList_Release(c->frame_list[0]);
    if (c->frame_list[1]) ID3D12GraphicsCommandList_Release(c->frame_list[1]);
    if (c->frame_allocator[0]) ID3D12CommandAllocator_Release(c->frame_allocator[0]);
    if (c->frame_allocator[1]) ID3D12CommandAllocator_Release(c->frame_allocator[1]);
    if (c->allocator) ID3D12CommandAllocator_Release(c->allocator);
    if (c->queue) ID3D12CommandQueue_Release(c->queue);
}

/* Prints "device", "config" and "tests" for a created device. */
static void bench_run(ID3D12Device *device, PFN_bench_serialize serialize, int quick, UINT64 device_create_ns)
{
    struct bench_ctx c;
    const char *step;
    HRESULT hr = S_OK;

    memset(&c, 0, sizeof(c));
    c.device = device;
    c.serialize = serialize;
    c.cfg = quick ? &bench_quick : &bench_full;
    c.first_test = 1;
    bench_caps(device, S_OK);
    bench_print_config(c.cfg);
    bench_puts(",\n\"tests\":[");
    bench_record[0] = device_create_ns;
    bench_test(&c, "device_create", "", 1, bench_record, 1, NULL, S_OK, 0, 0);
    if ((step = bench_setup(&c, &hr)))
        bench_test(&c, "setup", "", 1, bench_record, 0, step, hr, 0, 0);
    else
    {
        bench_variant(&c, 0);
        bench_variant(&c, 1);
        bench_latency(&c);
        bench_upload(&c);
    }
    bench_puts("\n]");
    bench_teardown(&c);
}

#endif
