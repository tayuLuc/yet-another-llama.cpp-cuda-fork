#!/usr/bin/env bash
# Build basalt inside the CUDA container and emit the author's release tree
# into binaries/${SUBDIR}/ so the llama-swap image fetcher unpacks it into
# /opt/llama/basalt unchanged (bin/basalt, serve/, tools/, requirements.txt).
#
# basalt is not a llama.cpp fork: its cmake options are BASALT_*, and its own
# release.yml (probed 27.11) configures with -DBASALT_MODELS=all on CUDA 13.0,
# builds the default target, then packs the tree with tools/package_release.py
# (one top-level dir: executables + serve/ + tools/ + data/ + requirements).
# This lane mirrors that recipe inside the lane's CUDA container; the packer
# stays theirs so the tar layout never drifts from the release archives the
# image already consumes (cross-repo lane, jesdga95/basalt).
# Env: REPO, REF, RELTAG (stable tag or empty), SUBDIR, MODE, ARCHS, CUDA_TAG.
set -e

# Same malformed-index workaround as the infernix lane (de mirrors, drop cuda apt
# list), applied to BOTH source formats: the 13.2 CUDA base ships the legacy
# /etc/apt/sources.list (only the 13.4 base moved to deb822 ubuntu.sources, which
# is all the infernix-lane sed knew about) - run 45801656634 died on
# security.ubuntu.com mid-sync ("File has unexpected size", exit 100) because the
# rewrite never touched its file.
for f in /etc/apt/sources.list.d/ubuntu.sources /etc/apt/sources.list; do
  sed -i 's|archive.ubuntu.com|de.archive.ubuntu.com|g; s|security.ubuntu.com|de.archive.ubuntu.com|g' "$f" 2>/dev/null || true
done
rm -f /etc/apt/sources.list.d/cuda*.list

# Mirror sync is transient (the Release file was minutes old against a moving
# Packages.gz): one retry, then fail loud.
apt-get update -qq || { echo "apt-get update failed, retrying in 30s (mirror sync?)"; sleep 30; apt-get update -qq; }
# Their Linux toolchain (actions/toolchain/action.yml:24-25): ninja + cuda-nvcc/
# cudart-dev/crt/cccl/nvrtc-dev/cublas-dev - all in the nvidia/cuda devel image
# we run in, so the apt list here is their runner additions plus python3 for
# the packer (release.yml uses setup-python 3.12; ubuntu24.04 python3 is 3.12).
apt-get install -y --no-install-recommends \
    cmake ninja-build build-essential git ccache python3
apt-get clean
rm -rf /var/lib/apt/lists/*

# cuobjdump is the device-code probe of the sanity gate below. It ships in the CUDA
# devel image this lane builds in: in nvidia/cuda:13.2.0-cudnn-devel-ubuntu24.04
# (digest sha256:9a8b00be0596b5a2a088249ef1d5ed8e5cdd45bc662a4e6937e57af0cc495d1f,
# pulled and probed on the 5090 node) `dpkg -S /usr/local/cuda-13.2/bin/cuobjdump`
# answers "cuda-cuobjdump-13-2", the same component the author's Linux toolchain
# installs (.github/actions/toolchain/action.yml:39-40, `cuda-cuobjdump-13-0` there).
# Line 25 above drops the cuda*.list apt repos, so a base image without cuobjdump
# cannot be repaired from inside this script: the loop below is a loud FATAL, never a
# silent pass.
missing=""
for t in git cmake ninja ccache strip objdump readelf od python3 cuobjdump; do
  command -v "$t" >/dev/null 2>&1 || missing="$missing $t"
done
if [ -n "$missing" ]; then echo "FATAL: missing tools:$missing" >&2; exit 1; fi

ccache -M 3G
ccache -z

cd /workspace
git clone "https://github.com/${REPO}.git" src
cd src
git checkout "$REF"

# The author's release Configure, .github/workflows/release.yml at
# 26f09fdefa6f6016d38b96929921d4400ea64b5a lines 73-86, verbatim:
#   # the archive ships pyproject.toml and uv.lock, not an environment: the user's `uv sync` makes it;
#   # nor the build machine's CUDA folder as a RUNPATH: the user's loader finds cuBLAS
#   - name: Configure
#     run: >
#       cmake -S . -B build -G Ninja
#       -DCMAKE_BUILD_TYPE=Release
#       -DBUILD_TESTING=OFF
#       -DBASALT_MODELS=all
#       -DBASALT_PYTHON_ENV=OFF
#       -DBASALT_CUDA_RUNPATH=OFF
#       -DCMAKE_CUDA_ARCHITECTURES=${{ matrix.cuda_arch }}
# Of those two flags this lane adds only -DBASALT_CUDA_RUNPATH=OFF.
#
# RUNPATH=OFF is what the author ships: cmake/cublas.cmake:12 states "The release
# archives are built with -DBASALT_CUDA_RUNPATH=OFF (a build machine's folder means
# nothing elsewhere)", and :19-23 shows the flag's whole effect - a single
# `LINKER:--enable-new-dtags,-rpath,${CUDAToolkit_LIBRARY_DIR}` on cublas_library.
# Measured today: our published basalt-000b22f0ea46 asset carries RUNPATH
# /usr/local/cuda/lib64 (readelf -d), the author's v0.7.3 asset carries RUNPATH
# /usr/local/cuda-13.0/targets/x86_64-linux/lib. Both resolve inside the CUDA runtime
# image as it is built now (its LD_LIBRARY_PATH=/usr/local/cuda/lib64 is searched
# before RUNPATH), so OFF is hygiene, not a fix: it drops the last dependency on the
# builder's CUDA layout (the devel image's CUDAToolkit_LIBRARY_DIR is
# /usr/local/cuda/targets/x86_64-linux/lib, measured in the same container).
# The price, in the author's words (cmake/cublas.cmake:10-13): with ON "a source build
# finds the cuBLAS of the toolkit it was built with, ld.so.conf or not"; with OFF "the
# loader's own search decides", so a bare-metal consumer must carry cuBLAS on its own
# search path. The llama-swap image is not bare metal (it ships libcublas in
# /usr/local/cuda/lib64), so the lane takes the author's choice.
#
# -DBASALT_PYTHON_ENV is deliberately NOT passed. The flag is not inert
# (cmake/python_env.cmake at 055e5ea9bcb8: option BASALT_PYTHON_ENV ... ON at :11,
# `set(_basalt_uv_version 0.12.19)` at :13, the configure-time download message at :46
# (:45 at 26f09fdefa6f), the rationale comment at :2 and :6): with the default ON the
# build finds uv - downloading it into the build folder at configure time when PATH has
# none - and runs `uv sync --locked --inexact`, creating .venv in the source tree.
# The flag is inert for the
# ARTIFACT, because the packer ships no environment (tools/package_release.py:7, "No
# CUDA libraries and no Python environment are packed") and the consumer image builds
# the venv itself (tayuLuc/llama-swap-cuda-images Dockerfile:55 uv base, :71-72
# `uv venv ... /opt/llama/basalt/.venv` + `uv pip install -r ...`). Measured: the
# published basalt-000b22f0ea46 tree has no .venv and no pyvenv.cfg. Switching the flag
# changes build-time network and .venv behaviour, not the artifact, so it stays a lane
# owner's decision and out of this gate fix.
#
# Configure output goes to a file so the CUDA toolkit major can be asserted from it
# (probe (d) below), and the file is printed - in full, because the lines the probe
# reads (`The CUDA compiler identification is NVIDIA ...`, `basalt: CUDA arch ...`) are
# among the last ones a configure prints.
#
# The failure branch MUST be the condition of an `if`. The script runs under `set -e`
# (line 14), so `cmake ... > log` followed by `rc=$?` never reaches the handler: set -e
# kills the shell on the failing cmake and the log - the only copy of why the configure
# died, since it is no longer on stdout - stays in the container and dies with it. Probed
# on the node: `set -e; false > /tmp/p.log 2>&1; rc=$?; echo handler` prints nothing and
# exits 1; the `if !` form prints the handler. An `if` condition is exactly the context
# set -e does not fire in, so the handler runs, prints the log, and exits 1 itself.
if ! cmake -B build -S . \
  -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_TESTING=OFF \
  -DBASALT_MODELS=all \
  -DBASALT_CUDA_RUNPATH=OFF \
  -DCMAKE_CUDA_ARCHITECTURES="${ARCHS:-120}" \
  -DCMAKE_C_COMPILER_LAUNCHER=ccache \
  -DCMAKE_CXX_COMPILER_LAUNCHER=ccache \
  -DCMAKE_CUDA_COMPILER_LAUNCHER=ccache > /tmp/basalt-configure.log 2>&1; then
  echo "FATAL: cmake configure failed; full configure log follows" >&2
  cat /tmp/basalt-configure.log >&2
  exit 1
fi
cat /tmp/basalt-configure.log

# (d) The toolkit the build really used must be the major the lane advertises. nvcc
# names its version as major.minor.patch in the line CMake prints for the compiler
# id; CUDA_TAG is the lane's image (e.g. 13.2.0-cudnn-devel-ubuntu24.04). Measured in
# the 13.2 devel container: `-- The CUDA compiler identification is NVIDIA 13.2.51`.
# Catching a major change here (a re-based image, a new CUDA_TAG row in forks.json)
# beats discovering it as an unresolvable libcudart.so.12 at the consumer.
CUDA_ID_VER=$(awk '/The CUDA compiler identification is NVIDIA/ {print $NF; exit}' /tmp/basalt-configure.log)
CUDA_ID_MAJOR="${CUDA_ID_VER%%.*}"
IMAGE_MAJOR=$(printf '%s' "${CUDA_TAG}" | cut -d. -f1)
[ -n "${CUDA_ID_MAJOR}" ] || { echo "FATAL: configure log names no CUDA compiler id; cannot prove the toolkit major (log: /tmp/basalt-configure.log)" >&2; exit 1; }
[ "${CUDA_ID_MAJOR}" = "${IMAGE_MAJOR}" ] || { echo "FATAL: nvcc is CUDA ${CUDA_ID_VER}, the lane image is CUDA ${CUDA_TAG} (major ${IMAGE_MAJOR}) - the asset would be labelled cuda-${IMAGE_MAJOR}" >&2; exit 1; }
echo "CUDA toolkit major ${CUDA_ID_MAJOR} matches CUDA_TAG=${CUDA_TAG} - OK"

# Their build step is plain `cmake --build build -j nproc` (no explicit target). The ref
# we build already depends on cuobjdump in its own build: cmake/check_kernel_stack.cmake
# at 26f09fdefa6f runs `COMMAND "${CUOBJDUMP}" -res-usage "${input}"` (line 11) and
# FATALs when it fails (line 16), so requiring the tool in this lane is the author's own
# dependency, not a lane invention.
cmake --build build -j"$(nproc)"

echo '=== CCache Statistics ==='
ccache -s

# The author's packer wants a release tag; nightly builds are addressed by sha
# (RELTAG is empty for mode=nightly, per the workflow matrix). The packer's tag check
# (tools/package_release.py:65-66 at 26f09fdefa6f, unchanged at main head
# 055e5ea9bcb8e088fd1e3a8a42450c5b0793490a:
# `if not re.fullmatch(r"v\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?", a.tag)`) accepts
# v<maj>.<min>.<patch>-<suffix>, and :69-70 requires the numeric part to equal the
# CMakeLists project VERSION, so nightly tags read the version from CMakeLists:
# v<X.Y.Z>-nightly.<sha>. Measured with the author's own regex run as code against the
# forms this lane emits: v0.7.3, v0.7.3-nightly.26f09fd and
# v0.7.3-nightly.26f09fdefa6f6016d38b96929921d4400ea64b5a all fullmatch; "0.7.3" (no v)
# does not. The nightly leg of run 49105822725 printed
# pkg/basalt-v0.7.3-nightly.26f09fdef-linux-x64.tar.gz, so the tag form is proven in the
# log; the lane died at the gate below, not here.
VER=$(sed -nE 's/project\(basalt VERSION ([0-9.]+).*/\1/p' CMakeLists.txt | head -1)
[ -n "$VER" ] || { echo "build-basalt-inside: no project(basalt VERSION x.y.z) in CMakeLists.txt"; exit 1; }
TAG="${RELTAG:-v${VER}-nightly.$(git rev-parse --short "$REF")}"
python3 tools/package_release.py --tag "$TAG" --platform linux-x64 --out pkg

cd /workspace
mkdir -p "binaries/${SUBDIR}"
# The archive holds one top-level dir (basalt-<tag>-linux-x64/); flatten it
# into the lane subdir so the tar the workflow creates carries the tree root
# the image fetcher expects (same "flatten one level" rule as its lane).
tar -xzf "src/pkg/basalt-${TAG}-linux-x64.tar.gz" -C "binaries/${SUBDIR}" --strip-components=1

[ -x "binaries/${SUBDIR}/bin/basalt" ] || { echo "FATAL: bin/basalt missing after unpack" >&2; ls -R "binaries/${SUBDIR}" | head >&2; exit 1; }

# Tree completeness, from the consumer's own manifest. The image repo selects this asset
# by the basalt row of its BACKENDS table -
# tayuLuc/llama-swap-cuda-images/scripts/fetch-binaries.sh:65:
#   basalt|basalt-v[0-9]+\.[0-9]+\.[0-9]+-linux-x64\.tar\.gz$@llama\.cpp-.*basalt-nightly.*-amd64\.tar\.gz$|bin/basalt bin/basalt-vision|jesdga95/basalt|1|requirements.txt|builder
# field 4 = the executables it ldd-gates (Dockerfile:209-220), field 6 = the files whose
# absence it fails the image build on ("unpacked without $f", fetch-binaries.sh:233-240),
# and Dockerfile:58 COPYs that field-6 file into the venv stage. The lane is the producer
# of that tree, so the same list is checked here, at the stage that creates it: a missing
# path must name itself in a build log, not surface as a Docker COPY error three repos
# away. Measured on the node: the published basalt-000b22f0ea46 tree (226 files) ships
# bin/basalt, bin/basalt-bench, bin/basalt-vision, requirements.txt, serve/, tools/,
# data/, docs/ and no pyproject.toml/uv.lock; the author's v0.7.3 tree (216 files) also
# ships bin/basalt-probe and requirements.txt. Upstream moved that pin list into
# pyproject.toml + uv.lock (tree at 26f09fdefa6f6016d38b96929921d4400ea64b5a has both, no
# requirements.txt - gh api contents listing; its packer's FILES list,
# tools/package_release.py:24, ships them), and the consumer is moving to that form. So
# the manifest gate takes EITHER generation - it does not synthesise requirements.txt:
# upstream abandoned that file, and a lane-generated dependency file would be a pins
# sheet the lane owns for a tree the author no longer ships.
for p in bin/basalt bin/basalt-vision serve; do
  [ -e "binaries/${SUBDIR}/${p}" ] || { echo "FATAL: release tree is missing ${p} - the consumer's basalt row requires it (fetch-binaries.sh:65, checked at :227-240)" >&2; ls -R "binaries/${SUBDIR}" | head -40 >&2; exit 1; }
done
# Branch order mirrors the consumer's predicate exactly - lock pair first, requirements
# second (tayuLuc/llama-swap-cuda-images scripts/fetch-binaries.sh:296-305 at eadda37fec28,
# "form: lock" then "form: requirements"). The accepted SET is the same union either way,
# which is what this gate protects; the order is what makes the line below say the same
# thing the image will do when a tree carries both forms (the lock wins there, so a
# requirements-first wording would promise a pin list the image never installs). Measured
# tree shapes: author v0.7.3 = requirements.txt only, every tree after upstream
# 6b1012efdb5a = lock pair only, so the tie is not reachable in a release today.
if [ -f "binaries/${SUBDIR}/pyproject.toml" ] && [ -f "binaries/${SUBDIR}/uv.lock" ]; then
  echo "release tree manifest: pyproject.toml + uv.lock (upstream's uv form; the image builds the venv from it, and takes it over a coexisting requirements.txt)"
elif [ -f "binaries/${SUBDIR}/requirements.txt" ]; then
  echo "release tree manifest: $(wc -l < "binaries/${SUBDIR}/requirements.txt") lines of requirements.txt (the pin list the image installs)"
else
  echo "FATAL: release tree carries neither requirements.txt nor (pyproject.toml + uv.lock): nothing to install the server's Python side from" >&2
  ls -l "binaries/${SUBDIR}" >&2; exit 1
fi
find "binaries/${SUBDIR}/bin/" -type f -executable -exec strip {} \; 2>/dev/null || true

{
  echo "engine: ${REPO}"
  echo "mode: ${MODE:-nightly}"
  echo "ref: ${REF}"
  echo "tag: ${TAG}"
  echo "CUDA version: ${CUDA_TAG}"
  echo "Build date: $(date -u +%Y-%m-%d)"
} > "binaries/${SUBDIR}/VERSION.txt"

# ---------------------------------------------------------------------------
# Gate (b) + (a): every ELF the tarball ships is x86-64, and every ELF that claims
# CUDA carries device code for the arch the lane asked for.
#
# The probe this replaces demanded `objdump -p ... NEEDED ... libcudart.so.13`. That
# test is dead, not strict: the soname is a statement about upstream's link model at the
# ref being built, and it says nothing about device code.
#   green ref 000b22f0ea46  CMakeLists.txt:89   set(_gpu_runtime_target CUDA::cudart)
#   red   ref 26f09fdefa6f  CMakeLists.txt:88   set(_gpu_runtime_target CUDA::cudart_static)
# Line-for-line, at the ref this lane builds today (055e5ea9bcb8, main HEAD, 28 commits
# ahead of the red ref): CMakeLists.txt is 171 lines there - the file was split into
# cmake/ modules since the 3117-line green-ref version - and :85-88 carry the same
# comment and the same `set(_gpu_runtime_target CUDA::cudart_static)`. Also re-measured
# identical at that ref: cmake/cublas.cmake (24 lines, :10-13 and :19-23),
# cmake/programs.cmake:66, cmake/core_libs.cmake:99 and :129,
# cmake/check_kernel_stack.cmake:11 and :16, tools/package_release.py:24 and :65,
# .github/workflows/release.yml:73-86.
# (both lines quoted verbatim from the files at those refs; the executable's link line
# moved with the rewrite, from CMakeLists.txt:1295
# `target_link_libraries(basalt PRIVATE models serve_shared engine_session ${_gpu_runtime_target})`
# to the identical line at cmake/programs.cmake:66). The
# red ref states its own intent, CMakeLists.txt:85-87: "The CUDA runtime is linked
# statically everywhere ... so a program never needs a cudart library at run time; only
# the driver's own library loads. cuBLAS is reached through `cublas_library`
# (cmake/cublas.cmake), never linked."
# Measured on the node (objdump -p | awk '/NEEDED/'): the author's own
# basalt-v0.7.3-linux-x64 asset and our published basalt-000b22f0ea46 asset both carry
# NEEDED libcudart.so.13 libcublas.so.13 libcublasLt.so.13; the static build of the red
# ref carries none of them (run 49105822725, job 151054179367 ldd head: libstdc++.so.6,
# libm.so.6, libgcc_s.so.1, libc.so.6, ld-linux only). The old gate therefore FAILED the
# new link model and PASSED anything that simply does not link CUDA - a CPU-only
# /bin/ls satisfies "no libcudart.so.13" perfectly. Do not restore it.
#
# What the asset must prove, and how:
#   e_machine == 0x3e on every ELF (the amd64 asset pattern must not ship a foreign arch);
#   .nv_fatbin present and non-empty on every ELF that links a libcu* library;
#   cuobjdump --list-elf lists cubins for every arch in ARCHS on every such ELF;
#   at least one ELF in the tree carries device code - that is the CPU-only case, which
#   no NEEDED-based probe can see.
# The loop walks the tree, not a fixed path list: at this ref the kernels are their own
# library (cmake/core_libs.cmake:99 add_library(kernels STATIC ...) and more, linked into
# the executables), so which ELF carries the fatbin is upstream's layout choice. Measured
# release trees: author v0.7.3 = bin/basalt (.nv_fatbin 0xb6ae560, cuobjdump 175 cubins
# sm_120/sm_120a) + bin/basalt-vision (0x81ce8, 2 cubins sm_120) + bin/basalt-bench and
# bin/basalt-probe (no .nv_fatbin, no CUDA NEEDED: host-only tools); ours = the same
# three shapes. Requiring device code on a host-only tool would fail the author's own
# release, so the requirement is attached to the CUDA claim, measured per file.
TARGET_SMS=$(printf '%s' "${ARCHS:-120}" | awk '{ n = split($0, a, /[; ,]+/); for (i = 1; i <= n; i++) if (a[i] ~ /^[0-9]+$/) printf "sm_%s ", a[i] }')
[ -n "${TARGET_SMS}" ] || { echo "FATAL: ARCHS='${ARCHS:-}' names no numeric CUDA architecture" >&2; exit 1; }

# has_arch <wanted> <found...>: a cubin named sm_120a covers sm_120 (same ISA plus
# accelerator instructions); a different number never covers it.
has_arch() {
  want="$1"; shift
  for t in "$@"; do
    case "$t" in
      "$want"|"$want"[a-z]) return 0 ;;
    esac
  done
  return 1
}

elf_list=$(find "binaries/${SUBDIR}" -type f -print | sort)
[ -n "${elf_list}" ] || { echo "FATAL: nothing under binaries/${SUBDIR} after unpack" >&2; exit 1; }
checked=0
carriers=0
found_arches=""
while IFS= read -r f; do
  magic=$(od -An -N4 -tx1 "$f" 2>/dev/null | awk '{print $1 $2 $3 $4}')
  [ "${magic}" = "7f454c46" ] || continue
  checked=$((checked + 1))

  # e_machine: ELF offset 18, little-endian u16, x86-64 = 0x3e. Read from the header
  # bytes, not from `readelf -h` text: readelf localises its field labels (measured on
  # the node, locale ru_RU: "Machine:" is printed as "Машина:"), and the consumer image
  # reads the same two bytes for the same reason (Dockerfile:202-212, which also accepts
  # the leading-zero-stripped od form).
  machine=$(od -An -j18 -N2 --endian=little -tx2 "$f" | tr -d ' \n')
  case "${machine}" in
    3e|003e) ;;
    *) echo "FATAL: ${f} is not x86-64: e_machine=${machine}, expected 3e/003e (EM_X86_64). This asset is published as amd64." >&2; exit 1 ;;
  esac

  fatbin=$(readelf -SW "$f" 2>/dev/null | awk '$2 == ".nv_fatbin" {print $6; exit}')
  cuda_needed=$(objdump -p "$f" 2>/dev/null | awk '/NEEDED/ && $2 ~ /^libcu/ {printf "%s ", $2}')

  if [ -z "${fatbin}" ] || [ "${fatbin}" = "0" ]; then
    if [ -n "${cuda_needed}" ]; then
      echo "FATAL: ${f} links CUDA (${cuda_needed}) but ships no .nv_fatbin section: no device code in it" >&2
      exit 1
    fi
    echo "gate: ${f} e_machine=${machine} x86-64 .nv_fatbin=absent, no CUDA NEEDED -> host-only tool"
    continue
  fi

  if ! cubins=$(cuobjdump --list-elf "$f" 2>&1); then
    echo "FATAL: cuobjdump --list-elf failed on ${f}: ${cubins}" >&2
    exit 1
  fi
  arches=$(printf '%s\n' "${cubins}" | awk -F. '/^ELF file/ { for (i = 1; i <= NF; i++) if ($i ~ /^sm_[0-9]+/) print $i }' | sort -u | tr '\n' ' ')
  [ -n "${arches}" ] || { echo "FATAL: ${f} has .nv_fatbin (size 0x${fatbin}) but cuobjdump lists no cubin in it: $(printf '%s\n' "${cubins}" | tail -1)" >&2; exit 1; }
  for want in ${TARGET_SMS}; do
    # shellcheck disable=SC2086
    if ! has_arch "${want}" ${arches}; then
      echo "FATAL: ${f} carries device code for [${arches}] but not for ${want} (ARCHS=${ARCHS:-}) - the lane's target arch is missing from the fatbin" >&2
      printf '%s\n' "${cubins}" | awk '/^ELF file/ {print "  cubin: " $0}' | tail -5 >&2
      exit 1
    fi
  done
  carriers=$((carriers + 1))
  found_arches="${found_arches}${arches}"
  echo "gate: ${f} e_machine=${machine} x86-64 .nv_fatbin=0x${fatbin} cubins=[${arches}] target=[${TARGET_SMS}] -> OK"
done <<< "${elf_list}"

[ "${checked}" -gt 0 ] || { echo "FATAL: binaries/${SUBDIR} ships no ELF file at all" >&2; exit 1; }
[ "${carriers}" -gt 0 ] || { echo "FATAL: no ELF in binaries/${SUBDIR} carries CUDA device code (.nv_fatbin empty everywhere) - a CPU-only build" >&2; exit 1; }
echo "gate: ${checked} ELF file(s) checked, all x86-64; ${carriers} device-code carrier(s); arch(es) found: $(printf '%s\n' ${found_arches} | sort -u | tr '\n' ' ')"

# ---------------------------------------------------------------------------
# The engine tree of this build, relative to /workspace (the cwd from here on).
BIN_DIR="binaries/${SUBDIR}"

# ---------------------------------------------------------------------------
# Gate (c): the engine must run here, in the builder. Static cudart is what makes this
# possible: the red ref links CUDA::cudart_static, so the binary needs no libcudart at
# run time and no driver (cuBLAS is dlopen'd on first call, cmake/cublas.cmake:4-7:
# "A program therefore starts on a machine without cuBLAS, `basalt doctor` can say so").
# Measured in the builder image (nvidia/cuda:13.2.0-cudnn-devel-ubuntu24.04, no GPU, no
# driver, as a plain `docker run` with no --gpus): `basalt --version` prints "v0.7.3" and
# exits 0. The same binary of the OLD shared-cudart model, run on a machine without the
# CUDA runtime, exits 127 with "error while loading shared libraries: libcudart.so.13:
# cannot open shared object file" - that is the shape of a CUDA-12 build reaching a
# CUDA-13 consumer, and it is exactly what an arch probe cannot see: an sm_120 fatbin
# built by a CUDA 12 toolkit is a valid sm_120 fatbin.
# The probe runs after the strip above, so it tests the bytes that ship.
if ! version_out=$("${BIN_DIR}/bin/basalt" --version 2>&1); then
  echo "FATAL: bin/basalt --version exited non-zero in the builder: ${version_out}" >&2
  exit 1
fi
echo "gate: bin/basalt --version -> ${version_out} (rc 0 in the builder, no GPU attached)"

# ---------------------------------------------------------------------------
# Gate (e): the glibc the asset asks for must exist in the image that runs it.
# The consumer's runtime base is nvidia/cuda:13.4.2-cudnn-runtime-ubuntu26.04
# (tayuLuc/llama-swap-cuda-images Dockerfile:2), measured in that image on the node:
# `getconf GNU_LIBC_VERSION` -> glibc 2.43, /etc/os-release -> VERSION_ID="26.04".
# This builder is Ubuntu 24.04 / glibc 2.39 (same command in the devel image), so the
# direction is safe: symbols required here are older than the runtime's. The assert
# fixes that direction in numbers: measured with
# `objdump -T | awk match(GLIBC_x.y) | sort -V | tail -1`, our published
# basalt-000b22f0ea46 bin/basalt and the author's v0.7.3 bin/basalt both need at most
# GLIBC_2.38, bin/basalt-vision too. A binary demanding more than the runtime has dies
# at exec with a versioned-symbol message, which no NEEDED or fatbin probe can see.
GLIBC_MAX_ALLOWED="2.43"
for b in "${BIN_DIR}"/bin/*; do
  [ -f "$b" ] || continue
  magic=$(od -An -N4 -tx1 "$b" 2>/dev/null | awk '{print $1 $2 $3 $4}')
  [ "${magic}" = "7f454c46" ] || continue
  glibc_want=$(objdump -T "$b" 2>/dev/null | awk 'match($0, /GLIBC_[0-9]+\.[0-9]+/) {print substr($0, RSTART+6, RLENGTH-6)}' | sort -u -V | tail -1)
  [ -n "${glibc_want}" ] || { echo "FATAL: objdump -T found no GLIBC_* symbol version in $b - probe on empty, refusing to guess" >&2; exit 1; }
  newest=$(printf '%s\n' "${glibc_want}" "${GLIBC_MAX_ALLOWED}" | sort -V | tail -1)
  [ "${newest}" = "${GLIBC_MAX_ALLOWED}" ] || { echo "FATAL: $b requires GLIBC_${glibc_want}, the consumer image base (nvidia/cuda:13.4.2-cudnn-runtime-ubuntu26.04) ships ${GLIBC_MAX_ALLOWED}" >&2; exit 1; }
  echo "gate: $(basename "$b") needs at most GLIBC_${glibc_want} <= consumer glibc ${GLIBC_MAX_ALLOWED} -> OK"
done

# Gate (f): shared libraries resolve, with the driver library exempt. Same form as the
# consumer's own ABI gate (tayuLuc/llama-swap-cuda-images Dockerfile:209-221), including
# the capture: ldd's exit code is part of the verdict, because glibc's ldd dies in its
# --verify probe on a binary it cannot load, prints nothing on stdout, and an awk over an
# empty pipe reads as green (the reason that gate has the `|| { ...; exit 1; }` form).
mkdir -p /tmp/cuda-stubs
if [ -f /usr/local/cuda/lib64/stubs/libcuda.so ]; then
  cp /usr/local/cuda/lib64/stubs/libcuda.so /tmp/cuda-stubs/libcuda.so.1
fi
while IFS= read -r f; do
  magic=$(od -An -N4 -tx1 "$f" 2>/dev/null | awk '{print $1 $2 $3 $4}')
  [ "${magic}" = "7f454c46" ] || continue
  if ! ldd_out=$(LD_LIBRARY_PATH=/tmp/cuda-stubs ldd "$f" 2>&1); then
    echo "FATAL: ldd failed on ${f}: ${ldd_out}" >&2
    exit 1
  fi
  # The first token is what ldd blames (the soname in "libfoo.so.1 => not found", the
  # binary path in "...: version `GLIBC_2.43' not found") - the same unit the consumer
  # gate takes (Dockerfile:214), with its trailing colon stripped.
  missing=$(printf '%s\n' "${ldd_out}" | awk '/not found/ { lib = $1; sub(/:$/, "", lib); if (lib != "libcuda.so.1") printf "%s ", lib }')
  [ -z "${missing}" ] || { echo "FATAL: unresolved shared libraries in ${f}: ${missing}" >&2; printf '%s\n' "${ldd_out}" | awk '/not found/ {print "  " $0}' >&2; exit 1; }
done <<< "${elf_list}"
echo "gate: every shipped ELF's shared libraries resolve (libcuda.so.1 exempt, driver-provided) - OK"

ls -lh "binaries/${SUBDIR}/" "binaries/${SUBDIR}/bin/"
