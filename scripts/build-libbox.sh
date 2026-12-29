#!/bin/bash
# Build libbox.aar (sing-box v1.14.12, arm64, trimmed tags) for 02cloud-app.
# Prereqs: sing-box-src/ at tag v1.14.12 (68c269c0), gomobile/gobind
# github.com/sagernet/gomobile v0.1.13 in core/.gopath/bin, JDK17, NDK 28.2.
# Trimmed vs upstream build_libbox sharedTags: dropped with_wireguard,
# with_tailscale(+ts_omit_*), with_naive_outbound, with_usbip,
# with_openvpn, with_openconnect (unused by 02 nodes; smaller/faster).
set -euo pipefail
source ~/workspace/02cloud-client/env.sh >/dev/null 2>&1
export GOPATH=$HOME/workspace/02cloud-app/core/.gopath
export GOCACHE=$HOME/workspace/02cloud-app/core/.gocache
export GOMODCACHE=$GOPATH/pkg/mod
export GOMEMLIMIT=2500MiB
# /tmp is a 512MiB tmpfs here; gomobile+go-build overflow it.
export TMPDIR=$HOME/workspace/02cloud-app/core/.tmp
export GOTMPDIR=$TMPDIR
mkdir -p $TMPDIR
export ANDROID_NDK_HOME=$ANDROID_HOME/ndk/28.2.13676358
export PATH=$GOPATH/bin:$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin:$PATH
cd $HOME/workspace/02cloud-app/core/sing-box-src
time gomobile bind -v \
  -o $HOME/workspace/02cloud-app/android/app/libs/libbox.aar \
  -target android/arm64 \
  -androidapi 24 \
  -javapkg=io.nekohasekai \
  -libname=box \
  -trimpath -buildvcs=false \
  -ldflags "-X github.com/sagernet/sing-box/constant.Version=1.14.12 -X runtime.godebugDefault=multipathtcp=0,tlssha1=1 -checklinkname=0 -s -w -buildid=" \
  -tags "with_gvisor,with_quic,with_utls,with_clash_api,http2legacy,badlinkname,tfogo_checklinkname0" \
  ./experimental/libbox
ls -lh $HOME/workspace/02cloud-app/android/app/libs/
sha256sum $HOME/workspace/02cloud-app/android/app/libs/libbox.aar
