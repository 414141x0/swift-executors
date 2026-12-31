#!/bin/zsh
# Compiles everything as Embedded Swift, with strict memory safety and warnings as errors, checks that no Swift here says `unsafe`, and runs a program
# whose tasks run on this scheduler instead of the one that comes with Embedded Swift, which has a single thread.
# Usage: Tools/audit.sh [path to swiftc] [path to swift-sync]
set -e
root=${0:A:h:h} swiftc=${1:-swiftc} out=$root/.build/embedded
mkdir -p $out
# From Swift 6.5 on the toolchain has a concurrency library with threads for Embedded Swift. For the versions before, it is built here.
threads=$(cd ${swiftc:A:h}/../lib/swift/embedded/arm64-apple-macos && pwd)/libswiftEmbeddedPlatformMultiThreadedDarwin.a
if [[ -f $threads ]]; then
    runtime=${threads:h:h} libraries=(${threads:h}/libswift_Concurrency.a $threads) own=(-D STOCK)
else
    runtime=$(${0:A:h}/runtime.sh $swiftc $out/runtime) libraries=($runtime/libswift_Concurrency.a)
fi
export SDKROOT=${SDKROOT:-$(xcrun --show-sdk-path)}
flags=(-O -wmo -swift-version 6 -enable-experimental-feature Embedded -strict-memory-safety -warnings-as-errors -I $out -I $runtime -I ${2:-$root/.build/checkouts/swift-sync}/Sources/CSync/include -enable-upcoming-feature InternalImportsByDefault -enable-upcoming-feature NonisolatedNonsendingByDefault)
# swift-sync, as swift build has fetched it, unless told otherwise.
sync=${2:-$root/.build/checkouts/swift-sync}
print 'module CExecutors { header "cexecutors.h" }\nmodule CEvents { header "events.h" }' > $out/module.modulemap
cp $root/Sources/CExecutors/include/cexecutors.h $root/Sources/CEvents/include/events.h $out
# With checks of bounds, memory that is cleared, and signed pointers.
safe=(-std=c17 -O2 -fbounds-safety -ftrivial-auto-var-init=zero -fstack-protector-strong -Wall -Wextra -Werror -I $out)
for f in CEvents/events CExecutors/platform CExecutors/runtime; do
    xcrun clang -target arm64e-apple-macos27.0 $safe -fptrauth-intrinsics -fptrauth-returns -c $root/Sources/$f.c -o $out/signed.out
    xcrun clang -target arm64-apple-macos27.0 $safe -DEXEC_EMBEDDED -c $root/Sources/$f.c -o $out/c-${f:t}.o
done
print "CEvents, CExecutors: ok"
$swiftc $flags -parse-as-library -module-name Sync -Xfrontend -target-cpu -Xfrontend apple-m1 -enable-experimental-feature RawLayout -enable-experimental-feature StaticExclusiveOnly \
    -enable-experimental-feature BuiltinModule -enable-experimental-feature Extern -enable-experimental-feature Lifetimes -emit-module -emit-module-path $out/Sync.swiftmodule -emit-object -o $out/Sync.o $sync/Sources/Sync/*.swift
print "Sync: ok ($(stat -f %z $out/Sync.o) bytes)"
$swiftc $flags -parse-as-library -module-name Executors -emit-module -emit-module-path $out/Executors.swiftmodule -emit-object -o $out/Executors.o $root/Sources/Executors/*.swift
print "Executors: ok ($(stat -f %z $out/Executors.o) bytes)"
$swiftc $flags -parse-as-library -enable-experimental-feature SafeInteropWrappers -module-name Events -emit-module -emit-module-path $out/Events.swiftmodule -emit-object -o $out/Events.o $root/Sources/Events/*.swift
print "Events: ok ($(stat -f %z $out/Events.o) bytes)"
if sed 's,//.*,,' $root/Sources/{Executors,Events}/*.swift | grep -nE '(^|[^a-zA-Z])(unsafe|@safe|@unchecked)([^a-zA-Z]|$)|Unsafe[A-Z][a-zA-Z]*Pointer'; then print "contains unsafe code"; exit 1; fi
$swiftc $flags $own -parse-as-library -module-name Main $root/Tests/Embedded/Main.swift $out/*.o -Xlinker -dead_strip -lc++ $libraries -o $out/main
$out/main
