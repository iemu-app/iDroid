// SPDX-License-Identifier: Apache-2.0
package org.example.andarium.arm32probe;

/** The calls into libarm32probe.so (native/arm32probe.cpp). */
final class Native {
    private Native() {}

    static void load() {
        System.loadLibrary("arm32probe");
    }

    static native int pointerSize();

    static native long mix(long a, int b);

    static native double scale(double v, float f, int i);

    /** "pass DETAIL" or "fail DETAIL". */
    static native String gles();

    /** "pass DETAIL" or "fail DETAIL". */
    static native String vulkan();

    /** What mix computes. */
    static long mixInJava(long a, int b) {
        long x = a * 6364136223846793005L + b;
        long q = x / (b | 1);
        return x ^ q ^ (x >>> 17);
    }
}
