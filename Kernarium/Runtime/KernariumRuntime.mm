// SPDX-License-Identifier: GPL-2.0-or-later

#include "KernariumRuntime.h"
#include "KernariumAdbChannel.hpp"
#if KERNARIUM_RUNTIME_ANDROID_GUEST
#include "KernariumAndroidRoot.hpp"
#include "KernariumAotRelease.hpp"
#include "KernariumCamera.hpp"
#endif
#include "KernariumConsoleInput.hpp"
#include "KernariumConsoleOutput.hpp"
#include "KernariumEngine.hpp"
#include "KernariumGpuHold.hpp"
#include "KernariumGuestTimeZone.hpp"
#include "KernariumHostFeatures.hpp"
#include "KernariumImageBoot.hpp"
#if DARWIN_UML_X86_64_USERSPACE_ONLY && DARWIN_UML_X86_64_JIT
#include "KernariumImageJitReservation.hpp"
#endif
#if KERNARIUM_RUNTIME_ANDROID_GUEST
#include "KernariumIdentity.hpp"
#endif
#include "KernariumKeyWake.hpp"
#include "KernariumMemoryPressure.hpp"
#include "KernariumNetworkMode.hpp"
#include "KernariumLocation.hpp"
#include "KernariumRestartLoop.hpp"
#include "KernariumSettle.hpp"
#include "KernariumStatistics.hpp"
#include "KernariumStylus.hpp"
#include "KernariumVcpuQos.hpp"
#include "guest_end.hpp"
#if KERNARIUM_AUTOMATION_HARNESS
#include "KernariumHarness.hpp"
#endif
#if KERNARIUM_AUTOMATION_ADB_AUTH
#include "KernariumAdbAuthorization.hpp"
#endif
#if KERNARIUM_SIMULATOR_AUDIO_OUTPUT
#include "KernariumAudioOutput.hpp"
#endif

#include "audio/audio_background.hpp"
#include "audio/audio_session.hpp"
#include "audio/in_process_service.hpp"
#include "audio/microphone_switch.hpp"
#include "platform/background_figures.hpp"
#include "platform/host_environment.hpp"
#include "platform/microphone_authorization.hpp"
#include "video/in_process_service.hpp"
#include "video/video_frames.hpp"
#include "video/video_picture_index.hpp"
#include "video/virtio_video_device.hpp"
#include "video/virtio_video_encoder_device.hpp"
#include "audio_codec/protocol.hpp"
#include "audio_codec/service.hpp"
#include "network/guest_sockets/guest_socket_open.hpp"
#include "network/host_sockets/port_forwards.hpp"
#include "vsock/in_process_service.hpp"
#include "vsock/protocol.hpp"
#include "audio/protocol.hpp"
#include "battery/in_process_service.hpp"
#include "battery/protocol.hpp"
#if KERNARIUM_RUNTIME_ANDROID_GUEST
#include "camera/background_video.hpp"
#include "camera/in_process_service.hpp"
#endif
#include "console/in_process_service.hpp"
#include "console/protocol.hpp"
#include "gnss/in_process_service.hpp"
#include "gnss/protocol.hpp"
#include "gpu/display_layers.hpp"
#include "gpu/frame_tap.hpp"
#include "gpu/held_layer_reader.hpp"
#include "gpu/in_process_service.hpp"
#include "gpu/native_display.hpp"
#include "gpu/protocol.hpp"
#include "input/virtio/hardware_input.hpp"
#include "input/virtio/hardware_input_run.hpp"
#include "input/virtio/registration_summary.hpp"
#include "input/virtio/in_process_service.hpp"
#include "input/virtio/touchscreen.hpp"
#include "block/android_boot.hpp"
#include "block/boot_readahead.hpp"
#include "block/unpacked_files.hpp"
#include "block/boot_initramfs.hpp"
#include "block/image_data_disk.hpp"
#include "block/ubd_path.hpp"
#include "gpu_budget_plan.hpp"
#include "options.hpp"
#include "start_descriptors.hpp"
#include "start_refusal.hpp"
#include "runtime/execution_engine.hpp"
#if DARWIN_UML_X86_64_USERSPACE_ONLY
#include "runtime/context.hpp"
#endif
#include "runtime/guest_hold_participant.hpp"
#include "runtime/guest_memory_budget.hpp"
#include "runtime/memory_pressure_response.hpp"
#include "runtime/session_record.hpp"
#include "uml/emulator.h"
#if !KERNARIUM_RUNTIME_ANDROID_GUEST
#include "uml_slirp_net.h"
#endif

#import <Foundation/Foundation.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <climits>
#include <cmath>
#include <condition_variable>
#include <cctype>
#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <filesystem>
#include <memory>
#include <mutex>
#include <new>
#include <optional>
#include <pthread.h>
#include <signal.h>
#include <span>
#include <stdexcept>
#include <string>
#include <string_view>
#include <system_error>
#include <dlfcn.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <malloc/malloc.h>
#include <map>
#include <sys/resource.h>
#include <sys/socket.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <thread>
#include <unistd.h>
#include <utility>
#include <vector>

extern "C" {
extern const unsigned char uml_elf_start[]
    __asm("section$start$__TEXT$__uml_elf");
extern const unsigned char uml_elf_end[]
    __asm("section$end$__TEXT$__uml_elf");
#if !KERNARIUM_RUNTIME_ANDROID_GUEST
/* The accepted aarch64 boot base archive and the generic per-run /init
 * (tools/rootfs/boot-ramdisk), linked in beside the kernel. */
extern const unsigned char uml_boot_base_start[]
    __asm("section$start$__TEXT$__uml_boot_base");
extern const unsigned char uml_boot_base_end[]
    __asm("section$end$__TEXT$__uml_boot_base");
extern const unsigned char uml_boot_init_start[]
    __asm("section$start$__TEXT$__uml_boot_init");
extern const unsigned char uml_boot_init_end[]
    __asm("section$end$__TEXT$__uml_boot_init");
#endif
}

namespace {

[[noreturn]] void guestTimerMaskFailure() noexcept
{
    static constexpr char message[] =
        "Kernarium: unable to isolate the UML timer signal\n";
    (void)::write(STDERR_FILENO, message, sizeof(message) - 1U);
    _exit(127);
}

void blockGuestTimer(sigset_t* previous) noexcept
{
    sigset_t blocked;
    if (sigemptyset(&blocked) != 0 ||
        sigaddset(&blocked, SIGALRM) != 0 ||
        ::pthread_sigmask(SIG_BLOCK, &blocked, previous) != 0)
        guestTimerMaskFailure();
}

class ScopedGuestTimerBlock final {
public:
    ScopedGuestTimerBlock() noexcept
    {
        blockGuestTimer(&previous_);
    }

    ~ScopedGuestTimerBlock()
    {
        if (::pthread_sigmask(SIG_SETMASK, &previous_, nullptr) != 0)
            guestTimerMaskFailure();
    }

    ScopedGuestTimerBlock(const ScopedGuestTimerBlock&) = delete;
    ScopedGuestTimerBlock& operator=(const ScopedGuestTimerBlock&) = delete;

private:
    sigset_t previous_ {};
};

std::atomic_bool runtimeActive;
/*
 * Each registration has its own mutex, and a call through a registered pointer
 * holds the mutex that registration's destructor takes, so the pointer stays
 * valid for that call. Sync, quiesce and resume can take seconds, so they
 * serialize on a lifecycle mutex of their own rather than stall a stop request
 * or main-thread touch and key input; the emulator registration takes both.
 * Console input can wait on a guest that stops reading, so it goes through a
 * registry of its own that no caller holds while it writes; see
 * kernarium::console::InputRegistry.
 */
std::mutex emulatorLifecycleMutex;
/* The emulator that runs, for a sync, which must not wait for the mutex above.
 * Process lifetime, like the callers it serves: a sync still pinned while the
 * process exits must not unpin a destroyed mutex. */
kernarium::settle::Gate& emulatorGate = *new kernarium::settle::Gate;
/* A held key repeats, so an ordinary key sends the guest one wake edge a second
 * at most. */
kernarium::input::KeyWakePolicy keyWakePolicy {std::chrono::seconds(1)};
std::mutex activeEmulatorMutex;
uml_emulator* activeEmulator;
std::mutex activeInputMutex;
uml::input::virtio::InProcessInputService* activeTouchscreen;
uml::input::virtio::Touchscreen touchscreenContacts;
uml::input::virtio::InProcessInputService* activeKeyboard;
/* The guest's stylus, for a run whose request asked for it (null otherwise).
 * Its encoder keeps no state. */
uml::input::virtio::InProcessInputService* activeStylus;
/* The way into the running guest's vsock device. Callers copy the pointer and
 * open their stream without the mutex, which an open can hold for seconds. */
std::mutex activeVsockMutex;
std::shared_ptr<uml::vsock::Endpoint> activeVsock;
/* The running guest's picture index, which a held display's video layers are
 * resolved in. */
std::mutex activeVideoPicturesMutex;
std::shared_ptr<const uml::video::VideoPictureIndex> activeVideoPictures;
/* The way into the running guest's GNSS receiver, if its flavour has one, and
 * the one receiver of its power events. The callback is called with its mutex
 * held, which is what makes clearing it wait for a call in progress. */
std::mutex activeGnssMutex;
std::shared_ptr<uml::gnss::Endpoint> activeGnss;
std::mutex locationCallbackMutex;
kernarium_runtime_location_receiver_callback locationCallback;
void* locationContext;
/* The way into the running Android guest's hardware keyboard, mouse and
 * pointer, if its flavour has them, with what the application asked of them
 * across the run's boots, and the one receiver of their status. The callback
 * is called with its mutex held, as the location receiver's is. */
uml::input::virtio::HardwareInputRun hardwareInputRun;
std::mutex inputStatusCallbackMutex;
kernarium_runtime_input_status_callback inputStatusCallback;
void* inputStatusContext;
/* What the guest has registered, for the registration statuses. Guarded by the
 * same mutex, so the order the application hears them is the order they
 * happened in. */
uml::input::virtio::RegistrationSummary inputRegistrations;
/* The GPU service of the guest that runs, which the application's GPU hold
 * applies to. */
std::mutex activeGpuMutex;
uml::gpu::InProcessGpuService* activeGpu;
/* Longest a hold waits for a GPU request already running. The application
 * holds inside didEnterBackground, which iOS gives about five seconds. */
constexpr std::chrono::milliseconds gpuHoldBudget {1000};
/* Process lifetime, like the input callers it serves: the application's
 * terminal can still write while the process exits. */
kernarium::console::InputRegistry& consoleInputs =
    *new kernarium::console::InputRegistry;
/* What the application has told the runtime about the guest's life, which the
 * run loop reads between boots: a stop, a quiesce, the GPU hold. Process
 * lifetime, like the callers that reach it. */
kernarium::restart::Lifecycle& lifecycle = *new kernarium::restart::Lifecycle;
/* The raise of the vCPU carriers' quality of service the application last
 * asked for, and the overrides that carry it out. Process lifetime, like the
 * callers that reach it; a guest's end and a restart end the overrides, whose
 * threads are gone. */
kernarium::vcpu::QosRaise& vcpuQosRaise = *new kernarium::vcpu::QosRaise;
/* The run holds a callback that closes the raise when the guest reports its
 * shutdown (`VcpuQosForRun`); a boot opens the raise only while it does. */
std::atomic_bool vcpuQosGuestEndHooked;
/* The GPU hold the application last asked for (the lifecycle knows whether it
 * is asked for), applied to the guest's GPU service while a guest runs. A hold
 * asked for before the guest's GPU exists takes effect when it does. */
kernarium::gpu_hold::Gate<uml::gpu::InProcessGpuService>& gpuGate =
    *new kernarium::gpu_hold::Gate<uml::gpu::InProcessGpuService>(
        activeGpuMutex, activeGpu, lifecycle,
        kernarium::gpu_hold::Timing {gpuHoldBudget});
/* The one receiver of restart events, and the page-cache trimming the
 * application last asked for. The restarted guest's console is asked for the
 * latter to see whether it answers, so the question can never undo what the
 * application wants. */
std::mutex restartCallbackMutex;
kernarium_runtime_restart_callback restartCallback;
void* restartContext;
std::atomic_bool pageCacheTrimmingRequested;
/* How many times this launch's guest has restarted, for the statistics
 * readings: stored when a boot starts, with no guest running. */
std::atomic<std::uint32_t> bootIndex;

/* Runs with the receiver's mutex held, which is what makes clearing the
 * receiver wait for a call in progress. */
void publishRestart(std::uint32_t event, std::uint32_t restartCount)
{
    std::lock_guard lock(restartCallbackMutex);
    if (restartCallback != nullptr)
        restartCallback(restartContext, event, restartCount);
}

void publishLocationReceiver(bool powered)
{
    std::lock_guard lock(locationCallbackMutex);
    if (locationCallback != nullptr)
        locationCallback(locationContext, powered ? 1 : 0);
}

/* A guest that suspended itself, as Android does once its display is off,
 * takes none of the receiver's output until something wakes it, as a phone's
 * GNSS chip wakes its processor. The wake does nothing to a guest the host
 * quiesced. It can wait on the guest's console, so it leaves the device's
 * thread, and one wake in flight covers the periods that pass meanwhile. */
std::atomic_bool locationWakeInFlight;

void wakeGuestForLocation()
{
    if (locationWakeInFlight.exchange(true))
        return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        {
            std::lock_guard hold(emulatorLifecycleMutex);
            if (activeEmulator != nullptr)
                uml_emulator_wake(activeEmulator);
        }
        locationWakeInFlight.store(false);
    });
}

/* Calls the application's receiver of the input status with the mutex held. */
void callInputStatus(int status, bool on)
{
    if (inputStatusCallback != nullptr)
        inputStatusCallback(inputStatusContext, status, on ? 1 : 0);
}

[[nodiscard]] int registrationStatus(
    uml::input::virtio::RegistrationSummary::Group group) noexcept
{
    return group == uml::input::virtio::RegistrationSummary::Group::keyboard ?
        KERNARIUM_RUNTIME_INPUT_STATUS_KEYBOARD_REGISTERED :
        KERNARIUM_RUNTIME_INPUT_STATUS_POINTER_REGISTERED;
}

/* Android's lock lights and the pointer capture, and whether the guest has
 * registered its keyboard and its pointer, from the guest's side of the
 * hardware keyboard and mouse. */
void publishInputStatus(uml::input::virtio::HardwareStatus status, bool on)
{
    using uml::input::virtio::HardwareStatus;
    int published;
    switch (status) {
    case HardwareStatus::numLock:
        published = KERNARIUM_RUNTIME_INPUT_STATUS_NUM_LOCK;
        break;
    case HardwareStatus::capsLock:
        published = KERNARIUM_RUNTIME_INPUT_STATUS_CAPS_LOCK;
        break;
    case HardwareStatus::scrollLock:
        published = KERNARIUM_RUNTIME_INPUT_STATUS_SCROLL_LOCK;
        break;
    case HardwareStatus::pointerCapture:
        published = KERNARIUM_RUNTIME_INPUT_STATUS_POINTER_CAPTURE;
        break;
    case HardwareStatus::keyboardRegistered:
    case HardwareStatus::mouseRegistered:
    case HardwareStatus::pointerRegistered: {
        std::lock_guard lock(inputStatusCallbackMutex);
        if (const auto edge = inputRegistrations.update(status, on))
            callInputStatus(registrationStatus(edge->group), edge->on);
        return;
    }
    default:
        return;
    }
    std::lock_guard lock(inputStatusCallbackMutex);
    callInputStatus(published, on);
}

/* A boot of the guest has ended, whether it restarts or the run is over: the
 * guest registers nothing of the next until its drivers have probed, and the
 * application is told so. */
void publishRegistrationsLost()
{
    std::lock_guard lock(inputStatusCallbackMutex);
    for (const auto& edge : inputRegistrations.reset())
        callInputStatus(registrationStatus(edge.group), edge.on);
}

/* A key or a button going down, or a wheel step, wakes a guest that suspended
 * itself, as the keyboard and mouse of a phone with a display that is off do;
 * the key policy admits one wake edge a second, as a held key repeats. The
 * wake can wait on the guest's console, so it leaves the caller's thread. */
void wakeGuestForHardwareInput()
{
    if (!keyWakePolicy.shouldWake(
            false, true, std::chrono::steady_clock::now()))
        return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        std::lock_guard hold(emulatorLifecycleMutex);
        if (activeEmulator != nullptr)
            uml_emulator_wake(activeEmulator);
    });
}

/* A host socket written after its peer reset it would end the process with
 * SIGPIPE, and the library puts back the disposition it found after every run:
 * ignored here, before the first run, it is the one every later run returns
 * to. The user network marks its own sockets, and the console bridge its
 * socket, with SO_NOSIGPIPE; this covers the rest between two boots. */
void ignoreBrokenPipes() noexcept
{
    struct sigaction action {};
    action.sa_handler = SIG_IGN;
    sigemptyset(&action.sa_mask);
    if (sigaction(SIGPIPE, &action, nullptr) < 0)
        std::abort();
}

/* The Microphone setting lives as long as the process and a guest that starts
 * later follows it. It starts off, and creating it touches nothing: no
 * microphone is opened and no permission is asked until the application turns
 * it on and the system has granted access. */
/* The runtime's value of what the guest's recording gets. */
[[nodiscard]] constexpr int microphoneStateValue(
    uml::audio::MicrophoneSwitch::Capture capture) noexcept
{
    switch (capture) {
    case uml::audio::MicrophoneSwitch::Capture::idle:
        return KERNARIUM_RUNTIME_MICROPHONE_STATE_IDLE;
    case uml::audio::MicrophoneSwitch::Capture::recording:
        return KERNARIUM_RUNTIME_MICROPHONE_STATE_RECORDING;
    case uml::audio::MicrophoneSwitch::Capture::silenced:
        return KERNARIUM_RUNTIME_MICROPHONE_STATE_SILENCED;
    }
    return KERNARIUM_RUNTIME_MICROPHONE_STATE_IDLE;
}

const std::shared_ptr<uml::audio::MicrophoneSwitch>& microphoneSwitch()
{
    static const auto& instance = *new std::shared_ptr<uml::audio::MicrophoneSwitch>(
        std::make_shared<uml::audio::MicrophoneSwitch>(
            uml::platform::makeAppleMicrophoneAuthorization()));
    return instance;
}

/* The sound's mode and its activity channel live as long as the process too,
 * so a setting made between two boots, or before the first, reaches the device
 * of any boot. The output follows the mode from its first period. The hub is
 * also what the library's hold on a quiesced guest asks, through the one slot
 * the runtime has for it: the library's threads are stopped only at a moment
 * when the output holds no claim on the audio session. */
const std::shared_ptr<uml::audio::AudioBackground>& audioBackground()
{
    static const auto& instance = *[] {
        auto* const hub = new std::shared_ptr<uml::audio::AudioBackground>(
            std::make_shared<uml::audio::AudioBackground>());
        static const uml::runtime::GuestHoldParticipant participant {
            .context = hub->get(),
            .begin = [](void* context) noexcept {
                return static_cast<uml::audio::AudioBackground*>(context)->beginHold();
            },
            .settled = [](void* context) noexcept {
                return static_cast<const uml::audio::AudioBackground*>(context)->holdSettled();
            },
            .end = [](void* context) noexcept {
                static_cast<uml::audio::AudioBackground*>(context)->endHold();
            },
        };
        uml::runtime::set_guest_hold_participant(&participant);
        return hub;
    }();
    return instance;
}

static_assert(
    KERNARIUM_RUNTIME_AUDIO_EVENT_STARTED ==
        static_cast<int>(uml::audio::ActivityEvent::started) &&
    KERNARIUM_RUNTIME_AUDIO_EVENT_STOPPED ==
        static_cast<int>(uml::audio::ActivityEvent::stopped) &&
    KERNARIUM_RUNTIME_AUDIO_EVENT_RELEASED ==
        static_cast<int>(uml::audio::ActivityEvent::released) &&
    KERNARIUM_RUNTIME_AUDIO_EVENT_SILENT ==
        static_cast<int>(uml::audio::ActivityEvent::silent) &&
    KERNARIUM_RUNTIME_AUDIO_EVENT_SOUND ==
        static_cast<int>(uml::audio::ActivityEvent::sound));
static_assert(
    KERNARIUM_RUNTIME_AUDIO_BACKGROUND_FRONT ==
        static_cast<int>(uml::audio::BackgroundMode::front) &&
    KERNARIUM_RUNTIME_AUDIO_BACKGROUND_PAUSED ==
        static_cast<int>(uml::audio::BackgroundMode::paused) &&
    KERNARIUM_RUNTIME_AUDIO_BACKGROUND_MEDIA ==
        static_cast<int>(uml::audio::BackgroundMode::media));

#if KERNARIUM_RUNTIME_ANDROID_GUEST
/* The application's way to the camera: the one receiver of the camera state
 * and the rotation it states. They live as long as the process, so a device of
 * any boot, and a call that arrives between two boots, reach them. */
kernarium::camera::StateReceiver& cameraStateReceiver()
{
    static auto& instance = *new kernarium::camera::StateReceiver;
    return instance;
}

/* The camera mode of the run under way, which the application changes
 * (set_camera_mode). */
kernarium::camera::ModeControl& cameraModeControl()
{
    static auto& instance = *new kernarium::camera::ModeControl;
    return instance;
}

kernarium::camera::Rotation& cameraRotation()
{
    static auto& instance = *new kernarium::camera::Rotation;
    return instance;
}

/* The application's way to end the guest's camera video when it leaves the
 * foreground: the GPU hold (`runtimeSetGpuHold`) ends the video and waits for
 * the guest to stop it first. A device of any boot attaches to it. */
const std::shared_ptr<uml::camera::BackgroundVideo>& cameraBackgroundVideo()
{
    static const auto& instance = *new std::shared_ptr<uml::camera::BackgroundVideo>(
        std::make_shared<uml::camera::BackgroundVideo>());
    return instance;
}
#endif

/* The application's way to the host's response to the system's memory
 * pressure: the one receiver of its reports, which lives as long as the
 * process. The response reports to it through the observer installed with the
 * first callback, for every run after. */
kernarium::memory_pressure::Receiver& memoryPressureReceiver()
{
    static auto& instance = *new kernarium::memory_pressure::Receiver;
    return instance;
}

void publishConsoleOutput(const void* buffer, std::size_t length)
{
    kernarium::console::output().publish(buffer, length);
}

#if KERNARIUM_RUNTIME_ANDROID_GUEST
/* An Android guest's network is the host's (--network-mode) and it joins no
 * user network. */
class AppNetwork final {
public:
    [[nodiscard]] const uml_emulator_network_callbacks* callbacks() noexcept
    {
        return nullptr;
    }

    void resetLink() noexcept {}
};

/* The TCP port a launch asked adbd to listen on (KERNARIUM_ANDROID_ADB_TCP),
 * or 0 for none. */
unsigned adbTcpPort()
{
    return kernarium::adb::tcpPort(
        std::getenv(kernarium::adb::tcpVariable.data()));
}
#else
class AppNetwork final {
public:
    AppNetwork()
        : context_(uml_slirp_net_create())
    {
        if (context_ == nullptr)
            throw std::bad_alloc {};
        const char* forwarding = std::getenv("KERNARIUM_HOST_FORWARD");
        if (forwarding != nullptr && forwarding[0] != '\0') {
            const int error = uml_slirp_net_add_forward(context_, forwarding);
            if (error != 0) {
                uml_slirp_net_destroy(context_);
                context_ = nullptr;
                throw std::runtime_error(
                    "invalid Kernarium host-forward specification: " +
                    std::to_string(error));
            }
        }
    }

    ~AppNetwork()
    {
        if (context_ != nullptr) {
            uml_slirp_net_stop(context_);
            uml_slirp_net_destroy(context_);
        }
    }

    AppNetwork(const AppNetwork&) = delete;
    AppNetwork& operator=(const AppNetwork&) = delete;

    [[nodiscard]] const uml_emulator_network_callbacks* callbacks() noexcept
    {
        callbacks_ = {
            .struct_size = sizeof(uml_emulator_network_callbacks),
            .context = context_,
            .open = uml_slirp_net_open,
            .irq_fd = uml_slirp_net_irq_fd,
            .read = uml_slirp_net_read,
            .write = uml_slirp_net_write,
        };
        return &callbacks_;
    }

    /* The link goes down with the guest that used it: its connections end, as
     * they would if the cable were pulled, and a connection the guest never
     * closed does not keep the host side open for the next guest. The new link
     * is up at once, so the host forwards listen again while the next guest
     * boots; the guest's own open() then finds it open. The provider replays
     * the recorded forwards onto the new instance and keeps the descriptors
     * the guest's IRQ registration borrows. */
    void resetLink() noexcept
    {
        uml_slirp_net_stop(context_);
        unsigned char mac[6] {};
        unsigned int mtu {};
        const int opened = uml_slirp_net_open(context_, mac, &mtu);
        if (opened < 0) {
            std::fprintf(
                stderr,
                "Kernarium: unable to bring the user network up again: %d\n",
                opened);
        }
    }

    /* The hardware address the guest's eth0 has, in place of the provider's
     * default, from the guest's next open on. */
    [[nodiscard]] bool setEthernetAddress(
        const std::array<std::uint8_t, 6>& address) noexcept
    {
        return uml_slirp_net_set_mac(context_, address.data()) == 0;
    }

    [[nodiscard]] void* context() const noexcept { return context_; }

private:
    void* context_ {};
    uml_emulator_network_callbacks callbacks_ {};
};
#endif

#if !KERNARIUM_RUNTIME_ANDROID_GUEST
/* The user network whose counts the session record writes: the run's, from
 * when it exists to when it is destroyed. The record reads from its own
 * thread and from the end of a session, a signal handler included, so a
 * reader that is inside the provider holds the destruction back. A reader
 * announces itself (readers) and then looks for the context; the destructor
 * clears the context and then looks for readers. Each side must see the
 * other's first store, which only sequentially consistent ordering gives, so
 * the four operations carry it. */
struct PublishedNetwork final {
    std::atomic<void*> context {nullptr};
    std::atomic<int> readers {0};
};
PublishedNetwork publishedNetwork;

class NetworkRead final {
public:
    NetworkRead() noexcept
    {
        publishedNetwork.readers.fetch_add(1, std::memory_order_seq_cst);
        context = publishedNetwork.context.load(std::memory_order_seq_cst);
    }

    ~NetworkRead()
    {
        publishedNetwork.readers.fetch_sub(1, std::memory_order_release);
    }

    NetworkRead(const NetworkRead&) = delete;
    NetworkRead& operator=(const NetworkRead&) = delete;
    void* context {};
};

bool readPublishedNetwork(uml::runtime::SessionNetworkCounts& counts) noexcept
{
    const NetworkRead network;
    uml_slirp_net_counters read {};
    const bool ok = network.context != nullptr &&
        uml_slirp_net_read_counters(network.context, &read) == 0;
    if (!ok)
        return false;
    counts = {
        .dns_answered = read.dns_answered,
        .dns_policy_denied = read.dns_policy_denied,
        .dns_timed_out = read.dns_timed_out,
        .dns_failed = read.dns_failed,
        .dhcp_discovers = read.dhcp_discovers,
        .dhcp_requests = read.dhcp_requests,
        .dhcp_acks = read.dhcp_acks,
        .tcp_attempts = read.tcp_attempts,
        .tcp_established = read.tcp_established,
        .tcp_unreachable = read.tcp_unreachable,
        .tcp_reset = read.tcp_reset,
    };
    return true;
}

class PublishNetworkCounts final {
public:
    explicit PublishNetworkCounts(const AppNetwork& network) noexcept
    {
        uml::runtime::set_network_counts_reader(&readPublishedNetwork);
        publishedNetwork.context.store(
            network.context(), std::memory_order_seq_cst);
    }

    ~PublishNetworkCounts()
    {
        publishedNetwork.context.store(nullptr, std::memory_order_seq_cst);
        while (publishedNetwork.readers.load(std::memory_order_seq_cst) != 0)
            std::this_thread::yield();
    }

    PublishNetworkCounts(const PublishNetworkCounts&) = delete;
    PublishNetworkCounts& operator=(const PublishNetworkCounts&) = delete;
};
#endif


class ActiveRuntime final {
public:
    ActiveRuntime()
    {
        if (runtimeActive.exchange(true, std::memory_order_acq_rel))
            throw std::runtime_error("a Kernarium guest is already active");
    }

    ~ActiveRuntime()
    {
        runtimeActive.store(false, std::memory_order_release);
    }

    ActiveRuntime(const ActiveRuntime&) = delete;
    ActiveRuntime& operator=(const ActiveRuntime&) = delete;
};

/* The figures the memory of a restarting guest is checked by, which a guest
 * that gives its RAM back must return to the first boot's level. */
struct MemoryFigures final {
    /* What iOS holds the application to, its lifetime peak (the figure
     * Jetsam acts on), and the share of them that guest RAM wired. */
    std::uint64_t footprint {};
    std::uint64_t peak {};
    std::uint64_t wired {};
    /* The address space the process holds, in which a window reserved again
     * for every boot would show. */
    std::uint64_t virtualSize {};
    /* The default malloc zone: bytes handed out and still in use, and bytes
     * the zone holds, which empty chunks keep until the system takes them. */
    std::uint64_t inUse {};
    std::uint64_t allocated {};
    /* The resident pages of the ahead-of-time blob's mapping: file pages the
     * footprint does not count, which the system keeps or reads again. Zero
     * when the runtime does not carry the blob. */
    std::uint64_t aotResident {};
};

/* The resident pages of every mapping that holds a wire. */
std::uint64_t wiredBytes() noexcept
{
    std::uint64_t wired = 0;
    vm_address_t address = 0;
    natural_t depth = 0;
    for (;;) {
        /* A region that merged with the one before it since the last lookup
         * starts behind the cursor, and its first part is counted already. */
        const vm_address_t cursor = address;
        vm_size_t size = 0;
        vm_region_submap_info_data_64_t information {};
        mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
        if (vm_region_recurse_64(
                mach_task_self(),
                &address,
                &size,
                &depth,
                reinterpret_cast<vm_region_recurse_info_t>(&information),
                &count) != KERN_SUCCESS)
            break;
        if (information.is_submap) {
            ++depth;
            continue;
        }
        if (information.user_wired_count != 0) {
            const std::uint64_t repeated =
                address < cursor ? (cursor - address) / vm_page_size : 0;
            wired += (information.pages_resident > repeated
                    ? information.pages_resident - repeated
                    : 0) * vm_page_size;
        }
        address += size;
    }
    return wired;
}

/* The resident pages of the mapping that holds the ahead-of-time blob. */
std::uint64_t aotResidentBytes() noexcept
{
    const void* blob = dlsym(RTLD_DEFAULT, "uml_aot_blob");
    if (blob == nullptr)
        return 0;
    vm_address_t address = reinterpret_cast<vm_address_t>(blob);
    vm_size_t size = 0;
    natural_t depth = 0;
    vm_region_submap_info_data_64_t information {};
    mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
    if (vm_region_recurse_64(
            mach_task_self(),
            &address,
            &size,
            &depth,
            reinterpret_cast<vm_region_recurse_info_t>(&information),
            &count) != KERN_SUCCESS ||
        address > reinterpret_cast<vm_address_t>(blob))
        return 0;
    return static_cast<std::uint64_t>(information.pages_resident) *
        vm_page_size;
}

MemoryFigures measureMemory() noexcept
{
    MemoryFigures figures;
    task_vm_info_data_t info {};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO,
            reinterpret_cast<task_info_t>(&info), &count) == KERN_SUCCESS) {
        figures.footprint = info.phys_footprint;
        figures.peak = info.ledger_phys_footprint_peak;
        figures.virtualSize = info.virtual_size;
    }
    figures.wired = wiredBytes();
    figures.aotResident = aotResidentBytes();
    malloc_statistics_t zone {};
    malloc_zone_statistics(malloc_default_zone(), &zone);
    figures.inUse = zone.size_in_use;
    figures.allocated = zone.size_allocated;
    return figures;
}

/* One line of the memory figures for the place in the guest's life `label`
 * names. Only a launch that asked for the footprint log writes them. */
void reportMemory(const char* label)
{
    const MemoryFigures figures = measureMemory();
    constexpr double mebibyte = 1048576.0;
    std::printf(
        "Kernarium: memory %s footprint %.1f MiB peak %.1f MiB wired %.1f MiB "
        "virtual %.1f MiB in-use %.1f MiB allocated %.1f MiB "
        "aot-resident %.1f MiB\n",
        label,
        figures.footprint / mebibyte,
        figures.peak / mebibyte,
        figures.wired / mebibyte,
        figures.virtualSize / mebibyte,
        figures.inUse / mebibyte,
        figures.allocated / mebibyte,
        figures.aotResident / mebibyte);
}

#if KERNARIUM_RUNTIME_ANDROID_GUEST
/* What a harness launch turns off with "0" for a measurement: KERNARIUM_READAHEAD
 * and KERNARIUM_READAHEAD_RECORD (block/boot_readahead.hpp),
 * KERNARIUM_UNPACKED_FILES (block/unpacked_files.hpp) and KERNARIUM_FILES_WINDOW
 * (block/android_boot.hpp). */
[[nodiscard]] bool switchedOn(const char* name) noexcept
{
    const char* const value = std::getenv(name);
    return value == nullptr || std::string_view {value} != "0";
}
#endif

/* KERNARIUM_FOOTPRINT_LOG_MS reports the process footprint, the figure iOS
 * holds the application to, while the guest runs: one line per interval and
 * the peak when the guest stops. Each line also gives the headroom the kernel
 * leaves below the application's memory limit, so the footprint plus the
 * headroom is the limit and the least headroom is the closest approach, and
 * the process's CPU time, estimated energy, and performance-core time so far:
 * the difference between two lines over their interval is the average core use
 * and power, and how much of it ran on performance cores. Each interval also
 * writes a `Kernarium: memory tick` line (see reportMemory), and a guest that
 * restarts adds `ended` when its run returns and its services have stopped,
 * and `booted` when the restarted guest's console answers. */
class FootprintReporter final {
public:
    static long intervalMilliseconds() noexcept
    {
        const char* value = std::getenv("KERNARIUM_FOOTPRINT_LOG_MS");
        return value == nullptr ? 0 : std::strtol(value, nullptr, 10);
    }

    static bool enabled() noexcept { return intervalMilliseconds() > 0; }

    FootprintReporter()
    {
        const long interval = intervalMilliseconds();
        if (interval <= 0)
            return;
        interval_ = std::chrono::milliseconds {interval};
        /* The guest's timer signal must never land on this thread. */
        const ScopedGuestTimerBlock guestTimerBlock;
        thread_ = std::thread([this] { run(); });
    }

    ~FootprintReporter()
    {
        if (!thread_.joinable())
            return;
        {
            std::lock_guard lock(mutex_);
            stopping_ = true;
        }
        stopped_.notify_one();
        thread_.join();
        std::printf("Kernarium: footprint peak %.1f MiB least remaining %.1f MiB\n",
            peak_ / 1048576.0, leastRemaining_ / 1048576.0);
    }

    FootprintReporter(const FootprintReporter&) = delete;
    FootprintReporter& operator=(const FootprintReporter&) = delete;

private:
    struct Sample {
        std::uint64_t footprint;
        std::uint64_t remaining;
        /* The share of the footprint charged as graphics memory: Metal
         * resources and the driver's command storage alike. */
        std::uint64_t graphics;
        /* The process's user and system CPU time so far, every thread that
         * ever ran included: the difference between two lines over their
         * interval is the process's average core use. */
        double cpuSeconds;
        /* What the system estimates the process has consumed, in joules, and
         * how many of its CPU seconds ran on performance cores. */
        double energyJoules;
        double performanceCoreSeconds;
    };

    struct PowerSample {
        double energyJoules;
        double performanceCoreSeconds;
    };

    static PowerSample processPower() noexcept
    {
        task_power_info_v2_data_t info {};
        mach_msg_type_number_t count = TASK_POWER_INFO_V2_COUNT;
        if (task_info(mach_task_self(), TASK_POWER_INFO_V2,
                reinterpret_cast<task_info_t>(&info), &count) != KERN_SUCCESS)
            return {0.0, 0.0};
        mach_timebase_info_data_t timebase {};
        (void)mach_timebase_info(&timebase);
        const double ticksToSeconds = timebase.denom == 0 ? 0.0 :
            static_cast<double>(timebase.numer) /
                static_cast<double>(timebase.denom) / 1e9;
        return {
            static_cast<double>(info.task_energy) / 1e9,
            static_cast<double>(info.task_ptime) * ticksToSeconds,
        };
    }

    static double processCpuSeconds() noexcept
    {
        rusage usage {};
        if (getrusage(RUSAGE_SELF, &usage) != 0)
            return 0.0;
        const auto seconds = [](const timeval& time) {
            return static_cast<double>(time.tv_sec) +
                static_cast<double>(time.tv_usec) / 1e6;
        };
        return seconds(usage.ru_utime) + seconds(usage.ru_stime);
    }

    static Sample sample() noexcept
    {
        task_vm_info_data_t info {};
        mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
        if (task_info(mach_task_self(), TASK_VM_INFO,
                reinterpret_cast<task_info_t>(&info), &count) != KERN_SUCCESS)
            return {0, UINT64_MAX, 0, processCpuSeconds(), 0.0, 0.0};
        const std::int64_t graphics = info.ledger_tag_graphics_footprint +
            info.ledger_tag_graphics_footprint_compressed;
        const PowerSample power = processPower();
        return {info.phys_footprint, info.limit_bytes_remaining,
            static_cast<std::uint64_t>(std::max<std::int64_t>(graphics, 0)),
            processCpuSeconds(), power.energyJoules,
            power.performanceCoreSeconds};
    }

    void run()
    {
        (void)pthread_setname_np("kernarium-footprint");
        const auto start = std::chrono::steady_clock::now();
        std::unique_lock lock(mutex_);
        while (!stopped_.wait_for(lock, interval_, [this] { return stopping_; })) {
            const Sample current = sample();
            peak_ = std::max(peak_, current.footprint);
            leastRemaining_ = std::min(leastRemaining_, current.remaining);
            const auto elapsed = std::chrono::duration<double>(
                std::chrono::steady_clock::now() - start).count();
            std::printf("Kernarium: footprint %.1f s %.1f MiB graphics %.1f MiB "
                "remaining %.1f MiB cpu %.2f s energy %.2f J pcore %.2f s\n",
                elapsed, current.footprint / 1048576.0,
                current.graphics / 1048576.0, current.remaining / 1048576.0,
                current.cpuSeconds, current.energyJoules,
                current.performanceCoreSeconds);
            reportMemory("tick");
        }
    }

    std::chrono::milliseconds interval_ {};
    std::mutex mutex_;
    std::condition_variable stopped_;
    bool stopping_ {};
    std::uint64_t peak_ {};
    std::uint64_t leastRemaining_ {UINT64_MAX};
    std::thread thread_;
};

#if KERNARIUM_RUNTIME_ANDROID_GUEST
/* A connection to a forward wakes a guest that is paused, as a guest socket
 * the application opens does. The wake can wait on the guest's console, so it
 * leaves the forwards' thread, and one wake in flight covers the connections
 * that come meanwhile. */
std::atomic_bool portForwardWakeInFlight;

void wakeForPortForward() noexcept
{
    if (portForwardWakeInFlight.exchange(true))
        return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        {
            std::lock_guard lock(emulatorLifecycleMutex);
            if (activeEmulator != nullptr)
                uml_emulator_wake(activeEmulator);
        }
        portForwardWakeInFlight.store(false);
    });
}

/* The application's port forwards, kept for the process: a run's end and the
 * next run's start keep the list. Never destroyed, as its thread may be
 * waiting when the process exits. */
uml::network::GuestPortForwards& portForwards()
{
    static auto* const forwards = new uml::network::GuestPortForwards(
        uml::network::GuestPortForwards::Options {.wake = wakeForPortForward});
    return *forwards;
}

/* A launch with ADB over TCP (adbTcpPort, nonzero) has a test driver reach
 * adbd's TCP port at the same port of this device's loopback. With the
 * guest's own network that is a forward of its own, which the application's
 * list never shows. */
uml::network::GuestPortForwards& adbPortForward()
{
    static auto* const forwards = [] {
        auto* engine = new uml::network::GuestPortForwards(
            uml::network::GuestPortForwards::Options {
                .reserved_port = 0, .wake = wakeForPortForward});
        const auto port = static_cast<std::uint16_t>(adbTcpPort());
        const uml::network::GuestPortForward adb {
            .id = 1,
            .host_port = port,
            .guest_port = port,
            .protocols = uml::network::GuestPortForwards::tcp,
            .enabled = 1,
        };
        (void)engine->change(nullptr, &adb, nullptr);
        return engine;
    }();
    return *forwards;
}

/* A run whose guest has its own network (KERNARIUM_RUNTIME_NETWORK_TPROXY)
 * serves the forwards from its start to its end, across Android's restarts.
 * With the host's network a guest service listens on this device itself, and
 * with none there is nothing to reach, so the forwards are kept, not served. */
class PortForwardsServed final {
public:
    explicit PortForwardsServed(std::uint32_t networkMode)
        : serving_ {networkMode == KERNARIUM_RUNTIME_NETWORK_TPROXY}
    {
        if (!serving_)
            return;
        portForwards().serve(true);
        if (adbTcpPort() != 0)
            adbPortForward().serve(true);
    }

    ~PortForwardsServed()
    {
        if (!serving_)
            return;
        if (adbTcpPort() != 0)
            adbPortForward().serve(false);
        portForwards().serve(false);
    }

    PortForwardsServed(const PortForwardsServed&) = delete;
    PortForwardsServed& operator=(const PortForwardsServed&) = delete;

private:
    bool serving_;
};
#endif

class ActiveEmulatorRegistration final {
public:
    explicit ActiveEmulatorRegistration(uml_emulator* emulator)
    {
        {
            std::scoped_lock lock(emulatorLifecycleMutex, activeEmulatorMutex);
            activeEmulator = emulator;
        }
        emulatorGate.open(emulator);
    }

    ~ActiveEmulatorRegistration()
    {
        /* Waits for a sync that is still using the handle. */
        emulatorGate.close();
        std::scoped_lock lock(emulatorLifecycleMutex, activeEmulatorMutex);
        activeEmulator = nullptr;
    }

    ActiveEmulatorRegistration(const ActiveEmulatorRegistration&) = delete;
    ActiveEmulatorRegistration& operator=(
        const ActiveEmulatorRegistration&) = delete;
};

/* Closes the raise of the carriers' quality of service before they can be
 * retired, on every path a guest ends by, and ends what the application held
 * on them when the run ends.
 *
 * A guest that powers off, halts or restarts says so (`darwin_uml_guest_shutdown`)
 * before it shuts any driver down, and the carriers are joined well after that,
 * at the end of the kernel's `main`: the callback below runs between the two.
 * The application's stop (`runtimeRequestStop`) closes the raise itself before
 * it asks the guest to stop. A kernel that panics ends the process, and one that
 * ends with no report and no stop request has no hook before its carriers go
 * (nothing is raised for a boot that never ran, and the end below ends the
 * rest): a hook there is the kernel's to add. If the registry has no free slot
 * the raise stays closed for the run. Each boot opens it again
 * (`RestartableGuest::startBoot`) before it has a carrier. */
class VcpuQosForRun final {
public:
    VcpuQosForRun()
    {
        try {
            registration_.emplace(&kernarium::vcpu::closeAtGuestEnd, &vcpuQosRaise);
            vcpuQosGuestEndHooked.store(true, std::memory_order_release);
        } catch (...) {
            vcpuQosGuestEndHooked.store(false, std::memory_order_release);
            (void)vcpuQosRaise.close();
            std::fputs("Kernarium: no guest-end hook for the vCPU priority raise; it stays off\n", stderr);
        }
    }
    VcpuQosForRun(const VcpuQosForRun&) = delete;
    VcpuQosForRun& operator=(const VcpuQosForRun&) = delete;
    ~VcpuQosForRun()
    {
        /* Unregistering waits for a callback that is running. */
        registration_.reset();
        vcpuQosGuestEndHooked.store(false, std::memory_order_release);
        (void)vcpuQosRaise.close();
        kernarium::vcpu::endBackgroundPolicy(vcpuQosRaise);
    }

private:
    std::optional<uml::device::GuestEndRegistration> registration_;
};

class ActiveInputRegistration final {
public:
    ActiveInputRegistration(
        uml::input::virtio::InProcessInputService& touchscreen,
        uml::input::virtio::InProcessInputService& keyboard,
        uml::input::virtio::InProcessInputService* stylus)
    {
        std::lock_guard lock(activeInputMutex);
        touchscreenContacts = {};
        activeTouchscreen = &touchscreen;
        activeKeyboard = &keyboard;
        activeStylus = stylus;
    }

    ~ActiveInputRegistration()
    {
        std::lock_guard lock(activeInputMutex);
        activeTouchscreen = nullptr;
        activeKeyboard = nullptr;
        activeStylus = nullptr;
    }

    ActiveInputRegistration(const ActiveInputRegistration&) = delete;
    ActiveInputRegistration& operator=(const ActiveInputRegistration&) = delete;
};

class ActiveVsockRegistration final {
public:
    explicit ActiveVsockRegistration(std::shared_ptr<uml::vsock::Endpoint> endpoint)
    {
        std::lock_guard lock(activeVsockMutex);
        activeVsock = std::move(endpoint);
    }

    ~ActiveVsockRegistration()
    {
        std::lock_guard lock(activeVsockMutex);
        activeVsock.reset();
    }

    ActiveVsockRegistration(const ActiveVsockRegistration&) = delete;
    ActiveVsockRegistration& operator=(const ActiveVsockRegistration&) = delete;
};

class ActiveVideoPicturesRegistration final {
public:
    explicit ActiveVideoPicturesRegistration(
        std::shared_ptr<const uml::video::VideoPictureIndex> pictures)
    {
        std::lock_guard lock(activeVideoPicturesMutex);
        activeVideoPictures = std::move(pictures);
    }

    ~ActiveVideoPicturesRegistration()
    {
        std::lock_guard lock(activeVideoPicturesMutex);
        activeVideoPictures.reset();
    }

    ActiveVideoPicturesRegistration(const ActiveVideoPicturesRegistration&) = delete;
    ActiveVideoPicturesRegistration& operator=(
        const ActiveVideoPicturesRegistration&) = delete;
};

class ActiveGnssRegistration final {
public:
    explicit ActiveGnssRegistration(std::shared_ptr<uml::gnss::Endpoint> endpoint)
    {
        endpoint->setPowerObserver(publishLocationReceiver);
        endpoint->setWakeHook(wakeGuestForLocation);
        std::lock_guard lock(activeGnssMutex);
        activeGnss = std::move(endpoint);
    }

    ~ActiveGnssRegistration()
    {
        std::shared_ptr<uml::gnss::Endpoint> endpoint;
        {
            std::lock_guard lock(activeGnssMutex);
            endpoint = std::move(activeGnss);
            activeGnss.reset();
        }
        if (endpoint == nullptr)
            return;
        const bool powered = endpoint->powered();
        endpoint->setPowerObserver({});
        endpoint->setWakeHook({});
        /* The guest is ending with its receiver on: the device is only reset
         * after this, when nobody is listening. */
        if (powered)
            publishLocationReceiver(false);
    }

    ActiveGnssRegistration(const ActiveGnssRegistration&) = delete;
    ActiveGnssRegistration& operator=(const ActiveGnssRegistration&) = delete;
};

/* The Android run's hardware input requests, from its first boot to its end
 * and across the restarts between. */
class ActiveHardwareInputRun final {
public:
    ActiveHardwareInputRun() { hardwareInputRun.begin(); }
    ~ActiveHardwareInputRun()
    {
        hardwareInputRun.end();
        publishRegistrationsLost();
    }

    ActiveHardwareInputRun(const ActiveHardwareInputRun&) = delete;
    ActiveHardwareInputRun& operator=(const ActiveHardwareInputRun&) = delete;
};

/* One boot's hardware input, plugged as the application last asked. */
class ActiveHardwareInputRegistration final {
public:
    explicit ActiveHardwareInputRegistration(
        std::shared_ptr<uml::input::virtio::HardwareInput> input)
    {
        input->setStatusCallback(publishInputStatus);
        hardwareInputRun.attach(std::move(input));
    }

    ~ActiveHardwareInputRegistration()
    {
        if (const auto input = hardwareInputRun.detach())
            input->setStatusCallback({});
        publishRegistrationsLost();
    }

    ActiveHardwareInputRegistration(const ActiveHardwareInputRegistration&) =
        delete;
    ActiveHardwareInputRegistration& operator=(
        const ActiveHardwareInputRegistration&) = delete;
};

class ActiveGpuRegistration final {
public:
    explicit ActiveGpuRegistration(uml::gpu::InProcessGpuService& gpu)
    {
        std::lock_guard lock(activeGpuMutex);
        activeGpu = &gpu;
        /* The request gate belongs to the service, so a hold outlives the
         * guest it was placed for and still holds the next one: the run loop
         * reads it to keep a restarted guest from booting behind it. */
        lifecycle.setGpuHeld([&gpu] { return gpu.requestsHeld(); });
        if (lifecycle.gpuHoldRequested())
            (void)gpu.holdRequests(gpuHoldBudget);
    }

    ~ActiveGpuRegistration()
    {
        std::lock_guard lock(activeGpuMutex);
        activeGpu = nullptr;
        lifecycle.setGpuHeld({});
    }

    ActiveGpuRegistration(const ActiveGpuRegistration&) = delete;
    ActiveGpuRegistration& operator=(const ActiveGpuRegistration&) = delete;
};

class ConsoleBridge final {
public:
    ConsoleBridge()
    {
        int descriptors[2] {-1, -1};
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, descriptors) != 0) {
            throw std::runtime_error(
                "console socketpair failed: " +
                std::string(std::strerror(errno)));
        }
        guest_ = descriptors[0];
        const int host = descriptors[1];
        const int enabled = 1;
        if (setsockopt(
                host,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &enabled,
                sizeof(enabled)) != 0) {
            const int error = errno;
            close(guest_);
            close(host);
            guest_ = -1;
            throw std::runtime_error(
                "console socket setup failed: " +
                std::string(std::strerror(error)));
        }
        try {
            host_.emplace(host);
        } catch (...) {
            close(guest_);
            close(host);
            guest_ = -1;
            throw;
        }
        try {
            relay_ = std::thread([this] {
                char buffer[4096];
                for (;;) {
                    const ssize_t received = host_->receive(
                        buffer, sizeof(buffer));
                    if (received > 0) {
                        publishConsoleOutput(
                            buffer, static_cast<std::size_t>(received));
                        std::lock_guard outputLock(
                            kernarium::console::output().stdoutMutex());
                        std::string_view output(
                            buffer, static_cast<std::size_t>(received));
                        while (!output.empty()) {
                            const ssize_t written = write(
                                STDOUT_FILENO,
                                output.data(),
                                output.size());
                            if (written > 0) {
                                output.remove_prefix(
                                    static_cast<std::size_t>(written));
                            } else if (written < 0 && errno == EINTR) {
                                continue;
                            } else {
                                break;
                            }
                        }
                        continue;
                    }
                    if (received < 0 && errno == EINTR)
                        continue;
                    if (received < 0 && errno != ECONNRESET) {
                        std::fprintf(
                            stderr,
                            "Kernarium: console relay failed: %s\n",
                            std::strerror(errno));
                    }
                    break;
                }
                host_->close();
            });
        } catch (...) {
            close(guest_);
            guest_ = -1;
            throw;
        }
    }

    ~ConsoleBridge()
    {
        /* A console write still in progress ends with the input, and the
         * relay's receive ends when the guest end closes. */
        host_->stop();
        if (guest_ >= 0) {
            (void)shutdown(guest_, SHUT_RDWR);
            close(guest_);
        }
        if (relay_.joinable())
            relay_.join();
    }

    ConsoleBridge(const ConsoleBridge&) = delete;
    ConsoleBridge& operator=(const ConsoleBridge&) = delete;

    [[nodiscard]] kernarium::console::HostEnd& host() noexcept
    {
        return *host_;
    }

    [[nodiscard]] std::string kernelArgument() const
    {
        return "ssl0=fd:" + std::to_string(guest_) + ",fd:" +
            std::to_string(guest_);
    }

private:
    int guest_ {-1};
    std::optional<kernarium::console::HostEnd> host_;
    std::thread relay_;
};

class ActiveConsoleRegistration final {
public:
    explicit ActiveConsoleRegistration(ConsoleBridge& console)
    {
        consoleInputs.publish(console.host());
    }

    /* The guest has stopped reading for good, so a write that still waits
     * for it ends here rather than holding the run's teardown. */
    ~ActiveConsoleRegistration()
    {
        consoleInputs.retire();
    }

    ActiveConsoleRegistration(const ActiveConsoleRegistration&) = delete;
    ActiveConsoleRegistration& operator=(
        const ActiveConsoleRegistration&) = delete;
};

#if !KERNARIUM_RUNTIME_ANDROID_GUEST
bool usableFile(const char* path)
{
    if (path == nullptr || path[0] == '\0')
        return false;
    std::error_code error;
    return std::filesystem::is_regular_file(path, error) && !error;
}

bool ext4Rootfs(const char* path)
{
    std::string extension = std::filesystem::path {path}.extension().string();
    std::transform(
        extension.begin(),
        extension.end(),
        extension.begin(),
        [](unsigned char character) {
            return static_cast<char>(std::tolower(character));
        });
    return extension == ".ext4";
}

bool immutableExt4Rootfs(const char* path)
{
    if (!ext4Rootfs(path))
        return true;
    std::error_code error;
    const auto permissions = std::filesystem::status(path, error).permissions();
    if (error)
        return false;
    constexpr auto writable =
        std::filesystem::perms::owner_write |
        std::filesystem::perms::group_write |
        std::filesystem::perms::others_write;
    return (permissions & writable) == std::filesystem::perms::none;
}

#endif

/* The translating engine to run guest userspace under.
 *
 * "auto" defers to the build's platform default and its availability check
 * rather than deciding here, which keeps executable-memory policy with its
 * single owner in the CPU layer. Both Apple products resolve that to the
 * data-only gadget engine: a device cannot publish into a MAP_JIT mapping at
 * all, and while the Simulator can, measurement rejects the JIT for the
 * browser workloads that matter (G157). The override exists so that choice
 * stays re-testable without a rebuild.
 */
const char* selectedExecutionEngine()
{
    const char* requested = std::getenv("KERNARIUM_EXECUTION_ENGINE");
    if (requested == nullptr)
        return "auto";
    for (const char* allowed : {"auto", "jit", "gadgets"}) {
        if (std::strcmp(requested, allowed) == 0)
            return allowed;
    }
    std::fputs(
        "Kernarium: ignoring unknown KERNARIUM_EXECUTION_ENGINE\n", stderr);
    return "auto";
}

/* Whether quiescing also hibernates the guest's RAM. "auto" is what the
 * emulator decides, which is a physical device, the one host that wires guest
 * RAM; "off" keeps it wired and resident while paused, and "on" forces it on
 * the Simulator, for diagnosis. */
const char* selectedGuestHibernation()
{
    const char* requested = std::getenv("KERNARIUM_GUEST_HIBERNATION");
    if (requested == nullptr)
        return "auto";
    for (const char* allowed : {"auto", "off", "on"}) {
        if (std::strcmp(requested, allowed) == 0)
            return allowed;
    }
    std::fputs(
        "Kernarium: ignoring unknown KERNARIUM_GUEST_HIBERNATION\n", stderr);
    return "auto";
}

#if KERNARIUM_SIMULATOR_AUDIO_OUTPUT
/* The guest's audio output on the iOS Simulator: the null output when the
 * launch asks for it (KernariumAudioOutput.hpp), so that a test run makes no
 * sound on the Mac. The line it prints is how a run shows which output it
 * got. */
uml::audio::OutputMode selectedAudioOutput()
{
    return kernarium::audiooutput::selectOutput<uml::audio::OutputMode>(
        std::getenv(kernarium::audiooutput::outputVariable), stderr);
}
#endif

#if KERNARIUM_RUNTIME_ANDROID_GUEST
/* Whether the release's guest follows a change of the camera mode during a
 * boot, as its own command line says (uml::camera::coverFollowedArgument). A
 * command line that cannot be read says nothing; the boot reports it. */
[[nodiscard]] bool releaseFollowsCameraCover(
    const uml::android::Storage& storage) noexcept
{
    try {
        return uml::camera::releaseFollowsCover(
            uml::android::readKernelCommandLine(
                storage.release() / uml::android::releaseCommandLine, {}));
    } catch (...) {
        return false;
    }
}

void appendKernelCommandLine(
    std::vector<std::string>& arguments,
    const uml::android::Storage& storage,
    uint32_t dotsPerInch,
    uint32_t guestProcessorCount,
    std::string_view adbPublicKey,
    std::string_view timeZone,
    std::uint32_t hostFeatures,
    std::string_view cameraLayout,
    const std::optional<std::string>& serial,
    std::string_view displayCutout,
    std::uint32_t networkMode)
{
    const auto path = storage.release() / uml::android::releaseCommandLine;
    constexpr std::string_view adbAuthorizationPrefix {
        "androidboot.kernarium.adb_auth="};
    std::vector<std::string_view> launcherPrefixes {
        uml::android::lcdDensityPrefix,
        uml::android::hwTimeoutMultiplierPrefix,
        adbAuthorizationPrefix,
        kernarium::adb::keyPrefix,
        kernarium::adb::tcpPrefix,
        kernarium::timezone::prefix,
        uml::camera::layoutArgumentPrefix,
        uml::android::displayCutoutPrefix,
        kernarium::network::bootPrefix,
        uml::android::safeModePrefix};
    /* A run that has the installation's serial number drops the release's
     * fixed one; a run that has none leaves the release's command line as it
     * is. */
    if (serial)
        launcherPrefixes.push_back(uml::android::serialPrefix);
    for (const auto prefix : kernarium::hostfeatures::launcherPrefixes())
        launcherPrefixes.push_back(prefix);
    /* The software renderer's guest GPU has no Vulkan, so hwui draws with
     * GLES there in place of the release's pipeline. */
    std::vector<std::string_view> replaced;
#if UML_GPU_SOFTWARE_RENDERER
    replaced.push_back(uml::android::hwuiRendererPrefix);
#endif
    for (auto& argument :
         uml::android::readKernelCommandLine(path, launcherPrefixes, replaced))
        arguments.push_back(std::move(argument));
#if UML_GPU_SOFTWARE_RENDERER
    arguments.emplace_back(uml::android::glesHwuiRendererArgument);
#endif

    /* Android init imports this as ro.boot.lcd_density. The product's vendor
     * init then publishes the same value as ro.sf.lcd_density, keeping the
     * framework's logical density aligned with the per-launch EDID. Swift has
     * already scaled dotsPerInch by the display's scale. */
    arguments.emplace_back(
        std::string {uml::android::lcdDensityPrefix} +
        std::to_string(dotsPerInch));
    /* Android init imports this as ro.boot.hw_timeout_multiplier, which the
     * vendor init publishes as ro.hw_timeout_multiplier: the framework scales
     * its ANR, watchdog and input timeouts by it. It follows the guest's vCPU
     * count. */
    arguments.emplace_back(
        uml::android::hwTimeoutMultiplierArgument(guestProcessorCount));
    /* The kernel skips the calibration of its delay loop. */
    arguments.emplace_back(uml::android::presetLoopsPerJiffyArgument);
    /* androidboot properties become immutable ro.boot properties. iOS always
     * keeps the stock authorization prompt for a previously unseen ADB host.
     * Only the automation runtime lets a launch turn it off, as the macOS
     * launcher does, so a test driver can reach a fresh guest without a tap;
     * Kernarium/README.md owns that contract. */
#if KERNARIUM_AUTOMATION_ADB_AUTH
    const std::string_view adbAuthorization =
        kernarium::adb::authorizationValue(
            std::getenv(kernarium::adb::requestVariable.data()));
    if (adbAuthorization == "0")
        std::fputs(
            "Kernarium: ADB authorization is off for this launch\n", stderr);
    arguments.emplace_back(
        std::string {adbAuthorizationPrefix} + std::string {adbAuthorization});
#else
    arguments.emplace_back(std::string {adbAuthorizationPrefix} + "1");
#endif
    /* How the app reaches adbd: the key it asks the guest to authorize this
     * boot, and either the TCP port a launch asked adbd to listen on, which
     * the guest's host sockets put on this device's loopback, or the request
     * that adbd not listen on TCP. adbd and init read them as ro.boot
     * properties. */
    if (!adbPublicKey.empty()) {
        arguments.emplace_back(
            std::string {kernarium::adb::keyPrefix} + std::string {adbPublicKey});
    }
    const unsigned adbPort = adbTcpPort();
    if (adbPort == 0) {
        arguments.emplace_back(std::string {kernarium::adb::tcpPrefix} + "0");
    } else {
        arguments.emplace_back(
            std::string {kernarium::adb::portPrefix} + std::to_string(adbPort));
    }
    /* The host's time zone for this boot, which the guest's time zone script
     * applies while the person lets the guest follow the host. */
    if (!timeZone.empty()) {
        arguments.emplace_back(
            std::string {kernarium::timezone::prefix} + std::string {timeZone});
    }
    /* What the host has that the guest is to find, as the boot request states
     * it: one argument per feature the runtime knows. */
    for (auto& argument :
         kernarium::hostfeatures::kernelArguments(hostFeatures))
        arguments.push_back(std::move(argument));
    /* The layout that describes the host's cameras, which the release's file
     * cannot state. */
    if (!cameraLayout.empty()) {
        arguments.emplace_back(
            std::string {uml::camera::layoutArgumentPrefix} +
            std::string {cameraLayout});
    }
    /* Android init imports this as ro.boot.serialno and ro.serialno. */
    if (serial)
        arguments.emplace_back(uml::android::serialArgument(*serial));
    /* The shape of the host's screens under a display that covers one, which
     * the guest's display service reads as ro.boot.kernarium.display_cutout. */
    if (!displayCutout.empty()) {
        arguments.emplace_back(
            std::string {uml::android::displayCutoutPrefix} +
            std::string {displayCutout});
    }
    /* The network the emulator was asked for (--network-mode), which the
     * guest's network setup and host network service read as
     * ro.boot.kernarium.net_mode. */
    arguments.emplace_back(kernarium::network::bootArgument(networkMode));
}

#endif

#if !KERNARIUM_RUNTIME_ANDROID_GUEST
std::string fbconFontArgument(uint32_t dotsPerInch)
{
    static constexpr uint32_t largeConsoleFontDpi = 240U;
    return dotsPerInch >= largeConsoleFontDpi
        ? "fbcon=font:TER16x32"
        : "fbcon=font:VGA8x16";
}

/* A Linux guest boots the embedded base archive and a segment holding the
 * generic per-run /init and these parameters: the image read-only beneath an
 * overlay whose writable layer is a fresh ext4 filesystem on the overlay
 * disk, ubd1, and then the image's own init. Kernarium/README.md and
 * tools/rootfs/boot-ramdisk/README.md own the contract. */
std::string bootParameters(bool ext4Image)
{
    std::string parameters {"UML_BOOT_ROOT=/dev/ubda\nUML_BOOT_ROOT_TYPE="};
    parameters.append(ext4Image ? "ext4" : "erofs");
    parameters.append(
        "\nUML_BOOT_UPPER=ext4\n"
        "UML_BOOT_UPPER_DEVICE=/dev/ubdb\n"
        "UML_BOOT_ENTRY=/sbin/init\n");
    return parameters;
}

/* The run's initrd, a file in the application's temporary directory that the
 * kernel reads while it boots. The process runs one guest, so an initrd an
 * earlier, killed process left behind is removed first; this one is removed
 * when the run returns. */
class RunInitrd final {
public:
    /* `payload` is a padded newc segment appended after the runtime's own,
     * whose files replace the runtime's. */
    RunInitrd(bool ext4Image, std::span<const std::byte> payload)
    {
        const std::filesystem::path directory {
            NSTemporaryDirectory().fileSystemRepresentation};
        std::error_code error;
        for (const auto& entry :
             std::filesystem::directory_iterator(directory, error)) {
            if (entry.path().filename().string().starts_with(prefix)) {
                std::error_code ignored;
                std::filesystem::remove(entry.path(), ignored);
            }
        }
        path_ = directory /
            (std::string {prefix} + std::to_string(getpid()) + ".cpio");
        /* A kernel argument ends at whitespace and treats a double quote as
         * quoting. */
        for (const unsigned char character : path_.string()) {
            if (character <= ' ' || character == '"' || character >= 0x7f) {
                throw std::runtime_error(
                    "the temporary directory cannot be named on the kernel "
                    "command line: " + path_.string());
            }
        }
        uml::boot::InitramfsArchive archive;
        archive.addFile(
            "/init",
            std::as_bytes(std::span {
                uml_boot_init_start,
                static_cast<std::size_t>(
                    uml_boot_init_end - uml_boot_init_start)}),
            0755,
            0);
        const std::string parameters = bootParameters(ext4Image);
        archive.addFile(
            "/boot.env",
            std::as_bytes(std::span {parameters.data(), parameters.size()}),
            0644,
            0);
        auto initrd = uml::boot::composeInitrd(
            std::as_bytes(std::span {
                uml_boot_base_start,
                static_cast<std::size_t>(
                    uml_boot_base_end - uml_boot_base_start)}),
            archive.serialize());
        initrd.insert(initrd.end(), payload.begin(), payload.end());
        uml::boot::writeNewFile(path_, initrd);
    }

    ~RunInitrd()
    {
        std::error_code ignored;
        std::filesystem::remove(path_, ignored);
    }

    RunInitrd(const RunInitrd&) = delete;
    RunInitrd& operator=(const RunInitrd&) = delete;

    [[nodiscard]] std::string kernelArgument() const
    {
        return "initrd=" + path_.string();
    }

private:
    static constexpr std::string_view prefix {"kernarium-initrd-"};
    std::filesystem::path path_;
};
#endif

} // namespace

namespace {

/* What a launch asked for, as the guest needs it at every boot. */
struct GuestRequest final {
    std::uint32_t dotsPerInch {};
    std::uint32_t guestMemoryMiB {};
    std::uint32_t guestProcessorCount {};
    /* The adb host key an Android guest authorizes for the launch, empty for
     * none; a Linux guest ignores it. */
    std::string adbPublicKey;
    /* The host's time zone an Android guest is given for the launch, empty for
     * none; a Linux guest ignores it. */
    std::string timeZone;
    /* The host features an Android guest is told, the known bits of the boot
     * request's android_host_features; a Linux guest ignores them. */
    std::uint32_t hostFeatures {};
    /* The boot request asked for the guest's stylus (stylus). */
    bool stylus {};
#if KERNARIUM_RUNTIME_ANDROID_GUEST
    /* The boot request asked for a launch without the ahead-of-time component
     * (android_aot_disabled): the release is not stated to the emulator. */
    bool aotDisabled {};
    /* What the boot request states about the guest's cameras, and the host GPU
     * budget in bytes that sets their memory tier. */
    kernarium::camera::Request camera;
    std::uint64_t gpuBudgetBytes {};
    /* The installation's serial number and eth0 address, the ones this run
     * resolved; empty values leave the guest with what it has without them. */
    uml::android::InstallationIdentity identity;
#endif
    /* Where the run records how the session ended, empty for nowhere. */
    std::string sessionRecordPath;
    /* The engine the request stated (use_jit, kernarium::engine), or zero for
     * a request that leaves it to the environment. */
    std::uint32_t statedEngine {};
    /* The JIT cache budget of a run on the JIT engine, in bytes, or zero for
     * the gadget engine. Only a request that asked for the JIT, on a runtime
     * that has one and found its executable memory ready, sets it. */
    std::size_t jitCacheBudget {};
    /* How the guest's TCP and UDP reach the network, a
     * KERNARIUM_RUNTIME_SOCKETS_ value. */
    std::uint32_t hostSockets {KERNARIUM_RUNTIME_SOCKETS_GUEST};
    /* The host shows the guest's video layers itself (host_video_layers). */
    bool hostVideoLayers {};
#if KERNARIUM_RUNTIME_ANDROID_GUEST
    /* The host directory that holds Android's shared storage, empty for the
     * data folder. */
    std::string hostMediaPath;
    /* The shape of the host's screens (android_display_cutout), empty for
     * none. */
    std::string displayCutout;
    /* The guest's network, a KERNARIUM_RUNTIME_NETWORK_ value
     * (network_mode). */
    std::uint32_t networkMode {KERNARIUM_RUNTIME_NETWORK_HOST};
    /* The guest's storage: the release's system disk and the instance's
     * folders. */
    std::optional<uml::android::Storage> androidStorage;
    /* Maps what earlier guests decompressed of the system disk. */
    std::vector<std::string> unpackedArguments;
    /* Whether the guest boots the release's root ramdisk (android_root). */
    uml::android::RootMode androidRoot {};
    /* The KernelSU switch of every boot of the run (android_kernelsu). */
    kernarium::androidroot::KernelSU androidKernelSU {};
    /* Whether the run's first boot carries the one-shot safe-mode argument
     * (android_safe_mode); a restart of the run never does. */
    bool androidSafeMode {};
    /* Whether every boot of the run places the release's development seeds
     * (android_development_seeds). */
    bool androidDevelopmentSeeds {};
#else
    std::string rootfsPath;
    std::string overlayPath;
    bool derivativeRootfs {};
    /* The image boot's request, which replaces the rootfs, the overlay and the
     * run's initrd: the guest then has the image, the data disk and the seed
     * as its disks and boots the image's own init. */
    std::optional<kernarium::imageboot::ImageRequest> image;
    /* The run's initrd and the systemd target, both fixed for the launch. */
    std::string initrdArgument;
    std::string systemdUnit;
#if KERNARIUM_AUTOMATION_HARNESS
    kernarium::harness::AutomationBoot* automation {};
#endif
#endif
};

#if KERNARIUM_RUNTIME_ANDROID_GUEST
/* What the runtime did with the guest's bootloader message before a boot. */
void sayBootloaderAction(uml::android::BootloaderAction action)
{
    switch (action) {
    case uml::android::BootloaderAction::bootloaderCleared:
        std::fputs(
            "Kernarium: the guest asked for the bootloader; there is none, so "
            "the request is cleared and the guest boots normally\n",
            stdout);
        break;
    case uml::android::BootloaderAction::recoveryCleared:
        std::fputs(
            "Kernarium: the guest asked for recovery; there is none, so the "
            "request is cleared and the guest boots normally\n",
            stdout);
        break;
    case uml::android::BootloaderAction::wiped:
        std::fputs(
            "Kernarium: the guest asked for its data to be wiped; its data and "
            "metadata folders are empty again\n",
            stdout);
        break;
    case uml::android::BootloaderAction::none:
    case uml::android::BootloaderAction::factoryReset:
    case uml::android::BootloaderAction::rescuePrompt:
        break;
    }
}
#endif

#if KERNARIUM_RUNTIME_ANDROID_GUEST
/* What the runtime did with the release's seeds before a boot. */
void saySeeds(const uml::android::SeedPlacement& placement)
{
    if (placement.recordReplaced)
        std::fputs(
            "Kernarium: the seeds record could not be read and is written "
            "anew\n",
            stdout);
    for (const auto& seed : placement.seeds)
        if (seed.outcome != uml::android::SeedOutcome::current)
            std::fprintf(stdout, "Kernarium: seed %s %s\n", seed.name.c_str(),
                std::string {uml::android::seedOutcomeText(seed.outcome)}
                    .c_str());
}
#endif

#if KERNARIUM_RUNTIME_ANDROID_GUEST
/* The platform camera that serves the cameras: the host's, or the synthetic
 * ones its environment names (a value that names none gives the guest no
 * cameras, never the host's). */
uml::camera::CameraSourceHandle chooseCameraSource()
{
    const auto choice = kernarium::camera::parseSource(
        std::getenv(kernarium::camera::sourceVariable));
    if (choice.invalid)
        std::fprintf(
            stderr,
            "Kernarium: unknown %s: the guest gets no cameras, and never "
            "the host's\n",
            kernarium::camera::sourceVariable);
    return kernarium::camera::chooseSource(
        choice, [] { return uml::camera::makeHostCameraSource(); });
}

/* The cameras this run presents, discovered once for the run. The layout is
 * composed again at each boot (`kernarium::camera::recompose`). A host whose
 * cameras cannot be discovered has none, and a camera never fails a boot. */
kernarium::camera::Presentation presentCameras(const GuestRequest& request)
{
    const auto tier = uml::camera::cameraTierForBudget(request.gpuBudgetBytes);
    try {
        return kernarium::camera::present(
            chooseCameraSource(), tier, request.camera.calibrationDirectory);
    } catch (const std::exception& error) {
        std::fprintf(
            stderr, "Kernarium: the guest gets no cameras: %s\n",
            error.what());
        return kernarium::camera::present(
            nullptr, tier, request.camera.calibrationDirectory);
    }
}

/* The camera reserve the application plans with before a boot (runtime API
 * 40): what a boot at `tier` with this calibration directory would hold out of
 * the GPU's pool, while the source, the cameras and the calibration data are
 * as they were when the answer was composed. The application asks for every
 * size of guest memory, so the cameras are discovered once and kept, with the
 * answers composed from them (calibration files included), until a caller asks
 * to discover them again, which also composes every answer again (a boot
 * discovers for its own run). A host whose cameras cannot be discovered answers
 * the tier's ceiling. */
kernarium::camera::ReservePlan planCameraReserve(
    uml::camera::CameraTier tier,
    const std::string& calibrationDirectory,
    bool discoverAgain)
{
    static std::mutex mutex;
    static uml::camera::CameraSourceHandle source;
    static bool discovered = false;
    static std::map<std::pair<int, std::string>, kernarium::camera::ReservePlan>
        answers;
    std::lock_guard lock(mutex);
    try {
        if (discoverAgain || !discovered) {
            source = nullptr;
            discovered = false;
            answers.clear();
            source = chooseCameraSource();
            discovered = true;
        }
        const auto key = std::make_pair(static_cast<int>(tier), calibrationDirectory);
        const auto known = answers.find(key);
        if (known != answers.end())
            return known->second;
        const auto plan =
            kernarium::camera::planReserve(source, tier, calibrationDirectory);
        answers.emplace(key, plan);
        return plan;
    } catch (const std::exception& error) {
        std::fprintf(
            stderr,
            "Kernarium: the camera reserve is the tier's ceiling: %s\n",
            error.what());
        return kernarium::camera::ceilingReserve(tier);
    }
}
#endif

/*
 * A launch's guest: what kernarium::restart::run drives.
 *
 * The machine is what a guest that restarts itself keeps: the emulator handle,
 * the user network with its forwards, the GPU service with the view it draws
 * on, the microphone switch and the footprint log. runtimeRun makes it once
 * and this class borrows it. A boot is what the restarted guest does not keep:
 * the Virtio services, the guest's connection to the GPU, the registrations
 * that route the application's touch, key and console input to the guest, the
 * console bridge and the kernel command line that names them. Every boot makes
 * its own, in the order the guest's Virtio devices are numbered by, and
 * stopBoot() ends them all.
 */
class RestartableGuest final : public kernarium::restart::Machine {
public:
    RestartableGuest(
        GuestRequest request,
        uml::gpu::InProcessGpuService& gpu,
        std::shared_ptr<uml::virtio::SharedMemoryRegions> sharedMemoryRegions,
        std::shared_ptr<uml::video::VideoPictureIndex> videoPictures,
        AppNetwork& network)
        : request_(std::move(request))
        , gpu_(gpu)
        , sharedMemoryRegions_(std::move(sharedMemoryRegions))
        , videoPictures_(std::move(videoPictures))
        , network_(network)
    {
    }

    /* The handle every boot runs on; it outlives the guest's last boot. */
    void attach(uml_emulator* emulator) noexcept { emulator_ = emulator; }

#if KERNARIUM_RUNTIME_ANDROID_GUEST
    /* The run's cameras, discovered before the first boot (the GPU's pool
     * follows them); each boot composes the layout again. */
    void adoptCameras(kernarium::camera::Presentation cameras)
    {
        cameras_ = std::move(cameras);
    }
#endif

    kernarium::restart::BootStart startBoot(
        unsigned restarts, [[maybe_unused]] bool retry) override
    {
        dropBoot();
        bootIndex.store(restarts, std::memory_order_release);
        /* The boot has no carrier yet: a raise may begin for it, unless the
         * application's stop is already on its way (runtimeRequestStop). */
        if (vcpuQosGuestEndHooked.load(std::memory_order_acquire))
            kernarium::vcpu::openForBoot(
                vcpuQosRaise, [] { return lifecycle.stopRequested(); });
        /* What the session record says of this boot: an Android guest's
         * console reports when the boot finished, and the record counts the
         * restarts before it. */
#if KERNARIUM_RUNTIME_ANDROID_GUEST
        uml::runtime::set_session_boot_facts(true, restarts);
#else
        uml::runtime::set_session_boot_facts(false, restarts);
#endif
        try {
            ignoreBrokenPipes();
#if KERNARIUM_RUNTIME_ANDROID_GUEST
            if (!retry) {
                if (const auto waits = chooseAndroidBoot())
                    return *waits;
            }
            /* The record says which ramdisk this boot starts with, so that an
             * application reads from it, and not from what it asked for,
             * whether a boot that did not finish was the root ramdisk's. */
            uml::runtime::set_session_boot_ramdisk(bootRamdisk(androidBoot_));
            uml::runtime::set_session_boot_kernelsu(
                bootKernelSU(request_.androidKernelSU));
#endif
            /* Ends the old guest's connection, which resets its device and
             * its renderer, and opens the next one. The hold on the request
             * gate carries over, which is why the loop waited for it. */
            if (restarts != 0)
                gpu_.startNextConnection();
            boot_ = buildBoot();
#if KERNARIUM_RUNTIME_ANDROID_GUEST
            attachCameraMode();
#endif
            return kernarium::restart::BootStart::built;
        } catch (const std::exception& error) {
            dropBoot();
            std::fprintf(
                stderr,
                restarts == 0 ? "Kernarium: startup failed: %s\n" :
                                "Kernarium: unable to restart the guest: %s\n",
                error.what());
            return kernarium::restart::BootStart::failed;
        } catch (...) {
            dropBoot();
            std::fputs(restarts == 0 ? "Kernarium: startup failed\n" :
                                       "Kernarium: unable to restart the guest\n",
                stderr);
            return kernarium::restart::BootStart::failed;
        }
    }

    int enter() override
    {
        if (stopRequested())
            return 0;
        return uml::emulator::run_with_descriptors(
            emulator_,
            static_cast<int>(boot_->pointers.size()),
            boot_->pointers.data(),
            nullptr,
            std::move(boot_->descriptors));
    }

    bool startRefusedForMemory() noexcept override
    {
        return uml::emulator::start_refused_for_memory(emulator_);
    }

    bool runEnd(kernarium::restart::RunEnd& end) override
    {
        uml_emulator_run_end information {.struct_size = sizeof(information)};
        if (uml_emulator_get_run_end(emulator_, &information) !=
            UML_EMULATOR_OK)
            return false;
        information.restart_command[sizeof(information.restart_command) - 1U] =
            '\0';
        using Kind = kernarium::restart::RunEnd::Kind;
        switch (information.kind) {
        case UML_EMULATOR_RUN_END_POWER_OFF:
            end.kind = Kind::powerOff;
            break;
        case UML_EMULATOR_RUN_END_RESTART:
            end.kind = Kind::restart;
            break;
        case UML_EMULATOR_RUN_END_STOPPED:
            end.kind = Kind::stopped;
            break;
        case UML_EMULATOR_RUN_END_FAILED:
            end.kind = Kind::failed;
            break;
        case UML_EMULATOR_RUN_END_NONE:
        default:
            end.kind = Kind::none;
            break;
        }
        end.command = information.restart_command;
#if KERNARIUM_RUNTIME_ANDROID_GUEST
        // Only an Android guest's console says when its boot finishes.
        end.completion = uml::emulator::boot_completion(
            true, information.init_observed != 0U,
            information.boot_completed != 0U);
#endif
        return true;
    }

    void stopBoot() noexcept override
    {
        dropBoot();
        gpu_.stopConnection();
#if KERNARIUM_AUTOMATION_HARNESS && !KERNARIUM_RUNTIME_ANDROID_GUEST
        if (request_.automation != nullptr)
            request_.automation->stopRelay();
#endif
        /* The old guest's carriers are gone with it, and the new guest's have
         * neither the raise nor the throttle until the application asks again;
         * the raise was closed before they went, and this ends what stands. */
        kernarium::vcpu::endBackgroundPolicy(vcpuQosRaise);
        /* The guest records no more; its sound device is gone, so nothing
         * reports after this. */
        microphoneSwitch()->reportCapture(
            uml::audio::MicrophoneSwitch::Capture::idle);
#if KERNARIUM_RUNTIME_ANDROID_GUEST
        /* No camera is open any more; the device is gone, so nothing
         * reports after this. */
        cameraStateReceiver().ended();
#endif
    }

    void resetLink() noexcept override { network_.resetLink(); }

    bool stopRequested() noexcept override
    {
        return lifecycle.stopRequested();
    }

    bool bootHeld() noexcept override { return lifecycle.held(); }

    void waitWhileHeld(std::chrono::milliseconds slice) override
    {
        lifecycle.waitWhileHeld(slice);
    }

    void pause(std::chrono::milliseconds delay) override
    {
        std::this_thread::sleep_for(delay);
    }

    kernarium::restart::Clock::time_point now() noexcept override
    {
        return kernarium::restart::Clock::now();
    }

    void say(const std::string& message) noexcept override
    {
        std::printf("Kernarium: %s\n", message.c_str());
    }

    void restarting(unsigned restarts) noexcept override
    {
        if (FootprintReporter::enabled())
            reportMemory("ended");
        publishRestart(KERNARIUM_RUNTIME_RESTART_BEGAN, restarts);
    }

    bool consoleAnswers() noexcept override
    {
        /* The guest boots with trimming off, and the application's last
         * request is what it should have, so asking for that changes nothing
         * the application did not ask for. */
        return uml_emulator_set_page_cache_trimming(
                   emulator_,
                   pageCacheTrimmingRequested.load(
                       std::memory_order_acquire) ? 1 : 0) == UML_EMULATOR_OK;
    }

    void booted(unsigned restarts, bool answered) noexcept override
    {
        std::printf(
            "Kernarium: restart %u: the new guest's console %s\n",
            restarts,
            answered ? "answers" : "has not answered; sending the event anyway");
        if (FootprintReporter::enabled())
            reportMemory("booted");
        publishRestart(KERNARIUM_RUNTIME_RESTART_BOOTED, restarts);
    }

private:
    /* Ends the boot: nothing switches its cameras any more, and its services
     * stop. */
    void dropBoot() noexcept
    {
#if KERNARIUM_RUNTIME_ANDROID_GUEST
        cameraModeControl().bootEnds();
#endif
        boot_.reset();
    }

#if KERNARIUM_RUNTIME_ANDROID_GUEST
    /* A boot whose guest follows a change of the camera mode is switched by
     * the application's set_camera_mode: its cameras and the lens cover of its
     * side keys. */
    void attachCameraMode()
    {
        if (boot_->cameraModeSwitch == nullptr) {
            cameraModeControl().attach({});
            return;
        }
        cameraModeControl().attach(
            [modeSwitch = boot_->cameraModeSwitch,
             keyboard = boot_->keyboard.get()](uml::camera::CameraMode mode) {
                modeSwitch->set(mode);
                (void)keyboard->changeSwitch(mode == uml::camera::CameraMode::blocked);
            });
    }
#endif

    struct Boot final {
        uml::emulator::StartDescriptors descriptors;
#if KERNARIUM_RUNTIME_HARDWARE_INPUT
        /* Before the devices whose threads call it, so it outlives them. */
        std::shared_ptr<uml::input::virtio::HardwareInput> hardwareInput;
#endif
        std::unique_ptr<uml::input::virtio::InProcessInputService> touchscreen;
        std::unique_ptr<uml::input::virtio::InProcessInputService> keyboard;
        std::unique_ptr<uml::gpu::InProcessVhostUserService> audio;
        std::unique_ptr<uml::gpu::InProcessVhostUserService> video;
        std::unique_ptr<uml::gpu::InProcessVhostUserService> videoEncoder;
#if KERNARIUM_RUNTIME_ANDROID_GUEST
        std::unique_ptr<uml::gpu::InProcessVhostUserService> battery;
#endif
        /* The vsock device, after every device that existed before it. */
        std::optional<uml::vsock::InProcessService> vsock;
#if KERNARIUM_RUNTIME_ANDROID_GUEST
        /* The GNSS receiver. */
        std::optional<uml::gnss::InProcessService> gnss;
        /* The cameras, when the host has any, and the way to change their
         * mode for a guest that follows a change. */
        std::unique_ptr<uml::gpu::InProcessVhostUserService> camera;
        std::shared_ptr<uml::camera::CameraModeSwitch> cameraModeSwitch;
#endif
#if KERNARIUM_RUNTIME_HARDWARE_INPUT
        /* The hardware keyboard, mouse and pointer, the last Virtio devices
         * of the boot. */
        std::unique_ptr<uml::input::virtio::InProcessInputService>
            hardwareKeyboard;
        std::unique_ptr<uml::input::virtio::InProcessInputService>
            hardwareMouse;
        std::unique_ptr<uml::input::virtio::InProcessInputService>
            hardwarePointer;
#endif
        /* The stylus, when the request asked for it: the last Virtio device of
         * the boot, in either guest flavour. */
        std::unique_ptr<uml::input::virtio::InProcessInputService> stylus;
        std::optional<ConsoleBridge> console;
        std::vector<std::string> arguments;
        std::vector<const char*> pointers;
        std::optional<ActiveConsoleRegistration> consoleRegistration;
        std::optional<ActiveInputRegistration> inputRegistration;
        std::optional<ActiveVsockRegistration> vsockRegistration;
#if KERNARIUM_RUNTIME_ANDROID_GUEST
        std::optional<ActiveGnssRegistration> gnssRegistration;
#endif
#if KERNARIUM_RUNTIME_HARDWARE_INPUT
        std::optional<ActiveHardwareInputRegistration>
            hardwareInputRegistration;
#endif
#if KERNARIUM_RUNTIME_ANDROID_GUEST
        /* The host end of the image's AAC components; it stops first. */
        std::unique_ptr<uml::audio_codec::Service> audioCodec;
#endif
    };

    [[nodiscard]] std::unique_ptr<Boot> buildBoot()
    {
        auto boot = std::make_unique<Boot>();
        boot->touchscreen =
            std::make_unique<uml::input::virtio::InProcessInputService>(
                uml::input::virtio::DeviceKind::touchscreen);
        boot->keyboard =
            std::make_unique<uml::input::virtio::InProcessInputService>(
                uml::input::virtio::DeviceKind::keyboard);
        uml::audio::ServiceOptions audioOptions {
            .microphone = microphoneSwitch(),
            .background = audioBackground()};
#if KERNARIUM_SIMULATOR_AUDIO_OUTPUT
        audioOptions.output = selectedAudioOutput();
#endif
        boot->audio = uml::audio::makeInProcessService(audioOptions);
        if (!uml::platform::videoDecodeCapabilities().empty())
            boot->video = uml::video::makeInProcessService(
                sharedMemoryRegions_, videoPictures_);
        if (!uml::platform::videoEncodeCapabilities().empty())
            boot->videoEncoder = uml::video::makeInProcessEncoderService(
                sharedMemoryRegions_);
#if KERNARIUM_RUNTIME_ANDROID_GUEST
        boot->battery = uml::battery::makeInProcessService();
#endif
        boot->console.emplace();

        auto& arguments = boot->arguments;
        arguments = {
            "uml-kernarium",
            std::string {"--execution-engine="} +
                kernarium::engine::starting(
                    request_.statedEngine, selectedExecutionEngine),
            std::string {"--guest-hibernation="} + selectedGuestHibernation(),
            "mem=" + std::to_string(request_.guestMemoryMiB) + "M",
            "ncpus=" + std::to_string(request_.guestProcessorCount),
            /* iOS can reclaim the application without running any more of its
             * code, and only the guest can write back its own page cache. The
             * host asks for that through UML's management console, which needs
             * magic SysRq to act rather than silently ignore the request;
             * Android's init turns SysRq off, so state it here. */
            "sysrq_always_enabled",
        };
        if (!request_.sessionRecordPath.empty())
            arguments.emplace_back(
                "--session-record=" + request_.sessionRecordPath);
        if (request_.jitCacheBudget != 0) {
            /* The later engine argument wins, and the budget is the one the
             * executable memory was prepared for. */
            arguments.emplace_back("--execution-engine=jit");
            arguments.emplace_back(
                "--jit-cache-budget=" +
                std::to_string(request_.jitCacheBudget));
        }
        std::uint32_t hostSockets = request_.hostSockets;
#if KERNARIUM_RUNTIME_ANDROID_GUEST
        /* An Android guest mirrors the host's network, which its sockets
         * need to be the host's. A launch that has adbd listen on TCP for a
         * test driver, perhaps with ADB authorization off, keeps the guest's
         * listeners on loopback whatever the request. */
        if (hostSockets == KERNARIUM_RUNTIME_SOCKETS_GUEST)
            hostSockets = KERNARIUM_RUNTIME_SOCKETS_HOST_NETWORK;
        const bool listenersStayOnLoopback = adbTcpPort() != 0;
        const char* loopbackReason = "a launch with ADB over TCP";
#else
        /* A launch with a host forward serves a test driver, so its guest
         * listeners stay on loopback whatever the request. */
        const char* hostForward = std::getenv("KERNARIUM_HOST_FORWARD");
        const bool listenersStayOnLoopback =
            hostForward != nullptr && hostForward[0] != '\0';
        const char* loopbackReason = "a launch with a host forward";
#endif
        if (hostSockets == KERNARIUM_RUNTIME_SOCKETS_HOST_NETWORK &&
            listenersStayOnLoopback) {
            std::fprintf(stderr, "Kernarium: guest listeners stay on loopback "
                         "for %s\n", loopbackReason);
            hostSockets = KERNARIUM_RUNTIME_SOCKETS_HOST_LOOPBACK;
        }
        if (hostSockets == KERNARIUM_RUNTIME_SOCKETS_HOST_LOOPBACK)
            arguments.emplace_back("--host-sockets");
        else if (hostSockets == KERNARIUM_RUNTIME_SOCKETS_HOST_NETWORK)
            arguments.emplace_back("--host-sockets=network");
#if KERNARIUM_RUNTIME_ANDROID_GUEST
        arguments.emplace_back(
            kernarium::network::optionArgument(request_.networkMode));
#endif
#if KERNARIUM_RUNTIME_ANDROID_GUEST
        /* Android tags heap pointers, so the guest must run with the top byte
         * ignored exactly as it does on the macOS Android product. */
        arguments.emplace_back("--guest-top-byte-ignore");
        /* The KernelSU switch reaches the kernel as a host-private
         * parameter, which the guest's command line never shows. */
        if (const auto root = kernarium::androidroot::emulatorArgument(
                request_.androidKernelSU);
            !root.empty())
            arguments.emplace_back(root);
        arguments.emplace_back(boot->console->kernelArgument());
#else
        if (request_.image) {
            /* An image boot has no initrd and no overlay: the kernel mounts
             * the image's EROFS as its root and runs the image's own init,
             * with the data disk and the seed beside it. */
            arguments.emplace_back(boot->console->kernelArgument());
            for (auto& argument :
                 kernarium::imageboot::kernelArguments(*request_.image))
                arguments.push_back(std::move(argument));
        } else {
            arguments.emplace_back(request_.initrdArgument);
            arguments.emplace_back(uml::boot::missingInitArgument);
            arguments.emplace_back("console=tty0");
            arguments.emplace_back("console=ttyS0");
            arguments.emplace_back(fbconFontArgument(request_.dotsPerInch));
            arguments.emplace_back(boot->console->kernelArgument());
            arguments.emplace_back("ubd1=" + request_.overlayPath);
        }
#endif
        boot->descriptors.append_virtio(arguments,
            gpu_.takeConnectionDescriptor(),
            uml::gpu::protocol::virtioGpuDeviceId);
#if KERNARIUM_RUNTIME_ANDROID_GUEST
        /* Android's vendor policy labels the battery's sysfs path by its
         * position among the Virtio devices
         * (android/lineage-24/overlay/sepolicy/vendor/genfs_contexts). Straight
         * after the GPU it is always virtio-uml.1/virtio1, whatever optional
         * devices follow. */
        boot->descriptors.append_virtio(arguments,
            boot->battery->takeConnectionDescriptor(),
            uml::battery::protocol::deviceId);
#endif
        boot->descriptors.append_virtio(arguments,
            boot->touchscreen->takeConnectionDescriptor(),
            uml::input::virtio::protocol::deviceId);
        boot->descriptors.append_virtio(arguments,
            boot->keyboard->takeConnectionDescriptor(),
            uml::input::virtio::protocol::deviceId);
        boot->descriptors.append_virtio(arguments,
            boot->audio->takeConnectionDescriptor(),
            uml::audio::protocol::deviceId);
        if (boot->video) {
            boot->descriptors.append_virtio(arguments,
                boot->video->takeConnectionDescriptor(),
                uml::video::deviceId);
        }
        if (boot->videoEncoder) {
            boot->descriptors.append_virtio(arguments,
                boot->videoEncoder->takeConnectionDescriptor(),
                uml::video::encoderDeviceId);
        }
#if KERNARIUM_AUTOMATION_HARNESS && !KERNARIUM_RUNTIME_ANDROID_GUEST
        if (request_.automation != nullptr) {
            if (auto relay = request_.automation->takeRelayDescriptor();
                relay.get() >= 0)
                boot->descriptors.append_virtio(arguments, std::move(relay),
                    uml::console::protocol::deviceId);
        }
#endif
        /* Appended after the devices that existed before it, so that no other
         * device's index moves. */
        boot->vsock.emplace(uml::vsock::makeInProcessService());
        boot->descriptors.append_virtio(arguments,
            boot->vsock->service->takeConnectionDescriptor(),
            uml::vsock::protocol::deviceId);
#if KERNARIUM_RUNTIME_ANDROID_GUEST
        /* Present in every Android launch, with or without a position, so the
         * guest's /dev/gnss0 always exists; it is found by class, never by the
         * device's index. */
        boot->gnss.emplace(uml::gnss::makeInProcessService());
        boot->descriptors.append_virtio(arguments,
            boot->gnss->service->takeConnectionDescriptor(),
            uml::gnss::protocol::deviceId);
        /* The cameras, after the GNSS receiver. A session that is blocked
         * lists the same cameras and delivers black frames, and its side keys
         * report Android's camera lens cover; a host with no camera gets no
         * device and no cover. */
        kernarium::camera::recompose(cameras_);
        /* The boot starts with the run's mode in force, which the application
         * may have changed since the run began. */
        const auto cameraMode = cameraModeControl().bootStarts();
        std::printf(
            "Kernarium: cameras: layout %s, %s, %s%s, device turned %u "
            "degrees\n",
            cameras_.layout.c_str(),
            cameras_.tier == uml::camera::CameraTier::small
                ? "small tier" : "large tier",
            cameraMode == uml::camera::CameraMode::live ? "live" : "blocked",
            request_.camera.coverFollowed ? ", switched in the boot" : "",
            cameraRotation().degrees());
        if (cameras_.hasCameras()) {
            auto cameraOptions = kernarium::camera::deviceOptions(
                cameras_, cameraMode,
                cameraStateReceiver(), cameraRotation(),
                cameraBackgroundVideo());
            if (request_.camera.coverFollowed) {
                boot->cameraModeSwitch =
                    std::make_shared<uml::camera::CameraModeSwitch>();
                cameraOptions.modeSwitch = boot->cameraModeSwitch;
            }
            /* A still that does not end in a picture says why in the session
             * record's camera slot, which a bug report carries (numbers and
             * fixed words only). */
            cameraOptions.onStillFailure =
                [](const uml::platform::CameraStillFailure& failure) {
                    uml::runtime::note_camera_still_failure(failure);
                };
            /* How each camera is presented to the guest (its mounting, what
             * its connections were set to, the photo output's compensation)
             * goes to the same slot, in numbers and fixed words. */
            cameraOptions.onCameraPresentation =
                [](const uml::platform::CameraPresentation& presentation) {
                    uml::runtime::note_camera_presentation(presentation);
                };
            /* A camera of the guest in video mode (its video runs and the
             * guest asks for it stabilized) opens the microphone before the
             * guest records, when the Microphone setting allows it, so a
             * recording does not begin in silence. */
            cameraOptions.onVideoMode = [](bool inMode) {
                std::printf("Kernarium: camera video mode %s\n",
                            inMode ? "on" : "off");
                microphoneSwitch()->setStandby(inMode);
            };
            boot->camera = uml::camera::makeInProcessCameraService(
                cameras_.source, std::move(cameraOptions),
                sharedMemoryRegions_);
            boot->descriptors.append_virtio(arguments,
                boot->camera->takeConnectionDescriptor(),
                uml::camera::cameraDeviceId);
        }
        if (uml::camera::lensCoverAdvertised(
                cameraMode, cameras_.layout, request_.camera.coverFollowed))
            boot->keyboard->setSwitch(
                {uml::input::virtio::protocol::switchCameraLensCover,
                 cameraMode == uml::camera::CameraMode::blocked});
#endif
#if KERNARIUM_RUNTIME_HARDWARE_INPUT
        /* The hardware keyboard, mouse and pointer come last and stay
         * unplugged until the application plugs them; they are found by name,
         * never by the device's index. */
        {
            using uml::input::virtio::DeviceKind;
            using uml::input::virtio::InProcessInputService;
            boot->hardwareKeyboard = std::make_unique<InProcessInputService>(
                DeviceKind::hardwareKeyboard);
            boot->hardwareMouse =
                std::make_unique<InProcessInputService>(DeviceKind::mouse);
            boot->hardwarePointer =
                std::make_unique<InProcessInputService>(DeviceKind::pointer);
            boot->hardwareInput =
                std::make_shared<uml::input::virtio::HardwareInput>(
                    boot->hardwareKeyboard->events(),
                    boot->hardwareMouse->events(),
                    boot->hardwarePointer->events());
            for (auto* device :
                 {boot->hardwareKeyboard.get(), boot->hardwareMouse.get(),
                  boot->hardwarePointer.get()}) {
                boot->descriptors.append_virtio(arguments,
                    device->takeConnectionDescriptor(),
                    uml::input::virtio::protocol::deviceId);
            }
        }
#endif
        /* The stylus comes after every other device, so that no other device's
         * index moves, and is found by name like the devices before it. */
        if (request_.stylus) {
            boot->stylus =
                std::make_unique<uml::input::virtio::InProcessInputService>(
                    uml::input::virtio::DeviceKind::stylus);
            boot->descriptors.append_virtio(arguments,
                boot->stylus->takeConnectionDescriptor(),
                uml::input::virtio::protocol::deviceId);
        }
#if KERNARIUM_RUNTIME_ANDROID_GUEST
        /* The release's read-only system disk is the guest's only block
         * device, and the instance's folders (and the shared storage's, when
         * the request names one) its darwinfs shares. The selected ramdisk is
         * exposed from the system disk without a standalone image. */
        for (auto& argument :
             request_.androidStorage->launchArguments(androidBoot_))
            arguments.push_back(std::move(argument));
        if (switchedOn("KERNARIUM_FILES_WINDOW"))
            uml::android::addFilesWindow(arguments);
        arguments.insert(arguments.end(), request_.unpackedArguments.begin(),
                         request_.unpackedArguments.end());
        /* The release the guest boots, as its files state it: the
         * ahead-of-time component runs only with the release it was made
         * from. A release that states none gets no such code, and neither
         * does a launch whose request keeps it out (android_aot_disabled). */
        if (request_.aotDisabled)
            std::fputs(
                "Kernarium: the launch states no ahead-of-time release; the "
                "guest runs on the engine alone\n",
                stderr);
        if (auto argument = kernarium::aot::releaseArgument(
                request_.aotDisabled, *request_.androidStorage);
            !argument.empty())
            arguments.push_back(std::move(argument));
        appendKernelCommandLine(
            arguments,
            *request_.androidStorage,
            request_.dotsPerInch,
            request_.guestProcessorCount,
            request_.adbPublicKey,
            request_.timeZone,
            request_.hostFeatures,
            cameras_.layout,
            request_.identity.serial,
            request_.displayCutout,
            request_.networkMode);
        /* The person's safe start is the run's first boot alone: a restart
         * inside the run (Android's Restart, a reboot from a root manager)
         * boots without it. */
        if (const auto safe = uml::android::safeModeArgument(
                request_.androidSafeMode,
                bootIndex.load(std::memory_order_acquire), false);
            !safe.empty()) {
            arguments.emplace_back(safe);
            std::fputs(
                "Kernarium: the first boot starts in safe mode\n", stderr);
        }
#else
        if (!request_.image) {
            /* A sealed ext4 derivative is attached read-only; the per-run
             * /init mounts either kind of image beneath the overlay. */
            if (request_.derivativeRootfs)
                arguments.emplace_back("ubd0cr=" + request_.rootfsPath);
            arguments.emplace_back("systemd.unit=" + request_.systemdUnit);
            arguments.emplace_back("plymouth.enable=0");
        }
#endif
        boot->pointers.reserve(arguments.size());
        for (const auto& argument : arguments)
            boot->pointers.push_back(argument.c_str());
        requireKernelCommandLineFits(boot->pointers);
        boot->consoleRegistration.emplace(*boot->console);
        boot->inputRegistration.emplace(
            *boot->touchscreen, *boot->keyboard, boot->stylus.get());
        boot->vsockRegistration.emplace(boot->vsock->endpoint);
#if KERNARIUM_RUNTIME_ANDROID_GUEST
        boot->gnssRegistration.emplace(boot->gnss->endpoint);
#endif
#if KERNARIUM_RUNTIME_HARDWARE_INPUT
        boot->hardwareInputRegistration.emplace(boot->hardwareInput);
#endif
#if KERNARIUM_RUNTIME_ANDROID_GUEST
        boot->audioCodec = std::make_unique<uml::audio_codec::Service>(
            [endpoint = boot->vsock->endpoint] {
                return endpoint->connect(uml::audio_codec::protocol::port,
                    std::chrono::seconds(1));
            });
#endif
        return boot;
    }

    /* The kernel exits the process when its arguments do not fit its command
     * line, so a launch whose arguments, as the emulator completes them, do
     * not is refused here, with the reason. */
    void requireKernelCommandLineFits(
        const std::vector<const char*>& pointers) const
    {
#if KERNARIUM_RUNTIME_ANDROID_GUEST
        const std::string_view rootfs;
#else
        const std::string_view rootfs = request_.rootfsPath;
#endif
        const auto prepared = uml::emulator::prepare_emulator_options(
            static_cast<int>(pointers.size()), pointers.data(), rootfs);
        /* The run reports why it is invalid itself. */
        if (!prepared.valid)
            return;
        const auto length =
            kernarium::adb::kernelCommandLineLength(prepared.arguments);
        if (!kernarium::adb::fitsKernelCommandLine(length))
            throw std::runtime_error(kernarium::adb::commandLineTooLong(length));
    }

#if KERNARIUM_RUNTIME_ANDROID_GUEST
    /* Every boot, the first and each restart, acts on the guest's bootloader
     * message first (a retry of the same boot keeps its choice). With nothing
     * chosen, what the boot waits for when the
     * message holds RescueParty's request, which the application answers, or
     * Android's factory reset, which the application carries out, before the
     * guest boots again. A boot then places the release's seeds in the data
     * folder, which the guest has not mounted yet. A run that asked for root
     * boots the release's root ramdisk every time. */
    [[nodiscard]] std::optional<kernarium::restart::BootStart>
    chooseAndroidBoot()
    {
        const auto action = request_.androidStorage->takeBootloaderRequest(
            uml::android::FactoryReset::leave);
        if (action == uml::android::BootloaderAction::rescuePrompt)
            return kernarium::restart::BootStart::rescuePrompt;
        if (action == uml::android::BootloaderAction::factoryReset)
            return kernarium::restart::BootStart::factoryReset;
        sayBootloaderAction(action);
        /* The seeds that require root wait for a start with KernelSU on,
         * and the development seeds for a run that asks for them. */
        const bool kernelSUOn =
            request_.androidKernelSU == kernarium::androidroot::KernelSU::on ||
            request_.androidKernelSU == kernarium::androidroot::KernelSU::safe;
        saySeeds(request_.androidStorage->placeSeeds(
            kernelSUOn, request_.androidDevelopmentSeeds));
        androidBoot_ = request_.androidStorage->selectBoot(request_.androidRoot);
        return std::nullopt;
    }

    static uml::runtime::BootKernelSU bootKernelSU(
        kernarium::androidroot::KernelSU switch_) noexcept
    {
        switch (switch_) {
        case kernarium::androidroot::KernelSU::off:
            return uml::runtime::BootKernelSU::off;
        case kernarium::androidroot::KernelSU::on:
            return uml::runtime::BootKernelSU::on;
        case kernarium::androidroot::KernelSU::safe:
            return uml::runtime::BootKernelSU::safe;
        case kernarium::androidroot::KernelSU::unstated:
            break;
        }
        return uml::runtime::BootKernelSU::unreported;
    }

    static uml::runtime::BootRamdisk bootRamdisk(
        const uml::android::BootSelection& boot) noexcept
    {
        switch (boot.kind()) {
        case uml::android::RamdiskKind::root:
            return uml::runtime::BootRamdisk::root;
        case uml::android::RamdiskKind::stock:
            break;
        }
        return uml::runtime::BootRamdisk::stock;
    }

    uml::android::BootSelection androidBoot_ {};
    /* The run's cameras, discovered before the first boot (`adoptCameras`). */
    kernarium::camera::Presentation cameras_;
#endif

    const GuestRequest request_;
    uml::gpu::InProcessGpuService& gpu_;
    const std::shared_ptr<uml::virtio::SharedMemoryRegions>
        sharedMemoryRegions_;
    const std::shared_ptr<uml::video::VideoPictureIndex> videoPictures_;
    AppNetwork& network_;
    uml_emulator* emulator_ {};
    std::unique_ptr<Boot> boot_;
};

constexpr std::uint64_t mebibyte = 1024ULL * 1024ULL;
#if DARWIN_UML_X86_64_USERSPACE_ONLY && DARWIN_UML_X86_64_JIT
kernarium::imagejit::Reservation imageJitReservation;
#endif

/* The host GPU's budget for a guest of `guestMemoryMiB` and
 * `guestProcessorCount` vCPUs with the launch parameters `boot` states, which
 * is what both the application's warning and the run use.
 *
 * `usesPreparedJitMemory` says whether the guest runs on the executable memory
 * a debugger prepared for this process. That memory is wired from the moment
 * it is prepared, which may be long before the start, and it stays so. A JIT
 * run's cache term is that memory, so the plan holds it already. A run that
 * does not use it (the JIT is off, or the guest changed after the memory was
 * prepared) carries it beside its own cache, and the plan counts it as engine
 * memory so the GPU does not take what it holds. The application's estimate
 * before a start takes the memory as used. */
uml::emulator::GpuBudgetPlan planGpuBudget(
    const kernarium_runtime_boot* boot,
    std::uint32_t guestMemoryMiB,
    std::uint32_t guestProcessorCount,
    bool usesPreparedJitMemory
#if DARWIN_UML_X86_64_USERSPACE_ONLY && DARWIN_UML_X86_64_JIT
    , std::size_t reservedJitBytes = 0
#endif
    )
{
    std::uint64_t unusedJitMemory = 0;
    if (!usesPreparedJitMemory)
#if DARWIN_UML_X86_64_USERSPACE_ONLY && DARWIN_UML_X86_64_JIT
        unusedJitMemory = kernarium::imagejit::charge(
            uml::runtime::prepared_jit_region_bytes(), reservedJitBytes);
#else
        unusedJitMemory = uml::runtime::prepared_jit_region_bytes();
#endif
    auto plan = uml::emulator::plan_gpu_budget(
        static_cast<std::uint64_t>(guestMemoryMiB) * mebibyte,
        /* The host sets the limit; a launch states neither it nor the
         * gadget cache. */
        0,
        0,
        guestProcessorCount,
        {
            .application = boot->gpu_budget_application_mib * mebibyte,
            .engine_rest =
                boot->gpu_budget_engine_mib * mebibyte + unusedJitMemory,
            .headroom = boot->gpu_budget_headroom_mib * mebibyte,
        });
#if UML_GPU_SOFTWARE_RENDERER
    /* The Simulator's renderer draws on the CPU and holds no device memory,
     * so no GPU budget applies and a limit, which the Simulator never
     * states, cannot leave the GPU short: plan as if there were none. */
    plan.process_limit = 0;
    plan.budget = uml::platform::compute_gpu_budget({
        .process_limit = 0,
        .guest_memory = plan.guest_memory,
    });
#endif
    return plan;
}

int runtimePlanGpuBudget(
    std::uint32_t guestMemoryMiB,
    std::uint32_t guestProcessorCount,
    std::uint32_t applicationMiB,
    std::uint32_t engineMiB,
    std::uint32_t headroomMiB,
    kernarium_runtime_gpu_budget* plan)
{
    if (plan == nullptr || plan->struct_size < sizeof(*plan) ||
        guestMemoryMiB == 0 || guestProcessorCount == 0)
        return -UML_EMULATOR_INVALID_ARGUMENT;
    kernarium_runtime_boot parameters {};
    parameters.gpu_budget_application_mib = applicationMiB;
    parameters.gpu_budget_engine_mib = engineMiB;
    parameters.gpu_budget_headroom_mib = headroomMiB;
    const auto planned = planGpuBudget(
        &parameters, guestMemoryMiB, guestProcessorCount, true);
    const std::uint32_t size = plan->struct_size;
    *plan = {};
    plan->struct_size = size;
    plan->short_of_floor = planned.budget.short_of_floor ? 1U : 0U;
    plan->budget_bytes = planned.budget.bytes;
    plan->process_limit_bytes = planned.process_limit;
    plan->available_bytes = planned.budget.available;
    plan->guest_memory_bytes = planned.guest_memory;
    plan->engine_bytes = planned.engine;
    plan->application_bytes = planned.parameters.application;
    plan->headroom_bytes = planned.parameters.headroom;
    return 0;
}

#if KERNARIUM_RUNTIME_ANDROID_GUEST
/* Where all instances keep what their guests decompress of the system disk
 * (block/unpacked_files.hpp): the caches folder, which iOS may empty while the
 * application does not run and leaves out of backups. */
[[nodiscard]] std::filesystem::path unpackedFilesFolder()
{
    @autoreleasepool {
        NSString* const caches = NSSearchPathForDirectoriesInDomains(
            NSCachesDirectory, NSUserDomainMask, YES).firstObject;
        if (caches == nil)
            return {};
        return [caches stringByAppendingPathComponent:@"unpacked-files"]
            .fileSystemRepresentation;
    }
}

/* The caller's absolute path, at most PATH_MAX - 1 bytes, read no further. */
[[nodiscard]] bool absolutePath(const char* text, std::string& path)
{
    if (text == nullptr)
        return false;
    const std::size_t length = ::strnlen(text, PATH_MAX);
    if (length == 0 || length == PATH_MAX || text[0] != '/')
        return false;
    path.assign(text, length);
    return true;
}
#endif

/* What a request states before the adb key was added to it. A request this
 * large states everything but the key. */
constexpr std::size_t bootSizeBeforeAdbKey =
    offsetof(kernarium_runtime_boot, android_adb_public_key);

/* What a request states before the time zone was added to it: everything but
 * the time zone, the adb key included. */
constexpr std::size_t bootSizeBeforeTimeZone =
    offsetof(kernarium_runtime_boot, android_time_zone);

/* What a request states before the session record was added to it. */
constexpr std::size_t bootSizeBeforeSessionRecord =
    offsetof(kernarium_runtime_boot, session_record_path);

/* What a request states before the JIT choice was added to it: everything but
 * use_jit, the session record included. */
constexpr std::size_t bootSizeBeforeJit =
    offsetof(kernarium_runtime_boot, use_jit);

/* What a request states with the host sockets, the host video layers and
 * the shared storage directory (runtime API 47). */
constexpr std::size_t bootSizeWithHostMedia =
    offsetof(kernarium_runtime_boot, android_host_media_path) +
    sizeof(kernarium_runtime_boot::android_host_media_path);

#if KERNARIUM_RUNTIME_ANDROID_GUEST
/* What a request states with the display cutout (runtime API 48). Only an
 * Android guest reads it. */
constexpr std::size_t bootSizeWithDisplayCutout =
    offsetof(kernarium_runtime_boot, android_display_cutout) +
    sizeof(kernarium_runtime_boot::android_display_cutout);
#endif

#if KERNARIUM_RUNTIME_ANDROID_GUEST
/* What a request states with the network mode (runtime API 52). Only an
 * Android guest reads it. */
constexpr std::size_t bootSizeWithNetworkMode =
    offsetof(kernarium_runtime_boot, network_mode) +
    sizeof(kernarium_runtime_boot::network_mode);
#endif

#if KERNARIUM_RUNTIME_ANDROID_GUEST
/* What a request states with the development seeds (runtime API 66). Only an
 * Android guest reads it. */
constexpr std::size_t bootSizeWithDevelopmentSeeds =
    offsetof(kernarium_runtime_boot, android_development_seeds) +
    sizeof(kernarium_runtime_boot::android_development_seeds);
#endif

/* What a request states with the host video layers (runtime API 47). */
constexpr std::size_t bootSizeWithHostVideoLayers =
    offsetof(kernarium_runtime_boot, host_video_layers) +
    sizeof(kernarium_runtime_boot::host_video_layers);

#if KERNARIUM_RUNTIME_ANDROID_GUEST
/* What a request states before the host features were added to it (runtime API
 * 31; the word was reserved, and zero, before). Only an Android guest reads
 * them. */
constexpr std::size_t bootSizeBeforeHostFeatures =
    offsetof(kernarium_runtime_boot, android_host_features);
#endif

/* The JIT cache budget a boot that asks for the JIT runs with, or zero when it
 * runs on gadgets. Preparing again is cheap when an earlier prepare_jit
 * succeeded, and it is what prepares the memory for a caller that never called
 * prepare_jit. */
std::size_t readyJitCacheBudget(
    std::uint32_t guestMemoryMiB, std::uint32_t guestProcessorCount)
{
    const std::size_t memory =
        static_cast<std::size_t>(guestMemoryMiB) * mebibyte;
    const char* reason = nullptr;
    switch (uml::runtime::prepare_jit_memory(
        memory, guestProcessorCount,
        uml::emulator::default_jit_executor_cache_budget)) {
    case uml::runtime::JitMemoryStatus::ready:
        return uml::runtime::jit_cache_budget_for(
            memory, guestProcessorCount);
    case uml::runtime::JitMemoryStatus::unsupported:
        reason = "this runtime cannot make executable memory";
        break;
    case uml::runtime::JitMemoryStatus::no_debugger:
        reason = "no debugger is attached";
        break;
    case uml::runtime::JitMemoryStatus::failed:
        reason = "the executable memory could not be prepared";
        break;
    case uml::runtime::JitMemoryStatus::other_settings:
        reason = "the executable memory was prepared for other settings";
        break;
    }
    std::printf(
        "Kernarium: running on gadgets, not the JIT: %s\n", reason);
    return 0;
}

#if DARWIN_UML_X86_64_USERSPACE_ONLY
int runGuest(
#else
int runtimeRun(
#endif
    KernariumMetalView view,
    const kernarium_runtime_boot* boot)
{
    try {
        /* A pre-existing Swift worker need not inherit the initial main-thread
         * mask. Keep the launcher itself ineligible for ITIMER_REAL throughout
         * the managed run; every runtime worker it creates inherits this mask.
         */
        ScopedGuestTimerBlock guestTimerBlock;
        ActiveRuntime active;
        if (view == nullptr || boot == nullptr ||
            boot->struct_size < bootSizeBeforeAdbKey) {
            std::fputs("Kernarium: invalid boot request\n", stderr);
            return -UML_EMULATOR_INVALID_ARGUMENT;
        }
        /* Read only from a request large enough to hold it, and no further
         * than the longest key: the string is the caller's. */
        std::string adbPublicKey;
        if (boot->struct_size >= bootSizeBeforeTimeZone &&
            boot->android_adb_public_key != nullptr) {
            const std::size_t length = ::strnlen(
                boot->android_adb_public_key,
                kernarium::adb::maximumKeyLength + 1U);
            if (!kernarium::adb::validPublicKey(
                    {boot->android_adb_public_key, length})) {
                std::fputs("Kernarium: invalid adb public key\n", stderr);
                return -UML_EMULATOR_INVALID_ARGUMENT;
            }
            adbPublicKey.assign(boot->android_adb_public_key, length);
        }
        /* The same for the time zone, which differs in one respect: a name
         * that is not valid is dropped, because the guest keeps its own zone
         * without one and no boot should fail over it. */
        std::string timeZone;
        if (boot->struct_size >= bootSizeBeforeSessionRecord &&
            boot->android_time_zone != nullptr) {
            const std::size_t length = ::strnlen(
                boot->android_time_zone,
                kernarium::timezone::maximumLength + 1U);
            if (kernarium::timezone::validIdentifier(
                    {boot->android_time_zone, length}))
                timeZone.assign(boot->android_time_zone, length);
            else
                std::fputs(
                    "Kernarium: ignoring an invalid time zone name\n",
                    stderr);
        }
        const uint32_t width = boot->width;
        const uint32_t height = boot->height;
        const uint32_t dotsPerInch = boot->dots_per_inch;
        const uint32_t guestMemoryMiB = boot->guest_memory_mib;
        const uint32_t guestProcessorCount = boot->guest_processor_count;
        if (width == 0 || height == 0 ||
            width > uml::gpu::protocol::maximumEdidDimension ||
            height > uml::gpu::protocol::maximumEdidDimension ||
            dotsPerInch == 0) {
            std::fputs("Kernarium: invalid display geometry\n", stderr);
            return -UML_EMULATOR_INVALID_ARGUMENT;
        }
        if (boot->auto_resize_guest > 1U) {
            std::fputs("Kernarium: invalid display resize policy\n", stderr);
            return -UML_EMULATOR_INVALID_ARGUMENT;
        }
        const NSUInteger hostProcessorCount =
            [NSProcessInfo processInfo].processorCount;
        const uint32_t maximumGuestProcessorCount = hostProcessorCount == 0
            ? 1U : static_cast<uint32_t>(hostProcessorCount);
        /* The sizes the settings offer, by the rule the loader answers them
         * with, and no others. */
        const uint32_t guestMemoryCeilingMiB =
            uml::runtime::guest_memory::process_guest_memory_ceiling_mib(
                uml::platform::running_ios_app_on_macos(),
                [NSProcessInfo processInfo].physicalMemory);
        if (guestProcessorCount == 0 ||
            guestProcessorCount > maximumGuestProcessorCount ||
            !uml::runtime::guest_memory::guest_memory_admitted(
                guestMemoryMiB, guestMemoryCeilingMiB)) {
            std::fprintf(stderr,
                "Kernarium: invalid guest CPU or memory configuration: "
                "%u vCPUs (1 to %u), %u MiB (%u to %u in %u MiB steps)\n",
                guestProcessorCount, maximumGuestProcessorCount,
                guestMemoryMiB,
                uml::runtime::guest_memory::guest_memory_minimum_mib,
                guestMemoryCeilingMiB,
                uml::runtime::guest_memory::guest_memory_step_mib);
            return -UML_EMULATOR_INVALID_ARGUMENT;
        }
        GuestRequest request;
        std::uint32_t grantedRefreshRate = 60;
        request.adbPublicKey = std::move(adbPublicKey);
        request.timeZone = std::move(timeZone);
        if (boot->struct_size >= bootSizeBeforeJit &&
            boot->session_record_path != nullptr) {
            const std::size_t length =
                ::strnlen(boot->session_record_path, PATH_MAX);
            if (length == 0 || length == PATH_MAX) {
                std::fputs("Kernarium: invalid session record path\n",
                    stderr);
                return -UML_EMULATOR_INVALID_ARGUMENT;
            }
            request.sessionRecordPath.assign(boot->session_record_path,
                length);
        }
        request.dotsPerInch = dotsPerInch;
        request.guestMemoryMiB = guestMemoryMiB;
        request.guestProcessorCount = guestProcessorCount;
        if (boot->struct_size >=
            bootSizeBeforeJit + sizeof(boot->use_jit)) {
            request.statedEngine = boot->use_jit;
            if (kernarium::engine::asksForJit(boot->use_jit))
                request.jitCacheBudget =
                    readyJitCacheBudget(guestMemoryMiB, guestProcessorCount);
        }
        request.stylus = kernarium::stylus::requested(*boot);
        if (boot->struct_size >= bootSizeWithHostMedia) {
            if (boot->host_sockets > KERNARIUM_RUNTIME_SOCKETS_HOST_NETWORK) {
                std::fputs("Kernarium: invalid host sockets choice\n", stderr);
                return -UML_EMULATOR_INVALID_ARGUMENT;
            }
            request.hostSockets = boot->host_sockets;
#if KERNARIUM_RUNTIME_ANDROID_GUEST
            if (boot->android_host_media_path != nullptr) {
                const std::size_t length =
                    ::strnlen(boot->android_host_media_path, PATH_MAX);
                if (length == 0 || length == PATH_MAX ||
                    boot->android_host_media_path[0] != '/') {
                    std::fputs("Kernarium: invalid shared storage directory\n",
                        stderr);
                    return -UML_EMULATOR_INVALID_ARGUMENT;
                }
                request.hostMediaPath.assign(
                    boot->android_host_media_path, length);
            }
#endif
        }
        request.hostVideoLayers =
            boot->struct_size >= bootSizeWithHostVideoLayers &&
            boot->host_video_layers != 0;
#if KERNARIUM_RUNTIME_ANDROID_GUEST
        /* A shape the guest could not read, or one that would make more than
         * one argument, is dropped: the guest then has no cutout. */
        if (boot->struct_size >= bootSizeWithDisplayCutout &&
            boot->android_display_cutout != nullptr) {
            const std::size_t length = ::strnlen(boot->android_display_cutout,
                uml::android::maximumDisplayCutoutLength + 1U);
            const std::string_view value {boot->android_display_cutout, length};
            if (uml::android::validDisplayCutoutValue(value))
                request.displayCutout.assign(value);
            else
                std::fputs("Kernarium: ignoring an invalid display cutout\n",
                    stderr);
        }
        if (boot->struct_size >= bootSizeWithNetworkMode) {
            if (kernarium::network::modeName(boot->network_mode).empty()) {
                std::fputs("Kernarium: invalid network mode\n", stderr);
                return -UML_EMULATOR_INVALID_ARGUMENT;
            }
            request.networkMode = boot->network_mode;
        }
        request.androidDevelopmentSeeds =
            boot->struct_size >= bootSizeWithDevelopmentSeeds &&
            boot->android_development_seeds != 0U;
#endif
#if KERNARIUM_RUNTIME_ANDROID_GUEST
        /* A bit the runtime has no row for is dropped, because a feature
         * never fails a boot: the guest finds the others and not that one. */
        if (boot->struct_size >= bootSizeBeforeHostFeatures +
                sizeof(boot->android_host_features)) {
            const std::uint32_t unknown = kernarium::hostfeatures::unknownBits(
                boot->android_host_features);
            if (unknown != 0)
                std::fprintf(
                    stderr,
                    "Kernarium: ignoring unknown host features 0x%x\n",
                    unknown);
            request.hostFeatures = boot->android_host_features & ~unknown;
            /* The one 120 Hz mode is granted here, once: to a run on an iPhone
             * or iPad whose boot view's own screen shows 100 frames a second
             * or more, for a display size whose EDID can state 120 Hz. The
             * answer is the host-feature bit and the guest's boot property,
             * the display's rate (EDID and pacing), and what the application
             * reads of the run (statistics.display_refresh_hz). A request on
             * any other keeps the 60 Hz display, and the guest is not told of
             * a mode it will not find. */
            if ((request.hostFeatures &
                 KERNARIUM_RUNTIME_ANDROID_HOST_HIGH_REFRESH) != 0) {
                grantedRefreshRate = uml::gpu::NativeDisplay::grantedRefreshRate(
                    120U, (__bridge void*)view, width, height);
                if (grantedRefreshRate != 120U) {
                    std::fputs(
                        "Kernarium: this display has no 120 Hz mode: keeping "
                        "60 Hz\n",
                        stderr);
                    request.hostFeatures &=
                        ~KERNARIUM_RUNTIME_ANDROID_HOST_HIGH_REFRESH;
                }
            }
        }
        request.aotDisabled = kernarium::aot::aotDisabled(*boot);
        /* The identity a request states is kept as given: a value that is not
         * valid fails the run, since the caller wants exactly that one. */
        const auto statedIdentity = kernarium::identity::readRequest(*boot);
        if (statedIdentity.invalid) {
            std::fputs(
                "Kernarium: invalid Android serial number or ethernet "
                "address\n",
                stderr);
            return -UML_EMULATOR_INVALID_ARGUMENT;
        }
        /* The camera is read the same way, and never fails a boot: what is not
         * a mode or a path is dropped, with a line. */
        request.camera = kernarium::camera::readRequest(*boot);
        if (request.camera.unknownMode)
            std::fprintf(
                stderr,
                "Kernarium: ignoring unknown camera mode %u; the cameras are "
                "blocked\n",
                boot->android_camera_mode);
        if (request.camera.invalidCalibrationPath)
            std::fputs(
                "Kernarium: ignoring an invalid camera calibration path; "
                "colour data stays in memory\n",
                stderr);
        if (const auto refusal = kernarium::imageboot::refusalFor(
                kernarium::imageboot::shapesOf(boot),
                kernarium::imageboot::androidRuntimeShapes);
            !refusal.empty()) {
            std::fprintf(stderr, "Kernarium: %s\n", refusal.c_str());
            return -UML_EMULATOR_INVALID_ARGUMENT;
        }
        /* Records and reads ahead for as long as the guest runs. */
        std::optional<uml::android::BootReadahead> readahead;
        /* Keeps what this guest decompresses of the system disk. */
        std::optional<uml::android::UnpackedFiles> unpacked;
        std::string dataFolder;
        std::string metadataFolder;
        if (boot->android_release_path == nullptr ||
            !absolutePath(boot->android_data_folder_path, dataFolder) ||
            !absolutePath(boot->android_metadata_folder_path, metadataFolder)) {
            std::fputs("Kernarium: incomplete Android bundle or invalid data or "
                       "metadata folder\n", stderr);
            return -UML_EMULATOR_INVALID_ARGUMENT;
        }
        try {
            const std::filesystem::path release = boot->android_release_path;
            const uml::android::InstanceFolders folders {
                dataFolder, metadataFolder};
            uml::android::checkFolderPaths(folders);
            /* A release this runtime cannot start is refused before the
             * folders are touched. */
            (void)uml::android::readLayout(
                release / uml::android::releaseLayout);
            /* Locked from the folders' preparation to the identity's
             * resolution: a start that makes them and a start that finds them
             * are not interleaved. The identity comes from the file beside the
             * data folder unless the request states values, and a data folder
             * this start made is a new installation. The host's own messages
             * never carry the values. */
            const auto prepared = uml::android::prepareInstallation(
                folders,
                kernarium::identity::identityRequest(
                    statedIdentity, folders.data,
                    { release / uml::android::releaseSystemDisk,
                      release / uml::android::releaseRootBootImage }));
            const auto& resolved = prepared.identity;
            if (prepared.folders.dataCreated)
                std::puts("Kernarium: made the instance's data folder");
            if (prepared.folders.metadataCreated)
                std::puts("Kernarium: made the instance's metadata folder");
            else if (prepared.folders.miscCreated)
                std::puts("Kernarium: made the bootloader message file again");
            switch (resolved.outcome) {
            case uml::android::IdentityOutcome::created:
                std::puts("Kernarium: made the installation's identity");
                break;
            case uml::android::IdentityOutcome::replaced:
                std::puts(
                    "Kernarium: replaced an identity file that was not valid");
                break;
            case uml::android::IdentityOutcome::unsaved:
                std::puts(
                    "Kernarium: the identity file cannot be kept; this start "
                    "uses values it will not keep");
                break;
            case uml::android::IdentityOutcome::fixed:
            case uml::android::IdentityOutcome::stated:
            case uml::android::IdentityOutcome::kept:
                break;
            }
            /* The Bluetooth values are the application's controller's, which
             * reads them from their file; the run keeps what the guest is
             * given, and nothing of the runtime holds them past this call. */
            if (resolved.outcome == uml::android::IdentityOutcome::kept &&
                resolved.bluetoothOutcome ==
                    uml::android::BluetoothOutcome::created)
                std::puts(
                    "Kernarium: made the installation's Bluetooth values");
            else if (resolved.outcome != uml::android::IdentityOutcome::unsaved &&
                     resolved.bluetoothOutcome ==
                         uml::android::BluetoothOutcome::unsaved)
                std::puts(
                    "Kernarium: the Bluetooth values cannot be kept; this "
                    "start uses values it will not keep");
            request.identity = kernarium::identity::guestIdentity(resolved);
            request.androidStorage.emplace(
                release, folders, request.hostMediaPath);
            if (switchedOn("KERNARIUM_UNPACKED_FILES")) {
                auto pieces = uml::android::unpackedRequest(
                    *request.androidStorage, unpackedFilesFolder());
                /* The application carries one release. */
                pieces.onlyRelease = true;
                unpacked.emplace(pieces);
                request.unpackedArguments = unpacked->launchArguments();
            }
            /* As early as the paths are known: the storage has the rest of the
             * preparation and the kernel's start to get ahead. */
            auto ahead = uml::android::readaheadRequest(
                *request.androidStorage,
                uml::android::identityFile(folders.data));
            ahead.prefetch = switchedOn("KERNARIUM_READAHEAD");
            ahead.record = switchedOn("KERNARIUM_READAHEAD_RECORD");
            if (unpacked)
                ahead.unpackedPieces = unpacked->piecesFile();
            ahead.unfinished = [] {
                return uml::runtime::console_init_observed() &&
                    !uml::runtime::console_boot_completed();
            };
            if (ahead.prefetch || ahead.record)
                readahead.emplace(std::move(ahead));
            request.camera.coverFollowed =
                releaseFollowsCameraCover(*request.androidStorage);
            /* The root ramdisk is the release's own file; a release that has
             * none cannot be asked for root. */
            request.androidRoot = kernarium::androidroot::rootMode(*boot);
            request.androidSafeMode = kernarium::androidroot::safeMode(*boot);
            if (request.androidRoot == uml::android::RootMode::on) {
                if (!request.androidStorage->carriesRoot()) {
                    std::fputs(
                        "Kernarium: this Android release carries no root "
                        "boot image\n",
                        stderr);
                    return -UML_EMULATOR_INVALID_ARGUMENT;
                }
                std::fputs(
                    "Kernarium: Android boots the release's root ramdisk\n",
                    stderr);
            }
            /* KernelSU is the kernel's: the run states its switch to the
             * emulator, and a request for it beside the root ramdisk, or a
             * word that is no switch, cannot be run. */
            const auto kernelSU = kernarium::androidroot::kernelSU(*boot);
            if (!kernelSU) {
                std::fputs(
                    "Kernarium: the request's KernelSU switch is not one this "
                    "runtime knows, or comes with the root ramdisk\n",
                    stderr);
                return -UML_EMULATOR_INVALID_ARGUMENT;
            }
            request.androidKernelSU = *kernelSU;
            if (*kernelSU == kernarium::androidroot::KernelSU::on)
                std::fputs("Kernarium: Android boots with KernelSU on\n",
                    stderr);
            else if (*kernelSU == kernarium::androidroot::KernelSU::safe)
                std::fputs(
                    "Kernarium: Android boots with KernelSU in safe mode\n",
                    stderr);
        } catch (const std::exception& error) {
            std::fprintf(
                stderr, "Kernarium: cannot prepare the Android storage: %s\n",
                error.what());
            return -UML_EMULATOR_INVALID_ARGUMENT;
        }
#else
        const auto shapes = kernarium::imageboot::shapesOf(boot);
        if (const auto refusal = kernarium::imageboot::refusalFor(
                shapes, kernarium::imageboot::linuxRuntimeShapes);
            !refusal.empty()) {
            std::fprintf(stderr, "Kernarium: %s\n", refusal.c_str());
            return -UML_EMULATOR_INVALID_ARGUMENT;
        }
        if (shapes == kernarium::imageboot::imageShape) {
            const int status = kernarium::imageboot::prepareRequest(
                boot, request.image);
            if (status != 0)
                return status;
        } else {
            const char* const rootfs = boot->rootfs_path;
            const char* const overlayPath = boot->overlay_path;
            if (!usableFile(rootfs) || !immutableExt4Rootfs(rootfs) ||
                !usableFile(overlayPath)) {
                std::fputs("Kernarium: invalid rootfs or overlay path\n", stderr);
                return -UML_EMULATOR_INVALID_ARGUMENT;
            }
            /* Both are named in UBD kernel arguments, which cannot carry a path
             * with whitespace, a quote, a comma or a colon as itself. */
            if (!uml::block::usable_ubd_path(rootfs) ||
                !uml::block::usable_ubd_path(overlayPath)) {
                std::fprintf(
                    stderr,
                    "Kernarium: %s cannot be named on the kernel command line; "
                    "rename it without spaces, quotes, commas or colons\n",
                    uml::block::usable_ubd_path(rootfs) ? overlayPath
                                                        : rootfs);
                return -UML_EMULATOR_INVALID_ARGUMENT;
            }
            request.rootfsPath = rootfs;
            request.overlayPath = overlayPath;
            request.derivativeRootfs = ext4Rootfs(rootfs);
        }
#endif
        /* A stop asked for before this run is not carried into it, and the
         * disposition every later run of the library returns to is set before
         * the first. */
        lifecycle.begin();
        ignoreBrokenPipes();
        (void)setvbuf(stdout, nullptr, _IONBF, 0);
        const auto bootingAt = std::chrono::steady_clock::now();
        std::printf(
            "Kernarium: booting %ux%u guest at %u DPI with mem=%uM "
            "ncpus=%u\n",
            width,
            height,
            dotsPerInch,
            guestMemoryMiB,
            guestProcessorCount);

        AppNetwork network;
#if KERNARIUM_RUNTIME_ANDROID_GUEST
        /* An Android guest mirrors the host's network: it has no user
         * network, so no eth0 for the installation's ethernet address to go
         * to and no user-network counts for the session record. */
#else
        const PublishNetworkCounts publishedCounts {network};
#endif
        const auto* networkCallbacks = network.callbacks();
#if KERNARIUM_RUNTIME_ANDROID_GUEST
        constexpr bool releaseOnPowerOff = true;
#else
        const bool releaseOnPowerOff = request.image.has_value();
#endif
        const auto destroy = &uml_emulator_destroy;
        std::unique_ptr<uml_emulator, decltype(destroy)> emulator {nullptr, destroy};
        int result = 0;
#if DARWIN_UML_X86_64_USERSPACE_ONLY && DARWIN_UML_X86_64_JIT
        std::size_t reservedJitBytes = 0;
        std::optional<kernarium::imagejit::Reservation::GadgetRun> imageGadgets;
        if (request.image && request.jitCacheBudget == 0) {
            imageGadgets.emplace(imageJitReservation);
            reservedJitBytes = imageGadgets->bytes();
        }
#endif
        {
            /* The host-visible shared-memory region belongs to the GPU backend,
             * and the video decoder fills capture buffers that live in it, so
             * both backends share one index of the ranges published there. */
            auto sharedMemoryRegions =
                std::make_shared<uml::virtio::SharedMemoryRegions>();
            /* The video decoder records the pictures it writes into guest
             * memory, and the GPU device looks the guest's video layers up
             * in them; like the region, the index outlives every boot. */
            auto videoPictures =
                std::make_shared<uml::video::VideoPictureIndex>(
                    request.hostVideoLayers);
            /* The decoder keeps its pictures' images for a host that shows
             * them, and none past its copy otherwise. */
            uml::video::keepVideoFrameImages(request.hostVideoLayers);
            struct ImagesKept final {
                ~ImagesKept() { uml::video::keepVideoFrameImages(false); }
            } imagesKept;
            ActiveVideoPicturesRegistration videoPicturesRegistration(
                videoPictures);
            /* GPU memory is charged to the application like guest RAM: the GPU's
             * budget is what the application's memory limit leaves after the
             * guest, the gadget cache and the launch's allowances, and at least
             * 352 MiB. The application has already warned the user when the limit
             * leaves less than the floor (runtimePlanGpuBudget); the guest boots
             * with the floor. */
            const auto gpuBudget = planGpuBudget(
                boot, guestMemoryMiB, guestProcessorCount,
                request.jitCacheBudget != 0
#if DARWIN_UML_X86_64_USERSPACE_ONLY && DARWIN_UML_X86_64_JIT
                , reservedJitBytes
#endif
                );
            /* The pool the GPU service gets is the budget less the host-side
             * memory of a live camera session, which the same limit holds. */
            std::uint64_t cameraReserve = 0;
#if KERNARIUM_RUNTIME_ANDROID_GUEST
            /* The cameras' memory tier follows the launch's fixed GPU budget.
             * The cameras are discovered here, before the pool is set, because
             * only a live session whose layout has cameras holds host memory,
             * and it holds what that layout lets it use; the guest takes the
             * presentation over for its boots. */
            request.gpuBudgetBytes = gpuBudget.budget.bytes;
            auto cameras = presentCameras(request);
            cameraReserve = uml::camera::liveCameraReserveMiB(
                                request.camera.mayGoLive
                                    ? uml::camera::CameraMode::live
                                    : uml::camera::CameraMode::blocked,
                                cameras.layout, cameras.reserved,
                                cameras.tier) *
                mebibyte;
#endif
            /* A pool of zero is no limit to the renderer: a reserve that
             * leaves none is a launch that cannot be given a pool. */
            if (uml::platform::gpu_pool_exhausted(
                    gpuBudget.budget, cameraReserve)) {
                std::fprintf(
                    stderr,
                    "Kernarium: live cameras would hold %llu MiB, all of the "
                    "%llu MiB GPU budget\n",
                    static_cast<unsigned long long>(cameraReserve >> 20),
                    static_cast<unsigned long long>(
                        gpuBudget.budget.bytes >> 20));
                return -UML_EMULATOR_INVALID_ARGUMENT;
            }
            const std::uint64_t deviceMemoryLimit =
                uml::platform::gpu_pool_bytes(gpuBudget.budget, cameraReserve);
            if (gpuBudget.budget.short_of_floor) {
                std::fprintf(
                    stderr,
                    "Kernarium: %s\n",
                    uml::emulator::describe_gpu_budget_shortfall(gpuBudget)
                        .c_str());
            }
#if UML_GPU_SOFTWARE_RENDERER
            std::puts(
                "Kernarium: no GPU budget: the software renderer holds no "
                "device memory");
#else
            std::printf(
                "Kernarium: GPU budget %llu MiB of a %llu MiB limit\n",
                static_cast<unsigned long long>(
                    gpuBudget.budget.bytes >> 20),
                static_cast<unsigned long long>(gpuBudget.process_limit >> 20));
            if (cameraReserve != 0)
                std::printf(
                    "Kernarium: live cameras hold %llu MiB of it: GPU pool "
                    "%llu MiB\n",
                    static_cast<unsigned long long>(cameraReserve >> 20),
                    static_cast<unsigned long long>(deviceMemoryLimit >> 20));
#endif
            /* The display outlives the guest: the GPU service keeps the view and
             * the frame mirror, and hands each boot its own connection. */
            uml::gpu::InProcessGpuService gpuService(
                uml::gpu::InProcessGpuOptions {
                    .displayMode = uml::gpu::DisplayMode::native,
                    .width = width,
                    .height = height,
                    .dotsPerInch = dotsPerInch,
                    .nativeView = (__bridge void*)view,
                    .autoResizeGuest = boot->auto_resize_guest != 0,
                    .refreshRate = grantedRefreshRate,
                    .sharedMemoryRegions = sharedMemoryRegions,
                    .videoPictures = videoPictures,
                    .deviceMemoryLimit = deviceMemoryLimit,
                });
            /* Discovery of the hardware encoder takes test encodes, so it starts
             * now and the capability check at each boot finds it done or nearly. */
            uml::platform::prepareVideoEncodeCapabilities();
#if !KERNARIUM_RUNTIME_ANDROID_GUEST
            /* The generic Linux boot's initrd, systemd target and automation
             * payload; an image boot has none of them. */
            std::optional<RunInitrd> initrd;
#if KERNARIUM_AUTOMATION_HARNESS
            std::unique_ptr<kernarium::harness::AutomationBoot> automation;
            if (!request.image) {
                automation =
                    kernarium::harness::AutomationBoot::fromEnvironment(
                        kernarium::console::output().stdoutMutex());
                if (automation)
                    std::fprintf(
                        stderr,
                        "Kernarium: automation boot with a %zu-byte payload "
                        "and target %s\n",
                        automation->payload().size(),
                        automation->systemdUnit().empty()
                            ? "graphical.target"
                            : automation->systemdUnit().c_str());
                initrd.emplace(
                    request.derivativeRootfs,
                    automation ? automation->payload()
                               : std::span<const std::byte> {});
                request.automation = automation.get();
                request.systemdUnit =
                    automation && !automation->systemdUnit().empty()
                    ? automation->systemdUnit()
                    : std::string {"graphical.target"};
            }
#else
            if (!request.image) {
                initrd.emplace(
                    request.derivativeRootfs, std::span<const std::byte> {});
                request.systemdUnit = "graphical.target";
            }
#endif
            if (initrd)
                request.initrdArgument = initrd->kernelArgument();
#endif
#if !KERNARIUM_RUNTIME_ANDROID_GUEST
            /* What the emulator takes as its own rootfs is the request's, the
             * one the command line check read (requireKernelCommandLineFits):
             * a Linux boot's rootfs, and for an image boot nothing, its image
             * being a disk argument of the guest's own. */
            const std::string emulatorRootfs = request.rootfsPath;
#endif
#if KERNARIUM_RUNTIME_ANDROID_GUEST
            const auto cameraRequest = request.camera;
            const auto networkMode = request.networkMode;
#endif
            /* Every boot's device services end before guest RAM is released. */
            RestartableGuest guest {
                std::move(request),
                gpuService,
                sharedMemoryRegions,
                videoPictures,
                network};
#if KERNARIUM_RUNTIME_ANDROID_GUEST
            guest.adoptCameras(std::move(cameras));
            /* The run's camera mode, which the application may change until
             * the run ends. */
            struct CameraModeRun final {
                explicit CameraModeRun(const kernarium::camera::Request& camera)
                {
                    cameraModeControl().begin(camera);
                }
                ~CameraModeRun() { cameraModeControl().end(); }
            } cameraModeRun {cameraRequest};
#endif
            const uml_emulator_config config {
                .abi_version = UML_EMULATOR_ABI_VERSION,
                .struct_size = sizeof(uml_emulator_config),
#if KERNARIUM_RUNTIME_ANDROID_GUEST
                .rootfs_path = nullptr,
#else
                .rootfs_path = emulatorRootfs.empty()
                    ? nullptr : emulatorRootfs.c_str(),
#endif
                .kernel_image = uml_elf_start,
                .kernel_image_size = static_cast<std::size_t>(
                    uml_elf_end - uml_elf_start),
                .network = networkCallbacks,
            };
            uml_emulator* created = nullptr;
            const int createResult = uml_emulator_create(&config, &created);
            if (createResult != UML_EMULATOR_OK) {
                std::fprintf(
                    stderr, "Kernarium: emulator creation failed: %d\n",
                    createResult);
                return createResult;
            }
            emulator.reset(created);
            guest.attach(emulator.get());
            /* The host devices, the GPU driver among them, start before the
             * guest does; the footprint log times that stretch. */
            if (FootprintReporter::enabled())
                std::printf("Kernarium: emulator created %.1f ms after booting\n",
                    std::chrono::duration<double, std::milli>(
                        std::chrono::steady_clock::now() - bootingAt).count());
            {
                /* The handle and the GPU stay registered between boots: a sync
                 * flushes what the last guest left open, a hold is applied to the
                 * next guest's GPU, and a stop reaches the loop. */
                ActiveEmulatorRegistration registration {emulator.get()};
                ActiveGpuRegistration gpuRegistration {gpuService};
                const VcpuQosForRun qosForRun;
#if KERNARIUM_RUNTIME_HARDWARE_INPUT
                const ActiveHardwareInputRun hardwareInputRequests;
#endif
                const FootprintReporter footprintReporter;
#if KERNARIUM_RUNTIME_ANDROID_GUEST
                const PortForwardsServed portForwardsServed {networkMode};
#endif
                result = kernarium::restart::run(guest);
            }
        }
        // Android and image boots can run again after a clean power-off, and
        // so can Android's restart into a factory reset or a rescue that the
        // run leaves to the application; a request found before the first
        // boot ends a run that never claimed the guest.
        const bool leftToApplication = KERNARIUM_RUNTIME_ANDROID_GUEST &&
            (result == KERNARIUM_RUNTIME_RESULT_FACTORY_RESET ||
             result == KERNARIUM_RUNTIME_RESULT_RESCUE_PROMPT);
        if ((releaseOnPowerOff && result == 0) || leftToApplication) {
            uml_emulator_run_end end {.struct_size = sizeof(end)};
            const bool read = uml_emulator_get_run_end(emulator.get(), &end) == UML_EMULATOR_OK;
            const uml_emulator_run_end_kind released =
                leftToApplication ? UML_EMULATOR_RUN_END_RESTART : UML_EMULATOR_RUN_END_POWER_OFF;
            if (leftToApplication && read && end.kind == UML_EMULATOR_RUN_END_NONE) {
                // Nothing ran.
            } else if (!read || end.kind != released) {
                result = -UML_EMULATOR_RUNTIME_ERROR;
            } else {
                const int status = result;
                result = uml_emulator_release_guest(emulator.get());
                for (unsigned attempt = 0;
                     result == -UML_EMULATOR_RUNTIME_ERROR &&
                     attempt < uml::emulator::restart_run_retries; ++attempt) {
                    std::this_thread::sleep_for(uml::emulator::restart_run_retry_delay);
                    result = uml_emulator_release_guest(emulator.get());
                }
                if (result != 0)
                    std::fprintf(stderr,
                        "Kernarium: clean shutdown could not release the guest: %d\n", result);
                else
                    result = status;
            }
        }
        std::printf("Kernarium: guest exited with status %d\n", result);
        return result;
    } catch (const std::exception& error) {
        std::fprintf(stderr, "Kernarium: startup failed: %s\n", error.what());
        return -UML_EMULATOR_RUNTIME_ERROR;
    } catch (...) {
        std::fputs("Kernarium: startup failed\n", stderr);
        return -UML_EMULATOR_RUNTIME_ERROR;
    }
}

#if DARWIN_UML_X86_64_USERSPACE_ONLY
int runtimeRun(KernariumMetalView view, const kernarium_runtime_boot* boot)
{
    const int status = runGuest(view, boot);
    if (boot != nullptr && kernarium::imageboot::imagePath(boot) != nullptr)
        return kernarium::imageboot::sessionResult(status,
            uml::runtime::process_guest_spent());
    return status;
}
#endif

void runtimeRequestStop(void)
{
    /* The handle drops a stop made while it is idle, which is what the gap
     * between two boots is, so the loop keeps the request itself and looks at
     * it before every run. */
    /* The carriers retire once the guest has stopped: the raise ends first,
     * while they live, and no later one starts. The request goes first, so a
     * boot that begins meanwhile closes the raise again. */
    kernarium::vcpu::closeForStop(vcpuQosRaise, [] { lifecycle.requestStop(); });
    std::lock_guard lock(activeEmulatorMutex);
    if (activeEmulator != nullptr)
        uml_emulator_request_stop(activeEmulator);
}

/*
 * iOS can reclaim a suspended application without running anything else in it,
 * so the guest's writable images have to reach stable storage while the app is
 * still scheduled. This flushes what the guest has already handed to the host;
 * pages still dirty inside the guest are written back by the guest itself.
 *
 * A sync does not take the lifecycle mutex, which a quiesce or a resume holds
 * for seconds: it pins the handle, and the library bounds how long it waits for
 * its own lifecycle lock, so the call's promise holds whoever else is in the
 * runtime.
 */
int runtimeSync(kernarium_runtime_settle* settle)
{
    return kernarium::settle::sync(emulatorGate, settle,
        [](uml_emulator* emulator, uml_emulator_settle* report) {
            return uml_emulator_sync(emulator, report);
        });
}

/*
 * Flushing alone is not enough once the application stops being scheduled at a
 * predictable moment: the guest keeps running afterwards and dirties what was
 * just written back. Freezing it as well means the disk it leaves behind is
 * the disk that was flushed.
 */
int quiesceGuest(bool resident, kernarium_runtime_settle* settle)
{
    if (!kernarium::settle::usable(settle))
        return -EINVAL;
    /* A guest that restarts between the quiesce and the resume waits for the
     * resume before it boots: the library's quiesce of an idle handle only
     * flushes, and a guest booted behind it would run while the application
     * is away. */
    lifecycle.quiesce();
    std::lock_guard lock(emulatorLifecycleMutex);
    return kernarium::settle::run(settle, activeEmulator,
        [resident](uml_emulator* emulator, uml_emulator_settle* report) {
            return resident ? uml_emulator_quiesce_resident(emulator, report)
                            : uml_emulator_quiesce(emulator, report);
        });
}

int runtimeQuiesce(kernarium_runtime_settle* settle)
{
    return quiesceGuest(false, settle);
}

/* The quiesce that keeps the guest's RAM in the process, for a host short of
 * the space a hibernation image takes. */
int runtimeQuiesceResident(kernarium_runtime_settle* settle)
{
    return quiesceGuest(true, settle);
}

void runtimeResume(void)
{
    std::lock_guard lock(emulatorLifecycleMutex);
    const int result = activeEmulator == nullptr ? 0 :
        uml_emulator_resume(activeEmulator);
    kernarium::restart::resumeAfterWake(lifecycle, result, [](int) {});
}

/* Port forwarding (runtime API 63). An Android guest's forwards are the
 * runtime's for the process (portForwards) and are served while a run's guest
 * has a network of its own (PortForwardsServed); a Linux guest's user network
 * forwards what KERNARIUM_HOST_FORWARD states, so every call says so there. */
#if KERNARIUM_RUNTIME_ANDROID_GUEST
uml::network::GuestPortForward engineForward(const kernarium_runtime_port_forward& forward)
{
    return {forward.id, forward.host_port, forward.guest_port, forward.protocols,
        forward.enabled, forward.external};
}

kernarium_runtime_port_forward_state runtimeForwardState(
    const uml::network::GuestPortForwardState& state)
{
    const auto& forward = state.forward;
    return {
        .forward = {forward.id, forward.host_port, forward.guest_port,
            forward.protocols, forward.enabled, forward.external},
        .error = state.error,
        .failed_protocol = state.failed_protocol,
        .listening = state.listening,
        .waiting_for_resume = 0,
    };
}
#endif

int runtimeSetPortForwards(const kernarium_runtime_port_forward* before,
    const kernarium_runtime_port_forward* after, kernarium_runtime_port_forward_state* detail)
{
#if KERNARIUM_RUNTIME_ANDROID_GUEST
    if (before == nullptr && after == nullptr)
        return -EINVAL;
    const auto old = before != nullptr ? engineForward(*before) : uml::network::GuestPortForward {};
    const auto wanted = after != nullptr ? engineForward(*after) : uml::network::GuestPortForward {};
    uml::network::GuestPortForwardState state {};
    const int result = portForwards().change(
        before != nullptr ? &old : nullptr, after != nullptr ? &wanted : nullptr, &state);
    if (detail != nullptr)
        *detail = runtimeForwardState(state);
    return result;
#else
    (void)before;
    (void)after;
    (void)detail;
    return -ENOTSUP;
#endif
}

int runtimeEnablePortForwarding(int enabled)
{
#if KERNARIUM_RUNTIME_ANDROID_GUEST
    return portForwards().enable(enabled != 0);
#else
    (void)enabled;
    return -ENOTSUP;
#endif
}

int runtimePortForwardStates(kernarium_runtime_port_forward_state* states, size_t capacity)
{
#if KERNARIUM_RUNTIME_ANDROID_GUEST
    if (states == nullptr && capacity != 0)
        return -EINVAL;
    const auto saved = portForwards().states();
    for (std::size_t index = 0; index < saved.size() && index < capacity; ++index)
        states[index] = runtimeForwardState(saved[index]);
    return static_cast<int>(saved.size());
#else
    (void)states;
    (void)capacity;
    return -ENOTSUP;
#endif
}

int runtimeCheckPortForwards()
{
#if KERNARIUM_RUNTIME_ANDROID_GUEST
    return portForwards().check();
#else
    return -ENOTSUP;
#endif
}

int runtimeSetMicrophone(int enabled)
{
    namespace audio = uml::audio;
    const auto microphone = microphoneSwitch();
    if (enabled == 0) {
        microphone->disable();
        return KERNARIUM_RUNTIME_MICROPHONE_OFF;
    }
    /* Never asks: the application asks, and this only carries its answer. */
    switch (microphone->restore()) {
    case audio::MicrophoneSwitch::State::off:
        return KERNARIUM_RUNTIME_MICROPHONE_OFF;
    case audio::MicrophoneSwitch::State::unasked:
    case audio::MicrophoneSwitch::State::asking:
        // The runtime never asks, so a question is never open here.
        return KERNARIUM_RUNTIME_MICROPHONE_UNASKED;
    case audio::MicrophoneSwitch::State::denied:
        return KERNARIUM_RUNTIME_MICROPHONE_DENIED;
    case audio::MicrophoneSwitch::State::on:
        return KERNARIUM_RUNTIME_MICROPHONE_ON;
    }
    return KERNARIUM_RUNTIME_MICROPHONE_OFF;
}

int runtimeSetPageCacheTrimming(int enabled)
{
    /* Remembered even when no console answers yet: the restarted guest's
     * console is asked for this. */
    pageCacheTrimmingRequested.store(enabled != 0, std::memory_order_release);
    std::lock_guard lock(emulatorLifecycleMutex);
    if (activeEmulator == nullptr)
        return -UML_EMULATOR_UNSUPPORTED;
    return uml_emulator_set_page_cache_trimming(activeEmulator, enabled);
}

static_assert(
    KERNARIUM_RUNTIME_TOUCH_MAXIMUM ==
    uml::input::virtio::protocol::touchscreenAbsoluteMaximum);

static_assert(
    KERNARIUM_RUNTIME_TOUCH_CONTACTS ==
    uml::input::virtio::protocol::touchscreenContactCount);

static_assert(
    KERNARIUM_RUNTIME_BUTTON_PRIMARY == uml::input::virtio::buttonPrimary &&
    KERNARIUM_RUNTIME_BUTTON_SECONDARY == uml::input::virtio::buttonSecondary &&
    KERNARIUM_RUNTIME_BUTTON_MIDDLE == uml::input::virtio::buttonMiddle &&
    KERNARIUM_RUNTIME_BUTTON_BACK == uml::input::virtio::buttonBack &&
    KERNARIUM_RUNTIME_BUTTON_FORWARD == uml::input::virtio::buttonForward);

static_assert(
    KERNARIUM_RUNTIME_WHEEL_DETENT ==
    uml::input::virtio::protocol::wheelDetent);

void runtimeSendTouch(
    uint32_t slot,
    uint32_t x,
    uint32_t y,
    int pressed)
{
    std::lock_guard lock(activeInputMutex);
    if (activeTouchscreen != nullptr) {
        const auto report = touchscreenContacts.touch(slot, x, y, pressed != 0);
        activeTouchscreen->send(report.span());
    }
}

void runtimeSendStylus(const kernarium_runtime_stylus_sample* sample)
{
    const auto converted = kernarium::stylus::sampleOf(sample);
    if (!converted)
        return;
    const auto report = uml::input::virtio::encodeStylus(*converted);
    if (!report)
        return;
    /* No wake: a stylus, like a touch, never wakes a guest that suspended
     * itself. */
    std::lock_guard lock(activeInputMutex);
    if (activeStylus != nullptr)
        activeStylus->send(report->span());
}

void runtimeCancelTouch(uint32_t slot)
{
    std::lock_guard lock(activeInputMutex);
    if (activeTouchscreen != nullptr) {
        const auto report = touchscreenContacts.cancel(slot);
        activeTouchscreen->send(report.span());
    }
}

/* Wakes a guest that suspended itself. The wake can wait on the guest's
 * console, so it leaves the caller's thread. */
void wakeGuestAsync()
{
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        std::lock_guard hold(emulatorLifecycleMutex);
        if (activeEmulator != nullptr)
            uml_emulator_wake(activeEmulator);
    });
}

void runtimeSendKey(uint16_t code, int pressed)
{
    namespace input = uml::input::virtio::protocol;
    const std::array events {
        input::InputEvent {
            .type = input::eventKey,
            .code = code,
            .value = pressed != 0 ? 1 : 0,
        },
        input::InputEvent {
            .type = input::eventSynchronize,
            .code = input::synchronizeReport,
            .value = 0,
        },
    };
    {
        std::lock_guard lock(activeInputMutex);
        if (activeKeyboard == nullptr)
            return;
        activeKeyboard->send(events);
    }
    /* A guest that suspended itself, as Android does once its display is off,
     * holds the key until something wakes it. A key-down wakes it, as a phone
     * wakes to its keyboard, and a touch does not; see KeyWakePolicy. The wake
     * can wait on the guest's console, so it leaves this thread. */
    if (!keyWakePolicy.shouldWake(
            code == input::keyPower, pressed != 0,
            std::chrono::steady_clock::now()))
        return;
    wakeGuestAsync();
}

/* A game controller's button went down: the same wake as a key's, under the
 * keyboard's own limit (see KeyWakePolicy). */
void runtimeWakeForInput(void)
{
    if (!keyWakePolicy.shouldWakeForButtonDown(
            std::chrono::steady_clock::now()))
        return;
    wakeGuestAsync();
}

int runtimeSetNetworkNotice(int notice)
{
    using uml::runtime::NetworkNotice;
    switch (notice) {
    case KERNARIUM_RUNTIME_NETWORK_NOTICE_NONE:
        uml::runtime::set_network_notice(NetworkNotice::none);
        return 0;
    case KERNARIUM_RUNTIME_NETWORK_NOTICE_CELLULAR_DENIED:
        uml::runtime::set_network_notice(NetworkNotice::cellular_denied);
        return 0;
    case KERNARIUM_RUNTIME_NETWORK_NOTICE_WIFI_DENIED:
        uml::runtime::set_network_notice(NetworkNotice::wifi_denied);
        return 0;
    default:
        return -EINVAL;
    }
}

int runtimeSetGpuHold(int held)
{
#if KERNARIUM_RUNTIME_ANDROID_GUEST
    /* A camera video that runs as the application leaves the foreground ends
     * first, and the guest has stopped it before the hold lands: a guest that
     * has not acted on the lost video when its GPU requests stop stalls its
     * camera pipeline until the application is back, and a recording that
     * runs stops only then. The sequence is in KernariumGpuHold.hpp. */
    return gpuGate.set(
        held, cameraBackgroundVideo().get(), [](const std::string& line) {
            std::fprintf(stderr, "Kernarium: %s; the GPU is held as it is\n",
                         line.c_str());
        });
#else
    return gpuGate.set(held, nullptr, [](const std::string&) {});
#endif
}

static_assert(
    KERNARIUM_RUNTIME_GPU_IDLE_NO_GUEST ==
        static_cast<int>(kernarium::gpu_hold::IdleOutcome::noGuest) &&
    KERNARIUM_RUNTIME_GPU_IDLE_QUIET ==
        static_cast<int>(kernarium::gpu_hold::IdleOutcome::idle) &&
    KERNARIUM_RUNTIME_GPU_IDLE_LIMIT ==
        static_cast<int>(kernarium::gpu_hold::IdleOutcome::limit) &&
    KERNARIUM_RUNTIME_GPU_IDLE_ALREADY_HELD ==
        static_cast<int>(kernarium::gpu_hold::IdleOutcome::alreadyHeld));

int runtimeHoldGpuWhenIdle(
    std::uint32_t quietMs,
    std::uint32_t limitMs,
    kernarium_runtime_gpu_idle_hold* report)
{
    if (report != nullptr && report->struct_size < sizeof(*report))
        return -EINVAL;
    namespace gpu_hold = kernarium::gpu_hold;
    gpu_hold::IdleReport idle;
    const std::chrono::milliseconds quiet {quietMs};
    const std::chrono::milliseconds limit {limitMs};
#if KERNARIUM_RUNTIME_ANDROID_GUEST
    /* The camera's video ends first, as for the plain hold, inside the limit. */
    const int result = gpuGate.setWhenIdle(
        quiet, limit, cameraBackgroundVideo().get(),
        [](const std::string& line) {
            std::fprintf(stderr, "Kernarium: %s; the GPU is held as it is\n",
                         line.c_str());
        },
        idle);
#else
    const int result = gpuGate.setWhenIdle(
        quiet, limit, nullptr, [](const std::string&) {}, idle);
#endif
    if (report != nullptr) {
        report->outcome = static_cast<std::uint32_t>(idle.outcome);
        report->waited_ms = gpu_hold::reportedMilliseconds(idle.waited);
    }
    return result;
}

int runtimeGuestDisplayActive()
{
    std::lock_guard lock(activeGpuMutex);
    if (activeGpu == nullptr)
        return -1;
    const auto active = activeGpu->guestScanoutActive();
    return active.has_value() ? (*active ? 1 : 0) : -1;
}

int runtimeReadStatistics(kernarium_runtime_statistics* statistics)
{
    if (statistics == nullptr || statistics->struct_size < sizeof(*statistics))
        return -EINVAL;
    uml_emulator_statistics guest {.struct_size = sizeof(guest)};
    int result;
    {
        std::lock_guard lock(activeEmulatorMutex);
        if (activeEmulator == nullptr)
            return -ENODEV;
        result = uml_emulator_get_statistics(activeEmulator, &guest);
    }
    if (const int error = kernarium::statistics::statisticsResult(result))
        return error;
    const auto timestamp = static_cast<std::uint64_t>(
        std::chrono::duration_cast<std::chrono::nanoseconds>(
            std::chrono::steady_clock::now().time_since_epoch()).count());
    std::optional<kernarium::statistics::DisplayFigures> display;
    std::optional<bool> scanout;
    std::optional<std::uint64_t> memoryRefusals;
    std::optional<kernarium::statistics::GpuMemoryFigures> gpuMemory;
    {
        std::lock_guard lock(activeGpuMutex);
        if (activeGpu != nullptr) {
            if (const auto frames = activeGpu->displayStatistics())
                display = kernarium::statistics::DisplayFigures {
                    .presentedFrames = frames->presentedFrames,
                    .offeredFrames = frames->guestFrames,
                    .refreshRate =
                        activeGpu->displayRefreshRate().value_or(0U),
                };
            scanout = activeGpu->guestScanoutActive();
            memoryRefusals = activeGpu->memoryRefusals();
            if (const auto memory = activeGpu->deviceMemory())
                gpuMemory = kernarium::statistics::GpuMemoryFigures {
                    .budgetBytes = memory->budgetBytes,
                    .usedBytes = memory->usageBytes,
                };
        }
    }
    *statistics = kernarium::statistics::reading(
        guest,
        display,
        scanout,
        bootIndex.load(std::memory_order_acquire),
        timestamp,
        memoryRefusals,
        gpuMemory);
    return 0;
}

int runtimeReadGraphicsMemory(kernarium_runtime_graphics_memory* memory)
{
    if (memory == nullptr || memory->struct_size < sizeof(*memory))
        return -EINVAL;
    std::optional<uml::gpu::GraphicsMemory> figures;
    std::optional<std::uint64_t> refusals;
    {
        std::lock_guard lock(activeGpuMutex);
        if (activeGpu == nullptr)
            return -ENODEV;
        figures = activeGpu->graphicsMemory(
            KERNARIUM_RUNTIME_GRAPHICS_HOLDERS,
            std::chrono::milliseconds {memory->minimum_idle_ms},
            memory->minimum_holder_bytes);
        refusals = activeGpu->memoryRefusals();
    }
    if (!figures)
        return -ENODEV;
    std::array<kernarium::statistics::GraphicsHolderFigures,
        KERNARIUM_RUNTIME_GRAPHICS_HOLDERS> holders;
    const auto count = std::min<std::size_t>(
        figures->holders.size(), holders.size());
    for (std::size_t index = 0; index < count; ++index) {
        const auto& holder = figures->holders[index];
        holders[index] = {
            .pid = holder.pid,
            .contexts = holder.contexts,
            .bytes = holder.bytes,
            .idleMs = static_cast<std::uint64_t>(
                std::chrono::duration_cast<std::chrono::milliseconds>(
                    holder.idle).count()),
            .name = holder.name,
        };
    }
    *memory = kernarium::statistics::graphicsReading({
        .budgetBytes = figures->budgetBytes,
        .usageBytes = figures->usageBytes,
        .contextBytes = figures->contextBytes,
        .memoryRefusals = refusals.value_or(0U),
        .guestReclaims = figures->guestReclaims,
        .holders = std::span {holders.data(), count},
    });
    return 0;
}

int runtimeReadGpuWaiters(kernarium_runtime_gpu_waiters* waiters)
{
    if (waiters == nullptr || waiters->struct_size < sizeof(*waiters))
        return -EINVAL;
    std::array<uml::gpu::ProcessIdentity, KERNARIUM_RUNTIME_GPU_WAITERS> found;
    std::size_t count = 0;
    bool held = false;
    {
        std::lock_guard lock(activeGpuMutex);
        if (activeGpu == nullptr)
            return -ENODEV;
        held = activeGpu->requestsHeld();
        count = activeGpu->heldWaiters(found);
    }
    std::array<kernarium::statistics::GpuWaiterFigures,
        KERNARIUM_RUNTIME_GPU_WAITERS> figures;
    count = std::min(count, figures.size());
    for (std::size_t index = 0; index < count; ++index) {
        /* The name ends at its terminator, or at the end of the room. */
        figures[index] = {
            .pid = found[index].pid,
            .command = std::string_view {
                found[index].command.data(),
                ::strnlen(found[index].command.data(),
                          found[index].command.size())},
        };
    }
    *waiters = kernarium::statistics::gpuWaitersReading(
        held, std::span {figures.data(), count});
    return 0;
}

int runtimeReadGuestMemory(kernarium_runtime_guest_memory* memory)
{
    if (memory == nullptr || memory->struct_size < sizeof(*memory))
        return -EINVAL;
    std::optional<bool> scanout;
    {
        std::lock_guard lock(activeGpuMutex);
        if (activeGpu != nullptr)
            scanout = activeGpu->guestScanoutActive();
    }
    /* A quiesce holds the lifecycle mutex for seconds, and a request would
     * end the suspend it makes, so a busy mutex is not waited for. */
    std::unique_lock lock(emulatorLifecycleMutex, std::try_to_lock);
    const bool free = lock.owns_lock();
    if (const int refusal = kernarium::statistics::memoryRefusal(
            free,
            free && activeEmulator != nullptr,
            lifecycle.quiesced(),
            scanout))
        return refusal;
    uml_emulator_guest_memory figures {.struct_size = sizeof(figures)};
    const int result = uml_emulator_get_guest_memory(activeEmulator, &figures);
    lock.unlock();
    if (const int error = kernarium::statistics::guestMemoryResult(result))
        return error;
    memory->total_bytes = figures.total_bytes;
    memory->available_bytes = figures.available_bytes;
    return 0;
}

int runtimeSetBackgroundThrottle(int enabled)
{
    /* The session record counts the time some thread was held down. */
    return kernarium::vcpu::applyBackgroundThrottle(
        enabled != 0,
        [enabled](thread_act_t thread) {
            thread_background_policy_data_t policy {
                .priority = enabled != 0 ?
                    THREAD_BACKGROUND_POLICY_DARWIN_BG :
                    0,
            };
            return thread_policy_set(
                       thread,
                       THREAD_BACKGROUND_POLICY,
                       reinterpret_cast<thread_policy_t>(&policy),
                       THREAD_BACKGROUND_POLICY_COUNT) == KERN_SUCCESS;
        });
}

int runtimeSetBackgroundQos(int raised)
{
    return vcpuQosRaise.set(raised != 0);
}

int runtimeSetFrameSink(
    kernarium_runtime_frame_sink sink,
    void* context,
    std::uint32_t maximumWidth,
    std::uint32_t framesPerSecond)
{
    if (sink == nullptr) {
        uml::gpu::setFrameTap(nullptr, nullptr);
        return 0;
    }
    if (maximumWidth == 0 || framesPerSecond == 0)
        return -EINVAL;
    uml::gpu::setFrameTap(
        sink,
        context,
        {.maximumWidth = maximumWidth, .framesPerSecond = framesPerSecond});
    return 0;
}

/* The application's receivers of the display's regions and video layers. The
 * display calls the thunk on the main thread, which also sets the receivers,
 * so they need no lock of their own: the display holds its observer under its
 * lock. */
struct DisplayLayersReceiver final {
    kernarium_runtime_display_layers_callback callback {};
    void* context {};
    kernarium_runtime_video_layers_callback videoCallback {};
    void* videoContext {};
};
DisplayLayersReceiver displayLayersReceiver;

void displayLayersThunk(
    void* context, const uml::gpu::DisplayLayer* layers, std::uint32_t count)
{
    const auto* receiver = static_cast<const DisplayLayersReceiver*>(context);
    std::array<kernarium_runtime_display_layer, 16> regions {};
    std::array<kernarium_runtime_video_layer, 16> videos {};
    std::uint32_t regionCount = 0;
    std::uint32_t videoCount = 0;
    for (std::uint32_t index = 0; index < count; ++index) {
        const auto& layer = layers[index];
        if (layer.video) {
            if (videoCount == videos.size())
                continue;
            videos[videoCount++] = {
                .id = layer.id,
                .x = layer.x,
                .y = layer.y,
                .width = layer.width,
                .height = layer.height,
                .z = layer.z,
                .alpha = layer.alpha,
                .transform = layer.videoTransform,
                .pixel_buffer = layer.videoImage.get(),
                .source_x = layer.videoX,
                .source_y = layer.videoY,
                .source_width = layer.videoWidth,
                .source_height = layer.videoHeight,
            };
            continue;
        }
        if (regionCount == regions.size())
            continue;
        regions[regionCount++] = {
            .id = layer.id,
            .x = layer.x,
            .y = layer.y,
            .width = layer.width,
            .height = layer.height,
            .z = layer.z,
            .alpha = layer.alpha,
        };
    }
    if (receiver->callback != nullptr)
        receiver->callback(receiver->context, regions.data(), regionCount);
    if (receiver->videoCallback != nullptr)
        receiver->videoCallback(receiver->videoContext, videos.data(),
            videoCount);
}

/* Observes the display while either receiver is set. */
void updateDisplayLayersObserver()
{
    uml::gpu::setDisplayLayersObserver(nullptr, nullptr);
    if (displayLayersReceiver.callback != nullptr ||
        displayLayersReceiver.videoCallback != nullptr)
        uml::gpu::setDisplayLayersObserver(
            displayLayersThunk, &displayLayersReceiver);
}

void runtimeSetDisplayLayersCallback(
    kernarium_runtime_display_layers_callback callback,
    void* context)
{
    uml::gpu::setDisplayLayersObserver(nullptr, nullptr);
    displayLayersReceiver.callback = callback;
    displayLayersReceiver.context = callback != nullptr ? context : nullptr;
    updateDisplayLayersObserver();
}

void runtimeSetVideoLayersCallback(
    kernarium_runtime_video_layers_callback callback,
    void* context)
{
    uml::gpu::setDisplayLayersObserver(nullptr, nullptr);
    displayLayersReceiver.videoCallback = callback;
    displayLayersReceiver.videoContext = callback != nullptr ? context : nullptr;
    updateDisplayLayersObserver();
}

int runtimeDisplayAlphaAt(std::int32_t x, std::int32_t y)
{
    return uml::gpu::displayAlphaAt(x, y);
}

/* The application's receiver of decoded pictures. The decoders call the thunk
 * under the platform's observer lock, which a change of receiver also takes. */
struct VideoFramesReceiver final {
    kernarium_runtime_video_frames_callback callback {};
    void* context {};
};
VideoFramesReceiver videoFramesReceiver;

void videoFramesThunk(void* context, std::uint64_t stream, const void* image,
    std::uint32_t x, std::uint32_t y, std::uint32_t width, std::uint32_t height,
    std::uint64_t timestamp)
{
    const auto* receiver = static_cast<const VideoFramesReceiver*>(context);
    receiver->callback(receiver->context, stream, image, x, y, width, height, timestamp);
}

void runtimeSetVideoFramesCallback(
    kernarium_runtime_video_frames_callback callback,
    void* context)
{
    uml::video::setVideoFramesObserver(nullptr, nullptr);
    videoFramesReceiver = {.callback = callback, .context = context};
    if (callback != nullptr)
        uml::video::setVideoFramesObserver(videoFramesThunk, &videoFramesReceiver);
}

void runtimeSetConsoleOutputCallback(
    kernarium_runtime_console_output_callback callback,
    void* context)
{
    kernarium::console::output().setCallback(callback, context);
}

int runtimeSendConsoleInput(const void* buffer, std::size_t length)
{
    const int error = consoleInputs.send(buffer, length);
    return error == 0 ? 0 : -error;
}

int runtimeConnectVsock(uint32_t port, uint32_t timeoutMilliseconds)
{
    std::shared_ptr<uml::vsock::Endpoint> endpoint;
    {
        std::lock_guard lock(activeVsockMutex);
        endpoint = activeVsock;
    }
    if (endpoint == nullptr)
        return -ENODEV;
    /* A guest that suspended itself, as Android does once its display is off,
     * answers nothing until something wakes it, as network traffic does. The
     * wake does nothing to a guest the host quiesced, which then does not
     * answer either, and the open times out. It can wait on the guest's
     * console, which is why this call leaves the main thread. */
    {
        std::lock_guard hold(emulatorLifecycleMutex);
        if (activeEmulator != nullptr)
            uml_emulator_wake(activeEmulator);
    }
    return endpoint->connect(
        port, std::chrono::milliseconds(timeoutMilliseconds));
}

/* The Darwin errno of a Linux one from the guest's socket. */
int darwinErrno(int linuxErrno)
{
    switch (linuxErrno) {
    case 1: return EPERM;
    case 13: return EACCES;
    case 19: return ENODEV;
    case 22: return EINVAL;
    case 12: return ENOMEM;
    case 97: return EAFNOSUPPORT;
    case 99: return EADDRNOTAVAIL;
    case 100: return ENETDOWN;
    case 101: return ENETUNREACH;
    case 103: return ECONNABORTED;
    case 104: return ECONNRESET;
    case 110: return ETIMEDOUT;
    case 111: return ECONNREFUSED;
    case 113: return EHOSTUNREACH;
    default: return EIO;
    }
}

int runtimeConnectGuestSocket(uint32_t uid, uint32_t type, const char* address,
                              uint32_t port, uint32_t timeoutMilliseconds)
{
    if (address == nullptr || port == 0 || port > 65535 ||
        (type != KERNARIUM_RUNTIME_GUEST_SOCKET_TCP &&
         type != KERNARIUM_RUNTIME_GUEST_SOCKET_UDP))
        return -EINVAL;
    if (!uml::network::guest_sockets_running())
        return -ENODEV;
    const bool stream = type == KERNARIUM_RUNTIME_GUEST_SOCKET_TCP;
    int ends[2] {-1, -1};
    if (socketpair(AF_UNIX, stream ? SOCK_STREAM : SOCK_DGRAM, 0, ends) != 0)
        return -errno;
    (void)fcntl(ends[1], F_SETFD, FD_CLOEXEC);
    const int on = 1;
    (void)setsockopt(ends[1], SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
    {
        std::lock_guard lock(emulatorLifecycleMutex);
        if (activeEmulator != nullptr)
            uml_emulator_wake(activeEmulator);
    }
    const int result = uml::network::connect_guest_socket(
        uml::platform::UniqueDescriptor {ends[0]}, uid, stream, address,
        static_cast<std::uint16_t>(port),
        std::chrono::milliseconds(timeoutMilliseconds));
    if (result != 0) {
        close(ends[1]);
        return -darwinErrno(-result);
    }
    return ends[1];
}

int runtimeSharedStorageChanged(const char* const* paths, uint32_t count)
{
    if (paths == nullptr && count != 0)
        return -EINVAL;
    const std::string tag {uml::android::mediaShareTag};
    std::lock_guard lock(emulatorLifecycleMutex);
    if (activeEmulator == nullptr)
        return -ENODEV;
    const int result = uml_emulator_host_directory_changed(
        activeEmulator, tag.c_str(), paths, count);
    if (result == -UML_EMULATOR_UNSUPPORTED)
        return -ENODEV;
    if (result == -UML_EMULATOR_INVALID_ARGUMENT)
        return -EINVAL;
    return result == UML_EMULATOR_OK ? 0 : -ENOMEM;
}

int runtimeSetAudioSessionHold(int on)
{
    uml::audio::session::hold(on != 0);
    return 0;
}

/* The composer's port for a held display's layer lists. */
constexpr std::uint32_t heldVideoLayersPort = 5568;

/* Hands a held display's video layers to the application's receiver on the
 * main thread, which owns the receiver. The layers hold their images until
 * the receiver has had them. */
void deliverHeldVideoLayers(std::vector<uml::gpu::DisplayLayer> layers)
{
    auto shared = std::make_shared<std::vector<uml::gpu::DisplayLayer>>(
        std::move(layers));
    dispatch_async(dispatch_get_main_queue(), ^{
        if (displayLayersReceiver.videoCallback == nullptr)
            return;
        std::array<kernarium_runtime_video_layer, 16> videos {};
        std::uint32_t count = 0;
        for (const auto& layer : *shared) {
            if (count == videos.size())
                break;
            videos[count++] = {
                .id = layer.id,
                .x = layer.x,
                .y = layer.y,
                .width = layer.width,
                .height = layer.height,
                .z = layer.z,
                .alpha = layer.alpha,
                .transform = layer.videoTransform,
                .pixel_buffer = layer.videoImage.get(),
                .source_x = layer.videoX,
                .source_y = layer.videoY,
                .source_width = layer.videoWidth,
                .source_height = layer.videoHeight,
            };
        }
        displayLayersReceiver.videoCallback(
            displayLayersReceiver.videoContext, videos.data(), count);
    });
}

/* Keeps a stream open to the composer of a guest whose display is held, and
 * a reader on it: the composer may not listen yet, or may restart, so the
 * stream is opened again until the application turns it off. */
class HeldVideoLayers final {
public:
    HeldVideoLayers() : thread_([this] { run(); }) {}

    ~HeldVideoLayers()
    {
        {
            std::lock_guard lock(mutex_);
            stopping_ = true;
        }
        wake_.notify_all();
        thread_.join();
    }

    HeldVideoLayers(const HeldVideoLayers&) = delete;
    HeldVideoLayers& operator=(const HeldVideoLayers&) = delete;

private:
    void run()
    {
        std::unique_ptr<uml::gpu::HeldLayerReader> reader;
        std::unique_lock lock(mutex_);
        while (!stopping_) {
            if (reader == nullptr || reader->ended()) {
                reader.reset();
                lock.unlock();
                const int stream =
                    runtimeConnectVsock(heldVideoLayersPort, 1000);
                if (stream >= 0) {
                    std::shared_ptr<const uml::video::VideoPictureIndex>
                        pictures;
                    {
                        std::lock_guard active(activeVideoPicturesMutex);
                        pictures = activeVideoPictures;
                    }
                    try {
                        reader = std::make_unique<uml::gpu::HeldLayerReader>(
                            uml::platform::UniqueDescriptor(stream),
                            std::move(pictures), deliverHeldVideoLayers);
                    } catch (const std::exception&) {
                    }
                }
                lock.lock();
            }
            wake_.wait_for(lock, std::chrono::milliseconds(500),
                [this] { return stopping_; });
        }
        lock.unlock();
        /* Closing the stream ends the composer's held mode; the display's
         * own frames name the video layers again. */
        reader.reset();
    }

    std::mutex mutex_;
    std::condition_variable wake_;
    bool stopping_ {};
    std::thread thread_;
};

std::mutex heldVideoLayersMutex;
std::unique_ptr<HeldVideoLayers> heldVideoLayers;

int runtimeSetHeldVideoLayers(int on)
{
    {
        std::lock_guard lock(activeVsockMutex);
        if (on != 0 && activeVsock == nullptr)
            return -ENODEV;
    }
    std::unique_ptr<HeldVideoLayers> ending;
    {
        std::lock_guard lock(heldVideoLayersMutex);
        if (on != 0) {
            if (heldVideoLayers == nullptr)
                heldVideoLayers = std::make_unique<HeldVideoLayers>();
        } else {
            ending = std::move(heldVideoLayers);
        }
    }
    /* Its thread may be opening a stream, which takes up to a second, so it
     * ends away from the caller, the main thread. */
    if (HeldVideoLayers* const raw = ending.release()) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            delete raw;
        });
    }
    return 0;
}

void runtimeSetRestartCallback(
    kernarium_runtime_restart_callback callback,
    void* context)
{
    std::lock_guard lock(restartCallbackMutex);
    restartCallback = callback;
    restartContext = context;
}

void runtimeSetLocationReceiverCallback(
    kernarium_runtime_location_receiver_callback callback,
    void* context)
{
    std::lock_guard lock(locationCallbackMutex);
    locationCallback = callback;
    locationContext = context;
    if (callback == nullptr)
        return;
    std::shared_ptr<uml::gnss::Endpoint> endpoint;
    {
        std::lock_guard active(activeGnssMutex);
        endpoint = activeGnss;
    }
    if (endpoint != nullptr && endpoint->powered())
        callback(context, 1);
}

void runtimeSetMicrophoneStateCallback(
    kernarium_runtime_microphone_state_callback callback,
    void* context)
{
    using Capture = uml::audio::MicrophoneSwitch::Capture;
    if (callback == nullptr) {
        microphoneSwitch()->setCaptureObserver({});
        return;
    }
    microphoneSwitch()->setCaptureObserver([callback, context](Capture capture) {
        callback(context, microphoneStateValue(capture));
    });
}

int runtimeSetCameraMode(uint32_t mode)
{
#if KERNARIUM_RUNTIME_ANDROID_GUEST
    return cameraModeControl().set(mode);
#else
    /* A Linux guest has no cameras. */
    (void)mode;
    return -ENODEV;
#endif
}

void runtimeSetCameraStateCallback(
    kernarium_runtime_camera_state_callback callback,
    void* context)
{
#if KERNARIUM_RUNTIME_ANDROID_GUEST
    cameraStateReceiver().set(callback, context);
#else
    /* A Linux guest has no cameras and never calls back. */
    (void)callback;
    (void)context;
#endif
}

int runtimePlanCameraReserve(
    uint32_t gpuBudgetMiB,
    const char* calibrationPath,
    kernarium_runtime_camera_reserve* reserve)
{
    if (reserve == nullptr || reserve->struct_size < sizeof(*reserve))
        return -UML_EMULATOR_INVALID_ARGUMENT;
    const std::uint32_t size = reserve->struct_size;
    const std::uint32_t flags = reserve->flags;
    *reserve = {};
    reserve->struct_size = size;
    reserve->flags = flags;
    reserve->basis = KERNARIUM_RUNTIME_CAMERA_RESERVE_EXACT;
#if KERNARIUM_RUNTIME_ANDROID_GUEST
    bool invalid = false;
    const auto directory =
        kernarium::camera::readCalibrationPath(calibrationPath, invalid);
    const auto plan = planCameraReserve(
        uml::camera::cameraTierForBudget(
            static_cast<std::uint64_t>(gpuBudgetMiB) * mebibyte),
        directory,
        (flags & KERNARIUM_RUNTIME_CAMERA_PLAN_DISCOVER_AGAIN) != 0);
    reserve->reserve_mib = plan.reserveMiB;
    reserve->basis = plan.exact ? KERNARIUM_RUNTIME_CAMERA_RESERVE_EXACT
                                : KERNARIUM_RUNTIME_CAMERA_RESERVE_CEILING;
#else
    /* A Linux guest has no cameras and holds nothing. */
    (void)gpuBudgetMiB;
    (void)calibrationPath;
    (void)flags;
#endif
    return 0;
}

void runtimeSetMemoryPressureCallback(
    kernarium_runtime_memory_pressure_callback callback,
    void* context)
{
    auto& receiver = memoryPressureReceiver();
    /* Installed once and kept, so that the response's lock is never taken
     * while the receiver's is held. */
    static const bool installed = [&receiver] {
        uml::runtime::set_pressure_observer(
            [](void* observed, const uml::runtime::PressureReport& report) noexcept {
                static_cast<kernarium::memory_pressure::Receiver*>(observed)->publish(report);
            },
            &receiver);
        return true;
    }();
    (void)installed;
    receiver.set(callback, context);
}

void runtimeSetAudioActivityCallback(
    kernarium_runtime_audio_activity_callback callback,
    void* context)
{
    /* The hub holds its lock while it calls the observer, so once this
     * returns the previous callback is neither running nor about to start. */
    audioBackground()->setObserver(
        callback == nullptr
            ? uml::audio::AudioBackground::Observer {}
            : uml::audio::AudioBackground::Observer {
                  [callback, context](uml::audio::ActivityEvent event, int detail) {
                      callback(context, static_cast<int>(event), detail);
                  }});
}

int runtimeGetAudioActivity(int* stream, int* silence)
{
    if (stream == nullptr || silence == nullptr)
        return -EINVAL;
    /* One load of the pair the sound thread published. */
    const auto activity = audioBackground()->activity();
    *stream = static_cast<int>(activity.stream);
    *silence = static_cast<int>(activity.silence);
    return 0;
}

int runtimeSetAudioBackground(int mode)
{
    if (!uml::audio::validBackgroundMode(mode))
        return -EINVAL;
    audioBackground()->setMode(static_cast<uml::audio::BackgroundMode>(mode));
    return 0;
}

int runtimeSetAudioMediaPaused(int paused)
{
    audioBackground()->setMediaPaused(paused != 0);
    return 0;
}

int runtimeSetAudioCushion(uint32_t milliseconds)
{
    if (milliseconds > KERNARIUM_RUNTIME_AUDIO_CUSHION_MAXIMUM_MS)
        return -EINVAL;
    audioBackground()->setCushion(milliseconds);
    return 0;
}

int runtimeAudioCushionCommand(int command)
{
    switch (command) {
    case KERNARIUM_RUNTIME_AUDIO_CUSHION_HOLD:
        audioBackground()->setPlaybackHeld(true);
        return 0;
    case KERNARIUM_RUNTIME_AUDIO_CUSHION_RESUME:
        audioBackground()->setPlaybackHeld(false);
        return 0;
    case KERNARIUM_RUNTIME_AUDIO_CUSHION_FLUSH:
        audioBackground()->flushCushion();
        return 0;
    default:
        return -EINVAL;
    }
}

int runtimeSetCameraRotation(uint32_t degrees)
{
#if KERNARIUM_RUNTIME_ANDROID_GUEST
    return cameraRotation().set(degrees) ? 0 : -EINVAL;
#else
    return degrees < 360 && degrees % 90 == 0 ? 0 : -EINVAL;
#endif
}

int runtimeReportLocation(const kernarium_runtime_location_fix* fix)
{
    std::shared_ptr<uml::gnss::Endpoint> endpoint;
    {
        std::lock_guard lock(activeGnssMutex);
        endpoint = activeGnss;
    }
    if (endpoint == nullptr)
        return -ENODEV;
    if (fix == nullptr) {
        endpoint->clear();
        return 0;
    }
    uml::gnss::Fix converted;
    if (const int error = kernarium::location::toFix(*fix, converted))
        return error;
    endpoint->report(converted);
    return 0;
}

[[nodiscard]] std::shared_ptr<uml::input::virtio::HardwareInput>
currentHardwareInput()
{
    return hardwareInputRun.current();
}

void runtimeSetInputStatusCallback(
    kernarium_runtime_input_status_callback callback,
    void* context)
{
    std::lock_guard lock(inputStatusCallbackMutex);
    inputStatusCallback = callback;
    inputStatusContext = context;
}

int runtimeSetInputConnected(int device, int connected)
{
    using Device = uml::input::virtio::HardwareInputRun::Device;
    switch (device) {
    case KERNARIUM_RUNTIME_INPUT_KEYBOARD:
        return hardwareInputRun.request(Device::keyboard, connected != 0) ?
            0 : -ENODEV;
    case KERNARIUM_RUNTIME_INPUT_MOUSE:
        return hardwareInputRun.request(Device::mouse, connected != 0) ?
            0 : -ENODEV;
    default:
        return -EINVAL;
    }
}

int runtimeSendKeyboardUsage(uint32_t usage, int pressed)
{
    const auto input = currentHardwareInput();
    if (input == nullptr)
        return -ENODEV;
    if (input->keyUsage(usage, pressed != 0))
        wakeGuestForHardwareInput();
    return 0;
}

int runtimeSendPointer(
    uint32_t x,
    uint32_t y,
    uint32_t buttons,
    int inRange)
{
    const auto input = currentHardwareInput();
    if (input == nullptr)
        return -ENODEV;
    uint32_t width = 0;
    uint32_t height = 0;
    if (inRange != 0) {
        if (x > KERNARIUM_RUNTIME_TOUCH_MAXIMUM ||
            y > KERNARIUM_RUNTIME_TOUCH_MAXIMUM)
            return -EINVAL;
        /* The position is relative to the guest's display, which only the GPU
         * service knows; a guest without one has nothing to point at. */
        std::lock_guard lock(activeGpuMutex);
        if (activeGpu != nullptr) {
            if (const auto mode = activeGpu->guestScanoutMode()) {
                width = mode->width;
                height = mode->height;
            }
        }
    }
    if (input->pointer(
            x, y, buttons & uml::input::virtio::buttonMask, inRange != 0,
            width, height))
        wakeGuestForHardwareInput();
    return 0;
}

int runtimeSendMouse(
    int32_t dx,
    int32_t dy,
    uint32_t buttons,
    int32_t wheel,
    int32_t horizontalWheel)
{
    const auto input = currentHardwareInput();
    if (input == nullptr)
        return -ENODEV;
    if (input->mouse(
            dx, dy, buttons & uml::input::virtio::buttonMask, wheel,
            horizontalWheel))
        wakeGuestForHardwareInput();
    return 0;
}

int runtimePrepareJit(
    int enable,
    std::uint32_t guestMemoryMiB,
    std::uint32_t guestProcessorCount)
{
    if (enable == 0) {
        uml::runtime::release_jit_debugger();
        return KERNARIUM_RUNTIME_JIT_DISABLED;
    }
    if (guestMemoryMiB == 0 || guestProcessorCount == 0)
        return KERNARIUM_RUNTIME_JIT_FAILED;
#if DARWIN_UML_X86_64_USERSPACE_ONLY && DARWIN_UML_X86_64_JIT
    const auto memory = static_cast<std::size_t>(guestMemoryMiB) * mebibyte;
    constexpr auto perExecutor = uml::emulator::default_jit_executor_cache_budget;
    const auto budget = uml::runtime::jit_cache_budget_for(memory, guestProcessorCount);
    const auto bytes = uml::runtime::x86_jit_preparation_region_bytes(
        budget, guestProcessorCount, perExecutor);
    if (bytes == 0)
        return KERNARIUM_RUNTIME_JIT_FAILED;
    if (!imageJitReservation.beginPreparation(bytes))
        return KERNARIUM_RUNTIME_JIT_OTHER_SETTINGS;
    const auto answer = uml::runtime::x86_jit_prepare_memory(
        budget, guestProcessorCount, perExecutor);
    // A rejected request may still own a mapping the debugger can touch.
    using JitStatus = uml::runtime::JitMemoryStatus;
    imageJitReservation.endPreparation(answer != JitStatus::no_debugger &&
        answer != JitStatus::unsupported && answer != JitStatus::other_settings);
    switch (answer) {
#else
    switch (uml::runtime::prepare_jit_memory(
        static_cast<std::size_t>(guestMemoryMiB) * mebibyte,
        guestProcessorCount,
        uml::emulator::default_jit_executor_cache_budget)) {
#endif
    case uml::runtime::JitMemoryStatus::ready:
        return KERNARIUM_RUNTIME_JIT_READY;
    case uml::runtime::JitMemoryStatus::unsupported:
        return KERNARIUM_RUNTIME_JIT_UNSUPPORTED;
    case uml::runtime::JitMemoryStatus::no_debugger:
        return KERNARIUM_RUNTIME_JIT_NO_DEBUGGER;
    case uml::runtime::JitMemoryStatus::other_settings:
        return KERNARIUM_RUNTIME_JIT_OTHER_SETTINGS;
    case uml::runtime::JitMemoryStatus::failed:
        break;
    }
    return KERNARIUM_RUNTIME_JIT_FAILED;
}

int runtimeJitMatchesPrepared(
    std::uint32_t guestMemoryMiB,
    std::uint32_t guestProcessorCount)
{
    if (guestMemoryMiB == 0 || guestProcessorCount == 0)
        return 0;
    return uml::runtime::jit_memory_prepared_for(
               static_cast<std::size_t>(guestMemoryMiB) * mebibyte,
               guestProcessorCount,
               uml::emulator::default_jit_executor_cache_budget)
        ? 1
        : 0;
}

int runtimeAnswerRescuePrompt(
    const char* dataFolderPath,
    const char* metadataFolderPath,
    std::uint32_t answer)
{
#if KERNARIUM_RUNTIME_ANDROID_GUEST
    std::string dataFolder;
    std::string metadataFolder;
    if (!absolutePath(dataFolderPath, dataFolder) ||
        !absolutePath(metadataFolderPath, metadataFolder) ||
        (answer != KERNARIUM_RUNTIME_RESCUE_TRY_AGAIN &&
         answer != KERNARIUM_RUNTIME_RESCUE_ERASE))
        return -EINVAL;
    /* Held as a run holds it: no run starts on the folders meanwhile. */
    if (runtimeActive.exchange(true, std::memory_order_acq_rel))
        return -EBUSY;
    struct Inactive final {
        ~Inactive() { runtimeActive.store(false, std::memory_order_release); }
    } const inactive;
    const bool erase = answer == KERNARIUM_RUNTIME_RESCUE_ERASE;
    try {
        uml::android::answerRescuePrompt(
            {dataFolder, metadataFolder},
            erase ? uml::android::RescueAnswer::erase
                  : uml::android::RescueAnswer::tryAgain);
    } catch (const std::invalid_argument& error) {
        std::fprintf(stderr, "Kernarium: cannot answer the rescue request: %s\n",
            error.what());
        return -EINVAL;
    } catch (const std::system_error& error) {
        std::fprintf(stderr, "Kernarium: cannot answer the rescue request: %s\n",
            error.what());
        return error.code().value() > 0 ? -error.code().value() : -EIO;
    } catch (const std::exception& error) {
        std::fprintf(stderr, "Kernarium: cannot answer the rescue request: %s\n",
            error.what());
        return -EIO;
    }
    std::puts(erase ? "Kernarium: wiped the guest's data, as the rescue "
                      "request asked"
                    : "Kernarium: cleared the rescue request; the guest boots "
                      "with its data");
    return 0;
#else
    (void)dataFolderPath;
    (void)metadataFolderPath;
    (void)answer;
    return -ENOTSUP;
#endif
}

const kernarium_runtime_api runtimeApi {
    .abi_version = KERNARIUM_RUNTIME_API_VERSION,
    .struct_size = sizeof(kernarium_runtime_api),
    .guest_page_size = DARWIN_UML_GUEST_PAGE_SIZE,
    .guest_flavor = KERNARIUM_RUNTIME_GUEST_FLAVOR,
    .run = runtimeRun,
    .request_stop = runtimeRequestStop,
    .sync = runtimeSync,
    .quiesce = runtimeQuiesce,
    .resume = runtimeResume,
    .send_touch = runtimeSendTouch,
    .send_key = runtimeSendKey,
    .set_console_output_callback = runtimeSetConsoleOutputCallback,
    .send_console_input = runtimeSendConsoleInput,
    .set_gpu_hold = runtimeSetGpuHold,
    .set_frame_sink = runtimeSetFrameSink,
    .set_background_throttle = runtimeSetBackgroundThrottle,
    .set_page_cache_trimming = runtimeSetPageCacheTrimming,
    .set_microphone = runtimeSetMicrophone,
    .set_restart_callback = runtimeSetRestartCallback,
    .guest_display_active = runtimeGuestDisplayActive,
    .plan_gpu_budget = runtimePlanGpuBudget,
    .connect_vsock = runtimeConnectVsock,
    .read_statistics = runtimeReadStatistics,
    .read_guest_memory = runtimeReadGuestMemory,
    .cancel_touch = runtimeCancelTouch,
    .quiesce_resident = runtimeQuiesceResident,
    .read_graphics_memory = runtimeReadGraphicsMemory,
    .prepare_jit = runtimePrepareJit,
    .set_location_receiver_callback = runtimeSetLocationReceiverCallback,
    .report_location = runtimeReportLocation,
    .set_input_connected = runtimeSetInputConnected,
    .send_keyboard_usage = runtimeSendKeyboardUsage,
    .send_pointer = runtimeSendPointer,
    .send_mouse = runtimeSendMouse,
    .set_input_status_callback = runtimeSetInputStatusCallback,
    .wake_for_input = runtimeWakeForInput,
    .set_network_notice = runtimeSetNetworkNotice,
    .set_camera_state_callback = runtimeSetCameraStateCallback,
    .set_camera_rotation = runtimeSetCameraRotation,
    .plan_camera_reserve = runtimePlanCameraReserve,
    .set_memory_pressure_callback = runtimeSetMemoryPressureCallback,
    .set_audio_activity_callback = runtimeSetAudioActivityCallback,
    .set_audio_background = runtimeSetAudioBackground,
    .get_audio_activity = runtimeGetAudioActivity,
    .jit_matches_prepared = runtimeJitMatchesPrepared,
    .hold_gpu_when_idle = runtimeHoldGpuWhenIdle,
    .set_background_qos = runtimeSetBackgroundQos,
    .set_audio_media_paused = runtimeSetAudioMediaPaused,
    .read_gpu_waiters = runtimeReadGpuWaiters,
    .set_audio_cushion = runtimeSetAudioCushion,
    .audio_cushion_command = runtimeAudioCushionCommand,
    .send_stylus = runtimeSendStylus,
    .set_memory_planning_limit = uml::platform::set_memory_planning_limit_bytes,
    .set_port_forwards = runtimeSetPortForwards,
    .enable_port_forwarding = runtimeEnablePortForwarding,
    .port_forward_states = runtimePortForwardStates,
    .check_port_forwards = runtimeCheckPortForwards,
    .set_display_layers_callback = runtimeSetDisplayLayersCallback,
    .display_alpha_at = runtimeDisplayAlphaAt,
    .set_video_frames_callback = runtimeSetVideoFramesCallback,
    .set_video_layers_callback = runtimeSetVideoLayersCallback,
    .set_held_video_layers = runtimeSetHeldVideoLayers,
    .answer_rescue_prompt = runtimeAnswerRescuePrompt,
    .set_microphone_state_callback = runtimeSetMicrophoneStateCallback,
    .set_camera_mode = runtimeSetCameraMode,
    .connect_guest_socket = runtimeConnectGuestSocket,
    .shared_storage_changed = runtimeSharedStorageChanged,
    .set_audio_session_hold = runtimeSetAudioSessionHold,
};

} // namespace

#define KERNARIUM_RUNTIME_STAMP_TEXT_(value) #value
#define KERNARIUM_RUNTIME_STAMP_TEXT(value) \
    KERNARIUM_RUNTIME_STAMP_TEXT_(value)

/* The API version this binary was compiled for, as text that scripts/
 * check-runtime-api-version.py reads without loading the runtime: the
 * packagers refuse a runtime of another version, which the application's
 * loader would refuse at launch. */
extern "C" __attribute__((used, visibility("default"))) const char
    kernarium_runtime_api_stamp[] =
        "kernarium-runtime-api-version="
        KERNARIUM_RUNTIME_STAMP_TEXT(KERNARIUM_RUNTIME_API_VERSION);

extern "C" const kernarium_runtime_api* kernarium_runtime_get_api_v28(void)
{
    return &runtimeApi;
}
