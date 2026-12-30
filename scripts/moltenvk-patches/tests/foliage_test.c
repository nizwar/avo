// Draws leaves in the wind the way Unreal Engine 4 games do, on the MoltenVK
// given: first their depth, then their colour only where the depth is equal,
// with two vertex shaders that work out the same position (`invariant
// gl_Position`) but are written differently. Every pixel the depth pass
// covers must get its colour; one that does not is a black hole.
//
//   foliage_test <libMoltenVK.dylib> <depth.vert.spv> <colour.vert.spv> <colour.frag.spv>
//
// Prints the device's pipeline cache UUID, then the holes and the covered
// pixels of all frames; exits 1 with holes, 2 when the test itself could not
// run.
#include <dlfcn.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>

enum { SIZE = 512, LEAVES = 24 * 24, FRAMES = 60 };

static PFN_vkGetInstanceProcAddr get_instance_proc;
static VkInstance instance;
static VkPhysicalDevice physical;
static VkDevice device;

#define VK(name) ((PFN_##name)get_instance_proc(instance, #name))
#define CHECK(call) do { VkResult r_ = (call); if (r_ != VK_SUCCESS) { fprintf(stderr, "%s: %d\n", #call, r_); exit(2); } } while (0)

struct push { float clip[16], model[16], wind[4], bend[4]; };

static uint32_t memory_type(uint32_t bits, VkMemoryPropertyFlags wanted) {
    VkPhysicalDeviceMemoryProperties memory;
    VK(vkGetPhysicalDeviceMemoryProperties)(physical, &memory);
    for (uint32_t i = 0; i < memory.memoryTypeCount; i++) {
        if ((bits & (1u << i)) && (memory.memoryTypes[i].propertyFlags & wanted) == wanted) return i;
    }
    fprintf(stderr, "no memory type\n");
    exit(2);
}

static VkDeviceMemory allocate(VkMemoryRequirements needs, VkMemoryPropertyFlags wanted) {
    VkDeviceMemory memory;
    CHECK(VK(vkAllocateMemory)(device, &(VkMemoryAllocateInfo){
        .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = needs.size,
        .memoryTypeIndex = memory_type(needs.memoryTypeBits, wanted) }, NULL, &memory));
    return memory;
}

static VkShaderModule shader(const char *path) {
    FILE *file = fopen(path, "rb");
    if (!file) { perror(path); exit(2); }
    fseek(file, 0, SEEK_END);
    long size = ftell(file);
    rewind(file);
    uint32_t *code = malloc((size_t)size);
    if (!code || fread(code, 1, (size_t)size, file) != (size_t)size) { fprintf(stderr, "%s: unreadable\n", path); exit(2); }
    fclose(file);
    VkShaderModule module;
    CHECK(VK(vkCreateShaderModule)(device, &(VkShaderModuleCreateInfo){
        .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = (size_t)size, .pCode = code }, NULL, &module));
    free(code);
    return module;
}

static VkImageView target(VkFormat format, VkImageUsageFlags usage, VkImageAspectFlags aspect, VkImage *image) {
    CHECK(VK(vkCreateImage)(device, &(VkImageCreateInfo){
        .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D, .format = format,
        .extent = { SIZE, SIZE, 1 }, .mipLevels = 1, .arrayLayers = 1, .samples = VK_SAMPLE_COUNT_1_BIT, .usage = usage }, NULL, image));
    VkMemoryRequirements needs;
    VK(vkGetImageMemoryRequirements)(device, *image, &needs);
    CHECK(VK(vkBindImageMemory)(device, *image, allocate(needs, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT), 0));
    VkImageView view;
    CHECK(VK(vkCreateImageView)(device, &(VkImageViewCreateInfo){
        .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = *image, .viewType = VK_IMAGE_VIEW_TYPE_2D, .format = format,
        .subresourceRange = { aspect, 0, 1, 0, 1 } }, NULL, &view));
    return view;
}

// `fragment` null: depth only. The colour pass draws where the depth is equal and leaves it.
static VkPipeline pipeline(VkPipelineLayout layout, VkRenderPass pass, VkShaderModule vertex, VkShaderModule fragment) {
    VkPipelineShaderStageCreateInfo stages[] = {
        { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_VERTEX_BIT, .module = vertex, .pName = "main" },
        { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_FRAGMENT_BIT, .module = fragment, .pName = "main" } };
    VkPipelineColorBlendAttachmentState blend = { .colorWriteMask = fragment ? 0xf : 0 };
    VkGraphicsPipelineCreateInfo info = {
        .sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO, .stageCount = fragment ? 2 : 1, .pStages = stages,
        .pVertexInputState = &(VkPipelineVertexInputStateCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO },
        .pInputAssemblyState = &(VkPipelineInputAssemblyStateCreateInfo){
            .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST },
        .pViewportState = &(VkPipelineViewportStateCreateInfo){
            .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, .viewportCount = 1, .scissorCount = 1,
            .pViewports = &(VkViewport){ 0, 0, SIZE, SIZE, 0, 1 }, .pScissors = &(VkRect2D){ { 0, 0 }, { SIZE, SIZE } } },
        .pRasterizationState = &(VkPipelineRasterizationStateCreateInfo){
            .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO, .polygonMode = VK_POLYGON_MODE_FILL, .lineWidth = 1 },
        .pMultisampleState = &(VkPipelineMultisampleStateCreateInfo){
            .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT },
        .pDepthStencilState = &(VkPipelineDepthStencilStateCreateInfo){
            .sType = VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO, .depthTestEnable = VK_TRUE,
            .depthWriteEnable = !fragment, .depthCompareOp = fragment ? VK_COMPARE_OP_EQUAL : VK_COMPARE_OP_LESS },
        .pColorBlendState = &(VkPipelineColorBlendStateCreateInfo){
            .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, .attachmentCount = 1, .pAttachments = &blend },
        .layout = layout, .renderPass = pass };
    VkPipeline result;
    CHECK(VK(vkCreateGraphicsPipelines)(device, VK_NULL_HANDLE, 1, &info, NULL, &result));
    return result;
}

static struct push frame_push(int frame) {
    float t = (float)frame * 0.37f, c = cosf(0.31f), s = sinf(0.31f);
    return (struct push){
        .clip = { 0.93f, 0.011f, 0.003f, 0.017f,  -0.013f, 0.97f, 0.007f, 0.023f,  0.031f, 0.019f, 0.71f, 0.37f,  0.007f, -0.011f, 0.13f, 1.07f },
        .model = { c, 0, s * 0.3f, 0,  0, 1, 0.07f, 0,  -s * 0.3f, 0, c, 0,  0.0123f, 0.0077f, 0.0191f, 1 },
        .wind = { 0.0137f, 0.0071f, 0.0113f, t }, .bend = { 1.71f, 2.39f, 0.83f, 0 } };
}

int main(int argc, char **argv) {
    if (argc != 5) { fprintf(stderr, "usage: %s libMoltenVK.dylib depth.vert.spv colour.vert.spv colour.frag.spv\n", argv[0]); return 2; }
    void *library = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!library) { fprintf(stderr, "%s\n", dlerror()); return 2; }
    get_instance_proc = (PFN_vkGetInstanceProcAddr)dlsym(library, "vkGetInstanceProcAddr");

    CHECK(((PFN_vkCreateInstance)get_instance_proc(NULL, "vkCreateInstance"))(&(VkInstanceCreateInfo){
        .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .pApplicationInfo = &(VkApplicationInfo){ .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_1 } }, NULL, &instance));
    uint32_t count = 1;
    VK(vkEnumeratePhysicalDevices)(instance, &count, &physical);
    if (count == 0) { fprintf(stderr, "no GPU\n"); return 2; }
    // Which MoltenVK writes and takes apps' cached shaders (0002).
    VkPhysicalDeviceProperties properties;
    VK(vkGetPhysicalDeviceProperties)(physical, &properties);
    printf("pipeline cache UUID ");
    for (uint32_t i = 0; i < VK_UUID_SIZE; i++) printf("%02x", properties.pipelineCacheUUID[i]);
    printf("\n");
    CHECK(VK(vkCreateDevice)(physical, &(VkDeviceCreateInfo){
        .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .queueCreateInfoCount = 1,
        .pQueueCreateInfos = &(VkDeviceQueueCreateInfo){
            .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &(float){ 1 } } }, NULL, &device));
    VkQueue queue;
    VK(vkGetDeviceQueue)(device, 0, 0, &queue);

    VkImage colour, depth;
    VkImageView views[2];
    views[0] = target(VK_FORMAT_R8G8B8A8_UNORM, VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT, VK_IMAGE_ASPECT_COLOR_BIT, &colour);
    views[1] = target(VK_FORMAT_D32_SFLOAT, VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT, VK_IMAGE_ASPECT_DEPTH_BIT, &depth);
    VkRenderPass pass;
    VkAttachmentDescription attachments[] = {
        { .format = VK_FORMAT_R8G8B8A8_UNORM, .samples = VK_SAMPLE_COUNT_1_BIT, .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR,
          .storeOp = VK_ATTACHMENT_STORE_OP_STORE, .finalLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL },
        { .format = VK_FORMAT_D32_SFLOAT, .samples = VK_SAMPLE_COUNT_1_BIT, .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR,
          .storeOp = VK_ATTACHMENT_STORE_OP_STORE, .finalLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL } };
    VkSubpassDescription subpass = {
        .pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS, .colorAttachmentCount = 1,
        .pColorAttachments = &(VkAttachmentReference){ 0, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL },
        .pDepthStencilAttachment = &(VkAttachmentReference){ 1, VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL } };
    CHECK(VK(vkCreateRenderPass)(device, &(VkRenderPassCreateInfo){
        .sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO, .attachmentCount = 2, .pAttachments = attachments,
        .subpassCount = 1, .pSubpasses = &subpass }, NULL, &pass));
    VkFramebuffer framebuffer;
    CHECK(VK(vkCreateFramebuffer)(device, &(VkFramebufferCreateInfo){
        .sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO, .renderPass = pass, .attachmentCount = 2, .pAttachments = views,
        .width = SIZE, .height = SIZE, .layers = 1 }, NULL, &framebuffer));

    VkPipelineLayout layout;
    CHECK(VK(vkCreatePipelineLayout)(device, &(VkPipelineLayoutCreateInfo){
        .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, .pushConstantRangeCount = 1,
        .pPushConstantRanges = &(VkPushConstantRange){ VK_SHADER_STAGE_VERTEX_BIT, 0, sizeof(struct push) } }, NULL, &layout));
    VkPipeline depth_pass = pipeline(layout, pass, shader(argv[2]), VK_NULL_HANDLE);
    VkPipeline colour_pass = pipeline(layout, pass, shader(argv[3]), shader(argv[4]));

    // The colour, then the depth.
    const VkDeviceSize plane = SIZE * SIZE * 4;
    VkBuffer buffer;
    CHECK(VK(vkCreateBuffer)(device, &(VkBufferCreateInfo){
        .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = plane * 2, .usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT }, NULL, &buffer));
    VkMemoryRequirements needs;
    VK(vkGetBufferMemoryRequirements)(device, buffer, &needs);
    VkDeviceMemory memory = allocate(needs, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
    CHECK(VK(vkBindBufferMemory)(device, buffer, memory, 0));
    uint32_t *pixels;
    CHECK(VK(vkMapMemory)(device, memory, 0, VK_WHOLE_SIZE, 0, (void **)&pixels));
    const float *depths = (const float *)(pixels + SIZE * SIZE);

    VkCommandPool pool;
    CHECK(VK(vkCreateCommandPool)(device, &(VkCommandPoolCreateInfo){
        .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT }, NULL, &pool));
    VkCommandBuffer commands;
    CHECK(VK(vkAllocateCommandBuffers)(device, &(VkCommandBufferAllocateInfo){
        .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = pool, .commandBufferCount = 1 }, &commands));

    long covered = 0, holes = 0;
    for (int frame = 0; frame < FRAMES; frame++) {
        struct push push = frame_push(frame);
        CHECK(VK(vkBeginCommandBuffer)(commands, &(VkCommandBufferBeginInfo){ .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO }));
        VkClearValue clears[2] = { { .color = { .float32 = { 0, 0, 0, 1 } } }, { .depthStencil = { 1, 0 } } };
        VK(vkCmdBeginRenderPass)(commands, &(VkRenderPassBeginInfo){
            .sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO, .renderPass = pass, .framebuffer = framebuffer,
            .renderArea = { { 0, 0 }, { SIZE, SIZE } }, .clearValueCount = 2, .pClearValues = clears }, VK_SUBPASS_CONTENTS_INLINE);
        VK(vkCmdPushConstants)(commands, layout, VK_SHADER_STAGE_VERTEX_BIT, 0, sizeof push, &push);
        VK(vkCmdBindPipeline)(commands, VK_PIPELINE_BIND_POINT_GRAPHICS, depth_pass);
        VK(vkCmdDraw)(commands, LEAVES * 3, 1, 0, 0);
        VK(vkCmdBindPipeline)(commands, VK_PIPELINE_BIND_POINT_GRAPHICS, colour_pass);
        VK(vkCmdDraw)(commands, LEAVES * 3, 1, 0, 0);
        VK(vkCmdEndRenderPass)(commands);
        VkBufferImageCopy copy = { .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 }, .imageExtent = { SIZE, SIZE, 1 } };
        VK(vkCmdCopyImageToBuffer)(commands, colour, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, buffer, 1, &copy);
        copy.bufferOffset = plane;
        copy.imageSubresource.aspectMask = VK_IMAGE_ASPECT_DEPTH_BIT;
        VK(vkCmdCopyImageToBuffer)(commands, depth, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, buffer, 1, &copy);
        CHECK(VK(vkEndCommandBuffer)(commands));
        CHECK(VK(vkQueueSubmit)(queue, 1, &(VkSubmitInfo){
            .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &commands }, VK_NULL_HANDLE));
        CHECK(VK(vkQueueWaitIdle)(queue));
        for (int i = 0; i < SIZE * SIZE; i++) {
            if (depths[i] >= 1) continue;
            covered++;
            if ((pixels[i] & 0xffffff) == 0) holes++;
        }
    }
    printf("%ld of %ld leaf pixels are holes\n", holes, covered);
    if (covered == 0) return 2;
    return holes > 0;
}
