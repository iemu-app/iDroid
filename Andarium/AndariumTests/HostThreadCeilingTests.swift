// SPDX-License-Identifier: GPL-2.0-or-later
import Darwin
import Foundation
import Testing

/// Threads parked on one condition until the test opens it.
private final class ParkedThreads: @unchecked Sendable {
    let mutex = UnsafeMutablePointer<pthread_mutex_t>.allocate(capacity: 1)
    let condition = UnsafeMutablePointer<pthread_cond_t>.allocate(capacity: 1)
    var open = false

    init() {
        pthread_mutex_init(mutex, nil)
        pthread_cond_init(condition, nil)
    }

    deinit {
        pthread_cond_destroy(condition)
        pthread_mutex_destroy(mutex)
        condition.deallocate()
        mutex.deallocate()
    }

    func release() {
        pthread_mutex_lock(mutex)
        open = true
        pthread_cond_broadcast(condition)
        pthread_mutex_unlock(mutex)
    }
}

private let park: @convention(c) (UnsafeMutableRawPointer) -> UnsafeMutableRawPointer? = { raw in
    let parked = Unmanaged<ParkedThreads>.fromOpaque(raw).takeUnretainedValue()
    pthread_mutex_lock(parked.mutex)
    while !parked.open {
        pthread_cond_wait(parked.condition, parked.mutex)
    }
    pthread_mutex_unlock(parked.mutex)
    return nil
}

/// How many threads this process can hold at once. A guest that gave each of
/// its threads a host thread would need one per guest thread, and an Android
/// guest holds about a thousand after its boot. iOS's ceiling is a kernel
/// build setting the SDK does not state, so the number comes from a run on
/// the device: the test parks threads with the smallest stack until
/// pthread_create refuses one, releases them, and prints the count.
struct HostThreadCeilingTests {
    @Test func hostThreadCeiling() throws {
        let parked = ParkedThreads()
        let context = Unmanaged.passRetained(parked)
        defer { context.release() }
        var attributes = pthread_attr_t()
        pthread_attr_init(&attributes)
        defer { pthread_attr_destroy(&attributes) }
        pthread_attr_setstacksize(&attributes, Int(PTHREAD_STACK_MIN))
        var threads: [pthread_t] = []
        var refusal: Int32 = 0
        // Far above any ceiling this is for, so a host without one still stops.
        while threads.count < 20_000 {
            var thread: pthread_t?
            let error = pthread_create(&thread, &attributes, park, context.toOpaque())
            guard error == 0, let thread else {
                refusal = error
                break
            }
            threads.append(thread)
        }
        parked.release()
        for thread in threads {
            pthread_join(thread, nil)
        }
        print("host thread ceiling: \(threads.count) more threads, then \(refusal == 0 ? "no refusal" : String(cString: strerror(refusal)))")
        #expect(threads.count > 0)
    }
}
