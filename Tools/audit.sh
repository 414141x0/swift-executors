#!/bin/zsh
# Compiles everything as Embedded Swift, with strict memory safety and warnings as errors, checks that no Swift here says `unsafe`, and runs a program
# whose tasks run on this scheduler instead of the one that comes with Embedded Swift, which has a single thread.
# Usage: Tools/audit.sh [path to swiftc]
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
flags=(-O -wmo -swift-version 6 -enable-experimental-feature Embedded -strict-memory-safety -warnings-as-errors -I $out -I $runtime -I $root/Sources/CExecutors/include -enable-upcoming-feature InternalImportsByDefault -enable-upcoming-feature NonisolatedNonsendingByDefault)
print 'module CExecutors { header "cexecutors.h" }' > $out/module.modulemap
cp $root/Sources/CExecutors/include/cexecutors.h $out
for f in platform runtime; do xcrun clang -O2 -Wall -Werror -DEXEC_EMBEDDED -I $out -c $root/Sources/CExecutors/$f.c -o $out/$f.o; done
$swiftc $flags -parse-as-library -module-name Executors -emit-module -emit-module-path $out/Executors.swiftmodule -emit-object -o $out/Executors.o $root/Sources/Executors/*.swift
print "Executors: ok ($(stat -f %z $out/Executors.o) bytes)"
if sed 's,//.*,,' $root/Sources/Executors/*.swift | grep -nE '(^|[^a-zA-Z])(unsafe|@safe|@unchecked)([^a-zA-Z]|$)|Unsafe[A-Z][a-zA-Z]*Pointer'; then print "contains unsafe code"; exit 1; fi
$swiftc $flags $own -parse-as-library -module-name Main $root/Tests/Embedded/Main.swift $out/*.o -Xlinker -dead_strip -lc++ $libraries -o $out/main
$out/main
