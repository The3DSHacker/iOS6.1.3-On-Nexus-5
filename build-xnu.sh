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
echo "== Nexus 5 startup patches"
(cd xnu; python3 - <<'N5'
# Nexus 5 startup patches. Run from the kernel source folder.
import re
def edit(path, old, new, count=1):
    s = open(path).read()
    assert s.count(old) >= 1, (path, old)
    open(path, 'w').write(s.replace(old, new, count))

L = 'osfmk/arm/locore.s'
def square(n, args='r0'):   # draw square n; boot args in r0, screen identity mapped or MMU off
    return f'''
    ldr     r1, [{args}, #20]           /* screen address */
    ldr     r2, [{args}, #28]           /* bytes per row */
    movw    r3, #1500
    mla     r1, r2, r3, r1
    movw    r3, #{(40+(n-1)*170)*3}
    add     r1, r1, r3
    mov     r5, #120
    mov     r6, #255
1:  mov     r3, #360
2:  subs    r3, r3, #1
    strb    r6, [r1, r3]
    bne     2b
    add     r1, r1, r2
    subs    r5, r5, #1
    bne     1b
    dsb
    movw    r1, #0x061c
    movt    r1, #0xfd90
    mov     r3, #1
    str     r3, [r1]
    mov     r3, #0x2000000
3:  subs    r3, r3, #1
    bne     3b
'''
edit(L, 'EnterARM(_start)\n', 'EnterARM(_start)\n    b       9f\n    .long   0x324f4f48\n9:\n    cpsid   if\n' + square(1))
edit(L, '    /* Identity map UART for right now */\n    LoadConstantToReg((0x7f600000), r7)\n    mov     r7, r7, lsr#20\n    add     r5, r4, r7, lsl#2\n    mov     r7, r7, lsl#20\n    orr     r8, r7, r6\n    str     r8, [r5]\n', '')
s = open(L).read()
a = s.index('#ifdef BOARD_CONFIG_QSD8250_LEO\n    /* Entry-only device identity maps')
b = s.index('#endif', a) + len('#endif')
s = s[:a] + '''    /* Nexus 5: strongly-ordered identity maps for the screen and display registers */
    movw    r8, #0x402
    ldr     r7, [r0, #20]
    lsr     r7, r7, #20
    lsl     r7, r7, #20
    mov     r9, #7
4:  add     r5, r4, r7, lsr#18
    orr     r2, r7, r8
    str     r2, [r5]
    add     r7, r7, #0x100000
    subs    r9, r9, #1
    bne     4b
    movw    r7, #0
    movt    r7, #0xfd90
    add     r5, r4, r7, lsr#18
    orr     r2, r7, r8
    str     r2, [r5]''' + s[b:]
open(L, 'w').write(s)
edit(L, 'start_trampoline:\n    nop     \n', 'start_trampoline:\n    nop     \n    sub     r7, r0, r11\n    add     r7, r7, r10\n' + square(2, 'r7'))

A = 'osfmk/arm/arm_init.c'
edit(A, 'void arm_init(boot_args * args)\n{', r'''static void n5_square(boot_args *args, int n)
{
    volatile unsigned char *fb = (volatile unsigned char *)args->Video.v_baseAddr;
    for (int y = 1500; y < 1620; y++)
        for (int x = 0; x < 360; x++)
            fb[y * args->Video.v_rowBytes + (40 + (n - 1) * 170) * 3 + x] = 255;
    __asm__ volatile("dsb");
    *(volatile unsigned int *)0xfd90061c = 1;
    for (volatile int i = 0; i < 3000000; i++);
}

void arm_init(boot_args * args)
{''')
edit(A, '    ios7leo_checkpoint(args,6);', '    n5_square(args, 3);')
edit(A, '    ios7leo_checkpoint(args,7);', '    n5_square(args, 4);')
edit(A, '    ios7leo_checkpoint(args,8);\n    ios7leo_forget_early_maps();', '')
edit('pexpert/arm/pe_qsd8250_leo.c', 'void PE_init_SocSupport_stub(void)\n{\n', 'void PE_init_SocSupport_stub(void)\n{\n return; /* Nexus 5: no HD2 hardware */\n')

# stop right after the platform expert, before serial and memory setup
edit(A, '    /*\n     * Initialize kprintf, but no VM', '    n5_square(args, 5);\n    for (;;) __asm__ volatile("wfe");   /* stop here for now */\n\n    /*\n     * Initialize kprintf, but no VM')
N5
)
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
