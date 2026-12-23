# Build image for Anthropic's OSS Scanner (https://github.com/anthropics/oss-scanner).
#
# This image is mostly for reading source. The app needs Xcode and Apple's SDKs, which do not run on
# Linux, so neither the app nor its tests are built here. What does build on Linux is built: the C++
# library that does the app's cryptography, config sync and networking, and the generated protobuf
# code that parses decrypted messages.
#
# The scanner builds this with network access, then audits the finished image with none, so the
# app's dependencies and everything libsession's build needs are fetched here.

FROM swift:6.4.4-trixie@sha256:3c0599b4618b541167e27ac00aa9ad3de38e5354d272d8f32db130606ec31064

ENV DEBIAN_FRONTEND=noninteractive

COPY . /src
WORKDIR /src

# The app's Swift packages at the revisions Xcode resolves, as source. The packages for libsession
# and WebRTC contain only a link to a prebuilt binary.
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates git jq \
    && resolved=Session.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved \
    && jq -r '.pins[] | [.identity, .location, .state.revision] | @tsv' "$resolved" >/tmp/pins \
    && while IFS="$(printf '\t')" read -r name url revision; do \
        git init --quiet "/opt/swift-packages/$name" \
        && git -C "/opt/swift-packages/$name" fetch --quiet --depth 1 "$url" "$revision" \
        && git -C "/opt/swift-packages/$name" -c advice.detachedHead=false checkout --quiet FETCH_HEAD \
        || exit 1; \
    done </tmp/pins

# libsession normally arrives as a prebuilt xcframework. This is its source at the version the app
# pins; the package and the library share their version numbers.
RUN resolved=Session.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved \
    && version="$(jq -r '.pins[] | select(.identity == "libsession-util-spm") | .state.version' "$resolved")" \
    && git -c advice.detachedHead=false clone --quiet --depth 1 --branch "v$version" \
        --recurse-submodules --shallow-submodules --jobs 8 \
        https://github.com/session-foundation/libsession.git /opt/libsession

# deb.session.foundation supplies the libraries that Debian lacks or ships too old, and libsession
# carries its signing key.
RUN cp /opt/libsession/utils/deb.session.foundation.gpg /etc/apt/trusted.gpg.d/ \
    && echo "deb https://deb.session.foundation trixie main" >/etc/apt/sources.list.d/session.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
        cmake make ninja-build pkg-config g++ \
        nlohmann-json3-dev libgnutls28-dev libprotobuf-dev libngtcp2-dev libngtcp2-crypto-gnutls-dev \
        libevent-dev libfmt-dev liboxen-quic-dev liboxenc-dev libsodium-dev \
        libspdlog-dev libzstd-dev nettle-dev \
    && rm -rf /var/lib/apt/lists/*

# Debug, because libsession's threading and state checks are asserts that a release build drops.
RUN cmake -S /opt/libsession -B /opt/libsession/build -G Ninja \
        -DCMAKE_BUILD_TYPE=Debug \
        -DCMAKE_C_COMPILER=gcc \
        -DCMAKE_CXX_COMPILER=g++ \
        -DCMAKE_C_FLAGS="-fno-omit-frame-pointer" \
        -DCMAKE_CXX_FLAGS="-fno-omit-frame-pointer" \
        -DBUILD_SHARED_LIBS=ON \
        -DBUILD_STATIC_DEPS=OFF \
        -DUSE_LTO=OFF \
    && cmake --build /opt/libsession/build -j"$(nproc)"

# A Swift package around the generated protobuf code. The wrapper files carry @objc attributes, which
# Swift on Linux rejects, so build.sh compiles copies without them. Rerun it after changing the
# originals under /src.
RUN mkdir -p /opt/linux-harness/Sources/SessionProtos \
    && cd /opt/linux-harness \
    && printf '%s\n' \
        '// swift-tools-version:5.5' \
        'import PackageDescription' \
        'let package = Package(' \
        '    name: "SessionProtos",' \
        '    products: [.library(name: "SessionProtos", targets: ["SessionProtos"])],' \
        '    dependencies: [.package(path: "/opt/swift-packages/swift-protobuf")],' \
        '    targets: [.target(' \
        '        name: "SessionProtos",' \
        '        dependencies: [.product(name: "SwiftProtobuf", package: "swift-protobuf")])]' \
        ')' >Package.swift \
    && printf '%s\n' \
        '#!/bin/sh' \
        'set -e' \
        'cd /opt/linux-harness' \
        'for file in /src/SessionMessagingKit/Protos/Generated/*.swift; do' \
        '    sed "s/@objc[^ ]* *//" "$file" >"Sources/SessionProtos/$(basename "$file")"' \
        'done' \
        'exec swift build "$@"' >build.sh \
    && chmod +x build.sh \
    && ./build.sh

# Smoke tests, not gates: a failure should reach the maintainers as a report, not as a build failure
# that stops the scan. Parsing checks the syntax of the app's Swift files without needing Apple's
# SDKs; the excluded folders hold standalone scripts.
RUN cd /opt/libsession/build \
    && { timeout 900 ./tests/testLogging || echo "WARNING: testLogging reported failures"; } \
    && { timeout 900 ./tests/testAll || echo "WARNING: testAll reported failures"; }
RUN git ls-files -z -- '*.swift' ':!Scripts/' ':!Session/Meta/Translations/' \
    | xargs -0 swiftc -frontend -parse \
    || echo "WARNING: some Swift files did not parse"
