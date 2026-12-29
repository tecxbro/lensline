#!/bin/bash
# Run with CMake 3.31 and a full Xcode install. Move the previous framework
# aside first. The script deliberately refuses to overwrite an existing one.
set -eu
cd "$(dirname "$0")/.."
test ! -e Vendor/CSRT.xcframework
root="$PWD/DerivedData/SRT"
mkdir -p "$root"
curl -fsSL https://codeload.github.com/Haivision/srt/tar.gz/refs/tags/v1.5.7 -o "$root/srt.tar.gz"
echo "017cd1e437ef2073a4dd10ddf7b55e86bc3d6ebac0393d13bd22f6a57055d32b  $root/srt.tar.gz" | shasum -a 256 -c -
tar -xzf "$root/srt.tar.gz" -C "$root"
for sdk in iphoneos iphonesimulator; do
  arch=arm64
  if [ "$sdk" = iphonesimulator ]; then arch='arm64;x86_64'; fi
  cmake -S "$root/srt-1.5.7" -B "$root/$sdk" \
    -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$sdk" -DCMAKE_OSX_ARCHITECTURES="$arch" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=16.0 -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$root/$sdk/out" -DENABLE_APPS=OFF -DENABLE_TESTING=OFF \
    -DENABLE_SHARED=OFF -DENABLE_STATIC=ON -DENABLE_ENCRYPTION=OFF \
    -DENABLE_LOGGING=OFF -DENABLE_CXX11=ON > "$root/$sdk.log" 2>&1
  cmake --build "$root/$sdk" --parallel 6 --target install >> "$root/$sdk.log" 2>&1
  ls "$root/$sdk/out/lib"
done
for sdk in iphoneos iphonesimulator; do
  headers="$root/$sdk/out/include/srt"
  printf 'module CSRT [system] { header "srt.h" export * }\n' > "$headers/module.modulemap"
done
mkdir -p Vendor
xcodebuild -create-xcframework \
  -library "$root/iphoneos/out/lib/libsrt.a" -headers "$root/iphoneos/out/include/srt" \
  -library "$root/iphonesimulator/out/lib/libsrt.a" -headers "$root/iphonesimulator/out/include/srt" \
  -output "$PWD/Vendor/CSRT.xcframework"
cp "$root/srt-1.5.7/LICENSE" App/SRT-License.txt
