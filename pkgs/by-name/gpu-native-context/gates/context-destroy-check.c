/* SPDX-License-Identifier: MIT
 * CPU-only: use Mesa's actual destroy, SIMPLE and vdrm request paths. The
 * transport completes synchronously with a scripted renderer response.
 */
#ifdef NDEBUG
#error This check requires assertions
#endif
#include "intel/dev/virtio/i915_virtio_ccmd.c"
#include "virtio/vdrm/vdrm.c"

static unsigned sends, pending;
static int terminal;
static int fence_fd;

static int
flush(struct vdrm_device *dev, uintptr_t *fence)
{
   struct i915_ccmd_ioctl_simple_req *req = (void *)dev->reqbuf;
   struct i915_ccmd_ioctl_simple_rsp *rsp = (void *)(dev->rsp_mem + req->hdr.rsp_off);
   assert(fence && dev->reqbuf_cnt == 1 && req->hdr.cmd == I915_CCMD_IOCTL_SIMPLE);
   assert(req->hdr.seqno == sends + 1 && sends < 64);
   assert(fcntl(fence_fd, F_GETFD) >= 0);
   if (req->cmd == DRM_IOCTL_I915_GEM_CONTEXT_DESTROY)
      assert(((struct drm_i915_gem_context_destroy *)(void *)req->payload)->ctx_id == 9);
   sends++;
   if (sends > pending && terminal < 0) {
      errno = -terminal;
      return -1;
   }
   rsp->ret = sends <= pending ? EAGAIN : terminal;
   dev->shmem->seqno = req->hdr.seqno;
   dev->reqbuf_cnt = dev->reqbuf_len = 0;
   return 0;
}

static void
completed(struct vdrm_device *dev, uintptr_t fence)
{
   assert(dev->shmem->seqno == sends);
}

static void
exercise(unsigned wire, unsigned callbacks, int result, unsigned expected_sends,
         int expected_error)
{
   const struct vdrm_device_funcs funcs = { .flush_locked = flush, .wait_fence = completed };
   struct vdrm_shmem shmem = { 0 };
   uint64_t responses[32] = { 0 };
   struct vdrm_device transport = {
      .funcs = &funcs, .shmem = &shmem, .caps.wire_format_version = wire,
      .rsp_mem = (void *)responses, .rsp_mem_len = sizeof(responses),
   };
   simple_mtx_init(&transport.rsp_lock, mtx_plain);
   simple_mtx_init(&transport.eb_lock, mtx_plain);
   struct intel_virtio_device dev = { .vdrm = &transport };
   sends = 0;
   int fds[2];
   assert(pipe(fds) == 0 && write(fds[1], "x", 1) == 1);
   dev.media_exec_slots[1].context_id = 9;
   dev.media_exec_slots[1].last_fence_fd = fence_fd = fds[0];
   if (wire == 3) {
      /* A different acknowledged SIMPLE command must never be replayed. */
      pending = 1;
      terminal = 0;
      struct drm_i915_gem_context_create create = { 0 };
      assert(i915_virtio_simple_ioctl(&dev, DRM_IOCTL_I915_GEM_CONTEXT_CREATE, &create) == EAGAIN);
      assert(sends == 1);
   }
   unsigned before = sends;
   pending = before + callbacks;
   terminal = result;
   struct drm_i915_gem_context_destroy destroy = { .ctx_id = 9 };
   int error = i915_virtio_gem_context_destroy(&dev, DRM_IOCTL_I915_GEM_CONTEXT_DESTROY, &destroy);
   assert(error == expected_error && sends - before == expected_sends);
   assert(dev.media_exec_slots[1].context_id == (error ? 9 : 0));
   assert(dev.media_exec_slots[1].last_fence_fd == (error ? fence_fd : -1));
   assert((fcntl(fence_fd, F_GETFD) >= 0) == (error != 0));
   if (error)
      close(fence_fd);
   close(fds[1]);
   simple_mtx_destroy(&transport.rsp_lock);
   simple_mtx_destroy(&transport.eb_lock);
}

int main(void)
{
   exercise(3, 2, 0, 3, 0);
   exercise(3, 64, 0, 33, EAGAIN);
   exercise(3, 0, EBUSY, 1, EBUSY);
   exercise(3, 1, -EAGAIN, 2, EAGAIN);
   exercise(4, 1, 0, 1, EAGAIN);
   puts("PASS: acknowledged V3 destroy retry and fence ownership");
}
