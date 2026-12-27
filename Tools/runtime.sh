#!/bin/zsh
# Builds what Embedded Swift needs to use more than one thread. The toolchain has a concurrency library for it, but one that was built without threads:
# its locks do nothing, and all threads would share one "current task". This builds it once more, with threads, from the sources of the very version
# of the compiler, and its module with the main actor, which Swift 6.4 leaves out there. It also makes the module `Synchronization` with `Mutex`,
# which the toolchain has only for the rest of the platform.
# Usage: Tools/runtime.sh <swiftc> <directory>. Prints that directory: the module and `libswift_Concurrency.a` are in it. It takes a minute, once.
set -e
swiftc=$1 out=$2
export SDKROOT=${SDKROOT:-$(xcrun --show-sdk-path)}
version=$($swiftc --version 2> /dev/null | grep -o 'swift-[0-9.]*-RELEASE' | head -1)
if [[ -z $version ]]; then print -u2 "No sources are known for this compiler."; exit 1; fi
if [[ -f $out/libswift_Concurrency.a && $(cat $out/version 2> /dev/null) == $version-3 ]]; then print $out; exit 0; fi
mkdir -p $out/o
s=$out/swift
rm -rf $s
git clone --quiet --depth 1 --branch $version --filter=blob:none --sparse -c advice.detachedHead=false https://github.com/swiftlang/swift.git $s >&2
git -C $s sparse-checkout set stdlib/public/{Concurrency,Synchronization,CompatibilityOverride,SwiftShims,runtime} stdlib/include include/swift lib/Threading utils >&2
c=$s/stdlib/public/Concurrency

# The library.
print '#define SWIFT_VERSION_MAJOR "6"\n#define SWIFT_VERSION_MINOR "4"' > $s/include/swift/Runtime/CMakeConfig.h
# The only actors with an executor of their own are those of the main actor here, and their jobs belong to the main thread.
sed -i '' 's/swift_unreachable("custom executors not supported in embedded Swift");/return swift_task_enqueueMainExecutor(job);/' $c/Actor.cpp
# Thread-local variables of its own: the numbered ones belong to the system's library, which may be in the same program.
flags=(-O2 -std=c++17 -w -fno-exceptions -fno-rtti -fno-unwind-tables -ffunction-sections -fdata-sections -DSWIFT_CONCURRENCY_EMBEDDED=1 -DSWIFT_RUNTIME_EMBEDDED=1
    -DSWIFT_THREADING_DARWIN=1 -DSWIFT_THREAD_LOCAL=thread_local -DSWIFT_CONCURRENCY_ENABLE_DISPATCH=0 -DSWIFT_STDLIB_HAS_ENVIRON=0 -DSWIFT_OBJC_INTEROP=0 -DSWIFT_TARGET_LIBRARY_NAME=swift_Concurrency -D__STDC_WANT_LIB_EXT1__=1 -DSWIFT_RUNTIME_NO_COMPATIBILITY_OVERRIDES=1
    -I $s/include -I $s/stdlib/include -I $s/stdlib/public -I $s/stdlib/public/SwiftShims)
for f in $c/{Actor,AsyncLet,AsyncStream,Clock,ConcurrencyHooks,GlobalExecutor,EmbeddedSupport,Error,ExecutorBridge,ExecutorChecks,Task,TaskAlloc,TaskStatus,TaskGroup,TaskLocal,ThreadingError}.cpp $s/lib/Threading/Errors.cpp; do
    xcrun clang++ $flags -c $f -o $out/o/${f:t:r}.o >&2
done
rm -f $out/libswift_Concurrency.a
xcrun libtool -static -o $out/libswift_Concurrency.a $out/o/*.o 2> /dev/null

# The module.
cd $c
sed -i '' 's/^#if os(WASI) || !\$Embedded$/#if true/' MainActor.swift
# Waiting for a time needs nothing but an executor that has a clock, as this one.
sed -i '' 's/^@_unavailableInEmbedded$//' TaskSleep.swift
sources=($(sed -n '/^set(SWIFT_RUNTIME_CONCURRENCY_SWIFT_SOURCES/,/^)/p' CMakeLists.txt | grep -o '[^ ]*\.swift') PlatformExecutorNone.swift)
for g in *.swift.gyb; do python3 $s/utils/gyb.py --line-directive '' $g > made-${g%.gyb}; sources+=(made-${g%.gyb}); done
flags=(-O -wmo -parse-as-library -parse-stdlib -swift-version 5 -strict-memory-safety -suppress-warnings -target arm64-apple-macos15.0 -DSWIFT_CONCURRENCY_EMBEDDED)
for f in Embedded Lifetimes AllowUnsafeAttribute IsolatedAny Extern SuppressedAssociatedTypes BuiltinModule; do flags+=(-enable-experimental-feature $f); done
grep -v '^#\|^$' $s/utils/availability-macros.def | while read -r line; do flags+=(-Xfrontend -define-availability -Xfrontend $line); done
$swiftc $flags -I InternalShims -module-name _Concurrency -module-link-name swift_Concurrency -Xfrontend -emit-empty-object-file \
    -emit-module -emit-module-path $out/_Concurrency.swiftmodule $sources >&2

# Atomics and locks. All of it is compiled into whatever uses it.
cd $s/stdlib/public/Synchronization
sources=(Cell.swift Atomics/*.swift Mutex/{Mutex,DarwinImpl}.swift)
for g in Atomics/*.swift.gyb; do python3 $s/utils/gyb.py --line-directive '' -DCMAKE_SIZEOF_VOID_P=8 $g > ${g%.gyb}; sources+=(${g%.gyb}); done
$swiftc ${flags:#-parse-stdlib} -enable-experimental-feature RawLayout -enable-experimental-feature StaticExclusiveOnly -enable-experimental-feature BackDeployFrozenValueTypes -enable-builtin-module -module-name Synchronization -Xfrontend -emit-empty-object-file \
    -emit-module -emit-module-path $out/Synchronization.swiftmodule $sources >&2
print $version-3 > $out/version
rm -rf $s $out/o
print $out
