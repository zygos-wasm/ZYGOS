FROM gcr.io/oss-fuzz-base/base-builder:ubuntu-24-04
ARG ZIG_VERSION=0.17.1
ARG ZIG_SHA256=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
RUN apt-get update && apt-get install -y --no-install-recommends curl xz-utils zip && rm -rf /var/lib/apt/lists/*
RUN curl -4 -fsSL "https://ziglang.org/download/${ZIG_VERSION}/zig-x86_64-linux-${ZIG_VERSION}.tar.xz" -o zig.tar.xz && \
    echo "${ZIG_SHA256}  zig.tar.xz" | sha256sum -c - && \
    tar -xf zig.tar.xz && \
    mv "zig-x86_64-linux-${ZIG_VERSION}" /usr/local/zig && \
    ln -s /usr/local/zig/zig /usr/local/bin/zig && \
    rm -f zig.tar.xz
COPY . $SRC/zygos
WORKDIR $SRC/zygos
COPY fuzz/oss_fuzz/build.sh $SRC/build.sh
RUN chmod +x $SRC/build.sh
