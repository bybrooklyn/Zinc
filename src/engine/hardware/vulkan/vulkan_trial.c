/* included by vulkan_hal.c: one kernel through the driver's compiler, before a real run needs it
   (app/setup/gpu_trial.zig calls it in a child process: a driver may crash here) */
bool zinc_vk_build(void *fp) {
    Func *f = fp;
    if (!f || lost) return false;
    lock(&mu);
    bool ok = pipeline(f, 256, 1, 1, 16384) != 0;
    unlock(&mu);
    return ok;
}
