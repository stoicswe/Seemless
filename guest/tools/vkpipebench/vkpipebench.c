/* vkpipebench: how fast the guest's Vulkan driver builds graphics pipelines,
 * from one thread and from several (WP7.11, shader compile speed).
 *
 *   vkpipebench [pipelines] [threads]...      default: 96 pipelines, 1 4 8
 *
 * Each pipeline gets a specialization constant from a per-run random base,
 * so nothing on the host (KosmicKrisp, Metal's shader cache) has seen it
 * before: every run measures cold compiles. Prints one line per thread
 * count and a JSON line for `seemlessctl bench` style comparisons.
 * vulkan-1.dll is loaded at run time: the one beside the exe wins. */
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include "bench_spirv.h"

#define F(x) static PFN_##x p##x
F(vkGetInstanceProcAddr); F(vkCreateInstance); F(vkEnumeratePhysicalDevices);
F(vkGetPhysicalDeviceProperties);
F(vkCreateDevice); F(vkGetDeviceProcAddr); F(vkCreateShaderModule); F(vkCreateRenderPass);
F(vkCreateDescriptorSetLayout); F(vkCreatePipelineLayout); F(vkCreateGraphicsPipelines);
F(vkDestroyPipeline); F(vkDestroyDevice); F(vkDestroyInstance);
#undef F

static VkDevice dev;
static VkRenderPass rp;
static VkPipelineLayout layout;
static VkShaderModule vs, fs;
static volatile LONG next_index;
static int total;
static unsigned seed_base;
static volatile LONG failures;
static VkPipeline *made;

static double now_s(void)
{
   LARGE_INTEGER f, c;
   QueryPerformanceFrequency(&f);
   QueryPerformanceCounter(&c);
   return (double)c.QuadPart / (double)f.QuadPart;
}

static void build_one(int i)
{
   int seed = (int)(seed_base + (unsigned)i);
   VkSpecializationMapEntry me = { 0, 0, sizeof(int) };
   VkSpecializationInfo si = { 1, &me, sizeof seed, &seed };
   VkPipelineShaderStageCreateInfo st[2] = {
      { VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, 0, 0, VK_SHADER_STAGE_VERTEX_BIT, vs, "main", 0 },
      { VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, 0, 0, VK_SHADER_STAGE_FRAGMENT_BIT, fs, "main", &si },
   };
   VkPipelineVertexInputStateCreateInfo vi = { VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO };
   VkPipelineInputAssemblyStateCreateInfo ia = { VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, 0, 0,
                                                 VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
   VkPipelineViewportStateCreateInfo vp = { VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, 0, 0, 1, 0, 1, 0 };
   VkPipelineRasterizationStateCreateInfo rs = { VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO };
   rs.cullMode = VK_CULL_MODE_NONE;
   rs.lineWidth = 1.0f;
   VkPipelineMultisampleStateCreateInfo ms = { VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO };
   ms.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT;
   VkPipelineColorBlendAttachmentState ba = { 0 };
   ba.colorWriteMask = 0xf;
   VkPipelineColorBlendStateCreateInfo cb = { VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO };
   cb.attachmentCount = 1;
   cb.pAttachments = &ba;
   VkDynamicState dyn[2] = { VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR };
   VkPipelineDynamicStateCreateInfo ds = { VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO, 0, 0, 2, dyn };
   VkGraphicsPipelineCreateInfo ci = { VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO };
   ci.stageCount = 2;
   ci.pStages = st;
   ci.pVertexInputState = &vi;
   ci.pInputAssemblyState = &ia;
   ci.pViewportState = &vp;
   ci.pRasterizationState = &rs;
   ci.pMultisampleState = &ms;
   ci.pColorBlendState = &cb;
   ci.pDynamicState = &ds;
   ci.layout = layout;
   ci.renderPass = rp;
   if (pvkCreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &ci, NULL, &made[i]) != VK_SUCCESS) {
      InterlockedIncrement(&failures);
      made[i] = VK_NULL_HANDLE;
   }
}

static DWORD WINAPI worker(LPVOID unused)
{
   (void)unused;
   for (;;) {
      LONG i = InterlockedIncrement(&next_index) - 1;
      if (i >= total)
         return 0;
      build_one((int)i);
   }
}

static double run(int threads)
{
   next_index = 0;
   failures = 0;
   seed_base = (unsigned)GetTickCount() * 2654435761u ^ (unsigned)GetCurrentProcessId() ^ (unsigned)(threads << 20);
   HANDLE h[64];
   double t0 = now_s();
   for (int k = 0; k < threads; k++)
      h[k] = CreateThread(NULL, 0, worker, NULL, 0, NULL);
   WaitForMultipleObjects((DWORD)threads, h, TRUE, INFINITE);
   double dt = now_s() - t0;
   for (int k = 0; k < threads; k++)
      CloseHandle(h[k]);
   for (int i = 0; i < total; i++)
      if (made[i])
         pvkDestroyPipeline(dev, made[i], NULL);
   return dt;
}

int main(int argc, char **argv)
{
   total = argc > 1 ? atoi(argv[1]) : 96;
   int counts[16] = { 1, 4, 8 }, ncounts = 3;
   if (argc > 2) {
      ncounts = 0;
      for (int a = 2; a < argc && ncounts < 16; a++) {
         int t = atoi(argv[a]);
         if (t >= 1 && t <= 64)
            counts[ncounts++] = t;
      }
   }
   if (total < 1 || total > 100000 || ncounts == 0) {
      puts("usage: vkpipebench [pipelines] [threads]...");
      return 2;
   }
   HMODULE m = LoadLibraryA("vulkan-1.dll");
   if (!m) {
      puts("no vulkan-1.dll");
      return 1;
   }
   char path[MAX_PATH];
   GetModuleFileNameA(m, path, sizeof path);
   pvkGetInstanceProcAddr = (PFN_vkGetInstanceProcAddr)(void (*)(void))GetProcAddress(m, "vkGetInstanceProcAddr");
#define GI(x) p##x = (PFN_##x)pvkGetInstanceProcAddr(inst, #x)
   VkInstance inst = VK_NULL_HANDLE;
   GI(vkCreateInstance);
   VkApplicationInfo ai = { VK_STRUCTURE_TYPE_APPLICATION_INFO, 0, "vkpipebench", 1, 0, 0, VK_API_VERSION_1_1 };
   VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, 0, 0, &ai };
   if (pvkCreateInstance(&ici, NULL, &inst) != VK_SUCCESS) {
      puts("vkCreateInstance failed");
      return 1;
   }
   GI(vkEnumeratePhysicalDevices); GI(vkGetPhysicalDeviceProperties);
   GI(vkCreateDevice); GI(vkGetDeviceProcAddr);
   GI(vkDestroyInstance);
   uint32_t n = 1;
   VkPhysicalDevice pd;
   if (pvkEnumeratePhysicalDevices(inst, &n, &pd) < 0 || n == 0) {
      puts("no Vulkan device");
      return 1;
   }
   VkPhysicalDeviceProperties props;
   pvkGetPhysicalDeviceProperties(pd, &props);
   float prio = 1.0f;
   VkDeviceQueueCreateInfo q = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, 0, 0, 0, 1, &prio };
   VkDeviceCreateInfo dci = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, 0, 0, 1, &q };
   if (pvkCreateDevice(pd, &dci, NULL, &dev) != VK_SUCCESS) {
      puts("vkCreateDevice failed");
      return 1;
   }
#define GD(x) p##x = (PFN_##x)pvkGetDeviceProcAddr(dev, #x)
   GD(vkCreateShaderModule); GD(vkCreateRenderPass); GD(vkCreateDescriptorSetLayout);
   GD(vkCreatePipelineLayout); GD(vkCreateGraphicsPipelines); GD(vkDestroyPipeline); GD(vkDestroyDevice);
   VkShaderModuleCreateInfo smi = { VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, 0, 0, sizeof vert_spv, vert_spv };
   pvkCreateShaderModule(dev, &smi, NULL, &vs);
   smi.codeSize = sizeof frag_spv;
   smi.pCode = frag_spv;
   pvkCreateShaderModule(dev, &smi, NULL, &fs);
   VkAttachmentDescription att = { 0, VK_FORMAT_B8G8R8A8_UNORM, VK_SAMPLE_COUNT_1_BIT, VK_ATTACHMENT_LOAD_OP_CLEAR,
                                   VK_ATTACHMENT_STORE_OP_STORE, VK_ATTACHMENT_LOAD_OP_DONT_CARE,
                                   VK_ATTACHMENT_STORE_OP_DONT_CARE, VK_IMAGE_LAYOUT_UNDEFINED,
                                   VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
   VkAttachmentReference ref = { 0, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
   VkSubpassDescription sub = { 0, VK_PIPELINE_BIND_POINT_GRAPHICS, 0, 0, 1, &ref };
   VkRenderPassCreateInfo rpi = { VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO, 0, 0, 1, &att, 1, &sub };
   pvkCreateRenderPass(dev, &rpi, NULL, &rp);
   VkDescriptorSetLayoutBinding b = { 0, VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 4, VK_SHADER_STAGE_FRAGMENT_BIT, 0 };
   VkDescriptorSetLayoutCreateInfo dli = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, 0, 0, 1, &b };
   VkDescriptorSetLayout dsl;
   pvkCreateDescriptorSetLayout(dev, &dli, NULL, &dsl);
   VkPipelineLayoutCreateInfo pli = { VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, 0, 0, 1, &dsl };
   pvkCreatePipelineLayout(dev, &pli, NULL, &layout);
   made = calloc((size_t)total, sizeof *made);

   printf("vkpipebench: %s, Vulkan %u.%u.%u, loader %s\n", props.deviceName, VK_API_VERSION_MAJOR(props.apiVersion),
          VK_API_VERSION_MINOR(props.apiVersion), VK_API_VERSION_PATCH(props.apiVersion), path);
   printf("%d unique pipelines per run (cold: random specialization constants)\n", total);
   double base = 0;
   char json[1024];
   int jl = snprintf(json, sizeof json, "{\"bench\":\"vkpipebench\",\"pipelines\":%d,\"runs\":[", total);
   for (int c = 0; c < ncounts; c++) {
      double dt = run(counts[c]);
      if (c == 0)
         base = dt;
      printf("threads %2d: %7.2f s, %6.1f ms/pipeline, %5.1f pipelines/s, x%.2f vs %d thread%s%s\n", counts[c], dt,
             dt * 1000.0 / total, total / dt, base / dt, counts[0], counts[0] == 1 ? "" : "s",
             failures ? " (FAILURES)" : "");
      jl += snprintf(json + jl, sizeof json - (size_t)jl, "%s{\"threads\":%d,\"seconds\":%.3f,\"failures\":%ld}",
                     c ? "," : "", counts[c], dt, failures);
      fflush(stdout);
   }
   snprintf(json + jl, sizeof json - (size_t)jl, "]}");
   puts(json);
   pvkDestroyDevice(dev, NULL);
   pvkDestroyInstance(inst, NULL);
   return failures ? 1 : 0;
}
