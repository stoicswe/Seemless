/*
 * VK_LAYER_SEEMLESS_trace: a small Vulkan layer for Windows guests that logs
 * what a program asks of the Vulkan driver (WP7.11 follow-up, Rainbow Six
 * Extraction). It writes one log per process to
 * C:\Users\Public\vktrace\<exe>-<pid>.log, flushed line by line:
 *   - instance creation (application, engine, API version, extensions,
 *     layers) and the result;
 *   - physical-device queries (properties, features, extensions, queue
 *     families, surface formats, present modes, image formats that fail);
 *   - device creation: every feature asked for (core and the pNext chain),
 *     the extensions, the core features asked for that the device lacks, and
 *     the result;
 *   - every Vulkan function name the program looks up (first time only);
 *   - results of calls that fail (allocation, images, pipelines, swapchain,
 *     submit, present, waits), counts of submits and presents;
 *   - process exit, and every first-chance exception (code, module+offset,
 *     return addresses on the stack) except routine ones (C++ throws, thread
 *     names, debug prints).
 * Installed for the current user by vktrace-install.exe (HKCU implicit
 * layer); setting SEEMLESS_VKTRACE_DISABLE=1 turns it off for one process.
 */
#include <windows.h>
#include <stdio.h>
#include <stdarg.h>
#include <string.h>
#define VK_USE_PLATFORM_WIN32_KHR
#include <vulkan/vulkan.h>
#include <vulkan/vk_layer.h>

#define LAYER_NAME "VK_LAYER_SEEMLESS_trace"
#define EXPORT __declspec(dllexport)

/* ------------------------------------------------------------------ log */

static FILE *g_log;
static CRITICAL_SECTION g_lock;
static LONG g_lock_ready;

static void lock_init(void)
{
   if (InterlockedCompareExchange(&g_lock_ready, 1, 0) == 0)
      InitializeCriticalSection(&g_lock);
}

static void log_open(void)
{
   if (g_log)
      return;
   char exe[MAX_PATH] = "unknown", *base;
   GetModuleFileNameA(NULL, exe, sizeof exe);
   base = strrchr(exe, '\\');
   base = base ? base + 1 : exe;
   CreateDirectoryA("C:\\Users\\Public\\vktrace", NULL);
   char path[MAX_PATH + 64];
   snprintf(path, sizeof path, "C:\\Users\\Public\\vktrace\\%s-%lu.log", base,
            (unsigned long)GetCurrentProcessId());
   g_log = fopen(path, "a");
}

static void logf_(const char *fmt, ...)
{
   lock_init();
   EnterCriticalSection(&g_lock);
   log_open();
   if (g_log) {
      SYSTEMTIME t;
      GetLocalTime(&t);
      fprintf(g_log, "%02u:%02u:%02u.%03u [%lu] ", t.wHour, t.wMinute, t.wSecond,
              t.wMilliseconds, (unsigned long)GetCurrentThreadId());
      va_list ap;
      va_start(ap, fmt);
      vfprintf(g_log, fmt, ap);
      va_end(ap);
      fputc('\n', g_log);
      fflush(g_log);
   }
   LeaveCriticalSection(&g_lock);
}
#define LOG(...) logf_(__VA_ARGS__)

static const char *res_str(VkResult r)
{
   switch (r) {
   case VK_SUCCESS: return "VK_SUCCESS";
   case VK_NOT_READY: return "VK_NOT_READY";
   case VK_TIMEOUT: return "VK_TIMEOUT";
   case VK_INCOMPLETE: return "VK_INCOMPLETE";
   case VK_SUBOPTIMAL_KHR: return "VK_SUBOPTIMAL_KHR";
   case VK_ERROR_OUT_OF_HOST_MEMORY: return "VK_ERROR_OUT_OF_HOST_MEMORY";
   case VK_ERROR_OUT_OF_DEVICE_MEMORY: return "VK_ERROR_OUT_OF_DEVICE_MEMORY";
   case VK_ERROR_INITIALIZATION_FAILED: return "VK_ERROR_INITIALIZATION_FAILED";
   case VK_ERROR_DEVICE_LOST: return "VK_ERROR_DEVICE_LOST";
   case VK_ERROR_MEMORY_MAP_FAILED: return "VK_ERROR_MEMORY_MAP_FAILED";
   case VK_ERROR_LAYER_NOT_PRESENT: return "VK_ERROR_LAYER_NOT_PRESENT";
   case VK_ERROR_EXTENSION_NOT_PRESENT: return "VK_ERROR_EXTENSION_NOT_PRESENT";
   case VK_ERROR_FEATURE_NOT_PRESENT: return "VK_ERROR_FEATURE_NOT_PRESENT";
   case VK_ERROR_INCOMPATIBLE_DRIVER: return "VK_ERROR_INCOMPATIBLE_DRIVER";
   case VK_ERROR_TOO_MANY_OBJECTS: return "VK_ERROR_TOO_MANY_OBJECTS";
   case VK_ERROR_FORMAT_NOT_SUPPORTED: return "VK_ERROR_FORMAT_NOT_SUPPORTED";
   case VK_ERROR_FRAGMENTED_POOL: return "VK_ERROR_FRAGMENTED_POOL";
   case VK_ERROR_OUT_OF_POOL_MEMORY: return "VK_ERROR_OUT_OF_POOL_MEMORY";
   case VK_ERROR_SURFACE_LOST_KHR: return "VK_ERROR_SURFACE_LOST_KHR";
   case VK_ERROR_NATIVE_WINDOW_IN_USE_KHR: return "VK_ERROR_NATIVE_WINDOW_IN_USE_KHR";
   case VK_ERROR_OUT_OF_DATE_KHR: return "VK_ERROR_OUT_OF_DATE_KHR";
   case VK_ERROR_FULL_SCREEN_EXCLUSIVE_MODE_LOST_EXT: return "VK_ERROR_FULL_SCREEN_EXCLUSIVE_MODE_LOST_EXT";
   default: {
      static char buf[32];
      snprintf(buf, sizeof buf, "VkResult(%d)", (int)r);
      return buf;
   }
   }
}

static const char *feature_names[] = {
   "robustBufferAccess", "fullDrawIndexUint32", "imageCubeArray", "independentBlend",
   "geometryShader", "tessellationShader", "sampleRateShading", "dualSrcBlend",
   "logicOp", "multiDrawIndirect", "drawIndirectFirstInstance", "depthClamp",
   "depthBiasClamp", "fillModeNonSolid", "depthBounds", "wideLines", "largePoints",
   "alphaToOne", "multiViewport", "samplerAnisotropy", "textureCompressionETC2",
   "textureCompressionASTC_LDR", "textureCompressionBC", "occlusionQueryPrecise",
   "pipelineStatisticsQuery", "vertexPipelineStoresAndAtomics",
   "fragmentStoresAndAtomics", "shaderTessellationAndGeometryPointSize",
   "shaderImageGatherExtended", "shaderStorageImageExtendedFormats",
   "shaderStorageImageMultisample", "shaderStorageImageReadWithoutFormat",
   "shaderStorageImageWriteWithoutFormat", "shaderUniformBufferArrayDynamicIndexing",
   "shaderSampledImageArrayDynamicIndexing", "shaderStorageBufferArrayDynamicIndexing",
   "shaderStorageImageArrayDynamicIndexing", "shaderClipDistance", "shaderCullDistance",
   "shaderFloat64", "shaderInt64", "shaderInt16", "shaderResourceResidency",
   "shaderResourceMinLod", "sparseBinding", "sparseResidencyBuffer",
   "sparseResidencyImage2D", "sparseResidencyImage3D", "sparseResidency2Samples",
   "sparseResidency4Samples", "sparseResidency8Samples", "sparseResidency16Samples",
   "sparseResidencyAliased", "variableMultisampleRate", "inheritedQueries",
};
#define N_FEATURES (sizeof(VkPhysicalDeviceFeatures) / sizeof(VkBool32))

static void log_features(const char *what, const VkPhysicalDeviceFeatures *f)
{
   char line[2048];
   size_t n = 0;
   const VkBool32 *b = (const VkBool32 *)f;
   line[0] = 0;
   for (unsigned i = 0; i < N_FEATURES && n < sizeof line - 64; i++)
      if (b[i])
         n += snprintf(line + n, sizeof line - n, " %s", feature_names[i]);
   LOG("%s:%s", what, line[0] ? line : " (none)");
}

/* Any features struct in a pNext chain: sType + pNext + VkBool32 members.
 * Logs the indexes of the members set to VK_TRUE (map them with the struct
 * in vulkan_core.h). */
static void log_bool_struct(const char *what, const VkBaseInStructure *s, size_t size)
{
   char line[2048];
   size_t n = 0;
   size_t count = (size - sizeof(VkBaseInStructure)) / sizeof(VkBool32);
   const VkBool32 *b = (const VkBool32 *)((const char *)s + sizeof(VkBaseInStructure));
   line[0] = 0;
   for (size_t i = 0; i < count && n < sizeof line - 16; i++)
      if (b[i])
         n += snprintf(line + n, sizeof line - n, " %zu", i);
   LOG("%s sType %d members set:%s", what, (int)s->sType, line[0] ? line : " (none)");
}

static size_t feature_struct_size(VkStructureType t)
{
   switch (t) {
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES: return sizeof(VkPhysicalDeviceVulkan11Features);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES: return sizeof(VkPhysicalDeviceVulkan12Features);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES: return sizeof(VkPhysicalDeviceVulkan13Features);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_4_FEATURES: return sizeof(VkPhysicalDeviceVulkan14Features);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DESCRIPTOR_INDEXING_FEATURES: return sizeof(VkPhysicalDeviceDescriptorIndexingFeatures);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TIMELINE_SEMAPHORE_FEATURES: return sizeof(VkPhysicalDeviceTimelineSemaphoreFeatures);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_BUFFER_DEVICE_ADDRESS_FEATURES: return sizeof(VkPhysicalDeviceBufferDeviceAddressFeatures);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SYNCHRONIZATION_2_FEATURES: return sizeof(VkPhysicalDeviceSynchronization2Features);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DYNAMIC_RENDERING_FEATURES: return sizeof(VkPhysicalDeviceDynamicRenderingFeatures);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_16BIT_STORAGE_FEATURES: return sizeof(VkPhysicalDevice16BitStorageFeatures);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_8BIT_STORAGE_FEATURES: return sizeof(VkPhysicalDevice8BitStorageFeatures);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_FLOAT16_INT8_FEATURES: return sizeof(VkPhysicalDeviceShaderFloat16Int8Features);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SCALAR_BLOCK_LAYOUT_FEATURES: return sizeof(VkPhysicalDeviceScalarBlockLayoutFeatures);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGELESS_FRAMEBUFFER_FEATURES: return sizeof(VkPhysicalDeviceImagelessFramebufferFeatures);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTENDED_DYNAMIC_STATE_FEATURES_EXT: return sizeof(VkPhysicalDeviceExtendedDynamicStateFeaturesEXT);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ROBUSTNESS_2_FEATURES_EXT: return sizeof(VkPhysicalDeviceRobustness2FeaturesEXT);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_CUSTOM_BORDER_COLOR_FEATURES_EXT: return sizeof(VkPhysicalDeviceCustomBorderColorFeaturesEXT);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DEPTH_CLIP_ENABLE_FEATURES_EXT: return sizeof(VkPhysicalDeviceDepthClipEnableFeaturesEXT);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TRANSFORM_FEEDBACK_FEATURES_EXT: return sizeof(VkPhysicalDeviceTransformFeedbackFeaturesEXT);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MULTIVIEW_FEATURES: return sizeof(VkPhysicalDeviceMultiviewFeatures);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SAMPLER_YCBCR_CONVERSION_FEATURES: return sizeof(VkPhysicalDeviceSamplerYcbcrConversionFeatures);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_DRAW_PARAMETERS_FEATURES: return sizeof(VkPhysicalDeviceShaderDrawParametersFeatures);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_MEMORY_MODEL_FEATURES: return sizeof(VkPhysicalDeviceVulkanMemoryModelFeatures);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_HOST_QUERY_RESET_FEATURES: return sizeof(VkPhysicalDeviceHostQueryResetFeatures);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_INLINE_UNIFORM_BLOCK_FEATURES: return sizeof(VkPhysicalDeviceInlineUniformBlockFeatures);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MAINTENANCE_4_FEATURES: return sizeof(VkPhysicalDeviceMaintenance4Features);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SUBGROUP_SIZE_CONTROL_FEATURES: return sizeof(VkPhysicalDeviceSubgroupSizeControlFeatures);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FRAGMENT_SHADING_RATE_FEATURES_KHR: return sizeof(VkPhysicalDeviceFragmentShadingRateFeaturesKHR);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MESH_SHADER_FEATURES_EXT: return sizeof(VkPhysicalDeviceMeshShaderFeaturesEXT);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ACCELERATION_STRUCTURE_FEATURES_KHR: return sizeof(VkPhysicalDeviceAccelerationStructureFeaturesKHR);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_RAY_TRACING_PIPELINE_FEATURES_KHR: return sizeof(VkPhysicalDeviceRayTracingPipelineFeaturesKHR);
   case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_RAY_QUERY_FEATURES_KHR: return sizeof(VkPhysicalDeviceRayQueryFeaturesKHR);
   default: return 0;
   }
}

static void log_chain(const char *what, const void *pNext)
{
   for (const VkBaseInStructure *s = pNext; s; s = s->pNext) {
      if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2) {
         log_features("  features2.features",
                      &((const VkPhysicalDeviceFeatures2 *)s)->features);
         continue;
      }
      size_t size = feature_struct_size(s->sType);
      if (size)
         log_bool_struct("  chain", s, size);
      else
         LOG("  %s chain sType %d", what, (int)s->sType);
   }
}


/* ----------------------------------------------------------- exceptions */

static LONG g_exceptions;

static void module_of(void *addr, char *out, size_t n, uintptr_t *offset)
{
   HMODULE m = NULL;
   out[0] = 0;
   *offset = 0;
   if (GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                             GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                          (LPCSTR)addr, &m) && m) {
      char path[MAX_PATH];
      GetModuleFileNameA(m, path, sizeof path);
      const char *b = strrchr(path, '\\');
      snprintf(out, n, "%s", b ? b + 1 : path);
      *offset = (uintptr_t)addr - (uintptr_t)m;
   } else {
      snprintf(out, n, "?");
   }
}


static void hexdump(const char *what, const void *addr, size_t n)
{
   char line[3 * 64 + 1];
   size_t k = 0;
   if (!addr || IsBadReadPtr(addr, n)) {
      LOG("%s %p: unreadable", what, addr);
      return;
   }
   for (size_t i = 0; i < n && i < 64; i++)
      k += snprintf(line + k, sizeof line - k, "%02x ", ((const unsigned char *)addr)[i]);
   char mod[MAX_PATH];
   uintptr_t off;
   module_of((void *)addr, mod, sizeof mod, &off);
   LOG("%s %p (%s+0x%llx): %s", what, addr, mod, (unsigned long long)off, line);
}

/* The loader's exports as this process sees them (x64 view of the ARM64X
 * vulkan-1.dll), to see whether something patched their entry points. */
static void dump_loader_entries(const char *when)
{
   static const char *names[] = {
      "vkGetInstanceProcAddr", "vkCreateInstance", "vkEnumeratePhysicalDevices",
      "vkEnumeratePhysicalDeviceGroups", "vkCreateDevice", "vkGetDeviceProcAddr",
      "vkQueuePresentKHR", "vkCreateSwapchainKHR", "vkCreateWin32SurfaceKHR",
   };
   HMODULE m = GetModuleHandleA("vulkan-1.dll");
   LOG("loader entry points %s (vulkan-1.dll at %p):", when, (void *)m);
   if (!m)
      return;
   for (size_t i = 0; i < sizeof names / sizeof *names; i++) {
      char what[96];
      snprintf(what, sizeof what, "  %s", names[i]);
      hexdump(what, (const void *)GetProcAddress(m, names[i]), 24);
   }
}

/* First chance: logs every exception except the ones programs raise on
 * purpose all the time (C++ throws, thread names, debugger probes), with
 * the module and offset it happened at. Never handles anything. */
static LONG CALLBACK on_exception(PEXCEPTION_POINTERS e)
{
   DWORD code = e->ExceptionRecord->ExceptionCode;
   /* OutputDebugString without a debugger: log the text (the game's own
    * diagnostics), at most 400 lines. */
   if ((code == DBG_PRINTEXCEPTION_C || code == 0x4001000A) && e->ExceptionRecord->NumberParameters >= 2) {
      static LONG lines;
      if (InterlockedIncrement(&lines) <= 400) {
         ULONG_PTR len = e->ExceptionRecord->ExceptionInformation[0];
         const void *txt = (const void *)e->ExceptionRecord->ExceptionInformation[1];
         if (len > 1000)
            len = 1000;
         if (txt && !IsBadReadPtr(txt, code == 0x4001000A ? len * 2 : len)) {
            if (code == 0x4001000A)
               LOG("debug output: %.*ls", (int)len, (const wchar_t *)txt);
            else
               LOG("debug output: %.*s", (int)len, (const char *)txt);
         }
      }
      return EXCEPTION_CONTINUE_SEARCH;
   }
   if (code == 0xE06D7363 || code == 0x406D1388 || code == DBG_PRINTEXCEPTION_C ||
       code == 0x4001000A /* DBG_PRINTEXCEPTION_WIDE_C */ || code == 0x40010006)
      return EXCEPTION_CONTINUE_SEARCH;
   LONG c = InterlockedIncrement(&g_exceptions);
   if (c > 60)
      return EXCEPTION_CONTINUE_SEARCH;
   char mod[MAX_PATH];
   uintptr_t off;
   module_of(e->ExceptionRecord->ExceptionAddress, mod, sizeof mod, &off);
   char extra[96] = "";
   if ((code == EXCEPTION_ACCESS_VIOLATION || code == EXCEPTION_IN_PAGE_ERROR) &&
       e->ExceptionRecord->NumberParameters >= 2)
      snprintf(extra, sizeof extra, " (%s 0x%llx)",
               e->ExceptionRecord->ExceptionInformation[0] == 0 ? "read" :
               e->ExceptionRecord->ExceptionInformation[0] == 1 ? "write" : "execute",
               (unsigned long long)e->ExceptionRecord->ExceptionInformation[1]);
   LOG("EXCEPTION #%ld code 0x%08lx at %p = %s+0x%llx flags 0x%lx%s", c, code,
       e->ExceptionRecord->ExceptionAddress, mod, (unsigned long long)off,
       e->ExceptionRecord->ExceptionFlags, extra);
#if defined(_M_X64) || defined(__x86_64__)
   {
      CONTEXT *x = e->ContextRecord;
      LOG("    rip %llx rsp %llx rbp %llx rax %llx rcx %llx rdx %llx r8 %llx r9 %llx r11 %llx",
          (unsigned long long)x->Rip, (unsigned long long)x->Rsp, (unsigned long long)x->Rbp,
          (unsigned long long)x->Rax, (unsigned long long)x->Rcx, (unsigned long long)x->Rdx,
          (unsigned long long)x->R8, (unsigned long long)x->R9, (unsigned long long)x->R11);
      hexdump("    code at exception", e->ExceptionRecord->ExceptionAddress, 32);
      if (c <= 3)
         dump_loader_entries("at this exception");
   }
   /* Return addresses near the top of the stack, as module+offset. */
   uintptr_t *sp = (uintptr_t *)e->ContextRecord->Rsp;
   if (!IsBadReadPtr(sp, 16 * sizeof *sp))
      for (int i = 0; i < 16; i += 4)
         LOG("    sp[%2d..] %016llx %016llx %016llx %016llx", i, (unsigned long long)sp[i],
             (unsigned long long)sp[i + 1], (unsigned long long)sp[i + 2], (unsigned long long)sp[i + 3]);
   LOG("    rbx %llx rsi %llx rdi %llx r10 %llx r12 %llx r13 %llx r14 %llx r15 %llx",
       (unsigned long long)e->ContextRecord->Rbx, (unsigned long long)e->ContextRecord->Rsi,
       (unsigned long long)e->ContextRecord->Rdi, (unsigned long long)e->ContextRecord->R10,
       (unsigned long long)e->ContextRecord->R12, (unsigned long long)e->ContextRecord->R13,
       (unsigned long long)e->ContextRecord->R14, (unsigned long long)e->ContextRecord->R15);
   int shown = 0;
   for (int i = 0; i < 256 && shown < 12; i++) {
      MEMORY_BASIC_INFORMATION mbi;
      uintptr_t v;
      if (IsBadReadPtr(sp + i, sizeof v))
         break;
      v = sp[i];
      if (v < 0x10000 || !VirtualQuery((void *)v, &mbi, sizeof mbi) ||
          !(mbi.Protect & (PAGE_EXECUTE | PAGE_EXECUTE_READ | PAGE_EXECUTE_READWRITE)))
         continue;
      module_of((void *)v, mod, sizeof mod, &off);
      LOG("    stack[%d] %s+0x%llx", i, mod, (unsigned long long)off);
      shown++;
   }
#endif
   return EXCEPTION_CONTINUE_SEARCH;
}

/* ------------------------------------------------------------ dispatch */

#define DISPATCH_KEY(h) (*(void **)(h))

typedef struct {
   void *key;
   VkInstance instance;
   PFN_vkGetInstanceProcAddr gipa;
   PFN_vkDestroyInstance DestroyInstance;
   PFN_vkEnumeratePhysicalDevices EnumeratePhysicalDevices;
   PFN_vkGetPhysicalDeviceProperties GetPhysicalDeviceProperties;
   PFN_vkGetPhysicalDeviceProperties2 GetPhysicalDeviceProperties2;
   PFN_vkGetPhysicalDeviceFeatures GetPhysicalDeviceFeatures;
   PFN_vkGetPhysicalDeviceFeatures2 GetPhysicalDeviceFeatures2;
   PFN_vkEnumerateDeviceExtensionProperties EnumerateDeviceExtensionProperties;
   PFN_vkGetPhysicalDeviceQueueFamilyProperties GetPhysicalDeviceQueueFamilyProperties;
   PFN_vkGetPhysicalDeviceImageFormatProperties GetPhysicalDeviceImageFormatProperties;
   PFN_vkGetPhysicalDeviceImageFormatProperties2 GetPhysicalDeviceImageFormatProperties2;
   PFN_vkGetPhysicalDeviceSurfaceFormatsKHR GetPhysicalDeviceSurfaceFormatsKHR;
   PFN_vkGetPhysicalDeviceSurfacePresentModesKHR GetPhysicalDeviceSurfacePresentModesKHR;
   PFN_vkGetPhysicalDeviceSurfaceCapabilitiesKHR GetPhysicalDeviceSurfaceCapabilitiesKHR;
   PFN_vkGetPhysicalDeviceSurfaceSupportKHR GetPhysicalDeviceSurfaceSupportKHR;
   PFN_vkCreateWin32SurfaceKHR CreateWin32SurfaceKHR;
   PFN_vkGetPhysicalDeviceMemoryProperties GetPhysicalDeviceMemoryProperties;
} inst_t;

typedef struct {
   void *key;
   VkDevice device;
   PFN_vkGetDeviceProcAddr gdpa;
   PFN_vkDestroyDevice DestroyDevice;
   PFN_vkAllocateMemory AllocateMemory;
   PFN_vkCreateImage CreateImage;
   PFN_vkCreateBuffer CreateBuffer;
   PFN_vkCreateShaderModule CreateShaderModule;
   PFN_vkCreateGraphicsPipelines CreateGraphicsPipelines;
   PFN_vkCreateComputePipelines CreateComputePipelines;
   PFN_vkCreateSwapchainKHR CreateSwapchainKHR;
   PFN_vkAcquireNextImageKHR AcquireNextImageKHR;
   PFN_vkQueueSubmit QueueSubmit;
   PFN_vkQueueSubmit2 QueueSubmit2;
   PFN_vkQueuePresentKHR QueuePresentKHR;
   PFN_vkDeviceWaitIdle DeviceWaitIdle;
   PFN_vkWaitForFences WaitForFences;
   PFN_vkWaitSemaphores WaitSemaphores;
   PFN_vkCreateDescriptorPool CreateDescriptorPool;
   PFN_vkAllocateDescriptorSets AllocateDescriptorSets;
   PFN_vkCreateQueryPool CreateQueryPool;
   PFN_vkCreatePipelineCache CreatePipelineCache;
   LONG submits, presents, failures;
} dev_t_;

#define MAX_OBJ 16
static inst_t g_inst[MAX_OBJ];
static dev_t_ g_dev[MAX_OBJ];

static inst_t *inst_for(const void *handle)
{
   void *key = DISPATCH_KEY(handle);
   for (int i = 0; i < MAX_OBJ; i++)
      if (g_inst[i].key == key)
         return &g_inst[i];
   return NULL;
}

static dev_t_ *dev_for(const void *handle)
{
   void *key = DISPATCH_KEY(handle);
   for (int i = 0; i < MAX_OBJ; i++)
      if (g_dev[i].key == key)
         return &g_dev[i];
   return NULL;
}

/* First-time lookups of each function name. */
#define MAX_NAMES 2048
static const char *g_names[MAX_NAMES];
static int g_name_count;

/* Returns 1 the first time a name is seen. */
static int note_name(const char *kind, const char *name)
{
   if (!name)
      return 0;
   lock_init();
   EnterCriticalSection(&g_lock);
   for (int i = 0; i < g_name_count; i++)
      if (strcmp(g_names[i], name) == 0) {
         LeaveCriticalSection(&g_lock);
         return 0;
      }
   if (g_name_count < MAX_NAMES)
      g_names[g_name_count++] = _strdup(name);
   LeaveCriticalSection(&g_lock);
   LOG("lookup %s %s", kind, name);
   return 1;
}

/* ------------------------------------------------------- instance level */

static VKAPI_ATTR VkResult VKAPI_CALL
t_CreateInstance(const VkInstanceCreateInfo *ci, const VkAllocationCallbacks *a, VkInstance *out)
{
   VkLayerInstanceCreateInfo *link = (VkLayerInstanceCreateInfo *)ci->pNext;
   while (link && !(link->sType == VK_STRUCTURE_TYPE_LOADER_INSTANCE_CREATE_INFO &&
                    link->function == VK_LAYER_LINK_INFO))
      link = (VkLayerInstanceCreateInfo *)link->pNext;
   if (!link)
      return VK_ERROR_INITIALIZATION_FAILED;
   PFN_vkGetInstanceProcAddr next = link->u.pLayerInfo->pfnNextGetInstanceProcAddr;
   link->u.pLayerInfo = link->u.pLayerInfo->pNext;

   const VkApplicationInfo *ai = ci->pApplicationInfo;
   LOG("vkCreateInstance app \"%s\" v%u engine \"%s\" v%u api %u.%u.%u",
       ai && ai->pApplicationName ? ai->pApplicationName : "",
       ai ? ai->applicationVersion : 0,
       ai && ai->pEngineName ? ai->pEngineName : "", ai ? ai->engineVersion : 0,
       ai ? VK_API_VERSION_MAJOR(ai->apiVersion) : 1,
       ai ? VK_API_VERSION_MINOR(ai->apiVersion) : 0,
       ai ? VK_API_VERSION_PATCH(ai->apiVersion) : 0);
   for (uint32_t i = 0; i < ci->enabledExtensionCount; i++)
      LOG("  instance extension %s", ci->ppEnabledExtensionNames[i]);
   for (uint32_t i = 0; i < ci->enabledLayerCount; i++)
      LOG("  instance layer %s", ci->ppEnabledLayerNames[i]);
   log_chain("instance", ci->pNext);

   PFN_vkCreateInstance create = (PFN_vkCreateInstance)next(NULL, "vkCreateInstance");
   VkResult r = create(ci, a, out);
   LOG("vkCreateInstance -> %s", res_str(r));
   dump_loader_entries("after vkCreateInstance");
   if (r != VK_SUCCESS)
      return r;

   inst_t *t = NULL;
   for (int i = 0; i < MAX_OBJ; i++)
      if (!g_inst[i].key) {
         t = &g_inst[i];
         break;
      }
   if (!t) {
      LOG("too many instances; not tracing this one");
      return r;
   }
   memset(t, 0, sizeof *t);
   t->instance = *out;
   t->gipa = next;
#define GI(n) t->n = (PFN_vk##n)next(*out, "vk" #n)
   GI(DestroyInstance);
   GI(EnumeratePhysicalDevices);
   GI(GetPhysicalDeviceProperties);
   GI(GetPhysicalDeviceProperties2);
   GI(GetPhysicalDeviceFeatures);
   GI(GetPhysicalDeviceFeatures2);
   GI(EnumerateDeviceExtensionProperties);
   GI(GetPhysicalDeviceQueueFamilyProperties);
   GI(GetPhysicalDeviceImageFormatProperties);
   GI(GetPhysicalDeviceImageFormatProperties2);
   GI(GetPhysicalDeviceSurfaceFormatsKHR);
   GI(GetPhysicalDeviceSurfacePresentModesKHR);
   GI(GetPhysicalDeviceSurfaceCapabilitiesKHR);
   GI(GetPhysicalDeviceSurfaceSupportKHR);
   GI(CreateWin32SurfaceKHR);
   GI(GetPhysicalDeviceMemoryProperties);
#undef GI
   t->key = DISPATCH_KEY(*out);
   return r;
}

static VKAPI_ATTR void VKAPI_CALL t_DestroyInstance(VkInstance in, const VkAllocationCallbacks *a)
{
   if (!in)
      return;
   inst_t *t = inst_for(in);
   LOG("vkDestroyInstance");
   if (t) {
      PFN_vkDestroyInstance d = t->DestroyInstance;
      t->key = NULL;
      d(in, a);
   }
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_EnumeratePhysicalDevices(VkInstance in, uint32_t *n, VkPhysicalDevice *pd)
{
   inst_t *t = inst_for(in);
   LOG("vkEnumeratePhysicalDevices (calling)");
   VkResult r = t->EnumeratePhysicalDevices(in, n, pd);
   LOG("vkEnumeratePhysicalDevices -> %s, %u%s", res_str(r), n ? *n : 0, pd ? "" : " (count)");
   return r;
}

static void log_props(const VkPhysicalDeviceProperties *p)
{
   LOG("  device \"%s\" vendor 0x%04x device 0x%04x type %d api %u.%u.%u driver 0x%x",
       p->deviceName, p->vendorID, p->deviceID, (int)p->deviceType,
       VK_API_VERSION_MAJOR(p->apiVersion), VK_API_VERSION_MINOR(p->apiVersion),
       VK_API_VERSION_PATCH(p->apiVersion), p->driverVersion);
}

/* Diagnostic only: C:\Users\Public\vktrace\spoof.txt holding
 * "<vendor hex> <device hex> <type> <driver id>" makes the layer report that
 * GPU to the program, to test whether a game rejects the Venus GPU by its
 * identity. Never shipped; the file is removed after the test. */
static struct { int on; unsigned vendor, device, type, driver; } spoof = { -1 };

static void spoof_load(void)
{
   if (spoof.on >= 0)
      return;
   spoof.on = 0;
   FILE *f = fopen("C:\\Users\\Public\\vktrace\\spoof.txt", "r");
   if (!f)
      return;
   if (fscanf(f, "%x %x %u %u", &spoof.vendor, &spoof.device, &spoof.type, &spoof.driver) == 4)
      spoof.on = 1;
   fclose(f);
   if (spoof.on)
      LOG("SPOOF on: vendor 0x%04x device 0x%04x type %u driver id %u", spoof.vendor, spoof.device, spoof.type, spoof.driver);
}

static void spoof_props(VkPhysicalDeviceProperties *p)
{
   spoof_load();
   if (spoof.on != 1)
      return;
   p->vendorID = spoof.vendor;
   p->deviceID = spoof.device;
   p->deviceType = (VkPhysicalDeviceType)spoof.type;
}

static VKAPI_ATTR void VKAPI_CALL
t_GetPhysicalDeviceProperties(VkPhysicalDevice pd, VkPhysicalDeviceProperties *p)
{
   inst_t *t = inst_for(pd);
   LOG("vkGetPhysicalDeviceProperties (calling)");
   t->GetPhysicalDeviceProperties(pd, p);
   LOG("vkGetPhysicalDeviceProperties");
   log_props(p);
   spoof_props(p);
}

static VKAPI_ATTR void VKAPI_CALL
t_GetPhysicalDeviceProperties2(VkPhysicalDevice pd, VkPhysicalDeviceProperties2 *p)
{
   inst_t *t = inst_for(pd);
   t->GetPhysicalDeviceProperties2(pd, p);
   LOG("vkGetPhysicalDeviceProperties2");
   log_props(&p->properties);
   spoof_props(&p->properties);
   for (const VkBaseInStructure *s = p->pNext; s; s = s->pNext) {
      if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES) {
         const VkPhysicalDeviceDriverProperties *d = (const void *)s;
         LOG("  driver id %d \"%s\" \"%s\"", (int)d->driverID, d->driverName, d->driverInfo);
         spoof_load();
         if (spoof.on == 1)
            ((VkPhysicalDeviceDriverProperties *)s)->driverID = (VkDriverId)spoof.driver;
      } else {
         LOG("  properties chain sType %d", (int)s->sType);
      }
   }
}

static VKAPI_ATTR void VKAPI_CALL
t_GetPhysicalDeviceFeatures(VkPhysicalDevice pd, VkPhysicalDeviceFeatures *f)
{
   inst_t *t = inst_for(pd);
   t->GetPhysicalDeviceFeatures(pd, f);
   LOG("vkGetPhysicalDeviceFeatures");
}

static VKAPI_ATTR void VKAPI_CALL
t_GetPhysicalDeviceFeatures2(VkPhysicalDevice pd, VkPhysicalDeviceFeatures2 *f)
{
   inst_t *t = inst_for(pd);
   t->GetPhysicalDeviceFeatures2(pd, f);
   LOG("vkGetPhysicalDeviceFeatures2");
   for (const VkBaseInStructure *s = f->pNext; s; s = s->pNext)
      LOG("  queried features chain sType %d", (int)s->sType);
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_EnumerateDeviceExtensionProperties(VkPhysicalDevice pd, const char *layer, uint32_t *n,
                                     VkExtensionProperties *p)
{
   if (layer && strcmp(layer, LAYER_NAME) == 0) {
      *n = 0;
      return VK_SUCCESS;
   }
   inst_t *t = inst_for(pd);
   VkResult r = t->EnumerateDeviceExtensionProperties(pd, layer, n, p);
   LOG("vkEnumerateDeviceExtensionProperties(%s) -> %s, %u%s", layer ? layer : "driver",
       res_str(r), *n, p ? "" : " (count)");
   return r;
}

static VKAPI_ATTR void VKAPI_CALL
t_GetPhysicalDeviceQueueFamilyProperties(VkPhysicalDevice pd, uint32_t *n,
                                         VkQueueFamilyProperties *p)
{
   inst_t *t = inst_for(pd);
   t->GetPhysicalDeviceQueueFamilyProperties(pd, n, p);
   if (p)
      for (uint32_t i = 0; i < *n; i++)
         LOG("vkGetPhysicalDeviceQueueFamilyProperties family %u flags 0x%x count %u", i,
             p[i].queueFlags, p[i].queueCount);
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_GetPhysicalDeviceImageFormatProperties(VkPhysicalDevice pd, VkFormat fmt, VkImageType type,
                                         VkImageTiling tiling, VkImageUsageFlags usage,
                                         VkImageCreateFlags flags, VkImageFormatProperties *p)
{
   inst_t *t = inst_for(pd);
   VkResult r = t->GetPhysicalDeviceImageFormatProperties(pd, fmt, type, tiling, usage, flags, p);
   if (r != VK_SUCCESS)
      LOG("vkGetPhysicalDeviceImageFormatProperties format %d type %d tiling %d usage 0x%x flags 0x%x -> %s",
          (int)fmt, (int)type, (int)tiling, usage, flags, res_str(r));
   return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_GetPhysicalDeviceImageFormatProperties2(VkPhysicalDevice pd,
                                          const VkPhysicalDeviceImageFormatInfo2 *i,
                                          VkImageFormatProperties2 *p)
{
   inst_t *t = inst_for(pd);
   VkResult r = t->GetPhysicalDeviceImageFormatProperties2(pd, i, p);
   if (r != VK_SUCCESS)
      LOG("vkGetPhysicalDeviceImageFormatProperties2 format %d type %d tiling %d usage 0x%x flags 0x%x -> %s",
          (int)i->format, (int)i->type, (int)i->tiling, i->usage, i->flags, res_str(r));
   return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_GetPhysicalDeviceSurfaceFormatsKHR(VkPhysicalDevice pd, VkSurfaceKHR s, uint32_t *n,
                                     VkSurfaceFormatKHR *f)
{
   inst_t *t = inst_for(pd);
   VkResult r = t->GetPhysicalDeviceSurfaceFormatsKHR(pd, s, n, f);
   LOG("vkGetPhysicalDeviceSurfaceFormatsKHR -> %s, %u", res_str(r), *n);
   if (f && r >= 0)
      for (uint32_t i = 0; i < *n; i++)
         LOG("  surface format %d colorspace %d", (int)f[i].format, (int)f[i].colorSpace);
   return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_GetPhysicalDeviceSurfacePresentModesKHR(VkPhysicalDevice pd, VkSurfaceKHR s, uint32_t *n,
                                          VkPresentModeKHR *m)
{
   inst_t *t = inst_for(pd);
   VkResult r = t->GetPhysicalDeviceSurfacePresentModesKHR(pd, s, n, m);
   LOG("vkGetPhysicalDeviceSurfacePresentModesKHR -> %s, %u", res_str(r), *n);
   if (m && r >= 0)
      for (uint32_t i = 0; i < *n; i++)
         LOG("  present mode %d", (int)m[i]);
   return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_GetPhysicalDeviceSurfaceCapabilitiesKHR(VkPhysicalDevice pd, VkSurfaceKHR s,
                                          VkSurfaceCapabilitiesKHR *c)
{
   inst_t *t = inst_for(pd);
   VkResult r = t->GetPhysicalDeviceSurfaceCapabilitiesKHR(pd, s, c);
   LOG("vkGetPhysicalDeviceSurfaceCapabilitiesKHR -> %s, images %u..%u, extent %ux%u",
       res_str(r), c->minImageCount, c->maxImageCount, c->currentExtent.width,
       c->currentExtent.height);
   return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_GetPhysicalDeviceSurfaceSupportKHR(VkPhysicalDevice pd, uint32_t q, VkSurfaceKHR s,
                                     VkBool32 *ok)
{
   inst_t *t = inst_for(pd);
   VkResult r = t->GetPhysicalDeviceSurfaceSupportKHR(pd, q, s, ok);
   LOG("vkGetPhysicalDeviceSurfaceSupportKHR family %u -> %s, %u", q, res_str(r), *ok);
   return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_CreateWin32SurfaceKHR(VkInstance in, const VkWin32SurfaceCreateInfoKHR *ci,
                        const VkAllocationCallbacks *a, VkSurfaceKHR *s)
{
   inst_t *t = inst_for(in);
   VkResult r = t->CreateWin32SurfaceKHR(in, ci, a, s);
   LOG("vkCreateWin32SurfaceKHR hwnd %p -> %s", (void *)ci->hwnd, res_str(r));
   return r;
}

static VKAPI_ATTR void VKAPI_CALL
t_GetPhysicalDeviceMemoryProperties(VkPhysicalDevice pd, VkPhysicalDeviceMemoryProperties *p)
{
   inst_t *t = inst_for(pd);
   t->GetPhysicalDeviceMemoryProperties(pd, p);
   LOG("vkGetPhysicalDeviceMemoryProperties: %u heaps, %u types", p->memoryHeapCount,
       p->memoryTypeCount);
}

/* --------------------------------------------------------- device level */

static VKAPI_ATTR VkResult VKAPI_CALL
t_CreateDevice(VkPhysicalDevice pd, const VkDeviceCreateInfo *ci, const VkAllocationCallbacks *a,
               VkDevice *out)
{
   VkLayerDeviceCreateInfo *link = (VkLayerDeviceCreateInfo *)ci->pNext;
   while (link && !(link->sType == VK_STRUCTURE_TYPE_LOADER_DEVICE_CREATE_INFO &&
                    link->function == VK_LAYER_LINK_INFO))
      link = (VkLayerDeviceCreateInfo *)link->pNext;
   if (!link)
      return VK_ERROR_INITIALIZATION_FAILED;
   PFN_vkGetInstanceProcAddr next_gipa = link->u.pLayerInfo->pfnNextGetInstanceProcAddr;
   PFN_vkGetDeviceProcAddr next_gdpa = link->u.pLayerInfo->pfnNextGetDeviceProcAddr;
   link->u.pLayerInfo = link->u.pLayerInfo->pNext;

   inst_t *t = inst_for(pd);
   LOG("vkCreateDevice: %u queue create infos", ci->queueCreateInfoCount);
   for (uint32_t i = 0; i < ci->queueCreateInfoCount; i++)
      LOG("  queue family %u count %u", ci->pQueueCreateInfos[i].queueFamilyIndex,
          ci->pQueueCreateInfos[i].queueCount);
   for (uint32_t i = 0; i < ci->enabledExtensionCount; i++)
      LOG("  device extension %s", ci->ppEnabledExtensionNames[i]);

   /* Features asked for, and the core ones the device lacks. */
   const VkPhysicalDeviceFeatures *asked = ci->pEnabledFeatures;
   for (const VkBaseInStructure *s = ci->pNext; s && !asked; s = s->pNext)
      if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2)
         asked = &((const VkPhysicalDeviceFeatures2 *)s)->features;
   if (ci->pEnabledFeatures)
      log_features("  pEnabledFeatures", ci->pEnabledFeatures);
   log_chain("device", ci->pNext);
   if (asked && t) {
      VkPhysicalDeviceFeatures have;
      t->GetPhysicalDeviceFeatures(pd, &have);
      const VkBool32 *ab = (const VkBool32 *)asked, *hb = (const VkBool32 *)&have;
      for (unsigned i = 0; i < N_FEATURES; i++)
         if (ab[i] && !hb[i])
            LOG("  ASKED BUT NOT SUPPORTED: %s", feature_names[i]);
   }

   PFN_vkCreateDevice create = (PFN_vkCreateDevice)next_gipa(t ? t->instance : NULL, "vkCreateDevice");
   LOG("vkCreateDevice (calling)");
   VkResult r = create(pd, ci, a, out);
   LOG("vkCreateDevice -> %s", res_str(r));
   if (r != VK_SUCCESS)
      return r;

   dev_t_ *d = NULL;
   for (int i = 0; i < MAX_OBJ; i++)
      if (!g_dev[i].key) {
         d = &g_dev[i];
         break;
      }
   if (!d) {
      LOG("too many devices; not tracing this one");
      return r;
   }
   memset(d, 0, sizeof *d);
   d->device = *out;
   d->gdpa = next_gdpa;
#define GD(n) d->n = (PFN_vk##n)next_gdpa(*out, "vk" #n)
   GD(DestroyDevice);
   GD(AllocateMemory);
   GD(CreateImage);
   GD(CreateBuffer);
   GD(CreateShaderModule);
   GD(CreateGraphicsPipelines);
   GD(CreateComputePipelines);
   GD(CreateSwapchainKHR);
   GD(AcquireNextImageKHR);
   GD(QueueSubmit);
   GD(QueueSubmit2);
   GD(QueuePresentKHR);
   GD(DeviceWaitIdle);
   GD(WaitForFences);
   GD(WaitSemaphores);
   GD(CreateDescriptorPool);
   GD(AllocateDescriptorSets);
   GD(CreateQueryPool);
   GD(CreatePipelineCache);
#undef GD
   d->key = DISPATCH_KEY(*out);
   return r;
}

static VKAPI_ATTR void VKAPI_CALL t_DestroyDevice(VkDevice dv, const VkAllocationCallbacks *a)
{
   if (!dv)
      return;
   dev_t_ *d = dev_for(dv);
   if (!d)
      return;
   LOG("vkDestroyDevice (submits %ld, presents %ld, failures %ld)", d->submits, d->presents,
       d->failures);
   PFN_vkDestroyDevice f = d->DestroyDevice;
   d->key = NULL;
   f(dv, a);
}

#define FAIL(d, ...)                                                                   \
   do {                                                                                \
      if (InterlockedIncrement(&(d)->failures) <= 200)                                 \
         LOG(__VA_ARGS__);                                                             \
   } while (0)

static VKAPI_ATTR VkResult VKAPI_CALL
t_AllocateMemory(VkDevice dv, const VkMemoryAllocateInfo *i, const VkAllocationCallbacks *a,
                 VkDeviceMemory *m)
{
   dev_t_ *d = dev_for(dv);
   VkResult r = d->AllocateMemory(dv, i, a, m);
   if (r != VK_SUCCESS)
      FAIL(d, "vkAllocateMemory %llu bytes type %u -> %s", (unsigned long long)i->allocationSize,
           i->memoryTypeIndex, res_str(r));
   return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_CreateImage(VkDevice dv, const VkImageCreateInfo *i, const VkAllocationCallbacks *a, VkImage *o)
{
   dev_t_ *d = dev_for(dv);
   VkResult r = d->CreateImage(dv, i, a, o);
   if (r != VK_SUCCESS)
      FAIL(d, "vkCreateImage format %d %ux%ux%u mips %u layers %u samples %d tiling %d usage 0x%x flags 0x%x -> %s",
           (int)i->format, i->extent.width, i->extent.height, i->extent.depth, i->mipLevels,
           i->arrayLayers, (int)i->samples, (int)i->tiling, i->usage, i->flags, res_str(r));
   return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_CreateBuffer(VkDevice dv, const VkBufferCreateInfo *i, const VkAllocationCallbacks *a, VkBuffer *o)
{
   dev_t_ *d = dev_for(dv);
   VkResult r = d->CreateBuffer(dv, i, a, o);
   if (r != VK_SUCCESS)
      FAIL(d, "vkCreateBuffer %llu bytes usage 0x%x flags 0x%x -> %s", (unsigned long long)i->size,
           i->usage, i->flags, res_str(r));
   return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_CreateShaderModule(VkDevice dv, const VkShaderModuleCreateInfo *i, const VkAllocationCallbacks *a,
                     VkShaderModule *o)
{
   dev_t_ *d = dev_for(dv);
   VkResult r = d->CreateShaderModule(dv, i, a, o);
   if (r != VK_SUCCESS)
      FAIL(d, "vkCreateShaderModule %zu bytes -> %s", (size_t)i->codeSize, res_str(r));
   return r;
}


/* Pipeline creation timing, per calling thread: how many threads a program
 * compiles from, how many calls overlap, and how long each takes. A summary
 * goes to the log every 200 calls and when the process exits. */
#define PSTAT_THREADS 64
static struct pstat { DWORD tid; LONG calls, pipelines; LONGLONG total_us, max_us; } g_pstat[PSTAT_THREADS];
static SRWLOCK g_pstat_lock = SRWLOCK_INIT;
static LONG g_pipe_inflight, g_pipe_inflight_max, g_pipe_calls;
static LONGLONG g_pipe_first_us, g_pipe_last_us;

static LONGLONG now_us(void)
{
   static LARGE_INTEGER f;
   LARGE_INTEGER c;
   if (!f.QuadPart)
      QueryPerformanceFrequency(&f);
   QueryPerformanceCounter(&c);
   return c.QuadPart * 1000000 / f.QuadPart;
}

static void pstat_summary(const char *why)
{
   AcquireSRWLockShared(&g_pstat_lock);
   LOG("pipeline stats (%s): %ld calls, at most %ld at once, %.1f s from first to last",
       why, g_pipe_calls, g_pipe_inflight_max, (g_pipe_last_us - g_pipe_first_us) / 1e6);
   for (int k = 0; k < PSTAT_THREADS && g_pstat[k].tid; k++)
      LOG("  thread %lu: %ld calls, %ld pipelines, total %.1f s, mean %.1f ms, max %.1f ms",
          g_pstat[k].tid, g_pstat[k].calls, g_pstat[k].pipelines, g_pstat[k].total_us / 1e6,
          g_pstat[k].calls ? g_pstat[k].total_us / 1e3 / g_pstat[k].calls : 0.0, g_pstat[k].max_us / 1e3);
   ReleaseSRWLockShared(&g_pstat_lock);
}

static LONGLONG pstat_begin(void)
{
   LONG in = InterlockedIncrement(&g_pipe_inflight);
   LONG m;
   while (in > (m = g_pipe_inflight_max) && InterlockedCompareExchange(&g_pipe_inflight_max, in, m) != m)
      ;
   LONGLONG t = now_us();
   InterlockedCompareExchange64(&g_pipe_first_us, t, 0);
   return t;
}

static void pstat_end(LONGLONG t0, uint32_t n)
{
   LONGLONG t1 = now_us(), dt = t1 - t0;
   InterlockedDecrement(&g_pipe_inflight);
   DWORD tid = GetCurrentThreadId();
   AcquireSRWLockExclusive(&g_pstat_lock);
   g_pipe_last_us = t1;
   for (int k = 0; k < PSTAT_THREADS; k++) {
      if (g_pstat[k].tid == 0)
         g_pstat[k].tid = tid;
      if (g_pstat[k].tid == tid) {
         g_pstat[k].calls++;
         g_pstat[k].pipelines += n;
         g_pstat[k].total_us += dt;
         if (dt > g_pstat[k].max_us)
            g_pstat[k].max_us = dt;
         break;
      }
   }
   ReleaseSRWLockExclusive(&g_pstat_lock);
   LONG c = InterlockedIncrement(&g_pipe_calls);
   if (c % 200 == 0)
      pstat_summary("every 200");
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_CreateGraphicsPipelines(VkDevice dv, VkPipelineCache c, uint32_t n,
                          const VkGraphicsPipelineCreateInfo *i, const VkAllocationCallbacks *a,
                          VkPipeline *o)
{
   dev_t_ *d = dev_for(dv);
   LONGLONG t0 = pstat_begin();
   VkResult r = d->CreateGraphicsPipelines(dv, c, n, i, a, o);
   pstat_end(t0, n);
   if (r != VK_SUCCESS)
      FAIL(d, "vkCreateGraphicsPipelines %u (stages %u) -> %s", n, n ? i[0].stageCount : 0,
           res_str(r));
   return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_CreateComputePipelines(VkDevice dv, VkPipelineCache c, uint32_t n,
                         const VkComputePipelineCreateInfo *i, const VkAllocationCallbacks *a,
                         VkPipeline *o)
{
   dev_t_ *d = dev_for(dv);
   LONGLONG t0 = pstat_begin();
   VkResult r = d->CreateComputePipelines(dv, c, n, i, a, o);
   pstat_end(t0, n);
   if (r != VK_SUCCESS)
      FAIL(d, "vkCreateComputePipelines %u -> %s", n, res_str(r));
   return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_CreateSwapchainKHR(VkDevice dv, const VkSwapchainCreateInfoKHR *i,
                     const VkAllocationCallbacks *a, VkSwapchainKHR *o)
{
   dev_t_ *d = dev_for(dv);
   VkResult r = d->CreateSwapchainKHR(dv, i, a, o);
   LOG("vkCreateSwapchainKHR %ux%u format %d colorspace %d images %u mode %d usage 0x%x flags 0x%x -> %s",
       i->imageExtent.width, i->imageExtent.height, (int)i->imageFormat, (int)i->imageColorSpace,
       i->minImageCount, (int)i->presentMode, i->imageUsage, i->flags, res_str(r));
   log_chain("swapchain", i->pNext);
   return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_AcquireNextImageKHR(VkDevice dv, VkSwapchainKHR s, uint64_t to, VkSemaphore sem, VkFence f,
                      uint32_t *idx)
{
   dev_t_ *d = dev_for(dv);
   VkResult r = d->AcquireNextImageKHR(dv, s, to, sem, f, idx);
   if (r != VK_SUCCESS)
      FAIL(d, "vkAcquireNextImageKHR -> %s", res_str(r));
   return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_QueueSubmit(VkQueue q, uint32_t n, const VkSubmitInfo *s, VkFence f)
{
   dev_t_ *d = dev_for(q);
   VkResult r = d->QueueSubmit(q, n, s, f);
   LONG c = InterlockedIncrement(&d->submits);
   if (c == 1 || r != VK_SUCCESS)
      LOG("vkQueueSubmit #%ld -> %s", c, res_str(r));
   return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_QueueSubmit2(VkQueue q, uint32_t n, const VkSubmitInfo2 *s, VkFence f)
{
   dev_t_ *d = dev_for(q);
   VkResult r = d->QueueSubmit2(q, n, s, f);
   LONG c = InterlockedIncrement(&d->submits);
   if (c == 1 || r != VK_SUCCESS)
      LOG("vkQueueSubmit2 #%ld -> %s", c, res_str(r));
   return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL t_QueuePresentKHR(VkQueue q, const VkPresentInfoKHR *p)
{
   dev_t_ *d = dev_for(q);
   VkResult r = d->QueuePresentKHR(q, p);
   LONG c = InterlockedIncrement(&d->presents);
   if (c == 1 || c % 600 == 0 || r != VK_SUCCESS)
      LOG("vkQueuePresentKHR #%ld -> %s", c, res_str(r));
   return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL t_DeviceWaitIdle(VkDevice dv)
{
   dev_t_ *d = dev_for(dv);
   VkResult r = d->DeviceWaitIdle(dv);
   if (r != VK_SUCCESS)
      FAIL(d, "vkDeviceWaitIdle -> %s", res_str(r));
   return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_WaitForFences(VkDevice dv, uint32_t n, const VkFence *f, VkBool32 all, uint64_t to)
{
   dev_t_ *d = dev_for(dv);
   VkResult r = d->WaitForFences(dv, n, f, all, to);
   if (r != VK_SUCCESS && r != VK_TIMEOUT)
      FAIL(d, "vkWaitForFences -> %s", res_str(r));
   return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_WaitSemaphores(VkDevice dv, const VkSemaphoreWaitInfo *i, uint64_t to)
{
   dev_t_ *d = dev_for(dv);
   VkResult r = d->WaitSemaphores(dv, i, to);
   if (r != VK_SUCCESS && r != VK_TIMEOUT)
      FAIL(d, "vkWaitSemaphores -> %s", res_str(r));
   return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_CreateDescriptorPool(VkDevice dv, const VkDescriptorPoolCreateInfo *i,
                       const VkAllocationCallbacks *a, VkDescriptorPool *o)
{
   dev_t_ *d = dev_for(dv);
   VkResult r = d->CreateDescriptorPool(dv, i, a, o);
   if (r != VK_SUCCESS)
      FAIL(d, "vkCreateDescriptorPool maxSets %u flags 0x%x -> %s", i->maxSets, i->flags,
           res_str(r));
   return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_AllocateDescriptorSets(VkDevice dv, const VkDescriptorSetAllocateInfo *i, VkDescriptorSet *o)
{
   dev_t_ *d = dev_for(dv);
   VkResult r = d->AllocateDescriptorSets(dv, i, o);
   if (r != VK_SUCCESS)
      FAIL(d, "vkAllocateDescriptorSets %u -> %s", i->descriptorSetCount, res_str(r));
   return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_CreateQueryPool(VkDevice dv, const VkQueryPoolCreateInfo *i, const VkAllocationCallbacks *a,
                  VkQueryPool *o)
{
   dev_t_ *d = dev_for(dv);
   VkResult r = d->CreateQueryPool(dv, i, a, o);
   if (r != VK_SUCCESS)
      FAIL(d, "vkCreateQueryPool type %d count %u stats 0x%x -> %s", (int)i->queryType,
           i->queryCount, i->pipelineStatistics, res_str(r));
   return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL
t_CreatePipelineCache(VkDevice dv, const VkPipelineCacheCreateInfo *i,
                      const VkAllocationCallbacks *a, VkPipelineCache *o)
{
   dev_t_ *d = dev_for(dv);
   VkResult r = d->CreatePipelineCache(dv, i, a, o);
   if (r != VK_SUCCESS)
      FAIL(d, "vkCreatePipelineCache %zu bytes -> %s", (size_t)i->initialDataSize, res_str(r));
   return r;
}

/* ------------------------------------------------------------ lookups */

typedef struct {
   const char *name;
   PFN_vkVoidFunction fn;
} hook_t;

#define H(n) { "vk" #n, (PFN_vkVoidFunction)t_##n }
static const hook_t inst_hooks[] = {
   H(CreateInstance), H(DestroyInstance), H(EnumeratePhysicalDevices),
   H(GetPhysicalDeviceProperties), H(GetPhysicalDeviceProperties2),
   { "vkGetPhysicalDeviceProperties2KHR", (PFN_vkVoidFunction)t_GetPhysicalDeviceProperties2 },
   H(GetPhysicalDeviceFeatures), H(GetPhysicalDeviceFeatures2),
   { "vkGetPhysicalDeviceFeatures2KHR", (PFN_vkVoidFunction)t_GetPhysicalDeviceFeatures2 },
   H(EnumerateDeviceExtensionProperties), H(GetPhysicalDeviceQueueFamilyProperties),
   H(GetPhysicalDeviceImageFormatProperties), H(GetPhysicalDeviceImageFormatProperties2),
   { "vkGetPhysicalDeviceImageFormatProperties2KHR", (PFN_vkVoidFunction)t_GetPhysicalDeviceImageFormatProperties2 },
   H(GetPhysicalDeviceSurfaceFormatsKHR), H(GetPhysicalDeviceSurfacePresentModesKHR),
   H(GetPhysicalDeviceSurfaceCapabilitiesKHR), H(GetPhysicalDeviceSurfaceSupportKHR),
   H(CreateWin32SurfaceKHR), H(GetPhysicalDeviceMemoryProperties), H(CreateDevice),
};
static const hook_t dev_hooks[] = {
   H(DestroyDevice), H(AllocateMemory), H(CreateImage), H(CreateBuffer), H(CreateShaderModule),
   H(CreateGraphicsPipelines), H(CreateComputePipelines), H(CreateSwapchainKHR),
   H(AcquireNextImageKHR), H(QueueSubmit), H(QueueSubmit2),
   { "vkQueueSubmit2KHR", (PFN_vkVoidFunction)t_QueueSubmit2 },
   H(QueuePresentKHR), H(DeviceWaitIdle), H(WaitForFences), H(WaitSemaphores),
   { "vkWaitSemaphoresKHR", (PFN_vkVoidFunction)t_WaitSemaphores },
   H(CreateDescriptorPool), H(AllocateDescriptorSets), H(CreateQueryPool),
   H(CreatePipelineCache),
};
#undef H

static PFN_vkVoidFunction find(const hook_t *h, size_t n, const char *name)
{
   for (size_t i = 0; i < n; i++)
      if (strcmp(h[i].name, name) == 0)
         return h[i].fn;
   return NULL;
}

EXPORT VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL
trace_GetDeviceProcAddr(VkDevice dv, const char *name);

EXPORT VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL
trace_GetInstanceProcAddr(VkInstance in, const char *name)
{
   if (!name)
      return NULL;
   if (strcmp(name, "vkGetInstanceProcAddr") == 0)
      return (PFN_vkVoidFunction)trace_GetInstanceProcAddr;
   if (strcmp(name, "vkGetDeviceProcAddr") == 0)
      return (PFN_vkVoidFunction)trace_GetDeviceProcAddr;
   if (strcmp(name, "vkCreateInstance") == 0)
      return (PFN_vkVoidFunction)t_CreateInstance;
   if (!in)
      return NULL;
   note_name("instance", name);
   inst_t *t = inst_for(in);
   PFN_vkVoidFunction next = t ? t->gipa(in, name) : NULL;
   PFN_vkVoidFunction mine = find(inst_hooks, sizeof inst_hooks / sizeof *inst_hooks, name);
   if (!mine)
      mine = find(dev_hooks, sizeof dev_hooks / sizeof *dev_hooks, name);
   /* Only hand out a wrapper when the driver has the function. */
   return mine && next ? mine : next;
}

EXPORT VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL
trace_GetDeviceProcAddr(VkDevice dv, const char *name)
{
   if (!name || !dv)
      return NULL;
   if (strcmp(name, "vkGetDeviceProcAddr") == 0)
      return (PFN_vkVoidFunction)trace_GetDeviceProcAddr;
   int first = note_name("device", name);
   dev_t_ *d = dev_for(dv);
   PFN_vkVoidFunction next = d ? d->gdpa(dv, name) : NULL;
   if (first && !next)
      LOG("  %s -> NULL from the driver", name);
   PFN_vkVoidFunction mine = find(dev_hooks, sizeof dev_hooks / sizeof *dev_hooks, name);
   return mine && next ? mine : next;
}

/* Exported through vktrace.def: vk_layer.h already declares it. */
VKAPI_ATTR VkResult VKAPI_CALL
vkNegotiateLoaderLayerInterfaceVersion(VkNegotiateLayerInterface *v)
{
   if (!v || v->sType != LAYER_NEGOTIATE_INTERFACE_STRUCT)
      return VK_ERROR_INITIALIZATION_FAILED;
   if (v->loaderLayerInterfaceVersion > 2)
      v->loaderLayerInterfaceVersion = 2;
   v->pfnGetInstanceProcAddr = trace_GetInstanceProcAddr;
   v->pfnGetDeviceProcAddr = trace_GetDeviceProcAddr;
   v->pfnGetPhysicalDeviceProcAddr = NULL;
   return VK_SUCCESS;
}

BOOL WINAPI DllMain(HINSTANCE h, DWORD reason, LPVOID reserved)
{
   (void)h;
   if (reason == DLL_PROCESS_ATTACH) {
      char cmd[512];
      snprintf(cmd, sizeof cmd, "%s", GetCommandLineA());
      LOG("layer loaded into: %s", cmd);
      AddVectoredExceptionHandler(1, on_exception);
      /* Stay loaded after vkDestroyInstance so the exit is logged too. */
      HMODULE self;
      GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_PIN,
                         (LPCSTR)DllMain, &self);
   } else if (reason == DLL_PROCESS_DETACH) {
      LOG("layer unloaded (%s)", reserved ? "process exit" : "FreeLibrary");
      if (g_pipe_calls)
         pstat_summary("at unload");
      if (reserved) {
         void *frames[48];
         USHORT n = RtlCaptureStackBackTrace(0, 48, frames, NULL);
         for (USHORT i = 0; i < n; i++) {
            char mod[MAX_PATH];
            uintptr_t off;
            module_of(frames[i], mod, sizeof mod, &off);
            LOG("    exit stack[%u] %s+0x%llx", i, mod, (unsigned long long)off);
         }
      }
      for (int i = 0; i < MAX_OBJ; i++)
         if (g_dev[i].key)
            LOG("  device still alive: submits %ld, presents %ld, failures %ld",
                g_dev[i].submits, g_dev[i].presents, g_dev[i].failures);
   }
   return TRUE;
}
