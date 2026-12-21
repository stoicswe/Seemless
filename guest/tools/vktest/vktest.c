/*
 * vktest: guest Vulkan ladder for Seemless (WP7.11, docs/spikes/vulkan-guest-plan.md §5).
 *
 *   vktest info       G1/G2: instance and device, version, the extensions games need
 *   vktest offscreen  G4: color bars with dynamic rendering into an image, read back, pixel check
 *   vktest present [frames]
 *                     G5-G7: a window, a swapchain, sync2 barriers, a timeline semaphore,
 *                     `frames` presents (default 300), swapchain recreated when out of date
 *   vktest all        everything, in that order
 *
 * No shaders: the bars are vkCmdClearAttachments rectangles inside dynamic rendering, so
 * the program needs no SPIR-V tools and the picture is easy to check in a screendump
 * (eight vertical bars: white, yellow, cyan, green, magenta, red, blue, black).
 * Loads vulkan-1.dll at run time (no import library). Exit code 0 = every step passed.
 * Built for x64 (as games run, through the ICD's ARM64EC half) and ARM64 by build.sh.
 */
#define VK_NO_PROTOTYPES
#define VK_USE_PLATFORM_WIN32_KHR
#include <windows.h>
#include <vulkan/vulkan.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures, verbose;
#define STEP(what) do { if (verbose) printf("  .. %s\n", what); } while (0)
#define CHECK(cond, ...) do { if (!(cond)) { printf("FAIL: " __VA_ARGS__); printf("\n"); failures++; } } while (0)
#define VKCHECK(call) do { VkResult r_ = (call); if (r_ != VK_SUCCESS) { printf("FAIL: %s = %d (line %d)\n", #call, r_, __LINE__); failures++; return 0; } } while (0)

static PFN_vkGetInstanceProcAddr gipa;
#define G(name) static PFN_##name name
G(vkCreateInstance); G(vkEnumerateInstanceExtensionProperties); G(vkEnumerateInstanceVersion);
G(vkDestroyInstance); G(vkEnumeratePhysicalDevices); G(vkGetPhysicalDeviceProperties2);
G(vkGetPhysicalDeviceFeatures2); G(vkEnumerateDeviceExtensionProperties);
G(vkGetPhysicalDeviceQueueFamilyProperties); G(vkGetPhysicalDeviceMemoryProperties);
G(vkCreateDevice); G(vkGetDeviceProcAddr); G(vkDestroyDevice); G(vkGetDeviceQueue);
G(vkCreateWin32SurfaceKHR); G(vkDestroySurfaceKHR); G(vkGetPhysicalDeviceSurfaceSupportKHR);
G(vkGetPhysicalDeviceSurfaceCapabilitiesKHR); G(vkGetPhysicalDeviceSurfaceFormatsKHR);
G(vkGetPhysicalDeviceSurfacePresentModesKHR);
G(vkCreateSwapchainKHR); G(vkDestroySwapchainKHR); G(vkGetSwapchainImagesKHR);
G(vkAcquireNextImageKHR); G(vkQueuePresentKHR);
G(vkCreateCommandPool); G(vkDestroyCommandPool); G(vkAllocateCommandBuffers);
G(vkBeginCommandBuffer); G(vkEndCommandBuffer); G(vkResetCommandBuffer);
G(vkQueueSubmit2); G(vkDeviceWaitIdle);
G(vkCmdPipelineBarrier2); G(vkCmdBeginRendering); G(vkCmdEndRendering); G(vkCmdClearAttachments);
G(vkCmdCopyImageToBuffer);
G(vkCreateImage); G(vkDestroyImage); G(vkCreateImageView); G(vkDestroyImageView);
G(vkGetImageMemoryRequirements); G(vkAllocateMemory); G(vkFreeMemory); G(vkBindImageMemory);
G(vkCreateBuffer); G(vkDestroyBuffer); G(vkGetBufferMemoryRequirements); G(vkBindBufferMemory);
G(vkMapMemory); G(vkUnmapMemory);
G(vkCreateSemaphore); G(vkDestroySemaphore); G(vkWaitSemaphores);
G(vkCreateFence); G(vkDestroyFence); G(vkWaitForFences);
#undef G

static VkInstance inst;
static VkPhysicalDevice pdev;
static VkDevice dev;
static VkQueue queue;
static uint32_t qfam;
static int have_swapchain;

/* The eight bars, left to right (RGBA). */
static const float bars[8][4] = {
    {1, 1, 1, 1}, {1, 1, 0, 1}, {0, 1, 1, 1}, {0, 1, 0, 1},
    {1, 0, 1, 1}, {1, 0, 0, 1}, {0, 0, 1, 1}, {0, 0, 0, 1},
};

static int has_ext(const VkExtensionProperties *e, uint32_t n, const char *name) {
    for (uint32_t i = 0; i < n; i++) if (!strcmp(e[i].extensionName, name)) return 1;
    return 0;
}

static int load_loader(void) {
    HMODULE h = LoadLibraryA("vulkan-1.dll");
    if (!h) { printf("FAIL: vulkan-1.dll not found (%lu)\n", GetLastError()); failures++; return 0; }
    gipa = (PFN_vkGetInstanceProcAddr)(void *)GetProcAddress(h, "vkGetInstanceProcAddr");
#define L(name) name = (PFN_##name)gipa(NULL, #name)
    L(vkCreateInstance); L(vkEnumerateInstanceExtensionProperties); L(vkEnumerateInstanceVersion);
#undef L
    return gipa && vkCreateInstance;
}

static int create_instance(void) {
    uint32_t v = 0; vkEnumerateInstanceVersion(&v);
    printf("loader: Vulkan %u.%u.%u\n", VK_API_VERSION_MAJOR(v), VK_API_VERSION_MINOR(v), VK_API_VERSION_PATCH(v));
    uint32_t n = 0; vkEnumerateInstanceExtensionProperties(NULL, &n, NULL);
    VkExtensionProperties *e = calloc(n, sizeof *e); vkEnumerateInstanceExtensionProperties(NULL, &n, e);
    int colorspace = has_ext(e, n, VK_EXT_SWAPCHAIN_COLOR_SPACE_EXTENSION_NAME);
    printf("instance extensions: %u; %s %s\n", n, VK_EXT_SWAPCHAIN_COLOR_SPACE_EXTENSION_NAME, colorspace ? "yes" : "no");
    CHECK(has_ext(e, n, VK_KHR_SURFACE_EXTENSION_NAME) && has_ext(e, n, VK_KHR_WIN32_SURFACE_EXTENSION_NAME),
          "no VK_KHR_surface/VK_KHR_win32_surface");
    CHECK(colorspace, "no %s", VK_EXT_SWAPCHAIN_COLOR_SPACE_EXTENSION_NAME);
    free(e);
    const char *exts[] = {VK_KHR_SURFACE_EXTENSION_NAME, VK_KHR_WIN32_SURFACE_EXTENSION_NAME};
    VkApplicationInfo ai = {VK_STRUCTURE_TYPE_APPLICATION_INFO, NULL, "vktest", 1, "seemless", 1, VK_API_VERSION_1_3};
    VkInstanceCreateInfo ci = {VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, NULL, 0, &ai, 0, NULL, 2, exts};
    VKCHECK(vkCreateInstance(&ci, NULL, &inst));
#define L(name) name = (PFN_##name)gipa(inst, #name)
    L(vkDestroyInstance); L(vkEnumeratePhysicalDevices); L(vkGetPhysicalDeviceProperties2);
    L(vkGetPhysicalDeviceFeatures2); L(vkEnumerateDeviceExtensionProperties);
    L(vkGetPhysicalDeviceQueueFamilyProperties); L(vkGetPhysicalDeviceMemoryProperties);
    L(vkCreateDevice); L(vkGetDeviceProcAddr); L(vkCreateWin32SurfaceKHR); L(vkDestroySurfaceKHR);
    L(vkGetPhysicalDeviceSurfaceSupportKHR); L(vkGetPhysicalDeviceSurfaceCapabilitiesKHR);
    L(vkGetPhysicalDeviceSurfaceFormatsKHR); L(vkGetPhysicalDeviceSurfacePresentModesKHR);
#undef L
    return 1;
}

static int create_device(void) {
    uint32_t n = 0; vkEnumeratePhysicalDevices(inst, &n, NULL);
    CHECK(n > 0, "no Vulkan device"); if (!n) return 0;
    VkPhysicalDevice *pd = calloc(n, sizeof *pd); vkEnumeratePhysicalDevices(inst, &n, pd); pdev = pd[0]; free(pd);

    VkPhysicalDeviceDriverProperties drv = {VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES};
    VkPhysicalDeviceProperties2 p2 = {VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, &drv};
    vkGetPhysicalDeviceProperties2(pdev, &p2);
    uint32_t v = p2.properties.apiVersion;
    printf("device: %s, Vulkan %u.%u.%u, driver \"%s\" \"%s\"\n", p2.properties.deviceName,
           VK_API_VERSION_MAJOR(v), VK_API_VERSION_MINOR(v), VK_API_VERSION_PATCH(v), drv.driverName, drv.driverInfo);
    CHECK(v >= VK_API_VERSION_1_3, "device below Vulkan 1.3");

    uint32_t ne = 0; vkEnumerateDeviceExtensionProperties(pdev, NULL, &ne, NULL);
    VkExtensionProperties *e = calloc(ne, sizeof *e); vkEnumerateDeviceExtensionProperties(pdev, NULL, &ne, e);
    const char *want[] = {VK_KHR_SWAPCHAIN_EXTENSION_NAME, VK_KHR_SWAPCHAIN_MUTABLE_FORMAT_EXTENSION_NAME,
                          VK_KHR_SYNCHRONIZATION_2_EXTENSION_NAME, VK_KHR_DYNAMIC_RENDERING_EXTENSION_NAME,
                          VK_KHR_TIMELINE_SEMAPHORE_EXTENSION_NAME, VK_EXT_DESCRIPTOR_INDEXING_EXTENSION_NAME,
                          VK_KHR_BUFFER_DEVICE_ADDRESS_EXTENSION_NAME};
    printf("device extensions: %u\n", ne);
    for (unsigned i = 0; i < sizeof want / sizeof *want; i++) {
        int ok = has_ext(e, ne, want[i]);
        printf("  %-40s %s\n", want[i], ok ? "yes" : "NO");
        CHECK(ok, "missing %s", want[i]);
    }
    have_swapchain = has_ext(e, ne, VK_KHR_SWAPCHAIN_EXTENSION_NAME);
    int mutable_fmt = has_ext(e, ne, VK_KHR_SWAPCHAIN_MUTABLE_FORMAT_EXTENSION_NAME);
    free(e);

    VkPhysicalDeviceVulkan13Features f13 = {VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES};
    VkPhysicalDeviceVulkan12Features f12 = {VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES, &f13};
    VkPhysicalDeviceFeatures2 f2 = {VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, &f12};
    vkGetPhysicalDeviceFeatures2(pdev, &f2);
    printf("features: synchronization2 %u, dynamicRendering %u, timelineSemaphore %u, descriptorIndexing %u, bufferDeviceAddress %u\n",
           f13.synchronization2, f13.dynamicRendering, f12.timelineSemaphore, f12.descriptorIndexing, f12.bufferDeviceAddress);
    CHECK(f13.synchronization2 && f13.dynamicRendering && f12.timelineSemaphore, "missing a 1.2/1.3 feature this test needs");
    if (!(f13.synchronization2 && f13.dynamicRendering && f12.timelineSemaphore)) return 0;

    uint32_t nq = 0; vkGetPhysicalDeviceQueueFamilyProperties(pdev, &nq, NULL);
    VkQueueFamilyProperties *q = calloc(nq, sizeof *q); vkGetPhysicalDeviceQueueFamilyProperties(pdev, &nq, q);
    qfam = UINT32_MAX;
    for (uint32_t i = 0; i < nq; i++) if (q[i].queueFlags & VK_QUEUE_GRAPHICS_BIT) { qfam = i; break; }
    free(q);
    CHECK(qfam != UINT32_MAX, "no graphics queue"); if (qfam == UINT32_MAX) return 0;

    /* Only what this test uses: 1.3 core features, no extra extensions but the swapchain ones. */
    VkPhysicalDeviceVulkan13Features e13 = {VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES};
    e13.synchronization2 = VK_TRUE; e13.dynamicRendering = VK_TRUE;
    VkPhysicalDeviceVulkan12Features e12 = {VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES, &e13};
    e12.timelineSemaphore = VK_TRUE;
    float prio = 1;
    VkDeviceQueueCreateInfo qci = {VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, NULL, 0, qfam, 1, &prio};
    const char *dexts[2]; uint32_t nd = 0;
    if (have_swapchain) dexts[nd++] = VK_KHR_SWAPCHAIN_EXTENSION_NAME;
    if (have_swapchain && mutable_fmt) dexts[nd++] = VK_KHR_SWAPCHAIN_MUTABLE_FORMAT_EXTENSION_NAME;
    VkDeviceCreateInfo dci = {VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, &e12, 0, 1, &qci, 0, NULL, nd, dexts, NULL};
    VKCHECK(vkCreateDevice(pdev, &dci, NULL, &dev));
#define L(name) name = (PFN_##name)vkGetDeviceProcAddr(dev, #name)
    L(vkDestroyDevice); L(vkGetDeviceQueue); L(vkCreateSwapchainKHR); L(vkDestroySwapchainKHR);
    L(vkGetSwapchainImagesKHR); L(vkAcquireNextImageKHR); L(vkQueuePresentKHR);
    L(vkCreateCommandPool); L(vkDestroyCommandPool); L(vkAllocateCommandBuffers);
    L(vkBeginCommandBuffer); L(vkEndCommandBuffer); L(vkResetCommandBuffer);
    L(vkQueueSubmit2); L(vkDeviceWaitIdle);
    L(vkCmdPipelineBarrier2); L(vkCmdBeginRendering); L(vkCmdEndRendering); L(vkCmdClearAttachments);
    L(vkCmdCopyImageToBuffer);
    L(vkCreateImage); L(vkDestroyImage); L(vkCreateImageView); L(vkDestroyImageView);
    L(vkGetImageMemoryRequirements); L(vkAllocateMemory); L(vkFreeMemory); L(vkBindImageMemory);
    L(vkCreateBuffer); L(vkDestroyBuffer); L(vkGetBufferMemoryRequirements); L(vkBindBufferMemory);
    L(vkMapMemory); L(vkUnmapMemory);
    L(vkCreateSemaphore); L(vkDestroySemaphore); L(vkWaitSemaphores);
    L(vkCreateFence); L(vkDestroyFence); L(vkWaitForFences);
#undef L
    vkGetDeviceQueue(dev, qfam, 0, &queue);
    printf("vkCreateDevice: ok (queue family %u)\n", qfam);
    return 1;
}

static uint32_t memtype(uint32_t bits, VkMemoryPropertyFlags want) {
    VkPhysicalDeviceMemoryProperties mp; vkGetPhysicalDeviceMemoryProperties(pdev, &mp);
    for (uint32_t i = 0; i < mp.memoryTypeCount; i++)
        if ((bits & (1u << i)) && (mp.memoryTypes[i].propertyFlags & want) == want) return i;
    return UINT32_MAX;
}

static void barrier(VkCommandBuffer cb, VkImage img, VkImageLayout from, VkImageLayout to,
                    VkPipelineStageFlags2 src, VkAccessFlags2 srca, VkPipelineStageFlags2 dst, VkAccessFlags2 dsta) {
    VkImageMemoryBarrier2 b = {VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER_2, NULL, src, srca, dst, dsta, from, to,
                               VK_QUEUE_FAMILY_IGNORED, VK_QUEUE_FAMILY_IGNORED, img,
                               {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1}};
    VkDependencyInfo d = {VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0, 0, NULL, 0, NULL, 1, &b};
    vkCmdPipelineBarrier2(cb, &d);
}

/* Bars into `view` (w x h), shifted by `phase` bars (animation in present mode). */
static void draw_bars(VkCommandBuffer cb, VkImageView view, uint32_t w, uint32_t h, int phase) {
    VkRenderingAttachmentInfo att = {VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO};
    att.imageView = view; att.imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    att.loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR; att.storeOp = VK_ATTACHMENT_STORE_OP_STORE;
    VkRenderingInfo ri = {VK_STRUCTURE_TYPE_RENDERING_INFO, NULL, 0, {{0, 0}, {w, h}}, 1, 0, 1, &att};
    vkCmdBeginRendering(cb, &ri);
    for (int i = 0; i < 8; i++) {
        const float *c = bars[(i + phase) % 8];
        VkClearAttachment ca = {VK_IMAGE_ASPECT_COLOR_BIT, 0, {.color = {.float32 = {c[0], c[1], c[2], c[3]}}}};
        uint32_t x0 = w * i / 8, x1 = w * (i + 1) / 8;
        VkClearRect r = {{{(int32_t)x0, 0}, {x1 - x0, h}}, 0, 1};
        vkCmdClearAttachments(cb, 1, &ca, 1, &r);
    }
    vkCmdEndRendering(cb);
}

static int submit_wait(VkCommandBuffer cb) {
    VkFence f; VkFenceCreateInfo fi = {VK_STRUCTURE_TYPE_FENCE_CREATE_INFO};
    VKCHECK(vkCreateFence(dev, &fi, NULL, &f));
    VkCommandBufferSubmitInfo cbi = {VK_STRUCTURE_TYPE_COMMAND_BUFFER_SUBMIT_INFO, NULL, cb, 0};
    VkSubmitInfo2 si = {VK_STRUCTURE_TYPE_SUBMIT_INFO_2, NULL, 0, 0, NULL, 1, &cbi, 0, NULL};
    VKCHECK(vkQueueSubmit2(queue, 1, &si, f));
    VkResult r = vkWaitForFences(dev, 1, &f, VK_TRUE, 10ull * 1000000000ull);
    vkDestroyFence(dev, f, NULL);
    CHECK(r == VK_SUCCESS, "fence wait = %d", r);
    return r == VK_SUCCESS;
}

static int test_offscreen(void) {
    printf("== offscreen (G4)\n");
    const uint32_t w = 256, h = 64;
    VkImageCreateInfo ii = {VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, NULL, 0, VK_IMAGE_TYPE_2D, VK_FORMAT_R8G8B8A8_UNORM,
                            {w, h, 1}, 1, 1, VK_SAMPLE_COUNT_1_BIT, VK_IMAGE_TILING_OPTIMAL,
                            VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT,
                            VK_SHARING_MODE_EXCLUSIVE, 0, NULL, VK_IMAGE_LAYOUT_UNDEFINED};
    VkImage img; STEP("vkCreateImage"); VKCHECK(vkCreateImage(dev, &ii, NULL, &img));
    VkMemoryRequirements mr; vkGetImageMemoryRequirements(dev, img, &mr);
    VkMemoryAllocateInfo mai = {VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, NULL, mr.size,
                                memtype(mr.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT)};
    VkDeviceMemory imem; STEP("vkAllocateMemory"); VKCHECK(vkAllocateMemory(dev, &mai, NULL, &imem)); STEP("vkBindImageMemory"); VKCHECK(vkBindImageMemory(dev, img, imem, 0));
    VkImageViewCreateInfo vi = {VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, NULL, 0, img, VK_IMAGE_VIEW_TYPE_2D,
                                VK_FORMAT_R8G8B8A8_UNORM, {0}, {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1}};
    VkImageView view; STEP("vkCreateImageView"); VKCHECK(vkCreateImageView(dev, &vi, NULL, &view));
    VkBufferCreateInfo bi = {VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, NULL, 0, w * h * 4, VK_BUFFER_USAGE_TRANSFER_DST_BIT};
    VkBuffer buf; STEP("vkCreateBuffer"); VKCHECK(vkCreateBuffer(dev, &bi, NULL, &buf));
    vkGetBufferMemoryRequirements(dev, buf, &mr);
    mai.allocationSize = mr.size;
    mai.memoryTypeIndex = memtype(mr.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
    VkDeviceMemory bmem; STEP("vkAllocateMemory"); VKCHECK(vkAllocateMemory(dev, &mai, NULL, &bmem)); STEP("vkBindBufferMemory"); VKCHECK(vkBindBufferMemory(dev, buf, bmem, 0));

    VkCommandPoolCreateInfo pci = {VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, NULL, 0, qfam};
    VkCommandPool pool; STEP("vkCreateCommandPool"); VKCHECK(vkCreateCommandPool(dev, &pci, NULL, &pool));
    VkCommandBufferAllocateInfo cai = {VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, NULL, pool, VK_COMMAND_BUFFER_LEVEL_PRIMARY, 1};
    VkCommandBuffer cb; STEP("vkAllocateCommandBuffers"); VKCHECK(vkAllocateCommandBuffers(dev, &cai, &cb));
    VkCommandBufferBeginInfo cbb = {VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT};
    STEP("vkBeginCommandBuffer"); VKCHECK(vkBeginCommandBuffer(cb, &cbb));
    barrier(cb, img, VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
            VK_PIPELINE_STAGE_2_NONE, 0, VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT);
    draw_bars(cb, view, w, h, 0);
    barrier(cb, img, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
            VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
            VK_PIPELINE_STAGE_2_COPY_BIT, VK_ACCESS_2_TRANSFER_READ_BIT);
    VkBufferImageCopy copy = {0, 0, 0, {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1}, {0, 0, 0}, {w, h, 1}};
    vkCmdCopyImageToBuffer(cb, img, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, buf, 1, &copy);
    STEP("vkEndCommandBuffer"); VKCHECK(vkEndCommandBuffer(cb));
    STEP("submit and wait");
    int ok = submit_wait(cb);
    if (ok) {
        unsigned char *px; STEP("vkMapMemory"); VKCHECK(vkMapMemory(dev, bmem, 0, w * h * 4, 0, (void **)&px));
        int bad = 0;
        for (int i = 0; i < 8; i++) {
            uint32_t x = w * i / 8 + w / 16, y = h / 2;
            unsigned char *p = px + (y * w + x) * 4;
            for (int c = 0; c < 4; c++) if (p[c] != (unsigned char)(bars[i][c] * 255)) bad++;
            if (bad) { printf("  bar %d at (%u,%u): %u %u %u %u\n", i, x, y, p[0], p[1], p[2], p[3]); break; }
        }
        vkUnmapMemory(dev, bmem);
        CHECK(!bad, "offscreen pixels differ from the bars");
        if (!bad) printf("  8 bars read back exactly\n");
    }
    vkDestroyCommandPool(dev, pool, NULL);
    vkDestroyBuffer(dev, buf, NULL); vkFreeMemory(dev, bmem, NULL);
    vkDestroyImageView(dev, view, NULL); vkDestroyImage(dev, img, NULL); vkFreeMemory(dev, imem, NULL);
    return ok;
}

static LRESULT CALLBACK wndproc(HWND h, UINT m, WPARAM w, LPARAM l) {
    if (m == WM_CLOSE) { PostQuitMessage(0); return 0; }
    return DefWindowProcW(h, m, w, l);
}

typedef struct {
    VkSwapchainKHR sc; uint32_t n; VkImage img[8]; VkImageView view[8]; VkExtent2D ext; VkFormat fmt;
} Chain;

static int make_chain(VkSurfaceKHR surf, Chain *c, VkPresentModeKHR mode) {
    VkSurfaceCapabilitiesKHR caps; VKCHECK(vkGetPhysicalDeviceSurfaceCapabilitiesKHR(pdev, surf, &caps));
    uint32_t nf = 0; vkGetPhysicalDeviceSurfaceFormatsKHR(pdev, surf, &nf, NULL);
    VkSurfaceFormatKHR fm[32]; if (nf > 32) nf = 32; vkGetPhysicalDeviceSurfaceFormatsKHR(pdev, surf, &nf, fm);
    VkSurfaceFormatKHR f = fm[0];
    for (uint32_t i = 0; i < nf; i++) if (fm[i].format == VK_FORMAT_B8G8R8A8_UNORM) f = fm[i];
    VkExtent2D ext = caps.currentExtent.width != UINT32_MAX ? caps.currentExtent : (VkExtent2D){640, 360};
    if (!ext.width || !ext.height) return 2; /* minimised */
    uint32_t count = caps.minImageCount + 1;
    if (caps.maxImageCount && count > caps.maxImageCount) count = caps.maxImageCount;
    VkSwapchainKHR old = c->sc;
    VkSwapchainCreateInfoKHR ci = {VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR, NULL, 0, surf, count, f.format, f.colorSpace,
                                   ext, 1, VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT, VK_SHARING_MODE_EXCLUSIVE, 0, NULL,
                                   caps.currentTransform, VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR, mode, VK_TRUE, old};
    for (uint32_t i = 0; i < c->n; i++) vkDestroyImageView(dev, c->view[i], NULL);
    VKCHECK(vkCreateSwapchainKHR(dev, &ci, NULL, &c->sc));
    if (old) vkDestroySwapchainKHR(dev, old, NULL);
    c->n = 8; VKCHECK(vkGetSwapchainImagesKHR(dev, c->sc, &c->n, c->img));
    c->ext = ext; c->fmt = f.format;
    for (uint32_t i = 0; i < c->n; i++) {
        VkImageViewCreateInfo vi = {VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, NULL, 0, c->img[i], VK_IMAGE_VIEW_TYPE_2D,
                                    f.format, {0}, {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1}};
        VKCHECK(vkCreateImageView(dev, &vi, NULL, &c->view[i]));
    }
    return 1;
}

static int test_present(int frames) {
    printf("== present (G5-G7)\n");
    CHECK(have_swapchain, "no VK_KHR_swapchain: cannot present"); if (!have_swapchain) return 0;
    HINSTANCE hi = GetModuleHandleW(NULL);
    WNDCLASSW wc = {0, wndproc, 0, 0, hi, NULL, LoadCursor(NULL, IDC_ARROW), NULL, NULL, L"vktest"};
    RegisterClassW(&wc);
    RECT rc = {0, 0, 640, 360}; AdjustWindowRect(&rc, WS_OVERLAPPEDWINDOW, FALSE);
    HWND hwnd = CreateWindowW(L"vktest", L"vktest (Vulkan)", WS_OVERLAPPEDWINDOW | WS_VISIBLE, 100, 100,
                              rc.right - rc.left, rc.bottom - rc.top, NULL, NULL, hi, NULL);
    CHECK(hwnd != NULL, "CreateWindow"); if (!hwnd) return 0;
    VkWin32SurfaceCreateInfoKHR sci = {VK_STRUCTURE_TYPE_WIN32_SURFACE_CREATE_INFO_KHR, NULL, 0, hi, hwnd};
    VkSurfaceKHR surf; VKCHECK(vkCreateWin32SurfaceKHR(inst, &sci, NULL, &surf));
    VkBool32 sup = 0; vkGetPhysicalDeviceSurfaceSupportKHR(pdev, qfam, surf, &sup);
    CHECK(sup, "queue family cannot present to the window");
    uint32_t npm = 0; vkGetPhysicalDeviceSurfacePresentModesKHR(pdev, surf, &npm, NULL);
    VkPresentModeKHR pm[8]; if (npm > 8) npm = 8; vkGetPhysicalDeviceSurfacePresentModesKHR(pdev, surf, &npm, pm);
    printf("  present modes:"); for (uint32_t i = 0; i < npm; i++) printf(" %d", pm[i]); printf("\n");

    Chain c = {0};
    if (make_chain(surf, &c, VK_PRESENT_MODE_FIFO_KHR) != 1) return 0;
    printf("  swapchain %ux%u, %u images, format %d\n", c.ext.width, c.ext.height, c.n, c.fmt);

    VkCommandPoolCreateInfo pci = {VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, NULL, VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT, qfam};
    VkCommandPool pool; VKCHECK(vkCreateCommandPool(dev, &pci, NULL, &pool));
    enum { INFLIGHT = 2 };
    VkCommandBuffer cbs[INFLIGHT];
    VkCommandBufferAllocateInfo cai = {VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, NULL, pool, VK_COMMAND_BUFFER_LEVEL_PRIMARY, INFLIGHT};
    VKCHECK(vkAllocateCommandBuffers(dev, &cai, cbs));
    VkSemaphore acquired[INFLIGHT], rendered[8];
    VkSemaphoreCreateInfo bsi = {VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO};
    for (int i = 0; i < INFLIGHT; i++) VKCHECK(vkCreateSemaphore(dev, &bsi, NULL, &acquired[i]));
    for (uint32_t i = 0; i < 8; i++) VKCHECK(vkCreateSemaphore(dev, &bsi, NULL, &rendered[i]));
    /* One timeline semaphore paces the frames in flight (G6). */
    VkSemaphoreTypeCreateInfo tsi = {VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO, NULL, VK_SEMAPHORE_TYPE_TIMELINE, 0};
    VkSemaphoreCreateInfo tci = {VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, &tsi};
    VkSemaphore timeline; VKCHECK(vkCreateSemaphore(dev, &tci, NULL, &timeline));

    LARGE_INTEGER fq, t0, t1; QueryPerformanceFrequency(&fq); QueryPerformanceCounter(&t0);
    int presented = 0, recreated = 0, mode_switch = 0;
    for (uint64_t frame = 1; presented < frames; frame++) {
        MSG msg; while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) { if (msg.message == WM_QUIT) frames = presented; DispatchMessageW(&msg); }
        int slot = frame % INFLIGHT;
        if (frame > INFLIGHT) {
            uint64_t wait = frame - INFLIGHT;
            VkSemaphoreWaitInfo wi = {VK_STRUCTURE_TYPE_SEMAPHORE_WAIT_INFO, NULL, 0, 1, &timeline, &wait};
            VkResult r = vkWaitSemaphores(dev, &wi, 5ull * 1000000000ull);
            CHECK(r == VK_SUCCESS, "timeline wait for frame %llu = %d", (unsigned long long)wait, r);
            if (r != VK_SUCCESS) break;
        }
        /* G7: halfway, resize the window and switch to IMMEDIATE when offered; the
         * swapchain must be recreated. */
        if (presented == frames / 2 && !mode_switch) {
            mode_switch = 1;
            SetWindowPos(hwnd, NULL, 0, 0, 800, 450, SWP_NOMOVE | SWP_NOZORDER);
            vkDeviceWaitIdle(dev);
            VkPresentModeKHR m = VK_PRESENT_MODE_FIFO_KHR;
            for (uint32_t i = 0; i < npm; i++) if (pm[i] == VK_PRESENT_MODE_IMMEDIATE_KHR) m = pm[i];
            if (make_chain(surf, &c, m) != 1) break;
            recreated++;
            printf("  resized: swapchain %ux%u, mode %d\n", c.ext.width, c.ext.height, m);
        }
        uint32_t idx;
        VkResult r = vkAcquireNextImageKHR(dev, c.sc, 5ull * 1000000000ull, acquired[slot], VK_NULL_HANDLE, &idx);
        if (r == VK_ERROR_OUT_OF_DATE_KHR) { vkDeviceWaitIdle(dev); if (make_chain(surf, &c, VK_PRESENT_MODE_FIFO_KHR) != 1) break; recreated++; continue; }
        CHECK(r == VK_SUCCESS || r == VK_SUBOPTIMAL_KHR, "acquire = %d", r);
        if (r != VK_SUCCESS && r != VK_SUBOPTIMAL_KHR) break;
        VkCommandBuffer cb = cbs[slot];
        vkResetCommandBuffer(cb, 0);
        VkCommandBufferBeginInfo cbb = {VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT};
        vkBeginCommandBuffer(cb, &cbb);
        barrier(cb, c.img[idx], VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, 0, VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT,
                VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT);
        /* Still bars for the last 60 frames, so a screendump after the run sees phase 0. */
        draw_bars(cb, c.view[idx], c.ext.width, c.ext.height, presented < frames - 60 ? (presented / 15) % 8 : 0);
        barrier(cb, c.img[idx], VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, VK_IMAGE_LAYOUT_PRESENT_SRC_KHR,
                VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
                VK_PIPELINE_STAGE_2_NONE, 0);
        vkEndCommandBuffer(cb);
        VkSemaphoreSubmitInfo wsi = {VK_STRUCTURE_TYPE_SEMAPHORE_SUBMIT_INFO, NULL, acquired[slot], 0, VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, 0};
        VkSemaphoreSubmitInfo ssi[2] = {
            {VK_STRUCTURE_TYPE_SEMAPHORE_SUBMIT_INFO, NULL, rendered[idx], 0, VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT, 0},
            {VK_STRUCTURE_TYPE_SEMAPHORE_SUBMIT_INFO, NULL, timeline, frame, VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT, 0}};
        VkCommandBufferSubmitInfo cbi = {VK_STRUCTURE_TYPE_COMMAND_BUFFER_SUBMIT_INFO, NULL, cb, 0};
        VkSubmitInfo2 si = {VK_STRUCTURE_TYPE_SUBMIT_INFO_2, NULL, 0, 1, &wsi, 1, &cbi, 2, ssi};
        r = vkQueueSubmit2(queue, 1, &si, VK_NULL_HANDLE);
        CHECK(r == VK_SUCCESS, "submit = %d", r); if (r != VK_SUCCESS) break;
        VkPresentInfoKHR pi = {VK_STRUCTURE_TYPE_PRESENT_INFO_KHR, NULL, 1, &rendered[idx], 1, &c.sc, &idx, NULL};
        r = vkQueuePresentKHR(queue, &pi);
        if (r == VK_ERROR_OUT_OF_DATE_KHR || r == VK_SUBOPTIMAL_KHR) { presented++; vkDeviceWaitIdle(dev); if (make_chain(surf, &c, VK_PRESENT_MODE_FIFO_KHR) != 1) break; recreated++; continue; }
        CHECK(r == VK_SUCCESS, "present = %d", r); if (r != VK_SUCCESS) break;
        presented++;
    }
    vkDeviceWaitIdle(dev);
    QueryPerformanceCounter(&t1);
    double s = (double)(t1.QuadPart - t0.QuadPart) / fq.QuadPart;
    printf("  presented %d frames in %.2f s (%.1f fps), swapchain recreated %d times\n", presented, s, presented / s, recreated);
    CHECK(recreated >= 1, "swapchain was never recreated after the resize");
    /* Keep the last picture up briefly for screendumps. */
    Sleep(3000);
    for (uint32_t i = 0; i < c.n; i++) vkDestroyImageView(dev, c.view[i], NULL);
    vkDestroySwapchainKHR(dev, c.sc, NULL);
    for (int i = 0; i < INFLIGHT; i++) vkDestroySemaphore(dev, acquired[i], NULL);
    for (uint32_t i = 0; i < 8; i++) vkDestroySemaphore(dev, rendered[i], NULL);
    vkDestroySemaphore(dev, timeline, NULL);
    vkDestroyCommandPool(dev, pool, NULL);
    vkDestroySurfaceKHR(inst, surf, NULL);
    DestroyWindow(hwnd);
    return presented == frames;
}

int main(int argc, char **argv) {
    const char *mode = argc > 1 ? argv[1] : "all";
    int frames = argc > 2 ? atoi(argv[2]) : 300;
    verbose = getenv("VKTEST_VERBOSE") != NULL || (argc > 3 && !strcmp(argv[3], "-v"));
    if (frames < 120) frames = 120;
    setvbuf(stdout, NULL, _IONBF, 0);
    printf("vktest (%s, %s)\n", sizeof(void *) == 8 ? (
#if defined(__aarch64__)
        "arm64"
#else
        "x64"
#endif
        ) : "x86", mode);
    if (!load_loader() || !create_instance()) goto done;
    if (!create_device()) goto done;
    if (!strcmp(mode, "info")) goto done;
    if (!strcmp(mode, "offscreen") || !strcmp(mode, "all")) test_offscreen();
    if (!strcmp(mode, "present") || !strcmp(mode, "all")) test_present(frames);
done:
    if (dev) vkDestroyDevice(dev, NULL);
    if (inst) vkDestroyInstance(inst, NULL);
    printf("%s (%d failure%s)\n", failures ? "FAILED" : "PASSED", failures, failures == 1 ? "" : "s");
    return failures ? 1 : 0;
}
