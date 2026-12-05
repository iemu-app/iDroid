// SPDX-License-Identifier: Apache-2.0
// libarm32probe.so, the armeabi-v7a library of AndariumArm32Probe (Native.java). gles() and vulkan() answer
// "pass DETAIL" or "fail DETAIL".
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <jni.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <vulkan/vulkan.h>

static jstring answer(JNIEnv *env, int ok, const char *format, ...) {
    char text[1024];
    int used = snprintf(text, sizeof text, "%s ", ok ? "pass" : "fail");
    va_list arguments;
    va_start(arguments, format);
    vsnprintf(text + used, sizeof text - (size_t)used, format, arguments);
    va_end(arguments);
    return env->NewStringUTF(text);
}

extern "C" JNIEXPORT jint JNICALL Java_org_example_andarium_arm32probe_Native_pointerSize(JNIEnv *env, jclass type) {
    (void)env, (void)type;
    return (jint)sizeof(void *);
}

// 64-bit multiplication, division and shifts, which a 32-bit ABI spreads over register pairs and helper calls;
// Native.mixInJava is the same computation.
extern "C" JNIEXPORT jlong JNICALL Java_org_example_andarium_arm32probe_Native_mix(JNIEnv *env, jclass type, jlong a,
                                                                                 jint b) {
    (void)env, (void)type;
    uint64_t x = (uint64_t)a * 6364136223846793005ull + (uint64_t)(int64_t)b;
    int64_t q = (int64_t)x / (int64_t)(b | 1);
    return (jlong)(x ^ (uint64_t)q ^ (x >> 17));
}

// Floating-point arguments and a double result, which armeabi-v7a passes in core registers (softfp).
extern "C" JNIEXPORT jdouble JNICALL Java_org_example_andarium_arm32probe_Native_scale(JNIEnv *env, jclass type,
                                                                                      jdouble v, jfloat f, jint i) {
    (void)env, (void)type;
    return v * (double)f + (double)i;
}

// --- OpenGL ES ----------------------------------------------------------------------------------------------------

static int near(const GLubyte *pixel, int r, int g, int b, int a) {
    const int want[4] = {r, g, b, a};
    for (int i = 0; i < 4; ++i) {
        int difference = (int)pixel[i] - want[i];
        if (difference < -2 || difference > 2) return 0;
    }
    return 1;
}

static GLuint compile(GLenum kind, const char *source) {
    GLuint shader = glCreateShader(kind);
    glShaderSource(shader, 1, &source, NULL);
    glCompileShader(shader);
    GLint ok = GL_FALSE;
    glGetShaderiv(shader, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        glDeleteShader(shader);
        return 0;
    }
    return shader;
}

// Clears a 16x16 pbuffer to (0.25, 0.5, 0.75, 1), reads a pixel, draws a triangle that covers it in (1, 0, 0.5, 1)
// with a shader program and reads the pixel again.
static jstring render(JNIEnv *env) {
    const char *renderer = (const char *)glGetString(GL_RENDERER);
    const char *version = (const char *)glGetString(GL_VERSION);
    GLubyte cleared[4] = {0}, drawn[4] = {0};
    glViewport(0, 0, 16, 16);
    glClearColor(0.25f, 0.5f, 0.75f, 1.0f);
    glClear(GL_COLOR_BUFFER_BIT);
    glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, cleared);

    GLuint vertex = compile(GL_VERTEX_SHADER, "attribute vec2 p;\n"
                                              "void main() { gl_Position = vec4(p, 0.0, 1.0); }\n");
    GLuint fragment = compile(GL_FRAGMENT_SHADER, "precision mediump float;\n"
                                                  "uniform vec4 c;\n"
                                                  "void main() { gl_FragColor = c; }\n");
    GLuint program = glCreateProgram();
    GLint linked = GL_FALSE;
    if (vertex && fragment) {
        glAttachShader(program, vertex);
        glAttachShader(program, fragment);
        glBindAttribLocation(program, 0, "p");
        glLinkProgram(program);
        glGetProgramiv(program, GL_LINK_STATUS, &linked);
    }
    if (linked) {
        static const GLfloat triangle[] = {-1.0f, -1.0f, 3.0f, -1.0f, -1.0f, 3.0f};
        glUseProgram(program);
        glUniform4f(glGetUniformLocation(program, "c"), 1.0f, 0.0f, 0.5f, 1.0f);
        glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, triangle);
        glEnableVertexAttribArray(0);
        glDrawArrays(GL_TRIANGLES, 0, 3);
        glReadPixels(8, 8, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, drawn);
    }
    GLenum error = glGetError();
    glDeleteProgram(program);
    if (vertex) glDeleteShader(vertex);
    if (fragment) glDeleteShader(fragment);
    int ok = linked && error == GL_NO_ERROR && near(cleared, 64, 128, 191, 255) && near(drawn, 255, 0, 128, 255);
    return answer(env, ok, "renderer=%s; version=%s; clear=%d,%d,%d,%d; draw=%d,%d,%d,%d; shaders=%s; error=0x%x",
                  renderer ? renderer : "?", version ? version : "?", cleared[0], cleared[1], cleared[2], cleared[3],
                  drawn[0], drawn[1], drawn[2], drawn[3], linked ? "linked" : "failed", error);
}

extern "C" JNIEXPORT jstring JNICALL Java_org_example_andarium_arm32probe_Native_gles(JNIEnv *env, jclass type) {
    (void)type;
    EGLDisplay display = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    EGLint major = 0, minor = 0;
    if (display == EGL_NO_DISPLAY || !eglInitialize(display, &major, &minor)) {
        return answer(env, 0, "eglInitialize: 0x%x", eglGetError());
    }
    static const EGLint config_attributes[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE,
                                               EGL_OPENGL_ES2_BIT, EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8,
                                               EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8, EGL_NONE};
    EGLConfig config;
    EGLint configs = 0;
    if (!eglChooseConfig(display, config_attributes, &config, 1, &configs) || configs < 1) {
        return answer(env, 0, "EGL %d.%d: no RGBA8888 pbuffer configuration for ES 2 (0x%x)", major, minor,
                      eglGetError());
    }
    static const EGLint surface_attributes[] = {EGL_WIDTH, 16, EGL_HEIGHT, 16, EGL_NONE};
    EGLSurface surface = eglCreatePbufferSurface(display, config, surface_attributes);
    if (surface == EGL_NO_SURFACE) return answer(env, 0, "eglCreatePbufferSurface: 0x%x", eglGetError());
    static const EGLint context_attributes[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    EGLContext context = eglCreateContext(display, config, EGL_NO_CONTEXT, context_attributes);
    jstring result;
    if (context == EGL_NO_CONTEXT) {
        result = answer(env, 0, "eglCreateContext: 0x%x", eglGetError());
    } else if (!eglMakeCurrent(display, surface, surface, context)) {
        result = answer(env, 0, "eglMakeCurrent: 0x%x", eglGetError());
    } else {
        result = render(env);
        eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
    }
    if (context != EGL_NO_CONTEXT) eglDestroyContext(display, context);
    eglDestroySurface(display, surface);
    return result;
}

// --- Vulkan -------------------------------------------------------------------------------------------------------

struct vulkan {
    VkInstance instance;
    VkPhysicalDevice physical;
    VkDevice device;
    VkBuffer buffer;
    VkDeviceMemory memory;
    VkCommandPool pool;
    VkFence fence;
};

static void release(struct vulkan *v) {
    if (v->device != VK_NULL_HANDLE) {
        vkDeviceWaitIdle(v->device);
        if (v->fence != VK_NULL_HANDLE) vkDestroyFence(v->device, v->fence, NULL);
        if (v->pool != VK_NULL_HANDLE) vkDestroyCommandPool(v->device, v->pool, NULL);
        if (v->buffer != VK_NULL_HANDLE) vkDestroyBuffer(v->device, v->buffer, NULL);
        if (v->memory != VK_NULL_HANDLE) vkFreeMemory(v->device, v->memory, NULL);
        vkDestroyDevice(v->device, NULL);
    }
    if (v->instance != VK_NULL_HANDLE) vkDestroyInstance(v->instance, NULL);
}

// Fills a host-visible buffer of 256 bytes with vkCmdFillBuffer on the device's first queue and reads it back.
// Returns NULL when the words read back are the ones written, or what failed.
static const char *fill(struct vulkan *v, uint32_t family, char *why, size_t size) {
    const VkDeviceSize bytes = 256;
    const uint32_t word = 0xa5c3e10fu;
    VkBufferCreateInfo buffer_info = {.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
                                      .size = bytes,
                                      .usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                                      .sharingMode = VK_SHARING_MODE_EXCLUSIVE};
    VkResult r = vkCreateBuffer(v->device, &buffer_info, NULL, &v->buffer);
    if (r != VK_SUCCESS) return snprintf(why, size, "vkCreateBuffer: %d", r), why;
    VkMemoryRequirements needs;
    vkGetBufferMemoryRequirements(v->device, v->buffer, &needs);
    VkPhysicalDeviceMemoryProperties memory;
    vkGetPhysicalDeviceMemoryProperties(v->physical, &memory);
    const VkMemoryPropertyFlags host = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    uint32_t chosen = UINT32_MAX;
    for (uint32_t i = 0; i < memory.memoryTypeCount && chosen == UINT32_MAX; ++i) {
        if ((needs.memoryTypeBits & (1u << i)) && (memory.memoryTypes[i].propertyFlags & host) == host) chosen = i;
    }
    if (chosen == UINT32_MAX) return snprintf(why, size, "no host-visible coherent memory type"), why;
    VkMemoryAllocateInfo allocation = {.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
                                       .allocationSize = needs.size,
                                       .memoryTypeIndex = chosen};
    if ((r = vkAllocateMemory(v->device, &allocation, NULL, &v->memory)) != VK_SUCCESS ||
        (r = vkBindBufferMemory(v->device, v->buffer, v->memory, 0)) != VK_SUCCESS) {
        return snprintf(why, size, "memory: %d", r), why;
    }
    uint32_t *words = NULL;
    if ((r = vkMapMemory(v->device, v->memory, 0, bytes, 0, (void **)&words)) != VK_SUCCESS) {
        return snprintf(why, size, "vkMapMemory: %d", r), why;
    }
    memset(words, 0, (size_t)bytes);

    VkCommandPoolCreateInfo pool_info = {.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
                                         .queueFamilyIndex = family};
    VkCommandBuffer commands = VK_NULL_HANDLE;
    VkCommandBufferAllocateInfo commands_info = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
                                                 .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
                                                 .commandBufferCount = 1};
    VkCommandBufferBeginInfo begin = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
                                      .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT};
    VkFenceCreateInfo fence_info = {.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO};
    if ((r = vkCreateCommandPool(v->device, &pool_info, NULL, &v->pool)) != VK_SUCCESS ||
        (commands_info.commandPool = v->pool,
         r = vkAllocateCommandBuffers(v->device, &commands_info, &commands)) != VK_SUCCESS ||
        (r = vkBeginCommandBuffer(commands, &begin)) != VK_SUCCESS) {
        return snprintf(why, size, "command buffer: %d", r), why;
    }
    vkCmdFillBuffer(commands, v->buffer, 0, bytes, word);
    VkBufferMemoryBarrier barrier = {.sType = VK_STRUCTURE_TYPE_BUFFER_MEMORY_BARRIER,
                                     .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT,
                                     .dstAccessMask = VK_ACCESS_HOST_READ_BIT,
                                     .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
                                     .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
                                     .buffer = v->buffer,
                                     .size = VK_WHOLE_SIZE};
    vkCmdPipelineBarrier(commands, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_HOST_BIT, 0, 0, NULL, 1,
                         &barrier, 0, NULL);
    VkQueue queue;
    vkGetDeviceQueue(v->device, family, 0, &queue);
    VkSubmitInfo submit = {.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1,
                           .pCommandBuffers = &commands};
    if ((r = vkEndCommandBuffer(commands)) != VK_SUCCESS ||
        (r = vkCreateFence(v->device, &fence_info, NULL, &v->fence)) != VK_SUCCESS ||
        (r = vkQueueSubmit(queue, 1, &submit, v->fence)) != VK_SUCCESS) {
        return snprintf(why, size, "submit: %d", r), why;
    }
    if ((r = vkWaitForFences(v->device, 1, &v->fence, VK_TRUE, 10ull * 1000 * 1000 * 1000)) != VK_SUCCESS) {
        return snprintf(why, size, "vkWaitForFences: %d", r), why;
    }
    uint32_t wrong = 0;
    for (VkDeviceSize i = 0; i < bytes / 4; ++i) wrong += words[i] != word;
    vkUnmapMemory(v->device, v->memory);
    if (wrong) return snprintf(why, size, "%u of %u words read back wrong", wrong, (unsigned)(bytes / 4)), why;
    return NULL;
}

extern "C" JNIEXPORT jstring JNICALL Java_org_example_andarium_arm32probe_Native_vulkan(JNIEnv *env, jclass type) {
    (void)type;
    struct vulkan v = {};
    VkApplicationInfo application = {.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
                                     .pApplicationName = "AndariumArm32Probe",
                                     .apiVersion = VK_API_VERSION_1_1};
    VkInstanceCreateInfo instance_info = {.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
                                          .pApplicationInfo = &application};
    VkResult r = vkCreateInstance(&instance_info, NULL, &v.instance);
    if (r != VK_SUCCESS) return answer(env, 0, "vkCreateInstance: %d", r);
    VkPhysicalDevice devices[8];
    uint32_t count = 8;
    r = vkEnumeratePhysicalDevices(v.instance, &count, devices);
    if ((r != VK_SUCCESS && r != VK_INCOMPLETE) || count == 0) {
        release(&v);
        return answer(env, 0, "vkEnumeratePhysicalDevices: %d, %u devices", r, count);
    }
    v.physical = devices[0];
    VkPhysicalDeviceProperties properties;
    vkGetPhysicalDeviceProperties(v.physical, &properties);
    VkQueueFamilyProperties families[16];
    uint32_t family_count = 16, family = UINT32_MAX;
    vkGetPhysicalDeviceQueueFamilyProperties(v.physical, &family_count, families);
    for (uint32_t i = 0; i < family_count && family == UINT32_MAX; ++i) {
        if (families[i].queueCount > 0 &&
            (families[i].queueFlags & (VK_QUEUE_GRAPHICS_BIT | VK_QUEUE_COMPUTE_BIT | VK_QUEUE_TRANSFER_BIT))) {
            family = i;
        }
    }
    char why[256];
    const char *problem = NULL;
    if (family == UINT32_MAX) {
        problem = "no queue family with transfers";
    } else {
        const float priority = 1.0f;
        VkDeviceQueueCreateInfo queue_info = {.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
                                              .queueFamilyIndex = family,
                                              .queueCount = 1,
                                              .pQueuePriorities = &priority};
        VkDeviceCreateInfo device_info = {.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
                                          .queueCreateInfoCount = 1,
                                          .pQueueCreateInfos = &queue_info};
        r = vkCreateDevice(v.physical, &device_info, NULL, &v.device);
        if (r != VK_SUCCESS) {
            v.device = VK_NULL_HANDLE;
            snprintf(why, sizeof why, "vkCreateDevice: %d", r);
            problem = why;
        } else {
            problem = fill(&v, family, why, sizeof why);
        }
    }
    jstring result = answer(env, problem == NULL, "device=%s; api=%u.%u.%u; driver=0x%x; devices=%u; fill=%s",
                            properties.deviceName, VK_API_VERSION_MAJOR(properties.apiVersion),
                            VK_API_VERSION_MINOR(properties.apiVersion), VK_API_VERSION_PATCH(properties.apiVersion),
                            properties.driverVersion, count, problem ? problem : "ok");
    release(&v);
    return result;
}
