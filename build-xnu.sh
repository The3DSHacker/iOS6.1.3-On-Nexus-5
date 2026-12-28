#!/bin/bash
# Builds the HD2 (QSD8250_LEO) XNU kernel on Ubuntu 24.04. Run from the repository root.
set -eo pipefail
W=$PWD/work; T=$W/tools; TC=$W/tc; rm -rf "$W"; mkdir -p "$T" "$W/sdk"; cd "$W"

get() { git init -q "$3"; git -C "$3" fetch -q --depth 1 "$1" "$2"; git -C "$3" checkout -q FETCH_HEAD; }
get https://github.com/Garysss123/xnu-hd2 8137aa25cd2188a270711e74b2a63346f381f67d h
get https://github.com/FuQuan233/A1260-iOS 6bc5c77878da0c36fc3a72dead2fde481294c058 a
get https://github.com/tpoechtrager/cctools-port 5ec5edcfb70adaa1473b83543c13622c8df8b829 cc
get https://github.com/apple-oss-distributions/bootstrap_cmds c71d2d72f48995baaea76148f61002e5299841de bc
git clone -q --depth 1 https://github.com/swiftlang/swift-corelibs-libdispatch ld

echo "== libdispatch"
cmake -S ld -B ld/b -G Ninja -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ -DCMAKE_INSTALL_PREFIX=/usr/local -DBUILD_TESTING=OFF >ld.log
sudo ninja -C ld/b install >>ld.log; sudo ldconfig

echo "== linker tools"
( cd cc/cctools; ./configure --target=arm-apple-darwin11 --prefix="$TC" CC=clang CXX=clang++ >"$W/cc.log" 2>&1
  make -j"$(nproc)" >>"$W/cc.log" 2>&1; make install >>"$W/cc.log" 2>&1 ) || { tail -40 cc.log; exit 1; }

I="-idirafter $W/cc/cctools/include -idirafter $W/cc/cctools/include/foreign"
echo "== mig"
( cd bc/migcom.tproj; bison -y -d parser.y; flex lexxer.l; rm handler.c
  clang -w -D_GNU_SOURCE -include sys/types.h -I. $I -DMIG_VERSION='""' *.c -o "$T/migcom"; install -m 755 mig.sh "$T/mig" )

echo "== kernel patches"
cp -a h/xnu xnu; cp -a h/nokextd h/network-port "$W/"
( cd xnu; git init -q .; git apply -p2 ../a/kernel/hd2-linux-build.patch
  D=iokit/Drivers/KernelBuiltIn/ARM/AppleARMPlatform
  # headers that are published in one folder but included from another
  find . -name 'IOS7*.h' ! -path "./$D/*" -exec cp --update=none {} $D/ \;
  cp --update=none $D/IOS7Leo*.h pexpert/arm/
  # sources that are published but missing from the build lists
  for f in IOS7LeoDisplay.cpp IOS7LeoHIDTouch.cpp IOS7LeoSDLogger.cpp leo_cow.c leo_log_format.c leo_log_locator.c leo_touch_transport.c; do
    echo "$D/$f standard" >> iokit/conf/files.arm; done
  echo "pexpert/arm/leo_missing_stubs.c standard" >> pexpert/conf/files.arm )
cat > xnu/pexpert/arm/leo_missing_stubs.c <<'STUBS'
/* Diagnostic functions that are not in the published HD2 source. Empty stand-ins. */
#include <stdint.h>
#include <string.h>
#include "IOS7LeoPresentCost.h"
#include "IOS7LeoSurfaceAdmission.h"
#include "IOS7LeoSwitchObservation.h"
#include "IOS7LeoScanoutRow.h"
void ios7leo_log_progress(uint32_t a, uint32_t b) { (void)a; (void)b; }
void ios7leo_mdp_ack_observe_v2(uint32_t *a, uint32_t *b, uint32_t *c, uint32_t *d, uint32_t *e, uint32_t *f)
{ *a = *b = *c = *d = *e = *f = 0; }
void ios7leo_present_cost_observe(LeoPresentCostObservation *out) { memset(out, 0, sizeof(*out)); }
void ios7leo_surface_admission_observe(LeoSurfaceAdmissionObservation *out) { memset(out, 0, sizeof(*out)); }
void ios7leo_switch_observe(LeoSwitchObservation *out) { memset(out, 0, sizeof(*out)); }
/* 320 pixels of BGRA or RGBA to 480 pixels of RGB565 */
void leo_scanout_copy_row(volatile uint16_t *out, const uint8_t *p, uint32_t format)
{
    for (int x = 0; x < 480; x++) {
        const uint8_t *s = p + (x * 2 / 3) * 4;
        uint8_t r = s[2], g = s[1], b = s[0];
        if (format == 0x52474241U) { r = s[0]; b = s[2]; }
        out[x] = (uint16_t)(((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3));
    }
}
STUBS

echo "== helper tools"
P=$TC/bin/arm-apple-darwin11
ln -s $P-strip $T/strip; ln -s $P-nmedit $T/nmedit; ln -s $P-seg_hack $T/setsegname
ln -s "$(which unifdef)" "$(which tcsh)" $T/
clang -w -D_GNU_SOURCE -include sys/types.h $I xnu/SETUP/kextsymboltool/kextsymboltool.c cc/cctools/libmacho/arch.c cc/cctools/libstuff/.libs/libstuff.a -lstdc++ -luuid -o $T/kextsymboltool
printf '#!/bin/sh\nexec clang --target=armv7-apple-ios6.0 "$@"\n' > $T/arm-clang; chmod +x $T/arm-clang

echo "== kernel"
export PATH=$T:$PATH
FLAGS="-Wno-error -Wno-ignored-optimization-argument -Wno-deprecated-non-prototype -Wno-int-conversion -Wno-implicit-function-declaration -Wno-incompatible-function-pointer-types -Wno-implicit-int"
B=$W/out; mkdir -p $B/obj $B/sym $B/dst
make -C "$W/xnu" "TARGET_CONFIGS=DEVELOPMENT ARM QSD8250_LEO" ARCH_CONFIGS=ARM MACHINE_CONFIG=QSD8250_LEO KERNEL_CONFIGS=DEVELOPMENT \
  OBJROOT=$B/obj SYMROOT=$B/sym DSTROOT=$B/dst SDKROOT=$W/sdk SDKROOT_RESOLVED=$W/sdk SDKVERSION=6.1 \
  "CC=clang --target=armv7-apple-ios6.0" "CXX=clang++ --target=armv7-apple-ios6.0" "HOST_CC=clang -std=gnu89" HOST_FLEX=/usr/bin/flex HOST_BISON=/usr/bin/bison \
  XCRUN=/bin/false MIG=$T/mig MIGCOM=$T/migcom MIGCC=$T/arm-clang UNIFDEF=$T/unifdef TAR=/bin/tar \
  KEXT_CREATE_SYMBOL_SET=$T/kextsymboltool SEG_HACK=$T/setsegname STRIP=$T/strip NM="$(which llvm-nm)" LIPO=$P-lipo LIBTOOL=$P-libtool NMEDIT=$T/nmedit \
  DEPLOYMENT_TARGET_FLAGS=-miphoneos-version-min=6.0 "RC_LDFLAGS=-fuse-ld=$P-ld -Wl,-Z" LD_KERNEL_LIBS= \
  "OTHER_CFLAGS=$FLAGS" "OTHER_CXXFLAGS=$FLAGS -std=gnu++98 -Wno-register -mllvm -disable-atexit-based-global-dtor-lowering -Wno-c++11-narrowing" \
  NO_DTRACE_SYMS=YES BUILD_LTO=0 MAKEJOBS=-j"$(nproc)" all >"$W/kernel.log" 2>&1 || true
K=$B/obj/DEVELOPMENT_ARM_QSD8250_LEO/mach_kernel
if [ ! -s "$K" ] || grep -qE '^make(\[[0-9]+\])?: \*\*\*' "$W/kernel.log"; then
  grep -E -m30 'error:|Undefined|not found|\*\*\*' "$W/kernel.log"; exit 1
fi
cp "$K" "$W/../mach_kernel"
echo "== done"; ls -l "$W/../mach_kernel"
