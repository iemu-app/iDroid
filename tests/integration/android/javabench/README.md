# Android Java benchmark

`AndariumJavaBench` measures an application's own Java: work that runs from
its dex, which ART interprets, compiles with its JIT, or compiles ahead of
time, as the product and the package's compiler filter decide. The framework
the application calls is the image's, compiled ahead of time either way.

It runs six workloads (calls, integer loops, collections, strings, object
allocation, floating point) three times each on a worker thread, then scrolls
a list whose rows it computes for eight seconds, and logs one line under the
tag `JavaBench`: each workload's fastest later round in milliseconds, the
first rounds together as `cold`, a check value that must not differ between
runs, and the scroll's frame count, mean and 90th-percentile frame time and
its frames over 16.7 ms.

[`build-apk.sh`](build-apk.sh) builds it from the SDK tools in an Android
source tree's prebuilts and signs it with the AOSP test key; it is never part
of an image. `tests/perf/android_launch_suite.py` runs it as the `javabench`
application with the scenario `tests/perf/android_scenarios/javabench.json`,
which records the logged values; `adb shell cmd package compile -m FILTER -f
com.android.frameworks.andariumjavabench` selects how ART runs it before a run.
