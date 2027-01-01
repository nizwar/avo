// Tests Vulkan YV12 row-stride alignment (0004-yv12-vulkan-row-stride.patch):
// 1) Unit checks on getFormatTransferInfo(VK_FORMAT_G8_B8_R8_3PLANE_420_UNORM)
//    across non-aligned and aligned widths (minigbm 32 B luma / 16 B chroma,
//    goldfish 16 B luma / 16 B chroma), matching VirtioGpuResource::GetTransferSize
//    and keeping VkBufferImageCopy.imageExtent within subresource bounds.
// 2) End-to-end GPU round-trip through the built libgfxstream_backend.dylib
//    (MoltenVK/Metal): uploads padded YV12 frames (1918x1080, 720x1280,
//    854x480) with poisoned padding columns via stream_renderer_transfer_write_iov
//    and reads the Vulkan VkImage directly via stream_renderer_avo_read_color_buffer,
//    verifying zero scanline shear across all rows and untouched padding columns.
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <string>
#include <vector>

#include "gfxstream/host/guest_operations.h"
#include "gfxstream/virtio-gpu-gfxstream-renderer-unstable.h"
#include "gfxstream/virtio-gpu-gfxstream-renderer.h"
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunused-parameter"
#include "virtio_gpu_format_utils.h"
#pragma clang diagnostic pop
#include "vk_format_utils.h"

using gfxstream::host::GetTransferSize;
using gfxstream::host::get_gfxstream_guest_android_gralloc;
using gfxstream::host::set_gfxstream_guest_android_gralloc;
using gfxstream::host::vk::TransferInfo;
using gfxstream::host::vk::getFormatTransferInfo;

namespace {

int failures = 0;

void expect(bool ok, const std::string& what) {
    if (!ok) {
        std::fprintf(stderr, "FAIL %s\n", what.c_str());
        failures++;
    }
}

void checkPlane(const VkBufferImageCopy& copy, VkImageAspectFlags aspect, VkDeviceSize offset,
                uint32_t rowLength, uint32_t width, uint32_t height, const char* label) {
    expect(copy.imageSubresource.aspectMask == aspect, std::string(label) + ": aspectMask");
    expect(copy.bufferOffset == offset,
           std::string(label) + ": bufferOffset=" + std::to_string(copy.bufferOffset) +
               " expected=" + std::to_string(offset));
    expect(copy.bufferRowLength == rowLength,
           std::string(label) + ": bufferRowLength=" + std::to_string(copy.bufferRowLength) +
               " expected=" + std::to_string(rowLength));
    expect(copy.imageExtent.width == width && copy.imageExtent.height == height &&
               copy.imageExtent.depth == 1,
           std::string(label) + ": imageExtent=" + std::to_string(copy.imageExtent.width) + "x" +
               std::to_string(copy.imageExtent.height) + " expected=" + std::to_string(width) +
               "x" + std::to_string(height));
    expect(copy.bufferRowLength >= copy.imageExtent.width,
           std::string(label) + ": VUID-VkBufferImageCopy-bufferRowLength-09101");
    expect((copy.bufferOffset % 4) == 0,
           std::string(label) + ": VUID-vkCmdCopyBufferToImage-dstImage-07978");
}

void testUnitLayouts() {
    const VkFormat fmt = VK_FORMAT_G8_B8_R8_3PLANE_420_UNORM;
    const GrallocImplementation saved = get_gfxstream_guest_android_gralloc();

    set_gfxstream_guest_android_gralloc(MINIGBM);
    struct Case {
        uint32_t w;
        uint32_t h;
        uint32_t yStride;
        uint32_t cStride;
    };
    const Case minigbmCases[] = {
        {32, 32, 32, 16},
        {1918, 1080, 1920, 960},
        {720, 1280, 736, 368},
        {854, 480, 864, 432},
        {1024, 576, 1024, 512},
        {1920, 1080, 1920, 960},
        {1918, 810, 1920, 960},  // odd chroma height (405): plane offsets remain 16-B aligned
    };
    for (const Case& c : minigbmCases) {
        TransferInfo info;
        std::string tag = "minigbm " + std::to_string(c.w) + "x" + std::to_string(c.h);
        expect(getFormatTransferInfo(fmt, {c.w, c.h, 1}, &info), tag + ": getFormatTransferInfo");
        const size_t virtioSize = GetTransferSize(VIRGL_FORMAT_YV12, c.w, c.h, 0, 0, c.w, c.h);
        const VkDeviceSize ySize = static_cast<VkDeviceSize>(c.yStride) * c.h;
        const VkDeviceSize cSize = static_cast<VkDeviceSize>(c.cStride) * (c.h / 2);
        expect(info.stagingBufferCopySize == ySize + 2 * cSize, tag + ": stagingBufferCopySize");
        expect(info.stagingBufferCopySize == virtioSize, tag + ": matches GetTransferSize");
        if (info.bufferImageCopies.size() == 3) {
            checkPlane(info.bufferImageCopies[0], VK_IMAGE_ASPECT_PLANE_0_BIT, 0, c.yStride, c.w,
                       c.h, (tag + " Y").c_str());
            checkPlane(info.bufferImageCopies[1], VK_IMAGE_ASPECT_PLANE_1_BIT, ySize, c.cStride,
                       c.w / 2, c.h / 2, (tag + " V").c_str());
            checkPlane(info.bufferImageCopies[2], VK_IMAGE_ASPECT_PLANE_2_BIT, ySize + cSize,
                       c.cStride, c.w / 2, c.h / 2, (tag + " U").c_str());
        } else {
            expect(false, tag + ": expected 3 planes");
        }
    }

    // Goldfish gralloc: 16 B luma alignment, 16 B chroma alignment (720 -> Y=720, V/U=368).
    set_gfxstream_guest_android_gralloc(GOLDFISH_GRALLOC);
    {
        TransferInfo info;
        expect(getFormatTransferInfo(fmt, {720, 1280, 1}, &info), "goldfish 720x1280");
        expect(info.stagingBufferCopySize == 1392640, "goldfish 720x1280 total=1392640");
        if (info.bufferImageCopies.size() == 3) {
            checkPlane(info.bufferImageCopies[0], VK_IMAGE_ASPECT_PLANE_0_BIT, 0, 720, 720, 1280,
                       "goldfish 720x1280 Y");
            checkPlane(info.bufferImageCopies[1], VK_IMAGE_ASPECT_PLANE_1_BIT, 921600, 368, 360,
                       640, "goldfish 720x1280 V");
            checkPlane(info.bufferImageCopies[2], VK_IMAGE_ASPECT_PLANE_2_BIT, 1157120, 368, 360,
                       640, "goldfish 720x1280 U");
        }
    }

    set_gfxstream_guest_android_gralloc(saved);
}

void fenceCallback(void*, struct stream_renderer_fence*) {}
void debugCallback(void*, struct stream_renderer_debug* debug) {
    if (debug->debug_type == STREAM_RENDERER_DEBUG_ERROR) {
        std::fprintf(stderr, "[gfxstream err] %s\n", debug->message);
    }
}

uint8_t samplePattern(uint32_t plane, uint32_t x, uint32_t y) {
    return static_cast<uint8_t>(((x * 73u) ^ (y * 151u) ^ (plane * 97u) ^ 0x3du) & 0xffu);
}

void testGpuRoundTrip(const char* rendererDir) {
    char path[4096];
    setenv("ANDROID_EMULATOR_LAUNCHER_DIR", rendererDir, 1);
    std::snprintf(path, sizeof path, "%s/lib64/vulkan/libvulkan.dylib", rendererDir);
    setenv("ANDROID_EMU_VK_LOADER_PATH", path, 1);
    setenv("ANDROID_EMU_VK_ICD", "moltenvk", 0);
    setenv("ANDROID_EMU_HEADLESS", "1", 0);
    setenv("MVK_CONFIG_LOG_LEVEL", "0", 0);

    std::snprintf(path, sizeof path, "%s/lib64/libgfxstream_backend.dylib", rendererDir);
    void* backend = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!backend) {
        expect(false, std::string("dlopen: ") + dlerror());
        return;
    }
    auto init = reinterpret_cast<int (*)(struct stream_renderer_param*, uint64_t)>(
        dlsym(backend, "stream_renderer_init"));
    auto teardown = reinterpret_cast<void (*)()>(dlsym(backend, "stream_renderer_teardown"));
    auto createRes = reinterpret_cast<int (*)(struct stream_renderer_resource_create_args*,
                                              struct iovec*, uint32_t)>(
        dlsym(backend, "stream_renderer_resource_create"));
    auto unrefRes =
        reinterpret_cast<void (*)(uint32_t)>(dlsym(backend, "stream_renderer_resource_unref"));
    auto writeIov = reinterpret_cast<int (*)(uint32_t, uint32_t, int, uint32_t, uint32_t,
                                             struct stream_renderer_box*, uint64_t, struct iovec*,
                                             unsigned int)>(
        dlsym(backend, "stream_renderer_transfer_write_iov"));
    auto avoRead = reinterpret_cast<int (*)(uint32_t, void*, uint64_t)>(
        dlsym(backend, "stream_renderer_avo_read_color_buffer"));
    auto avoForget = reinterpret_cast<void (*)(void*)>(
        dlsym(backend, "stream_renderer_avo_forget_readback_memory"));

    if (!init || !teardown || !createRes || !unrefRes || !writeIov || !avoRead || !avoForget) {
        expect(false, "missing stream_renderer entry points");
        return;
    }

    static int user = 0;
    struct stream_renderer_param params[] = {
        {STREAM_RENDERER_PARAM_USER_DATA, reinterpret_cast<uint64_t>(&user)},
        {STREAM_RENDERER_PARAM_RENDERER_FLAGS,
         STREAM_RENDERER_FLAGS_USE_SURFACELESS_BIT | STREAM_RENDERER_FLAGS_USE_VK_BIT},
        {STREAM_RENDERER_PARAM_FENCE_CALLBACK, reinterpret_cast<uint64_t>(fenceCallback)},
        {STREAM_RENDERER_PARAM_DEBUG_CALLBACK, reinterpret_cast<uint64_t>(debugCallback)},
        {STREAM_RENDERER_PARAM_WIN0_WIDTH, 720},
        {STREAM_RENDERER_PARAM_WIN0_HEIGHT, 1280},
        {STREAM_RENDERER_PARAM_RENDERER_FEATURES,
         reinterpret_cast<uint64_t>("AsyncComposeSupport:disabled")},
    };
    if (init(params, sizeof params / sizeof params[0]) != 0) {
        expect(false, "stream_renderer_init failed");
        return;
    }

    struct Dim {
        uint32_t handle;
        uint32_t w;
        uint32_t h;
        uint32_t yStride;
        uint32_t cStride;
    };
    const Dim dims[] = {
        {101, 1918, 1080, 1920, 960},
        {102, 720, 1280, 736, 368},
        {103, 854, 480, 864, 432},
    };

    for (const Dim& d : dims) {
        std::string tag = "gpu " + std::to_string(d.w) + "x" + std::to_string(d.h);
        const size_t ySize = static_cast<size_t>(d.yStride) * d.h;
        const size_t cSize = static_cast<size_t>(d.cStride) * (d.h / 2);
        const size_t total = ySize + 2 * cSize;

        std::vector<uint8_t> src(total, 0x55);  // poison padding columns with 0x55
        for (uint32_t y = 0; y < d.h; ++y) {
            for (uint32_t x = 0; x < d.w; ++x) {
                src[y * d.yStride + x] = samplePattern(0, x, y);
            }
        }
        for (uint32_t y = 0; y < d.h / 2; ++y) {
            for (uint32_t x = 0; x < d.w / 2; ++x) {
                src[ySize + y * d.cStride + x] = samplePattern(1, x, y);
                src[ySize + cSize + y * d.cStride + x] = samplePattern(2, x, y);
            }
        }

        // Page-aligned destination pre-filled with 0xCC canary so GPU readback
        // writes active extents directly while leaving padding columns 0xCC.
        const size_t allocBytes = (total + 16383u) & ~static_cast<size_t>(16383u);
        void* rawDst = nullptr;
        expect(posix_memalign(&rawDst, 16384, allocBytes) == 0 && rawDst != nullptr,
               tag + ": posix_memalign");
        uint8_t* dst = static_cast<uint8_t*>(rawDst);
        std::memset(dst, 0xcc, allocBytes);

        struct stream_renderer_resource_create_args args = {
            .handle = d.handle,
            .target = 2,  // PIPE_TEXTURE_2D
            .format = VIRGL_FORMAT_YV12,
            .bind = VIRGL_BIND_SAMPLER_VIEW | VIRGL_BIND_LINEAR,
            .width = d.w,
            .height = d.h,
            .depth = 1,
            .array_size = 1,
            .last_level = 0,
            .nr_samples = 0,
            .flags = 0,
        };
        struct stream_renderer_box box = {0, 0, 0, d.w, d.h, 1};
        struct iovec srcIov = {src.data(), src.size()};
        expect(createRes(&args, &srcIov, 1) == 0, tag + ": resource_create");
        expect(writeIov(d.handle, 0, 0, 0, 0, &box, 0, &srcIov, 1) == 0,
               tag + ": transfer_write_iov");
        expect(avoRead(d.handle, dst, allocBytes) == 0, tag + ": avo_read_color_buffer");

        size_t activeMismatches = 0;
        size_t padTouched = 0;
        for (uint32_t y = 0; y < d.h; ++y) {
            for (uint32_t x = 0; x < d.w; ++x) {
                if (dst[y * d.yStride + x] != samplePattern(0, x, y)) activeMismatches++;
            }
            for (uint32_t x = d.w; x < d.yStride; ++x) {
                if (dst[y * d.yStride + x] != 0xcc) padTouched++;
            }
        }
        for (uint32_t p = 1; p <= 2; ++p) {
            const size_t base = (p == 1) ? ySize : (ySize + cSize);
            for (uint32_t y = 0; y < d.h / 2; ++y) {
                for (uint32_t x = 0; x < d.w / 2; ++x) {
                    if (dst[base + y * d.cStride + x] != samplePattern(p, x, y)) {
                        activeMismatches++;
                    }
                }
                for (uint32_t x = d.w / 2; x < d.cStride; ++x) {
                    if (dst[base + y * d.cStride + x] != 0xcc) padTouched++;
                }
            }
        }
        expect(activeMismatches == 0,
               tag + ": active pixels mismatch=" + std::to_string(activeMismatches));
        expect(padTouched == 0,
               tag + ": padding canary overwritten=" + std::to_string(padTouched));

        avoForget(dst);
        unrefRes(d.handle);
        std::free(rawDst);
    }

    teardown();
}

}  // namespace

int main(int argc, char** argv) {
    testUnitLayouts();
    if (argc >= 2) {
        testGpuRoundTrip(argv[1]);
    }
    if (failures == 0) {
        std::printf("ok   YV12 Vulkan row-stride layouts and GPU round-trip (1918x1080, 720x1280, 854x480)\n");
    }
    return failures ? 1 : 0;
}
