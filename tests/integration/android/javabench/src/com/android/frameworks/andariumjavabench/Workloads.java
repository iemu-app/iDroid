// SPDX-License-Identifier: Apache-2.0
package com.android.frameworks.andariumjavabench;

import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * The benchmark's work, all of it in this application's dex. Each returns a
 * value derived from everything it computed, which the activity reports, so
 * none of it can be left out.
 */
final class Workloads {
    private Workloads() {}

    interface Shape {
        double area();
    }

    static final class Square implements Shape {
        private final double side;

        Square(double side) {
            this.side = side;
        }

        @Override
        public double area() {
            return side * side;
        }
    }

    static final class Circle implements Shape {
        private final double radius;

        Circle(double radius) {
            this.radius = radius;
        }

        @Override
        public double area() {
            return 3.14159 * radius * radius;
        }
    }

    static final class Rectangle implements Shape {
        private final double width;
        private final double height;

        Rectangle(double width, double height) {
            this.width = width;
            this.height = height;
        }

        @Override
        public double area() {
            return width * height;
        }
    }

    static int fibonacci(int n) {
        return n < 2 ? n : fibonacci(n - 1) + fibonacci(n - 2);
    }

    /** Method calls: recursion, and calls through an interface. */
    static long calls() {
        long sum = fibonacci(24);
        Shape[] shapes = new Shape[64];
        for (int i = 0; i < shapes.length; i++) {
            shapes[i] = i % 3 == 0 ? new Square(i) : i % 3 == 1 ? new Circle(i) : new Rectangle(i, i + 1);
        }
        double total = 0;
        for (int round = 0; round < 20000; round++) {
            for (Shape shape : shapes) {
                total += shape.area();
            }
        }
        return sum + (long) total;
    }

    /** Integer loops: a sieve, and a table-driven CRC-32. */
    static long arithmetic() {
        int limit = 1 << 20;
        boolean[] composite = new boolean[limit];
        int primes = 0;
        for (int i = 2; i < limit; i++) {
            if (composite[i]) {
                continue;
            }
            primes++;
            for (long j = (long) i * i; j < limit; j += i) {
                composite[(int) j] = true;
            }
        }
        int[] table = new int[256];
        for (int i = 0; i < 256; i++) {
            int c = i;
            for (int k = 0; k < 8; k++) {
                c = (c & 1) != 0 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
            }
            table[i] = c;
        }
        int crc = ~0;
        for (int i = 0; i < limit; i++) {
            crc = table[(crc ^ i) & 0xff] ^ (crc >>> 8);
        }
        return primes + (crc & 0xffffffffL);
    }

    /** Collections: a map of boxed keys, and a sort by a comparator. */
    static long collections() {
        Map<Integer, String> map = new HashMap<>();
        for (int i = 0; i < 100000; i++) {
            map.put(i * 7, "v" + (i & 1023));
        }
        long hits = 0;
        for (int i = 0; i < 200000; i++) {
            String value = map.get(i * 3);
            if (value != null) {
                hits += value.length();
            }
        }
        List<String> words = new ArrayList<>();
        for (int i = 0; i < 50000; i++) {
            words.add(Integer.toHexString((int) (i * 2654435761L)));
        }
        Collections.sort(words, new Comparator<String>() {
            @Override
            public int compare(String a, String b) {
                return a.length() != b.length() ? a.length() - b.length() : a.compareTo(b);
            }
        });
        return hits + words.get(words.size() / 2).hashCode();
    }

    /** Strings: building text, splitting it and parsing numbers back. */
    static long strings() {
        StringBuilder text = new StringBuilder();
        for (int i = 0; i < 20000; i++) {
            text.append(i).append(',').append(i * 31 % 977).append(';').append('\n');
        }
        long sum = 0;
        for (String line : text.toString().split("\n")) {
            int comma = line.indexOf(',');
            sum += Integer.parseInt(line.substring(0, comma))
                    ^ Integer.parseInt(line.substring(comma + 1, line.length() - 1));
        }
        return sum;
    }

    static final class Node {
        private final Node left;
        private final Node right;

        Node(Node left, Node right) {
            this.left = left;
            this.right = right;
        }

        int count() {
            return 1 + (left == null ? 0 : left.count() + right.count());
        }
    }

    static Node tree(int depth) {
        return depth == 0 ? new Node(null, null) : new Node(tree(depth - 1), tree(depth - 1));
    }

    /** Objects: binary trees made and walked, which the collector reclaims. */
    static long objects() {
        long sum = 0;
        for (int i = 0; i < 16; i++) {
            sum += tree(14).count();
        }
        return sum;
    }

    /** Floating point: the Mandelbrot set on a 400 by 300 grid. */
    static long floats() {
        long inside = 0;
        for (int y = 0; y < 300; y++) {
            for (int x = 0; x < 400; x++) {
                double cr = x * 3.0 / 400 - 2.0;
                double ci = y * 2.0 / 300 - 1.0;
                double zr = 0;
                double zi = 0;
                int k = 0;
                while (k < 100 && zr * zr + zi * zi < 4) {
                    double t = zr * zr - zi * zi + cr;
                    zi = 2 * zr * zi + ci;
                    zr = t;
                    k++;
                }
                if (k == 100) {
                    inside++;
                }
            }
        }
        return inside;
    }

    /** A list row's text, computed here rather than formatted by the framework. */
    static String row(int position) {
        long value = position;
        for (int i = 0; i < 200; i++) {
            value = value * 6364136223846793005L + 1442695040888963407L;
        }
        StringBuilder text = new StringBuilder();
        text.append("Row ").append(position).append(" · ").append(Long.toHexString(value));
        return text.toString();
    }
}
