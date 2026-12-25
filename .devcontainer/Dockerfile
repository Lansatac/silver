# Two stages: `build` has only what building and testing Silver needs, and is what CI runs in;
# `dev`, the dev container, adds the tools for working on it. A pin is set once, in `build`.
# The Ubuntu the image is built on. A release is built on an older one (release.yml), since a program needs
# at least the C library it was linked with.
ARG UBUNTU=26.04
FROM ubuntu:${UBUNTU} AS build
ENV DEBIAN_FRONTEND=noninteractive

# gnupg and xz-utils are for dlang's install.sh, which checks signatures and unpacks .tar.xz, and
# zstd unpacks LLVM's release, with --long=31 for the window it was packed with. build-essential
# has the C library's files and the gcc that clang takes its start files and libgcc from.
RUN apt-get update && apt-get install -y --no-install-recommends \
    bash \
    ca-certificates \
    curl \
    git \
    gnupg \
    xz-utils \
    zstd \
    build-essential \
    zlib1g-dev \
    && rm -rf /var/lib/apt/lists/*

# clang and lld, the backend's toolchain, from LLVM's own release and not the distribution's, so
# the container, CI's two jobs and the Windows release all compile with one version: tests that
# hold what the optimizer does are true of one clang. Only the two programs and clang's own
# directory are unpacked, of an archive that is several gigabytes whole. Bump it to upgrade.
ARG LLVM_VERSION=23.1.7
RUN case "$(dpkg --print-architecture)" in amd64) arch=X64 ;; arm64) arch=ARM64 ;; *) exit 1 ;; esac \
    && mkdir -p /opt/llvm \
    && curl -fsSL "https://github.com/llvm/llvm-project/releases/download/llvmorg-${LLVM_VERSION}/LLVM-${LLVM_VERSION}-Linux-${arch}.tar.zst" \
        | tar -I 'zstd -d --long=31' -x -C /opt/llvm --strip-components=1 --wildcards \
            '*/bin/clang' '*/bin/clang-[0-9]*' '*/bin/lld' '*/bin/ld.lld' '*/lib/clang/*' \
    && ln -s /opt/llvm/bin/clang /opt/llvm/bin/ld.lld /usr/local/bin/ \
    && clang --version && ld.lld --version \
    && chmod -R a+rX /opt/llvm

# Pinned to match the Windows host, so both sides see the same compiler behaviour.
ARG DMD_VERSION=2.113.0
RUN curl -fsS https://dlang.org/install.sh | bash -s install "dmd-${DMD_VERSION}" -p /opt/dlang \
    && DMD_DIR=/opt/dlang/dmd-${DMD_VERSION} \
    && ln -s ${DMD_DIR}/linux/bin64/dmd /usr/local/bin/dmd \
    && ln -s ${DMD_DIR}/linux/bin64/dub /usr/local/bin/dub \
    && ln -s ${DMD_DIR}/linux/bin64/rdmd /usr/local/bin/rdmd \
    && echo "${DMD_DIR}/linux/lib64" > /etc/ld.so.conf.d/dlang.conf && ldconfig \
    && chmod -R a+rX /opt/dlang

# redub, which runTests.sh builds and tests with. It needs 1.38.3 or later: before that `redub test`
# didn't generate the dub_test_root silver.testrunner needs, and builds dropped dub.selections.json's
# entries. Pinned to a release's tag; bump it to upgrade.
ARG REDUB_VERSION=1.38.4
RUN git clone --quiet --depth 1 --branch v${REDUB_VERSION} https://github.com/MrcSnm/redub.git /opt/redub \
    && cd /opt/redub \
    && dub build --quiet \
    && ln -s /opt/redub/build/redub /usr/local/bin/redub \
    && rm -rf /root/.dub \
    && chmod -R a+rX /opt/redub

FROM build AS dev

# strace, time, hyperfine and valgrind (callgrind) are for finding where time goes; perf is left
# out because it has to match WSL2's custom kernel. Python is for the scripts agents write.
RUN apt-get update && apt-get install -y --no-install-recommends \
    gdb \
    strace \
    time \
    hyperfine \
    valgrind \
    bc \
    jq \
    ripgrep \
    python3 \
    python3-venv \
    python3-pip \
    && rm -rf /var/lib/apt/lists/*

# The Windows clone, which setup.sh clones and fetches from, is owned by root as mounted. Cloning
# or fetching from a path checks its .git directory, and working in it checks the tree.
RUN git config --system --add safe.directory /mnt/windows-silver \
    && git config --system --add safe.directory /mnt/windows-silver/.git

# LDC, for optimized builds. Pinned to the release on dmd's frontend, druntime and Phobos, so the
# two compilers accept the same code. dub stays dmd's; `dub --compiler=ldc2` selects this one.
ARG LDC_VERSION=1.43.0
RUN curl -fsS https://dlang.org/install.sh | bash -s install "ldc-${LDC_VERSION}" -p /opt/dlang \
    && LDC_DIR=/opt/dlang/ldc-${LDC_VERSION} \
    && ln -s ${LDC_DIR}/bin/ldc2 /usr/local/bin/ldc2 \
    && ln -s ${LDC_DIR}/bin/ldmd2 /usr/local/bin/ldmd2 \
    && chmod -R a+rX /opt/dlang

# Beads (`bd`), the issue tracker. Pinned like dmd; bump the version to upgrade.
ARG BEADS_VERSION=1.3.4
RUN ARCH=$(dpkg --print-architecture) \
    && TARBALL=beads_${BEADS_VERSION}_linux_${ARCH}.tar.gz \
    && BASE=https://github.com/gastownhall/beads/releases/download/v${BEADS_VERSION} \
    && TMP=$(mktemp -d) && cd "$TMP" \
    && curl -fsSLO "${BASE}/${TARBALL}" \
    && curl -fsSL "${BASE}/checksums.txt" | grep " ${TARBALL}\$" | sha256sum -c - \
    && tar -xzf "${TARBALL}" \
    && install -m 0755 "$(find . -type f -name bd | head -n1)" /usr/local/bin/bd \
    && ln -s bd /usr/local/bin/beads \
    && cd / && rm -rf "$TMP"

# GitHub's CLI (`gh`), for pull requests and CI runs. Pinned like beads; bump the version to upgrade.
ARG GH_VERSION=2.105.0
RUN ARCH=$(dpkg --print-architecture) \
    && TARBALL=gh_${GH_VERSION}_linux_${ARCH}.tar.gz \
    && BASE=https://github.com/cli/cli/releases/download/v${GH_VERSION} \
    && TMP=$(mktemp -d) && cd "$TMP" \
    && curl -fsSLO "${BASE}/${TARBALL}" \
    && curl -fsSL "${BASE}/gh_${GH_VERSION}_checksums.txt" | grep " ${TARBALL}\$" | sha256sum -c - \
    && tar -xzf "${TARBALL}" \
    && install -m 0755 "gh_${GH_VERSION}_linux_${ARCH}/bin/gh" /usr/local/bin/gh \
    && cd / && rm -rf "$TMP"

# Ubuntu's image ships an `ubuntu` user with UID 1000; replace it with `dev`.
ARG USERNAME=dev
ARG USER_UID=1000
ARG USER_GID=$USER_UID
RUN userdel -r ubuntu \
    && groupadd --gid $USER_GID $USERNAME \
    && useradd --uid $USER_UID --gid $USER_GID -m -s /bin/bash $USERNAME \
    && mkdir -p /code /home/$USERNAME/.dub \
    && chown -R $USERNAME:$USERNAME /code /home/$USERNAME

WORKDIR /code
USER $USERNAME
