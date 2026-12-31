/* Part of vulkan_hal.c (included there), for tests only: a made-up Vulkan driver whose cards answer
 * what a test gives it (VkFacts). It keeps memory and runs copies at once; kernels do nothing. After
 * `good` submissions it is lost (mode 1: the driver says so) or hangs (mode 2: no answer, ever). */
static VkFacts fk_cards[8];
static int fk_n, fk_good, fk_mode, fk_submits;
static uint64_t fk_used[MAX_HEAPS], fk_allocs;
typedef struct { uint64_t n; uint32_t heap; char *p; } FkMem;
typedef struct { uint64_t n; FkMem *m; uint64_t at; } FkBuf;
typedef struct { int sType; const void *pNext; } FkNext;

static VkFacts *fk(VkPhysicalDevice p) { return &fk_cards[(uintptr_t)p - 1]; }
static VkResult fkCreateInstance(const VkInstanceCreateInfo *c, const void *a, VkInstance *i) {
    (void)c, (void)a;
    *i = (VkInstance)(uintptr_t)1;
    return fk_n < 0 ? -9 : 0; /* (-9: no driver takes this loader) */
}
static VkResult fkEnumerate(VkInstance i, uint32_t *n, VkPhysicalDevice *p) {
    (void)i;
    *n = (uint32_t)fk_n;
    for (int k = 0; p && k < fk_n; k++) p[k] = (VkPhysicalDevice)(uintptr_t)(k + 1);
    return 0;
}
static void fkProperties(VkPhysicalDevice p, VkPhysicalDeviceProperties2 *o) {
    VkFacts *f = fk(p);
    VkPhysicalDeviceProperties *q = &o->properties;
    memset(q, 0, sizeof *q);
    snprintf(q->deviceName, sizeof q->deviceName, "%s", f->name);
    q->apiVersion = f->api, q->driverVersion = f->driver_version, q->vendorID = f->vendor, q->deviceID = f->device, q->deviceType = f->type;
    q->limits.maxPushConstantsSize = 256, q->limits.maxMemoryAllocationCount = 4096, q->limits.maxComputeSharedMemorySize = 32768;
    for (FkNext *x = (void *)(uintptr_t)o->pNext; x; x = (void *)(uintptr_t)x->pNext) {
        if (x->sType == ST_DRIVER_PROPERTIES) {
            VkPhysicalDeviceDriverProperties *d = (void *)x;
            d->driverID = (int)f->driver_id;
            snprintf(d->driverName, sizeof d->driverName, "%s", f->driver);
            snprintf(d->driverInfo, sizeof d->driverInfo, "%s", f->info);
        } else if (x->sType == ST_MAINTENANCE_3_PROPERTIES) {
            ((VkPhysicalDeviceMaintenance3Properties *)(void *)x)->maxMemoryAllocationSize = f->max_alloc;
        } else if (x->sType == ST_SUBGROUP_PROPERTIES) ((VkPhysicalDeviceSubgroupProperties *)(void *)x)->subgroupSize = 64;
        else if (x->sType == ST_SUBGROUP_SIZE_CONTROL_PROPERTIES) {
            VkPhysicalDeviceSubgroupSizeControlProperties *s = (void *)x;
            s->minSubgroupSize = 32, s->maxSubgroupSize = 64, s->requiredSubgroupSizeStages = SHADER_STAGE_COMPUTE;
        }
    }
}
static void fkFeatures(VkPhysicalDevice p, VkPhysicalDeviceFeatures2 *o) {
    (void)p;
    for (int i = 0; i < 55; i++) o->f[i] = 1;
    for (FkNext *x = (void *)(uintptr_t)o->pNext; x; x = (void *)(uintptr_t)x->pNext) {
        VkBool32 *b = (VkBool32 *)(void *)(x + 1);
        int n = x->sType == ST_VULKAN_1_1_FEATURES ? 12 : x->sType == ST_VULKAN_1_2_FEATURES ? 47 : x->sType == ST_VULKAN_1_3_FEATURES ? 15 : 0;
        for (int i = 0; i < n; i++) b[i] = 1;
    }
}
/* the memory types of every AMD driver: a local one a heap (mapped too where the facts say so), then the host's */
static void fkMemory(VkPhysicalDevice p, VkPhysicalDeviceMemoryProperties2 *o) {
    VkFacts *f = fk(p);
    VkPhysicalDeviceMemoryProperties *m = &o->memoryProperties;
    memset(m, 0, sizeof *m);
    m->memoryHeapCount = f->n_heaps;
    for (uint32_t i = 0; i < f->n_heaps; i++) {
        m->memoryHeaps[i] = (VkMemoryHeap){ f->size[i], f->local[i] ? HEAP_DEVICE_LOCAL : 0 };
        uint32_t map = MEM_HOST_VISIBLE | MEM_HOST_COHERENT;
        if (f->local[i]) m->memoryTypes[m->memoryTypeCount++] = (VkMemoryType){ MEM_DEVICE_LOCAL, i };
        if (f->local[i] && f->visible[i]) m->memoryTypes[m->memoryTypeCount++] = (VkMemoryType){ MEM_DEVICE_LOCAL | map, i };
        if (!f->local[i]) m->memoryTypes[m->memoryTypeCount++] = (VkMemoryType){ map, i }, m->memoryTypes[m->memoryTypeCount++] = (VkMemoryType){ map | MEM_HOST_CACHED, i };
    }
    VkPhysicalDeviceMemoryBudgetPropertiesEXT *b = (void *)(uintptr_t)o->pNext;
    for (uint32_t i = 0; b && i < f->n_heaps; i++) b->heapBudget[i] = f->budget[i], b->heapUsage[i] = f->usage[i] + fk_used[i];
}
static VkResult fkExtensions(VkPhysicalDevice p, const char *l, uint32_t *n, VkExtensionProperties *e) {
    (void)l;
    *n = fk(p)->has_budget ? 1 : 0;
    if (e && *n) snprintf(e->extensionName, sizeof e->extensionName, "VK_EXT_memory_budget");
    return 0;
}
static void fkQueues(VkPhysicalDevice p, uint32_t *n, VkQueueFamilyProperties *q) {
    (void)p;
    *n = 1;
    if (q) *q = (VkQueueFamilyProperties){ QUEUE_GRAPHICS | QUEUE_COMPUTE | QUEUE_TRANSFER, 1, 64, { 1, 1, 1 } };
}
static VkResult fkCreateDevice(VkPhysicalDevice p, const VkDeviceCreateInfo *c, A a, VkDevice *d) { return (void)c, (void)a, *d = (VkDevice)p, 0; }
static void fkGetQueue(VkDevice d, uint32_t f, uint32_t i, VkQueue *q) { (void)f, (void)i, *q = (VkQueue)d; }
static VkResult fkCreateBuffer(VkDevice d, const VkBufferCreateInfo *c, A a, VkBuffer *b) {
    (void)d, (void)a;
    FkBuf *x = calloc(1, sizeof *x);
    return x ? (x->n = c->size, *b = (uint64_t)(uintptr_t)x, 0) : -1;
}
static void fkDestroyBuffer(VkDevice d, VkBuffer b, A a) { (void)d, (void)a, free((void *)(uintptr_t)b); }
static void fkRequirements(VkDevice d, VkBuffer b, VkMemoryRequirements *r) { (void)d, *r = (VkMemoryRequirements){ ((FkBuf *)(uintptr_t)b)->n, 256, UINT32_MAX }; }
static VkResult fkAllocate(VkDevice d, const VkMemoryAllocateInfo *ai, A a, VkDeviceMemory *o) {
    (void)a;
    VkPhysicalDeviceMemoryProperties2 m = { ST_MEMORY_PROPERTIES_2, NULL, {0} };
    fkMemory((VkPhysicalDevice)d, &m);
    uint32_t h = m.memoryProperties.memoryTypes[ai->memoryTypeIndex].heapIndex;
    VkFacts *f = fk((VkPhysicalDevice)d);
    if (f->usage[h] + fk_used[h] + ai->allocationSize > f->budget[h]) return -2;
    if (fk_allocs >= 4096) return -10; /* (too many objects) */
    FkMem *x = calloc(1, sizeof *x);
    if (!x) return -1;
    x->n = ai->allocationSize, x->heap = h, x->p = x->n < (64u << 20) ? calloc(1, x->n) : NULL; /* (a large one is only counted) */
    fk_used[h] += x->n, fk_allocs++;
    return *o = (uint64_t)(uintptr_t)x, 0;
}
static void fkFree(VkDevice d, VkDeviceMemory m, A a) {
    (void)d, (void)a;
    FkMem *x = (void *)(uintptr_t)m;
    fk_used[x->heap] -= x->n, fk_allocs--;
    free(x->p), free(x);
}
static VkResult fkBind(VkDevice d, VkBuffer b, VkDeviceMemory m, uint64_t o) { return (void)d, ((FkBuf *)(uintptr_t)b)->at = o, ((FkBuf *)(uintptr_t)b)->m = (void *)(uintptr_t)m, 0; }
static VkResult fkMap(VkDevice d, VkDeviceMemory m, uint64_t o, uint64_t n, uint32_t f, void **p) { return (void)d, (void)n, (void)f, *p = ((FkMem *)(uintptr_t)m)->p + o, 0; }
static uint64_t fkAddress(VkDevice d, const VkBufferDeviceAddressInfo *i) {
    (void)d;
    FkBuf *b = (void *)(uintptr_t)i->buffer;
    return (uint64_t)(uintptr_t)(b->m->p ? (void *)b->m->p : (void *)b->m) + b->at;
}
static void fkCopy(VkCommandBuffer c, VkBuffer s, VkBuffer d, uint32_t n, const VkBufferCopy *r) {
    (void)c;
    FkBuf *to = (void *)(uintptr_t)d, *from = (void *)(uintptr_t)s;
    for (uint32_t i = 0; i < n; i++) memmove(to->m->p + to->at + r[i].dstOffset, from->m->p + from->at + r[i].srcOffset, r[i].size);
}
static VkResult fkCreateSemaphore(VkDevice d, const VkSemaphoreCreateInfo *c, A a, VkSemaphore *s) {
    (void)d, (void)c, (void)a;
    uint64_t *v = calloc(1, sizeof *v);
    return *s = (uint64_t)(uintptr_t)v, v ? 0 : -1;
}
static void fkDestroySemaphore(VkDevice d, VkSemaphore s, A a) { (void)d, (void)a, free((void *)(uintptr_t)s); }
static VkResult fkSubmit(VkQueue q, uint32_t n, const VkSubmitInfo *s, uint64_t f) {
    (void)q, (void)n, (void)f;
    bool gone = fk_mode && fk_submits >= fk_good;
    fk_submits++;
    if (gone) return fk_mode == 1 ? DEVICE_LOST : 0; /* (a hang takes the job and never ends it) */
    *(uint64_t *)(uintptr_t)s->pSignalSemaphores[0] = ((const VkTimelineSemaphoreSubmitInfo *)s->pNext)->pSignalSemaphoreValues[0];
    return 0;
}
static VkResult fkValue(VkDevice d, VkSemaphore s, uint64_t *v) { return (void)d, *v = *(uint64_t *)(uintptr_t)s, 0; }
static VkResult fkHandle(VkDevice d, const void *c, A a, uint64_t *o) { return (void)d, (void)c, (void)a, *o = 1, 0; }
static VkResult fkCommandBuffers(VkDevice d, const VkCommandBufferAllocateInfo *i, VkCommandBuffer *c) {
    (void)d;
    for (uint32_t k = 0; k < i->commandBufferCount; k++) c[k] = (VkCommandBuffer)(uintptr_t)(k + 1);
    return 0;
}
static VkResult fkOk(void) { return 0; }
static void fkNothing(void) {}

static PFN_vkVoid fkGet(const char *n) {
    static const struct { const char *n; PFN_vkVoid f; } t[] = {
#define F(a, b) { #a, (PFN_vkVoid)b }
        F(vkCreateInstance, fkCreateInstance), F(vkEnumeratePhysicalDevices, fkEnumerate), F(vkGetPhysicalDeviceProperties2, fkProperties),
        F(vkGetPhysicalDeviceFeatures2, fkFeatures), F(vkGetPhysicalDeviceMemoryProperties2, fkMemory),
        F(vkEnumerateDeviceExtensionProperties, fkExtensions), F(vkGetPhysicalDeviceQueueFamilyProperties, fkQueues),
        F(vkCreateDevice, fkCreateDevice), F(vkGetDeviceQueue, fkGetQueue), F(vkCreateBuffer, fkCreateBuffer), F(vkDestroyBuffer, fkDestroyBuffer),
        F(vkGetBufferMemoryRequirements, fkRequirements), F(vkAllocateMemory, fkAllocate), F(vkFreeMemory, fkFree), F(vkBindBufferMemory, fkBind),
        F(vkMapMemory, fkMap), F(vkGetBufferDeviceAddress, fkAddress), F(vkCmdCopyBuffer, fkCopy), F(vkCreateSemaphore, fkCreateSemaphore),
        F(vkDestroySemaphore, fkDestroySemaphore), F(vkQueueSubmit, fkSubmit), F(vkGetSemaphoreCounterValue, fkValue),
        F(vkCreateCommandPool, fkHandle), F(vkAllocateCommandBuffers, fkCommandBuffers), F(vkDeviceWaitIdle, fkOk), F(vkBeginCommandBuffer, fkOk),
        F(vkEndCommandBuffer, fkOk), F(vkResetCommandBuffer, fkOk), F(vkCmdPipelineBarrier, fkNothing), F(vkDestroyCommandPool, fkNothing),
        F(vkDestroyDevice, fkNothing), F(vkDestroyInstance, fkNothing),
#undef F
    };
    for (size_t i = 0; i < sizeof t / sizeof *t; i++)
        if (!strcmp(t[i].n, n)) return t[i].f;
    return NULL;
}
static PFN_vkVoid fkDeviceProc(VkDevice d, const char *n) { return (void)d, fkGet(n); }
static PFN_vkVoid fkInstanceProc(VkInstance i, const char *n) { return (void)i, !strcmp(n, "vkGetDeviceProcAddr") ? (PFN_vkVoid)fkDeviceProc : fkGet(n); }

/* n cards from here on (-1: a loader without a driver); n = 0 with cards NULL: the real loader again.
 * What was open is forgotten, not closed: only for a process that never opened a real device. */
void zinc_vk_fake(const VkFacts *cards, int n, int mode, int good) {
    lock(&mu);
    if (n > 8) n = 8;
    for (int i = 0; i < n; i++) fk_cards[i] = cards[i];
    fk_n = n, fk_mode = mode, fk_good = good, fk_submits = 0;
    memset(fk_used, 0, sizeof fk_used), fk_allocs = 0;
    memset(&too_old, 0, sizeof too_old);
    inst = NULL, dev = NULL, npd = 0, cur = -1, trouble = 0, lost = false;
    nbufs = 0, nallocs = 0, used_bytes = 0, blocks = NULL, nstreams = 0, def = NULL;
    fake_loader = cards || n ? fkInstanceProc : NULL;
    unlock(&mu);
}
