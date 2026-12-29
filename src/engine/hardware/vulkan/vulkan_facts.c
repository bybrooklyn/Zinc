/* Part of vulkan_hal.c (included there): what a device says about itself before it is opened, and
 * which of its memory counts. The facts are plain data: tests hand in what real cards answer
 * (vk_facts.zig has the same struct). */
enum { MAX_HEAPS = 16, NOTHING_ELSE = MEM_DEVICE_LOCAL | MEM_HOST_VISIBLE | MEM_HOST_COHERENT | MEM_HOST_CACHED };
#define BAR_WINDOW ((uint64_t)512 << 20)
typedef struct {
    char name[256], driver[256], info[256];
    uint32_t vendor, device, type, driver_id, driver_version, api;
    uint32_t n_heaps, has_budget;
    uint64_t size[MAX_HEAPS], budget[MAX_HEAPS], usage[MAX_HEAPS];
    uint32_t local[MAX_HEAPS], visible[MAX_HEAPS]; /* the GPU's own; of its own, mapped by the CPU too */
    uint64_t max_alloc; /* the largest allocation the driver states; 0: it does not say */
} VkFacts;

/* the parts that change while others use the card: sizes, budgets, use */
static void read_memory(VkPhysicalDevice p, bool budget, VkFacts *f) {
    VkPhysicalDeviceMemoryBudgetPropertiesEXT b = { ST_MEMORY_BUDGET_PROPERTIES, NULL, {0}, {0} };
    VkPhysicalDeviceMemoryProperties2 m = { ST_MEMORY_PROPERTIES_2, budget ? &b : NULL, {0} };
    vkGetPhysicalDeviceMemoryProperties2(p, &m);
    f->n_heaps = m.memoryProperties.memoryHeapCount < MAX_HEAPS ? m.memoryProperties.memoryHeapCount : MAX_HEAPS;
    f->has_budget = budget;
    for (uint32_t i = 0; i < f->n_heaps; i++) {
        f->size[i] = m.memoryProperties.memoryHeaps[i].size;
        f->local[i] = m.memoryProperties.memoryHeaps[i].flags & HEAP_DEVICE_LOCAL ? 1 : 0;
        f->budget[i] = budget ? b.heapBudget[i] : f->size[i];
        f->usage[i] = budget ? b.heapUsage[i] : 0;
        f->visible[i] = 0;
    }
    for (uint32_t i = 0; i < m.memoryProperties.memoryTypeCount; i++) {
        VkMemoryType t = m.memoryProperties.memoryTypes[i];
        if (t.heapIndex < f->n_heaps && (t.propertyFlags & MEM_DEVICE_LOCAL) && (t.propertyFlags & MEM_HOST_VISIBLE)) f->visible[t.heapIndex] = 1;
    }
}

static void read_facts(VkPhysicalDevice p, VkFacts *f) {
    memset(f, 0, sizeof *f);
    VkPhysicalDeviceMaintenance3Properties m3 = { ST_MAINTENANCE_3_PROPERTIES, NULL, 0, 0 };
    VkPhysicalDeviceDriverProperties dp = { ST_DRIVER_PROPERTIES, &m3, 0, {0}, {0}, {0} };
    VkPhysicalDeviceProperties2 pr;
    memset(&pr, 0, sizeof pr);
    pr.sType = ST_PROPERTIES_2, pr.pNext = &dp;
    vkGetPhysicalDeviceProperties2(p, &pr);
    snprintf(f->name, sizeof f->name, "%s", pr.properties.deviceName);
    snprintf(f->driver, sizeof f->driver, "%s", dp.driverName);
    snprintf(f->info, sizeof f->info, "%s", dp.driverInfo);
    f->vendor = pr.properties.vendorID, f->device = pr.properties.deviceID, f->type = pr.properties.deviceType;
    f->max_alloc = m3.maxMemoryAllocationSize;
    f->driver_id = (uint32_t)dp.driverID, f->driver_version = pr.properties.driverVersion, f->api = pr.properties.apiVersion;
    read_memory(p, has_ext(p, "VK_EXT_memory_budget"), f);
}

/* Whether buffers for the GPU may live in heap i. Every heap of its own counts, not only the largest:
 * AMD splits a card's memory in two where the CPU maps a part of it (Windows with 96 GB for a
 * Radeon 8060S: 32 + 64). Not the 256 MB window of a PC without resizable BAR: what does not fit
 * there the driver may put into system memory. A chip that shares the PC's RAM reads all of it at
 * the same speed, and RADV shows a third of it as the host's. */
static bool heap_counts(const VkFacts *f, uint32_t i) {
    if (!f->local[i]) return f->type == DEVICE_INTEGRATED;
    if (f->size[i] > BAR_WINDOW) return true;
    for (uint32_t k = 0; k < f->n_heaps; k++)
        if (k != i && f->local[k] && f->size[k] > f->size[i]) return false;
    return true;
}

static uint64_t heap_free(const VkFacts *f, uint32_t i) { return f->budget[i] > f->usage[i] ? f->budget[i] - f->usage[i] : 0; }

/* `own`: bytes in our buffers, for a driver that has no budget to tell */
static void count_mem(const VkFacts *f, uint64_t own, uint64_t *free_, uint64_t *total) {
    uint64_t t = 0, a = 0;
    for (uint32_t i = 0; i < f->n_heaps; i++)
        if (heap_counts(f, i)) t += f->size[i], a += heap_free(f, i);
    if (!f->has_budget) a = a > own ? a - own : 0;
    *total = t, *free_ = a;
}

void zinc_vk_count(const VkFacts *f, uint64_t *free_, uint64_t *total) { count_mem(f, 0, free_, total); }
size_t zinc_vk_facts_size(void) { return sizeof(VkFacts); }

/* Memory types for a buffer of n bytes that the GPU works on, best first (at most 8): its own memory
 * the CPU does not map, then its own that it does, then, on a chip that shares the RAM, the host's
 * that the CPU does not cache. Heaps with room for n come before full ones. */
static int buffer_types(const VkFacts *f, const VkPhysicalDeviceMemoryProperties *m, uint32_t bits, uint64_t n, uint32_t *out) {
    int k = 0;
    for (int room = 1; room >= 0; room--)
        for (int want = 0; want < 3; want++)
            for (uint32_t i = 0; i < m->memoryTypeCount && k < 8; i++) {
                VkMemoryType t = m->memoryTypes[i];
                uint32_t p = t.propertyFlags;
                if (!(bits >> i & 1) || (p & ~(uint32_t)NOTHING_ELSE) || t.heapIndex >= f->n_heaps || !heap_counts(f, t.heapIndex)) continue;
                int kind = p & MEM_DEVICE_LOCAL ? (p & MEM_HOST_VISIBLE ? 1 : 0) : 2;
                if (kind != want || (kind == 2 && (p & MEM_HOST_CACHED)) || (heap_free(f, t.heapIndex) >= n) != (room == 1)) continue;
                out[k++] = i;
            }
    return k;
}
int zinc_vk_buffer_types(const VkFacts *f, const uint32_t *flags, const uint32_t *heaps, uint32_t nt, uint64_t n, uint32_t *out) { /* tests */
    VkPhysicalDeviceMemoryProperties m = { nt, {{0, 0}}, 0, {{0, 0}} };
    for (uint32_t i = 0; i < nt && i < 32; i++) m.memoryTypes[i] = (VkMemoryType){ flags[i], heaps[i] };
    return buffer_types(f, &m, UINT32_MAX, n, out);
}
