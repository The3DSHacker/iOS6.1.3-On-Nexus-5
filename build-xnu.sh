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
    movw    r3, #{(30+(n-1)*130)*3}
    add     r1, r1, r3
    mov     r5, #120
    mov     r6, #255
1:  mov     r3, #300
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
        for (int x = 0; x < 300; x++)
            fb[y * args->Video.v_rowBytes + (30 + (n - 1) * 130) * 3 + x] = 255;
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
import re
CONSOLE = '/* Text console on the Nexus 5 screen (mapped at its physical address) */\nstatic volatile unsigned char *fb; static unsigned stride, col, row;\nstatic const unsigned char font[95][14] = {{0,0,0,0,0,0,0,0,0,0,0,0,0,0},{0,0,0,0,24,24,24,24,24,24,0,24,24,0},{0,0,0,0,52,52,52,52,0,0,0,0,0,0},{0,0,0,72,104,40,254,36,52,127,22,18,18,0},{0,0,0,0,0,60,86,6,28,120,64,114,60,0},{0,0,0,0,14,9,9,110,24,118,208,208,112,0},{0,0,0,0,60,6,4,12,218,211,99,98,220,0},{0,0,0,0,24,24,24,24,0,0,0,0,0,0},{0,0,16,16,24,8,8,8,8,8,8,24,16,16},{0,0,12,8,24,24,16,16,16,16,24,24,8,12},{0,0,0,0,8,106,60,60,106,8,0,0,0,0},{0,0,0,0,0,24,24,24,127,24,24,24,0,0},{0,0,0,0,0,0,0,0,0,0,0,24,24,8},{0,0,0,0,0,0,0,0,0,60,0,0,0,0},{0,0,0,0,0,0,0,0,0,0,0,24,24,0},{0,0,0,0,96,32,48,16,24,8,8,12,4,6},{0,0,0,0,60,38,98,66,90,66,98,38,60,0},{0,0,0,0,30,16,16,16,16,16,16,16,124,0},{0,0,0,0,60,34,96,96,48,24,12,6,126,0},{0,0,0,0,60,34,96,32,60,96,96,98,60,0},{0,0,0,0,48,56,40,36,38,34,126,32,32,0},{0,0,0,0,62,6,6,62,32,96,96,34,62,0},{0,0,0,0,60,6,2,62,102,66,66,102,60,0},{0,0,0,0,126,96,32,48,16,24,24,8,12,0},{0,0,0,0,60,102,98,102,60,102,66,102,60,0},{0,0,0,0,60,38,98,98,102,124,96,32,28,0},{0,0,0,0,0,0,24,24,0,0,0,24,24,0},{0,0,0,0,0,0,24,24,0,0,0,24,24,8},{0,0,0,0,0,0,64,56,14,14,56,64,0,0},{0,0,0,0,0,0,0,127,0,0,127,0,0,0},{0,0,0,0,0,0,3,30,112,112,30,3,0,0},{0,0,0,0,60,100,96,48,24,8,0,8,8,0},{0,0,0,0,60,70,66,251,201,201,201,251,2,6},{0,0,0,0,24,24,60,52,36,102,126,66,195,0},{0,0,0,0,62,98,98,98,62,98,66,98,62,0},{0,0,0,0,56,68,6,2,2,2,6,68,56,0},{0,0,0,0,30,50,98,98,66,66,98,50,30,0},{0,0,0,0,126,6,6,6,126,6,6,6,126,0},{0,0,0,0,126,6,6,6,126,6,6,6,6,0},{0,0,0,0,60,70,2,2,114,66,66,70,60,0},{0,0,0,0,66,66,66,66,126,66,66,66,66,0},{0,0,0,0,126,24,24,24,24,24,24,24,126,0},{0,0,0,0,60,32,32,32,32,32,32,50,30,0},{0,0,0,0,66,34,18,14,30,18,50,98,194,0},{0,0,0,0,6,6,6,6,6,6,6,6,126,0},{0,0,0,0,103,103,103,95,91,91,67,67,67,0},{0,0,0,0,70,70,78,74,90,82,114,98,98,0},{0,0,0,0,60,102,98,66,66,66,98,102,60,0},{0,0,0,0,62,102,70,70,102,62,6,6,6,0},{0,0,0,0,60,102,98,66,66,66,98,102,60,48},{0,0,0,0,62,98,98,98,62,50,98,66,194,0},{0,0,0,0,60,38,2,6,60,96,64,98,60,0},{0,0,0,0,255,24,24,24,24,24,24,24,24,0},{0,0,0,0,66,66,66,66,66,66,98,102,60,0},{0,0,0,0,67,66,98,38,36,52,60,24,24,0},{0,0,0,0,193,195,195,91,90,90,118,102,102,0},{0,0,0,0,66,102,60,24,24,60,36,102,67,0},{0,0,0,0,67,102,36,60,24,24,24,24,24,0},{0,0,0,0,126,96,32,48,24,8,4,6,254,0},{0,0,56,8,8,8,8,8,8,8,8,8,8,56},{0,0,0,0,2,6,4,12,8,8,24,16,48,32},{0,0,28,16,16,16,16,16,16,16,16,16,16,28},{0,0,0,0,24,60,38,66,0,0,0,0,0,0},{0,0,0,0,0,0,0,0,0,0,0,0,0,0},{0,0,0,12,8,0,0,0,0,0,0,0,0,0},{0,0,0,0,0,0,60,98,96,124,98,98,126,0},{0,0,2,2,2,2,62,102,70,70,70,102,62,0},{0,0,0,0,0,0,56,68,6,6,6,68,56,0},{0,0,96,96,96,96,124,102,98,98,98,102,124,0},{0,0,0,0,0,0,60,102,66,126,2,70,60,0},{0,0,112,24,8,8,126,8,8,8,8,8,8,0},{0,0,0,0,0,0,124,102,98,98,98,102,124,96},{0,0,6,6,6,6,62,102,102,102,102,102,102,0},{0,0,24,0,0,0,28,24,24,24,24,24,126,0},{0,0,16,0,0,0,28,16,16,16,16,16,16,16},{0,0,6,6,6,6,102,54,30,30,54,102,70,0},{0,0,14,8,8,8,8,8,8,8,8,24,112,0},{0,0,0,0,0,0,126,90,90,90,90,90,90,0},{0,0,0,0,0,0,62,102,102,102,102,102,102,0},{0,0,0,0,0,0,60,102,98,66,98,102,60,0},{0,0,0,0,0,0,62,102,70,70,70,102,62,2},{0,0,0,0,0,0,124,102,98,98,98,102,124,96},{0,0,0,0,0,0,124,12,12,12,12,12,12,0},{0,0,0,0,0,0,60,38,6,60,96,98,60,0},{0,0,0,0,8,8,126,8,8,8,8,8,120,0},{0,0,0,0,0,0,102,102,102,102,102,102,124,0},{0,0,0,0,0,0,66,98,38,36,60,24,24,0},{0,0,0,0,0,0,193,195,91,90,126,118,38,0},{0,0,0,0,0,0,102,36,24,24,60,36,66,0},{0,0,0,0,0,0,66,102,36,36,60,24,24,24},{0,0,0,0,0,0,126,32,48,24,12,4,126,0},{0,0,112,24,24,24,24,14,8,24,24,24,24,112},{0,0,24,24,24,24,24,24,24,24,24,24,24,24},{0,0,14,8,24,24,24,112,24,24,24,24,8,14},{0,0,0,0,0,0,0,0,78,112,0,0,0,0}};\nvoid n5_console_init(unsigned base, unsigned rowbytes) { fb = (volatile unsigned char *)base; stride = rowbytes; }\nstatic void show(void) { __asm__ volatile("dsb"); *(volatile unsigned int *)0xfd90061c = 1; }\nstatic void clear(unsigned y0, unsigned h) { for (unsigned i = y0 * stride; i < (y0 + h) * stride; i++) fb[i] = 0; }\nvoid n5_putc(char c)\n{\n    if (!fb) return;\n    if (c == \'\\n\' || col >= 66) { col = 0; row++; show(); if (c == \'\\n\') return; }\n    if (row >= 44) row = 0;                 /* wrap to the top; squares stay below */\n    if (col == 0) clear(row * 30, 30);\n    if (c < 32 || c > 126) return;\n    for (int y = 0; y < 28; y++)\n        for (int x = 0; x < 16; x++) {\n            unsigned char v = (font[c - 32][y / 2] >> (x / 2)) & 1 ? 255 : 0;\n            volatile unsigned char *p = fb + (row * 30 + y) * stride + (8 + col * 16 + x) * 3;\n            p[0] = p[1] = p[2] = v;\n        }\n    col++;\n}\n'

open('pexpert/arm/n5_console.c','w').write(CONSOLE)
open('pexpert/conf/files.arm','a').write('pexpert/arm/n5_console.c standard\n')

edit(A, 'void arm_init(boot_args * args)\n{', 'extern void n5_console_init(unsigned, unsigned);\nvoid arm_init(boot_args * args)\n{\n    n5_console_init(args->Video.v_baseAddr, args->Video.v_rowBytes);')

# remove the old stop, and add squares for the next stages
edit(A, '    n5_square(args, 5);\n    for (;;) __asm__ volatile("wfe");   /* stop here for now */\n', '    n5_square(args, 5);\n')
edit(A, '    arm_vm_init(maxMem, args);\n', '    arm_vm_init(maxMem, args);\n    n5_square(args, 6);\n')
edit(A, '    kernel_early_bootstrap();\n', '    kernel_early_bootstrap();\n    n5_square(args, 7);\n')
s = open(A).read()
k = s.index('PE_init_platform(TRUE, (void *) args);') + len('PE_init_platform(TRUE, (void *) args);')
open(A, 'w').write(s[:k] + '\n    n5_square(args, 8);\n    PE_early_puts("N5: stopping here for now\\n");\n    for (;;) __asm__ volatile("wfe");' + s[k:])

# XNU's new page tables need the screen and display registers too
edit('osfmk/arm/arm_vm_init.c', '    set_mmu_ttb(cpu_ttb);\n', """    {
        unsigned int *l1 = (unsigned int *)phys_to_virt(cpu_ttb);
        unsigned int base = args->Video.v_baseAddr & ~0xfffffU;
        for (int i = 0; i < 7; i++)
            l1[(base >> 20) + i] = (base + (i << 20)) | 0x402;
        l1[0xfd9] = 0xfd900000 | 0x402;
    }
    set_mmu_ttb(cpu_ttb);
""")

B = 'pexpert/arm/pe_qsd8250_leo.c'
edit(B, 'void PE_init_SocSupport_stub(void)\n{\n return; /* Nexus 5: no HD2 hardware */\n', 'extern void n5_putc(char);\nstatic int n5_getc(void) { return -1; }\nstatic void n5_uart_init(void) { }\nvoid PE_init_SocSupport_stub(void)\n{\n gPESocDispatch.uart_putc = n5_putc;\n gPESocDispatch.uart_getc = n5_getc;\n gPESocDispatch.uart_init = n5_uart_init;\n return; /* Nexus 5: no HD2 hardware */\n')
edit('pexpert/arm/common/pe_bringup.c', 'ios7leo_debug_putc(*s);', 'extern void n5_putc(char); n5_putc(*s); ios7leo_debug_putc(*s);')

edit(B, 'static void n5_uart_init(void) { }\n', """static void n5_uart_init(void) { }
/* stand-ins: no interrupt controller or timer interrupt yet */
static void n5_nothing(void) { }
static void n5_irq(void *context) { (void)context; }
static uint64_t n5_timebase(void) { uint32_t lo, hi; __asm__ volatile("mrrc p15,0,%0,%1,c14" : "=r"(lo), "=r"(hi)); return ((uint64_t)hi << 32) | lo; }
static uint64_t n5_timer_value(void) { return 0x7fffffff; }
static void n5_timer_enabled(int on) { (void)on; }
""")
edit(B, ' gPESocDispatch.uart_init = n5_uart_init;\n', """ gPESocDispatch.uart_init = n5_uart_init;
 gPESocDispatch.interrupt_init = n5_nothing;
 gPESocDispatch.timebase_init = n5_nothing;
 gPESocDispatch.handle_interrupt = n5_irq;
 gPESocDispatch.get_timebase = n5_timebase;
 gPESocDispatch.timer_value = n5_timer_value;
 gPESocDispatch.timer_enabled = n5_timer_enabled;
""")

# ---- stage 2: real timer and interrupt controller (MSM8974 GIC + ARM generic timer) ----
TIMER = r'''
#include <stdint.h>
#include <mach/mach_types.h>
#include <machine/machine_routines.h>
extern void kprintf(const char *fmt, ...);
extern void rtc_configure(uint64_t hz);
extern void rtclock_intr(arm_saved_state_t *regs);
extern uint64_t clock_decrementer;
#define GICD(o) (*(volatile uint32_t *)(0xf9000000u + (o)))
#define GICC(o) (*(volatile uint32_t *)(0xf9002000u + (o)))
#define TICKS_HZ 19200000u
static uint64_t start;
static unsigned irq_count;
static uint64_t last_status;
extern void n5_status(unsigned seconds, unsigned interrupts);
static uint64_t counter(void) { uint32_t lo, hi; __asm__ volatile("isb\n mrrc p15,0,%0,%1,c14" : "=r"(lo), "=r"(hi)); return ((uint64_t)hi << 32) | lo; }
static void timer_ctl(uint32_t v) { __asm__ volatile("mcr p15,0,%0,c14,c2,1\n isb" :: "r"(v)); }

void n5_interrupt_init(void)
{
    GICD(0) = 0;
    for (int i = 0; i < 8; i++) GICD(0x180 + i * 4) = 0xffffffffu;   /* all off */
    for (int i = 0; i < 8; i++) GICD(0x400 + 16 + i) = 0;            /* keep the loop harmless */
    GICD(0x400 + 16) = 0xa0a0a0a0u;                                  /* priority, IRQ 16-19 */
    GICD(0x400 + 20) = 0xa0a0a0a0u;                                  /* priority, IRQ 20-23 */
    GICD(0x100) = (1u << 18) | (1u << 19) | (1u << 20);              /* the CPU timers */
    GICD(0) = 3;
    GICC(4) = 0xf0;
    GICC(0) = 7;
    kprintf("N5: interrupt controller ready\n");
}
void n5_timer_enabled(int on);
void n5_timebase_init(void)
{
    if (start) return;
    timer_ctl(0);
    start = counter();
    gPEClockFrequencyInfo.timebase_frequency_hz = TICKS_HZ;
    rtc_configure(TICKS_HZ);
    kprintf("N5: timer ready, 19.2 MHz\n");
    clock_decrementer = TICKS_HZ / 1000;
    n5_timer_enabled(1);
    uint64_t until = counter() + TICKS_HZ / 100;
    while (counter() < until) { }
    uint32_t ctl; __asm__ volatile("mrc p15,0,%0,c14,c2,1" : "=r"(ctl));
    kprintf("N5: timer check ctl=%x gic pending=%08x\n", ctl, GICD(0x200));
}
uint64_t n5_get_timebase(void) { return counter() - start; }
uint64_t n5_timer_value(void) { int32_t v; __asm__ volatile("mrc p15,0,%0,c14,c2,0" : "=r"(v)); return v > 0 ? v : 0; }
void n5_timer_enabled(int on)
{
    if (!on) { timer_ctl(0); return; }
    uint64_t d = clock_decrementer;
    uint32_t v = d > 0x7fffffffu ? 0x7fffffffu : (d < 2000 ? 2000 : (uint32_t)d);
    __asm__ volatile("mcr p15,0,%0,c14,c2,0" :: "r"(v));
    timer_ctl(1);
}
void n5_handle_interrupt(void *context)
{
    uint32_t iar = GICC(0x0c), id = iar & 0x3ff;
    if (id >= 1020) return;
    if (id >= 17 && id <= 20) {
        timer_ctl(0);
        GICC(0x10) = iar;
        if (++irq_count == 1) kprintf("N5: FIRST TIMER INTERRUPT (%u)\n", id);
        if (counter() - last_status >= TICKS_HZ) { last_status = counter(); n5_status((unsigned)((counter() - start) / TICKS_HZ), irq_count); }
        rtclock_intr((arm_saved_state_t *)context);
        /* always keep a next tick coming, at most 10 ms away */
        if (clock_decrementer > TICKS_HZ / 100) clock_decrementer = TICKS_HZ / 100;
        n5_timer_enabled(1);
        return;
    }
    GICD(0x180 + (id / 32) * 4) = 1u << (id % 32);
    GICC(0x10) = iar;
    kprintf("N5: turned off unexpected IRQ %u\n", id);
}
'''
TIMER = TIMER.replace('    for (int i = 0; i < 8; i++) GICD(0x400 + 16 + i) = 0;            /* keep the loop harmless */\n', '')
TIMER = TIMER.replace('#include <machine/machine_routines.h>\n', '#include <machine/machine_routines.h>\n#include <pexpert/pexpert.h>\n')
open('pexpert/arm/n5_timer.c', 'w').write(TIMER)
open('pexpert/conf/files.arm', 'a').write('pexpert/arm/n5_timer.c standard\n')
s = open(B).read()
a = s.index('/* stand-ins: no interrupt controller'); b = s.index('void PE_init_SocSupport_stub(void)', a)
s = s[:a] + '''extern void n5_interrupt_init(void); extern void n5_timebase_init(void); extern void n5_handle_interrupt(void *);
extern uint64_t n5_get_timebase(void); extern uint64_t n5_timer_value(void); extern void n5_timer_enabled(int);
''' + s[b:]
for old, new in (('interrupt_init = n5_nothing', 'interrupt_init = n5_interrupt_init'), ('timebase_init = n5_nothing', 'timebase_init = n5_timebase_init'),
                 ('handle_interrupt = n5_irq', 'handle_interrupt = n5_handle_interrupt'), ('get_timebase = n5_timebase;', 'get_timebase = n5_get_timebase;')):
    s = s.replace(old, new)
open(B, 'w').write(s)
edit('osfmk/arm/arm_vm_init.c', 'l1[0xfd9] = 0xfd900000 | 0x402;\n', 'l1[0xfd9] = 0xfd900000 | 0x402;\n        l1[0xf90] = 0xf9000000 | 0x402;\n')
# let XNU carry on
edit(A, '\n    PE_early_puts("N5: stopping here for now\\n");\n    for (;;) __asm__ volatile("wfe");', '\n    PE_early_puts("N5: carrying on\\n");')

# the HD2 progress hooks stop the machine without HD2 hardware: skip them
s = open(B).read()
for name in ('ios7leo_checkpoint', 'ios7leo_kernel_continuing', 'ios7leo_forget_early_maps'):
    s, n = re.subn(r'(\bvoid\s+%s\s*\([^)]*\)\s*\{)' % name, r'\1 return;', s, count=1)
    assert n == 1, name
head = 'ios7leo_final_boundary(unsigned int reason)\n{\n'
assert head in s
s = s.replace(head, head + ' kprintf("N5: HD2 stop %u, called from %p\\n", reason, __builtin_return_address(0));\n for (;;) __asm__ volatile("wfe");\n', 1)
open(B, 'w').write(s)

# replace the HD2's strict floating-point check with a report
s = open(A).read()
i = s.index('    init_vfp();\n') + len('    init_vfp();\n')
j = s.index('machine_startup();', i); j = s.rindex('    /*', i, j)
s = s[:i] + '''    {
        unsigned int cpacr;
        __asm__ volatile("mrc p15,0,%0,c1,c0,2" : "=r"(cpacr));
        kprintf("N5: VFP access CPACR=%08x\\n", cpacr);
        kprintf("N5: calling machine_startup\\n");
    }

''' + s[j:]
open(A, 'w').write(s)

# we have our own console; keep XNU's video console out of the way
V = 'osfmk/console/video_console.c'
s = open(V).read()
s, n = re.subn(r'(\ninitialize_screen\([^)]*\)\s*\{\n)', r'\1    return; /* Nexus 5: text goes through n5_console */\n', s, count=1)
assert n == 1
open(V, 'w').write(s)

# use the generic ARM platform driver on the Nexus 5
edit('iokit/KernelConfigTables.cpp', "'qsd8250,htcleo'", "'AppleARM'")

# do not start the HD2's SD card, display, touch or logger drivers
P = 'iokit/Drivers/KernelBuiltIn/ARM/AppleARMPlatform/AppleARMPE.cpp'
s = open(P, newline='').read()
s, n = re.subn(r'(?m)^([ \t]*)(ios7leo_(register_sd|register_display|prepare_root_file|register_hid_touch|prepare_log_reader)\()', r'\1if (0) \2', s)
assert n >= 3, n
open(P, 'w', newline='').write(s)

# one status line below the squares, updated in place
STATUS = r"""
static void put_at(unsigned x0, unsigned y0, char c)
{
    for (int y = 0; y < 28; y++)
        for (int x = 0; x < 16; x++) {
            unsigned char v = (font[c - 32][y / 2] >> (x / 2)) & 1 ? 255 : 0;
            volatile unsigned char *p = fb + (y0 + y) * stride + (x0 + x) * 3;
            p[0] = p[1] = p[2] = v;
        }
}
static unsigned put_number(unsigned x, unsigned y, unsigned n)
{
    if (n >= 10) x = put_number(x, y, n / 10);
    put_at(x, y, '0' + n % 10);
    return x + 16;
}
static unsigned put_text(unsigned x, unsigned y, const char *t) { while (*t) { put_at(x, y, *t++); x += 16; } return x; }
void n5_status(unsigned seconds, unsigned interrupts)
{
    if (!fb) return;
    unsigned x = put_text(8, 1700, "alive: ");
    x = put_number(x, 1700, seconds);
    x = put_text(x, 1700, " s, interrupts: ");
    put_number(x, 1700, interrupts);
    show();
}
"""
open('pexpert/arm/n5_console.c','a').write(STATUS)
# wipe the whole text area when the console wraps, so old and new never mix
edit('pexpert/arm/n5_console.c', 'if (row >= 44) row = 0;                 /* wrap to the top; squares stay below */', 'if (row >= 44) { row = 0; clear(0, 44 * 30); }')

# turn on XNU's own step-by-step BSD startup trace
edit('bsd/kern/bsd_init.c', '#define bsd_init_kprintf(x...) // kprintf("bsd_init: " x)', '#define bsd_init_kprintf(x...) kprintf("bsd_init: " x)')

# there is no real-time clock driver: do not wait 30 seconds for one
edit('bsd/kern/bsd_init.c', 'IOKitInitializeTime();', '/* no RTC on this port */')

# no CPU driver reports the processor count, and zero makes mcache loop forever
edit('osfmk/arm/machine_routines.c', 'return (machine_info.max_cpus);', 'return machine_info.max_cpus ? machine_info.max_cpus : 1;   /* Nexus 5: one core */')

# ---- cache fix ----
# 1. page table walks must look in the inner cache too (TTBR IRGN=WB), or they read stale entries
for path in ('osfmk/arm/locore.s', 'osfmk/arm/machine_routines_asm.s'):
    s = open(path).read()
    s, n = re.subn(r'(orr\s+r\d+, r\d+, )#0x18\b', r'\1#0x59', s)
    assert n >= 1, path
    open(path, 'w').write(s)
# 2. throw away whatever the bootloader left in the data caches before turning them on
C = 'osfmk/arm/armv/cache.s'
edit(C, 'EnterARM(cache_initialize)\n', '''EnterARM(cache_initialize)
    push    {r4-r11}
    dmb
    mrc     p15, 1, r0, c0, c0, 1       /* CLIDR */
    and     r3, r0, #0x7000000
    mov     r3, r3, lsr #23             /* levels * 2 */
    mov     r10, #0
n5_level:
    add     r2, r10, r10, lsr #1
    mov     r1, r0, lsr r2
    and     r1, r1, #7
    cmp     r1, #2
    blt     n5_next
    mcr     p15, 2, r10, c0, c0, 0
    isb
    mrc     p15, 1, r1, c0, c0, 0       /* size of this cache */
    and     r2, r1, #7
    add     r2, r2, #4
    movw    r4, #0x3ff
    and     r4, r4, r1, lsr #3          /* ways - 1 */
    clz     r5, r4
    movw    r7, #0x7fff
    and     r7, r7, r1, lsr #13         /* sets - 1 */
n5_set:
    mov     r9, r4
n5_way:
    orr     r11, r10, r9, lsl r5
    orr     r11, r11, r7, lsl r2
    mcr     p15, 0, r11, c7, c6, 2      /* invalidate by set/way */
    subs    r9, r9, #1
    bge     n5_way
    subs    r7, r7, #1
    bge     n5_set
n5_next:
    add     r10, r10, #2
    cmp     r3, r10
    bgt     n5_level
    dsb
    isb
    pop     {r4-r11}
''')

# never start a new screen transfer less than 50 ms after the last one (it makes the picture slide)
edit('pexpert/arm/n5_console.c', 'static void show(void) { __asm__ volatile("dsb"); *(volatile unsigned int *)0xfd90061c = 1; }',
'''static unsigned long long n5_now(void) { unsigned lo, hi; __asm__ volatile("isb\\\\n mrrc p15,0,%0,%1,c14" : "=r"(lo), "=r"(hi)); return ((unsigned long long)hi << 32) | lo; }
static void show(void)
{
    static unsigned long long last;
    while (n5_now() - last < 960000) { }    /* 19.2 MHz counter */
    __asm__ volatile("dsb");
    *(volatile unsigned int *)0xfd90061c = 1;
    last = n5_now();
}''')

# user programs replace the low half of the address space: put the screen in the kernel's half
edit('osfmk/arm/arm_vm_init.c', 'l1[0xf90] = 0xf9000000 | 0x402;\n', '''l1[0xf90] = 0xf9000000 | 0x402;
        for (int i = 0; i < 7; i++)
            l1[0xfa0 + i] = (base + (i << 20)) | 0x402;
''')
edit('osfmk/arm/arm_vm_init.c', '    set_mmu_ttb(cpu_ttb);\n', '''    set_mmu_ttb(cpu_ttb);
    { extern void n5_console_init(unsigned, unsigned); n5_console_init(0xfa000000 + (args->Video.v_baseAddr & 0xfffff), args->Video.v_rowBytes); }
''')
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
