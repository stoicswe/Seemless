/*
 * Seemless WP7.10b part 2: a DXIL test that needs more than SM 6.1, shared
 * by the host test (scripts/d3d12-host/d3d12hosttest.c) and the guest test
 * (guest/tools/d3d12test/d3d12guesttest.c).
 *
 * A cs_6_6 compute shader with 16-bit types (vkd3d-proton's
 * cs_pack_u16_u8: RW[i] = pack_u8(RO[i]), RO a StructuredBuffer<uint16_t4>
 * at t0, RW a RWStructuredBuffer<uint> at u0) runs over 4 elements. Both
 * views sit in one descriptor table in a shader-visible heap, so the test
 * also covers descriptor tables and compute. The 4 results are checked
 * against pack_u8 done on the CPU.
 *
 * The includer provides: memcpy/memset, rung3_wait(fence, value) and the
 * D3D12SerializeRootSignature function pointer (PFN_rung3_serialize, from
 * ladder_rung3.h, which must be included first).
 */
#ifndef SEEMLESS_LADDER_SM66_H
#define SEEMLESS_LADDER_SM66_H

struct sm66_result
{
    HRESULT hr;                 /* first failure, S_OK when the results were read back */
    const char *failed_step;
    unsigned int got[4];
    unsigned int expected[4];
    unsigned int bad;           /* results that differ */
};

static void sm66_compute(ID3D12Device *device, PFN_rung3_serialize serialize, struct sm66_result *r)
{
    enum { N = 4 };
    static const unsigned short input[N][4] =
    {
        { 0x01, 0x02, 0x03, 0x04 },
        { 0x10, 0x20, 0x30, 0x40 },
        { 0x1ff, 0x2fe, 0x3fd, 0x4fc }, /* pack_u8 keeps the low 8 bits */
        { 0xff, 0x00, 0xff, 0x00 },
    };
    D3D12_COMPUTE_PIPELINE_STATE_DESC pso_desc;
    D3D12_SHADER_RESOURCE_VIEW_DESC srv;
    D3D12_UNORDERED_ACCESS_VIEW_DESC uav;
    D3D12_DESCRIPTOR_RANGE ranges[2];
    D3D12_ROOT_PARAMETER parameter;
    D3D12_ROOT_SIGNATURE_DESC rs_desc;
    D3D12_DESCRIPTOR_HEAP_DESC heap_desc;
    D3D12_COMMAND_QUEUE_DESC queue_desc;
    D3D12_HEAP_PROPERTIES heap_props;
    D3D12_RESOURCE_BARRIER barrier;
    D3D12_CPU_DESCRIPTOR_HANDLE cpu;
    D3D12_GPU_DESCRIPTOR_HANDLE gpu;
    D3D12_RESOURCE_DESC desc;
    ID3D12CommandAllocator *allocator = NULL;
    ID3D12GraphicsCommandList *list = NULL;
    ID3D12RootSignature *root_signature = NULL;
    ID3D12DescriptorHeap *heap = NULL;
    ID3D12Resource *in = NULL, *out = NULL, *readback = NULL;
    ID3D12PipelineState *pso = NULL;
    ID3D12CommandQueue *queue = NULL;
    ID3D12Fence *fence = NULL;
    ID3DBlob *blob = NULL, *error = NULL;
    UINT increment;
    unsigned int i;
    void *map;
    HRESULT hr;

    memset(r, 0, sizeof(*r));
    for (i = 0; i < N; i++)
        r->expected[i] = (input[i][0] & 0xffu) | (input[i][1] & 0xffu) << 8 | (input[i][2] & 0xffu) << 16
                | (unsigned int)(input[i][3] & 0xffu) << 24;
#define SM66_STEP(call, name) do { if (FAILED(hr = (call))) { r->hr = hr; r->failed_step = name; goto done; } } while (0)

    memset(&queue_desc, 0, sizeof(queue_desc));
    queue_desc.Type = D3D12_COMMAND_LIST_TYPE_DIRECT;
    SM66_STEP(ID3D12Device_CreateCommandQueue(device, &queue_desc, &IID_ID3D12CommandQueue, (void **)&queue),
            "CreateCommandQueue");
    SM66_STEP(ID3D12Device_CreateCommandAllocator(device, D3D12_COMMAND_LIST_TYPE_DIRECT,
            &IID_ID3D12CommandAllocator, (void **)&allocator), "CreateCommandAllocator");

    /* One table: t0 then u0. */
    memset(ranges, 0, sizeof(ranges));
    ranges[0].RangeType = D3D12_DESCRIPTOR_RANGE_TYPE_SRV;
    ranges[0].NumDescriptors = 1;
    ranges[0].OffsetInDescriptorsFromTableStart = 0;
    ranges[1].RangeType = D3D12_DESCRIPTOR_RANGE_TYPE_UAV;
    ranges[1].NumDescriptors = 1;
    ranges[1].OffsetInDescriptorsFromTableStart = 1;
    memset(&parameter, 0, sizeof(parameter));
    parameter.ParameterType = D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE;
    parameter.DescriptorTable.NumDescriptorRanges = 2;
    parameter.DescriptorTable.pDescriptorRanges = ranges;
    parameter.ShaderVisibility = D3D12_SHADER_VISIBILITY_ALL;
    memset(&rs_desc, 0, sizeof(rs_desc));
    rs_desc.NumParameters = 1;
    rs_desc.pParameters = &parameter;
    SM66_STEP(serialize(&rs_desc, D3D_ROOT_SIGNATURE_VERSION_1, &blob, &error), "D3D12SerializeRootSignature");
    SM66_STEP(ID3D12Device_CreateRootSignature(device, 0, ID3D10Blob_GetBufferPointer(blob),
            ID3D10Blob_GetBufferSize(blob), &IID_ID3D12RootSignature, (void **)&root_signature), "CreateRootSignature");

    memset(&pso_desc, 0, sizeof(pso_desc));
    pso_desc.pRootSignature = root_signature;
    pso_desc.CS.pShaderBytecode = sm66_cs_dxil;
    pso_desc.CS.BytecodeLength = sizeof(sm66_cs_dxil);
    SM66_STEP(ID3D12Device_CreateComputePipelineState(device, &pso_desc, &IID_ID3D12PipelineState, (void **)&pso),
            "CreateComputePipelineState");
    SM66_STEP(ID3D12Device_CreateCommandList(device, 0, D3D12_COMMAND_LIST_TYPE_DIRECT, allocator, pso,
            &IID_ID3D12GraphicsCommandList, (void **)&list), "CreateCommandList");

    memset(&desc, 0, sizeof(desc));
    desc.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
    desc.Height = 1;
    desc.DepthOrArraySize = 1;
    desc.MipLevels = 1;
    desc.SampleDesc.Count = 1;
    desc.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
    memset(&heap_props, 0, sizeof(heap_props));

    heap_props.Type = D3D12_HEAP_TYPE_UPLOAD;
    desc.Width = sizeof(input);
    SM66_STEP(ID3D12Device_CreateCommittedResource(device, &heap_props, D3D12_HEAP_FLAG_NONE, &desc,
            D3D12_RESOURCE_STATE_GENERIC_READ, NULL, &IID_ID3D12Resource, (void **)&in), "CreateCommittedResource(in)");
    SM66_STEP(ID3D12Resource_Map(in, 0, NULL, &map), "Map(in)");
    memcpy(map, input, sizeof(input));
    ID3D12Resource_Unmap(in, 0, NULL);

    heap_props.Type = D3D12_HEAP_TYPE_DEFAULT;
    desc.Width = N * sizeof(unsigned int);
    desc.Flags = D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS;
    SM66_STEP(ID3D12Device_CreateCommittedResource(device, &heap_props, D3D12_HEAP_FLAG_NONE, &desc,
            D3D12_RESOURCE_STATE_UNORDERED_ACCESS, NULL, &IID_ID3D12Resource, (void **)&out),
            "CreateCommittedResource(out)");

    heap_props.Type = D3D12_HEAP_TYPE_READBACK;
    desc.Flags = D3D12_RESOURCE_FLAG_NONE;
    SM66_STEP(ID3D12Device_CreateCommittedResource(device, &heap_props, D3D12_HEAP_FLAG_NONE, &desc,
            D3D12_RESOURCE_STATE_COPY_DEST, NULL, &IID_ID3D12Resource, (void **)&readback),
            "CreateCommittedResource(readback)");

    memset(&heap_desc, 0, sizeof(heap_desc));
    heap_desc.Type = D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV;
    heap_desc.NumDescriptors = 2;
    heap_desc.Flags = D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE;
    SM66_STEP(ID3D12Device_CreateDescriptorHeap(device, &heap_desc, &IID_ID3D12DescriptorHeap, (void **)&heap),
            "CreateDescriptorHeap");
    increment = ID3D12Device_GetDescriptorHandleIncrementSize(device, D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV);
    cpu = ID3D12DescriptorHeap_GetCPUDescriptorHandleForHeapStart(heap);
    gpu = ID3D12DescriptorHeap_GetGPUDescriptorHandleForHeapStart(heap);

    memset(&srv, 0, sizeof(srv));
    srv.Format = DXGI_FORMAT_UNKNOWN;
    srv.ViewDimension = D3D12_SRV_DIMENSION_BUFFER;
    srv.Shader4ComponentMapping = D3D12_DEFAULT_SHADER_4_COMPONENT_MAPPING;
    srv.Buffer.NumElements = N;
    srv.Buffer.StructureByteStride = sizeof(input[0]);
    ID3D12Device_CreateShaderResourceView(device, in, &srv, cpu);
    cpu.ptr += increment;
    memset(&uav, 0, sizeof(uav));
    uav.Format = DXGI_FORMAT_UNKNOWN;
    uav.ViewDimension = D3D12_UAV_DIMENSION_BUFFER;
    uav.Buffer.NumElements = N;
    uav.Buffer.StructureByteStride = sizeof(unsigned int);
    ID3D12Device_CreateUnorderedAccessView(device, out, NULL, &uav, cpu);

    ID3D12GraphicsCommandList_SetDescriptorHeaps(list, 1, &heap);
    ID3D12GraphicsCommandList_SetComputeRootSignature(list, root_signature);
    ID3D12GraphicsCommandList_SetComputeRootDescriptorTable(list, 0, gpu);
    ID3D12GraphicsCommandList_Dispatch(list, N, 1, 1);

    memset(&barrier, 0, sizeof(barrier));
    barrier.Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
    barrier.Transition.pResource = out;
    barrier.Transition.Subresource = D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES;
    barrier.Transition.StateBefore = D3D12_RESOURCE_STATE_UNORDERED_ACCESS;
    barrier.Transition.StateAfter = D3D12_RESOURCE_STATE_COPY_SOURCE;
    ID3D12GraphicsCommandList_ResourceBarrier(list, 1, &barrier);
    ID3D12GraphicsCommandList_CopyResource(list, readback, out);
    SM66_STEP(ID3D12GraphicsCommandList_Close(list), "Close");
    ID3D12CommandQueue_ExecuteCommandLists(queue, 1, (ID3D12CommandList **)&list);

    SM66_STEP(ID3D12Device_CreateFence(device, 0, D3D12_FENCE_FLAG_NONE, &IID_ID3D12Fence, (void **)&fence),
            "CreateFence");
    SM66_STEP(ID3D12CommandQueue_Signal(queue, fence, 1), "Signal");
    if (!rung3_wait(fence, 1)) { r->hr = E_FAIL; r->failed_step = "fence wait"; goto done; }

    SM66_STEP(ID3D12Resource_Map(readback, 0, NULL, &map), "Map(readback)");
    memcpy(r->got, map, sizeof(r->got));
    ID3D12Resource_Unmap(readback, 0, NULL);
    for (i = 0; i < N; i++)
        if (r->got[i] != r->expected[i])
            r->bad++;
    r->hr = S_OK;

done:
#undef SM66_STEP
    if (fence) ID3D12Fence_Release(fence);
    if (heap) ID3D12DescriptorHeap_Release(heap);
    if (readback) ID3D12Resource_Release(readback);
    if (out) ID3D12Resource_Release(out);
    if (in) ID3D12Resource_Release(in);
    if (list) ID3D12GraphicsCommandList_Release(list);
    if (pso) ID3D12PipelineState_Release(pso);
    if (root_signature) ID3D12RootSignature_Release(root_signature);
    if (error) ID3D10Blob_Release(error);
    if (blob) ID3D10Blob_Release(blob);
    if (allocator) ID3D12CommandAllocator_Release(allocator);
    if (queue) ID3D12CommandQueue_Release(queue);
}

#endif
