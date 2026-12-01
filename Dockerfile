
# NOZHAT Docker build environment
# Use the same Alpine release as the target system.

FROM alpine:3.24

RUN apk update && apk add --no-cache \
      alpine-sdk \
      apk-tools \
      syslinux \
      grub \
      grub-efi \
      mtools \
      dosfstools \
      xorriso \
      squashfs-tools \
      mkinitfs \
      busybox-extras \
      cpio \
      findutils \
      ca-certificates \
      brotli \
      zstd \
      bash \
      git \
      curl \
      docker-cli

WORKDIR /work

CMD ["sh", "build/build.sh"]
