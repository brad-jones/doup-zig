# The image of doup_proxy, the sidecar run beside every container a plugin runs, see ./README.md.
#
# There's no build stage: Zig cross-compiles static (musl) binaries for both architectures on any host, so the build
# context is `zig-out` once `zig build release:doup_proxy` (`task build:proxy`) has put them in
# `<triple>/doup_proxy`. See `task build:proxy:image`, or by hand:
#
#   docker build -f projects/doup_proxy/Dockerfile --target release zig-out
#
# `docker buildx build --platform linux/amd64,linux/arm64 ...` builds the multi-arch image.

ARG TARGETARCH

FROM scratch AS release-amd64
COPY --chmod=0755 x86_64-linux-musl/doup_proxy /doup_proxy

FROM scratch AS release-arm64
COPY --chmod=0755 aarch64-linux-musl/doup_proxy /doup_proxy

FROM release-${TARGETARCH} AS release
USER 65534:65534
EXPOSE 3128
ENTRYPOINT ["/doup_proxy"]
