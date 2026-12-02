// SPDX-License-Identifier: MIT
// Build with Vulkan-Headers: clang -arch x86_64 -O2 -I.../include vulkan-memory-budget.c -o vkbench
// Run: vkbench /absolute/path/to/ICD.dylib [--observe]
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
#include <dlfcn.h>
#include <inttypes.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>

#define INSTANCE(name) PFN_##name name = (PFN_##name)gipa(instance, #name); if (!name) return 1
#define DEVICE(name) PFN_##name name = (PFN_##name)vkGetDeviceProcAddr(device, #name); if (!name) return 1
#define CHECK(x) do { VkResult r = (x); if (r != VK_SUCCESS) { fprintf(stderr, "%s: %d\n", #x, r); return 1; } } while (0)

static void snapshot(PFN_vkGetPhysicalDeviceMemoryProperties2 query, VkPhysicalDevice gpu, const char *label,
                     VkPhysicalDeviceMemoryBudgetPropertiesEXT *budget, VkPhysicalDeviceMemoryProperties *props)
{
    memset(budget, 0, sizeof(*budget));
    budget->sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MEMORY_BUDGET_PROPERTIES_EXT;
    VkPhysicalDeviceMemoryProperties2 m = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MEMORY_PROPERTIES_2, .pNext = budget };
    query(gpu, &m);
    *props = m.memoryProperties;
    for (uint32_t i = 0; i < props->memoryHeapCount; i++)
        printf("%s heap %u flags %x size %" PRIu64 " usage %" PRIu64 " budget %" PRIu64 "\n", label, i,
               (unsigned)props->memoryHeaps[i].flags, props->memoryHeaps[i].size, budget->heapUsage[i], budget->heapBudget[i]);
}

int main(int argc, char **argv)
{
    if (argc < 2 || argc > 3 || (argc == 3 && strcmp(argv[2], "--observe"))) return 2;
    const VkDeviceSize unit = 16ull << 20;
    void *lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!lib) { fprintf(stderr, "dlopen: %s\n", dlerror()); return 1; }
    PFN_vkGetInstanceProcAddr gipa = (PFN_vkGetInstanceProcAddr)dlsym(lib, "vkGetInstanceProcAddr");
    if (!gipa) gipa = (PFN_vkGetInstanceProcAddr)dlsym(lib, "vk_icdGetInstanceProcAddr");
    if (!gipa) return 1;
    VkInstance instance = VK_NULL_HANDLE;
    INSTANCE(vkCreateInstance);
    const VkApplicationInfo app = {.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .pApplicationName = "bo-budget-check",
                                   .apiVersion = VK_API_VERSION_1_1};
    const VkInstanceCreateInfo ic = {.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app};
    CHECK(vkCreateInstance(&ic, NULL, &instance));
    INSTANCE(vkEnumeratePhysicalDevices); INSTANCE(vkGetPhysicalDeviceProperties); INSTANCE(vkDestroyInstance);
    INSTANCE(vkEnumerateDeviceExtensionProperties); INSTANCE(vkGetPhysicalDeviceQueueFamilyProperties);
    INSTANCE(vkGetPhysicalDeviceMemoryProperties2); INSTANCE(vkCreateDevice); INSTANCE(vkGetDeviceProcAddr);
    VkPhysicalDevice gpu; uint32_t count = 1;
    CHECK(vkEnumeratePhysicalDevices(instance, &count, &gpu));
    if (count != 1) return 1;
    VkPhysicalDeviceProperties id;
    vkGetPhysicalDeviceProperties(gpu, &id);
    if (id.vendorID != 0x1002 || id.deviceID != 0x747e || id.deviceType != VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU) return 1;
    printf("GPU: %s\n", id.deviceName);
    count = 0;
    CHECK(vkEnumerateDeviceExtensionProperties(gpu, NULL, &count, NULL));
    VkExtensionProperties *ext = calloc(count, sizeof(*ext)); if (!ext) return 1;
    CHECK(vkEnumerateDeviceExtensionProperties(gpu, NULL, &count, ext));
    const char *name = VK_EXT_MEMORY_BUDGET_EXTENSION_NAME; unsigned supported = 0;
    for (uint32_t i = 0; i < count; ++i) if (!strcmp(name, ext[i].extensionName)) supported = 1;
    free(ext); if (!supported) return 1;
    count = 0; vkGetPhysicalDeviceQueueFamilyProperties(gpu, &count, NULL);
    VkQueueFamilyProperties *families = calloc(count, sizeof(*families)); if (!families) return 1;
    vkGetPhysicalDeviceQueueFamilyProperties(gpu, &count, families);
    uint32_t family = 0; while (family < count && !(families[family].queueFlags & VK_QUEUE_COMPUTE_BIT)) ++family;
    free(families); if (family == count) return 1;
    const float priority = 1;
    VkDeviceQueueCreateInfo qi = {.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueFamilyIndex = family,
                                  .queueCount = 1, .pQueuePriorities = &priority};
    VkDeviceCreateInfo di = {.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .queueCreateInfoCount = 1, .pQueueCreateInfos = &qi,
                             .enabledExtensionCount = 1, .ppEnabledExtensionNames = &name};
    VkDevice device; CHECK(vkCreateDevice(gpu, &di, NULL, &device));
    DEVICE(vkAllocateMemory); DEVICE(vkFreeMemory); DEVICE(vkDestroyDevice);
    VkPhysicalDeviceMemoryBudgetPropertiesEXT start, held, released;
    VkPhysicalDeviceMemoryProperties initial, props;
    snapshot(vkGetPhysicalDeviceMemoryProperties2, gpu, "before", &start, &initial);
    VkDeviceMemory mem[VK_MAX_MEMORY_HEAPS] = {0};
    for (uint32_t h = 0; h < initial.memoryHeapCount; ++h) {
        uint32_t t = 0;
        while (t < initial.memoryTypeCount && initial.memoryTypes[t].heapIndex != h) ++t;
        if (t == initial.memoryTypeCount) return 1;
        VkMemoryAllocateInfo a = {.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = unit, .memoryTypeIndex = t};
        CHECK(vkAllocateMemory(device, &a, NULL, &mem[h]));
    }
    snapshot(vkGetPhysicalDeviceMemoryProperties2, gpu, "held", &held, &props);
    int ok = 1;
    for (uint32_t h = 0; h < initial.memoryHeapCount; ++h) {
        ok &= props.memoryHeaps[h].size == initial.memoryHeaps[h].size &&
              held.heapUsage[h] == start.heapUsage[h] + unit &&
              held.heapBudget[h] <= initial.memoryHeaps[h].size && held.heapUsage[h] <= held.heapBudget[h];
        vkFreeMemory(device, mem[h], NULL);
    }
    snapshot(vkGetPhysicalDeviceMemoryProperties2, gpu, "released", &released, &props);
    for (uint32_t h = 0; h < initial.memoryHeapCount; ++h) ok &= released.heapUsage[h] == start.heapUsage[h];
    vkDestroyDevice(device, NULL); vkDestroyInstance(instance, NULL); dlclose(lib);
    printf("Per-heap logical usage across allocation and release: %s\n", ok ? "PASS" : "MISMATCH");
    return (ok || argc == 3) ? 0 : 1;
}
