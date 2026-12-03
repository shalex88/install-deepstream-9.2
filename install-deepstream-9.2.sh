#!/usr/bin/env bash
# DeepStream 9.2.0 for Jetson and x86-64 Ubuntu on WSL2.
set -euo pipefail
export LC_ALL=C

sdk_version=9.2.0-1
sdk_asset=deepstream-9.2_9.2.0-1_amd64.deb
sdk_sha=44abcba1c56962ddfa493c3d116d15b192b27dc36ee990226b2ef10e061db4f4
sdk_release=https://github.com/NVIDIA/DeepStream/releases/download/v9.2.0
cuda_repo=https://developer.download.nvidia.com/compute/cuda/repos
wsl_lib=/usr/lib/wsl/lib
prefix=/opt/deepstream-9.2-wsl
launcher=/usr/local/bin/deepstream-app
runtime_launchers=(/usr/local/bin/gst-inspect-1.0 /usr/local/bin/gst-launch-1.0)
script_path=$(realpath -- "$0")
work_dir=
stage_dir=
verify_dir=
apt_install=(apt-get install -y --no-install-recommends --no-remove)

die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'USAGE'
Usage:
  ./install-deepstream-9.2.sh --install
  ./install-deepstream-9.2.sh --remove
  ./install-deepstream-9.2.sh --verify

Jetson arm64 uses NVIDIA's native Debian package on L4T R39.2
(JetPack 7.2.1). It uses the existing Jetson package repositories.
On x86-64 WSL2, Ubuntu 24.04 uses NVIDIA's native Debian package with
CUDA 13.2. Ubuntu 26.04 uses an experimental private SDK and runtime
under /opt with CUDA 13.3. WSL2 requires a working NVIDIA Windows driver.
Install and remove request sudo when needed.
Remove uninstalls the SDK and its private runtime, retaining shared packages.
USAGE
}

cleanup() {
    local directory
    for directory in "$work_dir" "$stage_dir" "$verify_dir"; do
        [[ -z "$directory" ]] || rm -rf -- "$directory"
    done
}
trap cleanup EXIT

check_platform() {
    local architecture l4t
    architecture=$(dpkg --print-architecture)
    . /etc/os-release
    sdk=/opt/nvidia/deepstream/deepstream-9.2
    if [[ "$architecture" == arm64 ]]; then
        l4t=$(dpkg-query -W -f='${db:Status-Status} ${Version}' nvidia-l4t-core 2>/dev/null || true)
        [[ "$l4t" == 'installed 39.2.'* ]] || die 'Jetson requires L4T R39.2 (JetPack 7.2.1).'
        platform=jetson
        return
    fi
    [[ "${ID:-}" == ubuntu && "$VERSION_ID" =~ ^(24|26)\.04$ &&
        "$architecture" == amd64 ]] ||
        die 'Use Jetson arm64 or x86-64 Ubuntu 24.04 or 26.04 on WSL2.'
    grep -qi microsoft /proc/sys/kernel/osrelease || die 'Run this inside WSL.'
    platform=wsl
    if [[ "$VERSION_ID" == 26.04 ]]; then
        sdk="$prefix$sdk"
    fi
}

check_gpu() {
    [[ -c /dev/dxg ]] || die 'WSL2 GPU passthrough is unavailable.'
    "$wsl_lib/nvidia-smi" -L || die 'Check the Windows NVIDIA driver.'
    local library
    for library in libcuda.so.1 libnvcuvid.so.1 libnvidia-encode.so.1; do
        [[ -r "$wsl_lib/$library" ]] || die "WSL did not expose $library."
    done
}

apt_update() {
    apt-get -o APT::Update::Error-Mode=any update
}

install_packages() {
    local plan
    if ! plan=$("${apt_install[@]}" --simulate "$@" 2>&1); then
        printf '%s\n' "$plan" >&2
        die 'APT could not resolve the dependencies.'
    fi
    if grep -Eq '^Inst (cuda-drivers|cuda-compat|nvidia-(driver|open|dkms|kernel)|libnvidia-compute|linux-modules-nvidia)([-:[:space:]]|$)' <<< "$plan"; then
        printf '%s\n' "$plan" >&2
        die 'APT selected a Linux GPU driver or CUDA compatibility package.'
    fi
    "${apt_install[@]}" "$@"
}

fetch_package() {
    local url=$1 checksum=$2 filename dest
    filename=${url##*/}
    dest="$work_dir/$filename"
    # A root caller can supply a directory of previously downloaded packages.
    if [[ -n "${DEEPSTREAM_DEB_CACHE:-}" && -f "$DEEPSTREAM_DEB_CACHE/$filename" ]]; then
        # Copy into our directory before verifying and using the package.
        cp -- "$DEEPSTREAM_DEB_CACHE/$filename" "$dest"
    else
        printf 'Downloading %s\n' "$filename" >&2
        curl -fsSL --retry 3 "$url" -o "$dest"
    fi
    printf '%s  %s\n' "$checksum" "$dest" | sha256sum --check --status ||
        die "SHA-256 verification failed for $filename."
    printf '%s\n' "$dest"
}

configure_cuda_repo() {
    local keyring=/usr/share/keyrings/cuda-archive-keyring.gpg keyring_package
    if [[ ! -r "$keyring" ]]; then
        keyring_package=$(fetch_package "$cuda_repo/wsl-ubuntu/x86_64/cuda-keyring_1.1-1_all.deb" \
            eea6cc5f0eaeb99082d054b8c05ae206a378e31e88048df0310d59f651dceed2)
        install_packages "$keyring_package"
    fi
    if [[ "$VERSION_ID" == 24.04 ]]; then
        printf 'deb [arch=amd64 signed-by=%s] %s/ubuntu2404/x86_64/ /\n' "$keyring" "$cuda_repo" \
            > /etc/apt/sources.list.d/deepstream-cuda-ubuntu2404.list
    fi
    apt_update
}

package_status() {
    dpkg-query -W -f='${Status} ${Version}' "$1" 2>/dev/null || true
}

install_jetson() {
    local package dependency
    local -a missing=() dependencies=(
        libnvinfer10 libnvinfer-plugin10 libnvonnxparsers10 libcudnn9-cuda-13
        libnvjpeg-13-2 libcublas-13-2
        gstreamer1.0-tools gstreamer1.0-plugins-good gstreamer1.0-plugins-bad
        gstreamer1.0-plugins-ugly gstreamer1.0-libav libgstrtspserver-1.0-0
        libjansson4 libyaml-cpp0.8 libmosquitto1
    )
    for dependency in "${dependencies[@]}"; do
        [[ "$(package_status "$dependency")" == 'install ok installed '* ]] || missing+=("$dependency")
    done
    if [[ "$(package_status deepstream-9.2)" != "install ok installed $sdk_version" ]]; then
        apt_update
        install_packages ca-certificates curl
        work_dir=$(mktemp -d)
        chmod 0755 "$work_dir"
        package=$(fetch_package "$sdk_release/deepstream-9.2_${sdk_version}_arm64.deb" \
            3684921508c83774f2153d4b8ebcd9cc0258d3162bd98b2e24bb5120849732b3)
        install_packages "$package" "${missing[@]}"
    elif (( ${#missing[@]} )); then
        apt_update
        install_packages "${missing[@]}"
    fi
}

install_ubuntu24() {
    local trt=10.16.0.72-1+cuda13.2 cudnn=9.20.0.48-1 package
    configure_cuda_repo
    if [[ "$(package_status deepstream-9.2)" == "install ok installed $sdk_version" ]]; then
        package="deepstream-9.2=$sdk_version"
    else
        package=$(fetch_package "$sdk_release/$sdk_asset" "$sdk_sha")
    fi
    install_packages \
        'cuda-toolkit-13-2=13.2.2-1' \
        "libnvinfer-dev=$trt" "libnvinfer10=$trt" \
        "libnvinfer-headers-dev=$trt" "libnvinfer-safe-headers-dev=$trt" \
        "libnvinfer-plugin-dev=$trt" "libnvinfer-plugin10=$trt" \
        "libnvinfer-headers-plugin-dev=$trt" "libnvonnxparsers-dev=$trt" "libnvonnxparsers10=$trt" \
        "libcudnn9-cuda-13=$cudnn" "libcudnn9-dev-cuda-13=$cudnn" "libcudnn9-headers-cuda-13=$cudnn" \
        gstreamer1.0-tools gstreamer1.0-plugins-good gstreamer1.0-plugins-bad \
        gstreamer1.0-plugins-ugly gstreamer1.0-libav libgstrtspserver-1.0-0 \
        libjansson4 libcurl4-openssl-dev libjsoncpp-dev protobuf-compiler \
        libmosquitto1 librdkafka-dev libucx0 gcc make git "$package"
    ldconfig
}

managed_prefix() {
    [[ -d "$prefix" && ! -L "$prefix" && -f "$prefix/.deepstream-9.2-wsl" ]]
}

check_launcher() {
    if [[ -e "$launcher" || -L "$launcher" ]]; then
        [[ -L "$launcher" && "$(readlink -- "$launcher")" == "$prefix/deepstream-app" ]] ||
            die "$launcher already belongs to another installation."
    fi
}

extract_runtime() {
    local repo="$cuda_repo/ubuntu2404/x86_64" item filename hash package
    local -a packages=(
        'libnvinfer10_10.16.0.72-1+cuda13.2_amd64.deb 7c90f88ec72b7684075e0d16d389fd4582b68e24168035cc6433799326f73ba6'
        'libnvinfer-plugin10_10.16.0.72-1+cuda13.2_amd64.deb 2fe3dd8e7a1075a495a574677e168ce8cffeebe131f4bfb756e536a1fbe5dc85'
        'libnvonnxparsers10_10.16.0.72-1+cuda13.2_amd64.deb 208d61b7cbdb9ffb7381c43c1e186ec1c2e7364ea7120dc7f2add13a3c8c7c0b'
        'libcudnn9-cuda-13_9.20.0.48-1_amd64.deb ca1d6b44e5d0d465316953e9693cde1adbda89cdaab239ea1365c7d1426aa612'
        'libcudnn9-dev-cuda-13_9.20.0.48-1_amd64.deb 14a836c81b0bbef42a702dc8deb9e721c5c67ea536f407d658418a5aa372db0f'
    )
    for item in "${packages[@]}"; do
        read -r filename hash <<< "$item"
        package=$(fetch_package "$repo/$filename" "$hash")
        dpkg-deb -x "$package" "$stage_dir/runtime"
        rm -f -- "$package"
    done
    package=$(fetch_package \
        'https://archive.ubuntu.com/ubuntu/pool/main/libj/libjsoncpp/libjsoncpp25_1.9.5-6build1_amd64.deb' \
        8efea5b75952f3ad1c40e6b5b31de687c297ea29f87f8b63efebb55e13467211)
    dpkg-deb -x "$package" "$stage_dir/runtime"
}

install_ubuntu26() {
    local package
    check_launcher
    if [[ -e "$prefix" || -L "$prefix" ]]; then
        managed_prefix || die "Refusing to overwrite $prefix."
    fi
    if [[ "$(package_status cuda-toolkit-13-3)" != 'install ok installed 13.3.1-1' ]]; then
        configure_cuda_repo
    fi
    install_packages 'cuda-toolkit-13-3=13.3.1-1' \
        gstreamer1.0-tools gstreamer1.0-plugins-good gstreamer1.0-plugins-bad \
        gstreamer1.0-plugins-ugly gstreamer1.0-libav libucx0 \
        libgstrtspserver-1.0-0 libyaml-cpp0.8 libjson-glib-1.0-0 libjansson4 libmosquitto1 libgles2
    if ! managed_prefix; then
        stage_dir=$(mktemp -d /opt/.deepstream-9.2-wsl.XXXXXXXX)
        package=$(fetch_package "$sdk_release/$sdk_asset" "$sdk_sha")
        dpkg-deb -x "$package" "$stage_dir"
        rm -f -- "$package"
        extract_runtime
        install -m 0755 -- "$script_path" "$stage_dir/deepstream-app"
        touch "$stage_dir/.deepstream-9.2-wsl"
        chmod 0755 "$stage_dir"
        mv -T -- "$stage_dir" "$prefix"
        stage_dir=
    fi
    # Refresh the launcher on upgrades as well as first installation.
    install -m 0755 -- "$script_path" "$prefix/deepstream-app"
    [[ -L "$launcher" ]] || ln -s -- "$prefix/deepstream-app" "$launcher"
}

remove_native_package() {
    local plan removed status
    status=$(package_status deepstream-9.2)
    if [[ -z "$status" || "$status" == *'config-files '* ]]; then
        return
    fi
    plan=$(apt-get --simulate remove deepstream-9.2)
    removed=$(awk '/^Remv / {print $2}' <<< "$plan")
    [[ "$removed" == deepstream-9.2 ]] || die "Unexpected APT removal plan: $removed"
    apt-get remove -y deepstream-9.2
}

remove_ubuntu26() {
    if [[ -e "$prefix" || -L "$prefix" ]]; then
        managed_prefix || die "Refusing to delete unmanaged directory $prefix."
        rm -rf --one-file-system -- "$prefix"
    fi
    if [[ -L "$launcher" && "$(readlink -- "$launcher")" == "$prefix/deepstream-app" ]]; then
        rm -- "$launcher"
    fi
}

configure_runtime() {
    [[ -x "$sdk/bin/deepstream-app" ]] || die 'DeepStream 9.2 is missing. Run --install.'
    local paths="$wsl_lib:$sdk/lib:$sdk/lib/gst-plugins:/usr/local/cuda-13.2/lib64"
    if [[ "$VERSION_ID" == 26.04 ]]; then
        paths="$wsl_lib:$sdk/lib:$sdk/lib/gst-plugins:$prefix/runtime/usr/lib/x86_64-linux-gnu:/usr/local/cuda-13.3/targets/x86_64-linux/lib"
    fi
    if [[ -d /opt/tritonclient/lib ]]; then
        paths="$paths:/opt/tritonclient/lib"
    fi
    export LD_LIBRARY_PATH="$paths${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    export GST_PLUGIN_PATH_1_0="$sdk/lib/gst-plugins${GST_PLUGIN_PATH_1_0:+:$GST_PLUGIN_PATH_1_0}"
    export LIBV4L2_PLUGIN_DIR="$sdk/lib/libv4l/plugins"
    local cache="${XDG_CACHE_HOME:-$HOME/.cache}/deepstream-9.2-wsl"
    mkdir -p -- "$cache"
    export GST_REGISTRY="$cache/registry.bin"
}

check_runtime_launchers() {
    local tool
    for tool in "${runtime_launchers[@]}"; do
        if [[ -e "$tool" || -L "$tool" ]]; then
            [[ -L "$tool" && "$(readlink -- "$tool")" == "$sdk/bin/deepstream-env" ]] ||
                die "$tool already belongs to another installation."
        fi
    done
}

install_runtime_launchers() {
    local tool
    check_runtime_launchers
    [[ -x "$sdk/bin/deepstream-app" ]] || die 'DeepStream 9.2 is missing. Run --install.'
    if [[ -L /usr/local/bin/deepstream-env &&
        "$(readlink -- /usr/local/bin/deepstream-env)" == "$sdk/bin/deepstream-env" ]]; then
        rm -- /usr/local/bin/deepstream-env
    fi
    install -m 0755 -- "$script_path" "$sdk/bin/deepstream-env"
    for tool in "${runtime_launchers[@]}"; do
        [[ -L "$tool" ]] || ln -s -- "$sdk/bin/deepstream-env" "$tool"
    done
}

verify() {
    local version video model element tracker_links
    if [[ "$platform" == wsl ]]; then
        configure_runtime
    else
        [[ -x "$sdk/bin/deepstream-app" ]] || die 'DeepStream 9.2 is missing. Run --install.'
        # The tracker opens its low-level library at runtime, not during gst-inspect.
        tracker_links=$(ldd "$sdk/lib/libnvds_nvmultiobjecttracker.so") || die 'Could not inspect the NvDCF tracker library.'
        if [[ "$tracker_links" == *'not found'* ]]; then
            printf '%s\n' "$tracker_links" >&2
            die 'NvDCF tracker runtime dependencies could not load.'
        fi
    fi
    verify_dir=$(mktemp -d)
    export GST_REGISTRY="$verify_dir/registry.bin"
    for element in nvinfer nvstreammux nvtracker nvvideoconvert nvdsosd nvv4l2decoder nvv4l2h264enc; do
        gst-inspect-1.0 "$element" >/dev/null || die "Required GStreamer element $element could not load."
    done
    for element in nvinferserver nvdsucxserversink; do
        if ! gst-inspect-1.0 "$element" >/dev/null 2>&1; then
            printf 'Optional plugin %s is unavailable; check its Triton/UCX runtime dependencies.\n' "$element" >&2
        fi
    done
    version=$("$sdk/bin/deepstream-app" --version-all)
    printf '%s\n' "$version"
    grep -Fxq 'DeepStreamSDK 9.2.0' <<< "$version" || die 'Expected DeepStream SDK 9.2.0.'
    video="$sdk/samples/streams/sample_720p.mp4"
    timeout 120s gst-launch-1.0 -q filesrc "location=$video" \
        ! qtdemux ! h264parse ! nvv4l2decoder ! nvv4l2h264enc ! h264parse ! qtmux \
        ! filesink "location=$verify_dir/output.mp4"
    [[ -s "$verify_dir/output.mp4" ]] || die 'GPU codec test produced no video.'
    printf 'GPU H.264 decode and encode passed.\n'

    model="$verify_dir/detector.onnx"
    cp -- "$sdk/samples/models/Primary_Detector/resnet18_trafficcamnet_pruned.onnx" "$model"
    sed -e "s|=../../models/|=$sdk/samples/models/|g" \
        -e "s|^onnx-file=.*|onnx-file=$model|" \
        -e '/^model-engine-file=/d' -e 's/^batch-size=.*/batch-size=1/' \
        "$sdk/samples/configs/deepstream-app/config_infer_primary.txt" > "$verify_dir/detector.txt"
    USE_NEW_NVSTREAMMUX=yes timeout 180s gst-launch-1.0 -q nvstreammux name=mux batch-size=1 \
        ! nvinfer "config-file-path=$verify_dir/detector.txt" ! fakesink sync=false \
        filesrc "location=$video" ! qtdemux ! h264parse ! nvv4l2decoder ! queue ! mux.sink_0
    [[ -s "$model"_b1_gpu0_fp16.engine ]] || die 'TensorRT did not save the detector engine.'
    printf 'TensorRT detector test passed.\n'
}

case "${0##*/}" in
gst-inspect-1.0|gst-launch-1.0)
    check_platform
    configure_runtime
    # An absolute path avoids recursing through our launchers on PATH.
    exec "/usr/bin/${0##*/}" "$@"
    ;;
esac

if [[ "${0##*/}" == deepstream-app ]]; then
    check_platform
    configure_runtime
    exec "$sdk/bin/deepstream-app" "$@"
fi

(( $# == 1 )) || { usage >&2; exit 2; }
case "$1" in
    --help|-h) usage; exit 0 ;;
    --install|--remove|--verify) ;;
    *) usage >&2; exit 2 ;;
esac

check_platform
if [[ "$1" == --verify ]]; then
    if [[ "$platform" == wsl ]]; then check_gpu; fi
    verify
    exit
fi
if (( EUID != 0 )); then
    exec sudo -- bash "$script_path" "$@"
fi
lock=/run/lock/deepstream-9.2-native-wsl.lock
if [[ "$platform" == jetson ]]; then lock=/run/lock/deepstream-9.2-native-jetson.lock; fi
exec 9>"$lock"
flock 9

if [[ "$platform" == jetson ]]; then
    if [[ "$1" == --remove ]]; then
        remove_native_package
        printf 'DeepStream 9.2 removal complete on Jetson.\n'
    else
        install_jetson
        printf 'DeepStream 9.2 installed on Jetson. Run --verify for GPU checks.\n'
    fi
    exit
fi

if [[ "$1" == --remove ]]; then
    if [[ "$VERSION_ID" == 24.04 ]]; then remove_native_package; else remove_ubuntu26; fi
    for tool in "${runtime_launchers[@]}" /usr/local/bin/deepstream-env; do
        if [[ -L "$tool" && "$(readlink -- "$tool")" == "$sdk/bin/deepstream-env" ]]; then
            rm -- "$tool"
        fi
    done
    printf 'DeepStream 9.2 removal complete on Ubuntu %s.\n' "$VERSION_ID"
    exit
fi

check_gpu
check_runtime_launchers
work_dir=$(mktemp -d)
chmod 0755 "$work_dir"
apt_update
install_packages ca-certificates curl
if [[ "$VERSION_ID" == 24.04 ]]; then install_ubuntu24; else install_ubuntu26; fi
install_runtime_launchers
printf 'DeepStream 9.2 installed on Ubuntu %s. Run --verify for GPU checks.\n' "$VERSION_ID"
