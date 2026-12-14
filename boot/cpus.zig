//! Handing over the processors. The firmware leaves each in a state of its own; the kernel wants
//! them all in one the protocol spells out. So every CPU, the first one too, takes the same road:
//! down to 32-bit mode with paging off, where anything may be changed, and back up to 64-bit on
//! the kernel's page tables.
//!
//! The road is a page below 1 MiB (other CPUs wake up in 16-bit mode, and can't reach higher),
//! holding the code and the numbers it needs, copied there from `road` below.

const std = @import("std");
const limine = @import("limine.zig");
const serial = @import("serial.zig");

comptime {
    asm (
        \\.section .text
        \\.balign 16
        \\.global kite_road
        \\.global kite_road_end
        \\kite_road:
        \\.code16
        \\    cli
        \\    cld
        \\    movw %cs, %ax
        \\    movw %ax, %ds
        \\    xorl %ebx, %ebx
        \\    movw %ax, %bx
        \\    shll $4, %ebx
        \\    lgdtl r_gdtr - kite_road
        \\    movl %cr0, %eax
        \\    orl $1, %eax
        \\    movl %eax, %cr0
        \\    ljmpl *(r_far32 - kite_road)
        \\.code32
        \\r_32:
        \\    movw $0x20, %ax
        \\    movw %ax, %ds
        \\    movw %ax, %es
        \\    movw %ax, %ss
        \\    movl %cr0, %eax
        \\    andl $0x7fffffff, %eax
        \\    movl %eax, %cr0
        \\    movl $0x20, %eax
        \\    movl %eax, %cr4
        \\    movl $0x277, %ecx
        \\    movl $0x00070406, %eax
        \\    movl $0x00070105, %edx
        \\    wrmsr
        \\    movl (r_tables - kite_road)(%ebx), %eax
        \\    movl %eax, %cr3
        \\    movl $0xc0000080, %ecx
        \\    movl (r_efer - kite_road)(%ebx), %eax
        \\    xorl %edx, %edx
        \\    wrmsr
        \\    movl $0x80010011, %eax
        \\    movl %eax, %cr0
        \\    ljmpl *(r_far64 - kite_road)(%ebx)
        \\.code64
        \\r_64:
        \\    movw $0x30, %ax
        \\    movw %ax, %ds
        \\    movw %ax, %es
        \\    movw %ax, %ss
        \\    movw %ax, %fs
        \\    movw %ax, %gs
        \\    movq r_stack(%rip), %rsp
        \\    movq r_argument(%rip), %rdi
        \\    jmpq *r_high(%rip)
        // From here on at the address the kernel knows this page by.
        \\r_high_64:
        \\    lgdt r_gdtr_high(%rip)
        \\    lidt r_idtr(%rip)
        \\    xorl %eax, %eax
        \\    lldt %ax
        \\    testl $1, r_first(%rip)
        \\    jz r_other
        // The first CPU: nothing needs the low addresses any more. Then to the kernel.
        \\    movl $256, %ecx
        \\    rep stosq
        \\    movq %cr3, %rax
        \\    movq %rax, %cr3
        \\    pushq $0
        \\    pushq r_entry(%rip)
        \\    pushq $2
        \\    popfq
        \\    xorl %eax, %eax
        \\    xorl %ebx, %ebx
        \\    xorl %ecx, %ecx
        \\    xorl %edx, %edx
        \\    xorl %esi, %esi
        \\    xorl %edi, %edi
        \\    xorl %ebp, %ebp
        \\    xorl %r8d, %r8d
        \\    xorl %r9d, %r9d
        \\    xorl %r10d, %r10d
        \\    xorl %r11d, %r11d
        \\    xorl %r12d, %r12d
        \\    xorl %r13d, %r13d
        \\    xorl %r14d, %r14d
        \\    xorl %r15d, %r15d
        \\    ret
        // The others: say so, then wait for the kernel to say where to go.
        \\r_other:
        \\    movl $1, r_here(%rip)
        \\1:  pause
        \\    movq 16(%rdi), %rax
        \\    testq %rax, %rax
        \\    jz 1b
        \\    movq %cr3, %rcx
        \\    movq %rcx, %cr3
        \\    pushq $0
        \\    pushq %rax
        \\    pushq $2
        \\    popfq
        \\    xorl %eax, %eax
        \\    xorl %ebx, %ebx
        \\    xorl %ecx, %ecx
        \\    xorl %edx, %edx
        \\    xorl %esi, %esi
        \\    xorl %ebp, %ebp
        \\    xorl %r8d, %r8d
        \\    xorl %r9d, %r9d
        \\    xorl %r10d, %r10d
        \\    xorl %r11d, %r11d
        \\    xorl %r12d, %r12d
        \\    xorl %r13d, %r13d
        \\    xorl %r14d, %r14d
        \\    xorl %r15d, %r15d
        \\    ret
        \\.balign 16
        \\r_gdt:
        \\    .quad 0
        \\    .quad 0x00009b000000ffff
        \\    .quad 0x000093000000ffff
        \\    .quad 0x00cf9b000000ffff
        \\    .quad 0x00cf93000000ffff
        \\    .quad 0x00209b0000000000
        \\    .quad 0x0000930000000000
        \\r_gdt_end:
        \\.balign 16
        \\r_gdtr: .word r_gdt_end - r_gdt - 1
        \\    .quad 0
        \\.balign 16
        \\r_gdtr_high: .word r_gdt_end - r_gdt - 1
        \\    .quad 0
        \\.balign 16
        \\r_idtr: .word 0
        \\    .quad 0
        \\.balign 8
        \\r_far32: .long 0
        \\    .word 0x18
        \\.balign 8
        \\r_far64: .long 0
        \\    .word 0x28
        \\.balign 8
        \\r_tables: .long 0
        \\r_efer: .long 0
        \\r_first: .long 0
        \\r_here: .long 0
        \\r_stack: .quad 0
        \\r_argument: .quad 0
        \\r_high: .quad 0
        \\r_entry: .quad 0
        \\kite_road_end:
        // Where the parts are, for the code below.
        \\.global kite_road_parts
        \\.balign 4
        \\kite_road_parts:
        \\    .long r_32 - kite_road, r_64 - kite_road, r_high_64 - kite_road, r_gdt - kite_road
        \\    .long r_gdtr - kite_road, r_gdtr_high - kite_road, r_far32 - kite_road, r_far64 - kite_road
        \\    .long r_tables - kite_road, r_efer - kite_road, r_first - kite_road, r_here - kite_road
        \\    .long r_stack - kite_road, r_argument - kite_road, r_high - kite_road, r_entry - kite_road
    );
}
extern const kite_road: u8;
extern const kite_road_end: u8;
extern const kite_road_parts: [16]u32;
const Part = enum { at_32, at_64, at_high, gdt, gdtr, gdtr_high, far32, far64, tables, efer, first, here, stack, argument, high, entry };

pub const Road = struct {
    page: [*]u8,

    /// Lays the road in a page below 1 MiB. `tables` must be below 4 GiB.
    pub fn init(page: [*]u8, tables: u64) Road {
        const self: Road = .{ .page = page };
        const base: u64 = @intFromPtr(page);
        const from: [*]const u8 = @ptrCast(&kite_road);
        const n = @intFromPtr(&kite_road_end) - @intFromPtr(&kite_road);
        @memcpy(page[0..n], from[0..n]);
        self.put(u64, .gdtr, 2, base + at(.gdt));
        self.put(u64, .gdtr_high, 2, limine.virt(base) + at(.gdt));
        self.put(u32, .far32, 0, @intCast(base + at(.at_32)));
        self.put(u32, .far64, 0, @intCast(base + at(.at_64)));
        self.put(u32, .tables, 0, @intCast(tables));
        // Long mode, and no-execute pages where the processor has them.
        const no_execute = cpuid(0x8000_0000).eax >= 0x8000_0001 and cpuid(0x8000_0001).edx >> 20 & 1 != 0;
        self.put(u32, .efer, 0, 0x100 | if (no_execute) @as(u32, 0x800) else 0);
        self.put(u64, .high, 0, limine.virt(base) + at(.at_high));
        return self;
    }

    fn at(part: Part) usize {
        return kite_road_parts[@backingInt(part)];
    }

    fn put(self: Road, T: type, part: Part, skip: usize, value: T) void {
        @as(*align(1) volatile T, @ptrCast(self.page + at(part) + skip)).* = value;
    }

    /// Starts one other CPU and leaves it waiting on its `info`. False if it doesn't come.
    pub fn wake(self: Road, apic: Apic, clock: Clock, info: *limine.Cpu, stack_top: u64) bool {
        self.put(u32, .first, 0, 0);
        self.put(u32, .here, 0, 0);
        self.put(u64, .stack, 0, limine.virt(stack_top));
        self.put(u64, .argument, 0, limine.virt(@intFromPtr(info)));
        apic.send(info.lapic_id, 0x4500); // INIT
        clock.wait(10_000);
        const here: *align(1) volatile u32 = @ptrCast(self.page + at(.here));
        for (0..2) |_| {
            apic.send(info.lapic_id, 0x4600 | @as(u32, @intCast(@intFromPtr(self.page) >> 12)));
            for (0..1000) |_| {
                if (here.* != 0) return true;
                clock.wait(100);
            }
        }
        apic.send(info.lapic_id, 0x4500); // back to sleep, so it can't turn up late
        clock.wait(10_000);
        return false;
    }

    /// Takes this CPU to the kernel.
    pub fn go(self: Road, tables: u64, stack_top: u64, entry: u64) noreturn {
        self.put(u32, .first, 0, 1);
        self.put(u64, .stack, 0, limine.virt(stack_top));
        self.put(u64, .argument, 0, limine.virt(tables));
        self.put(u64, .entry, 0, entry);
        const base: u64 = @intFromPtr(self.page);
        asm volatile (
            \\cli
            \\cld
            \\lgdt (%[gdtr])
            \\pushq $0x18
            \\pushq %[to]
            \\lretq
            :
            : [gdtr] "r" (base + at(.gdtr)),
              [to] "r" (base + at(.at_32)),
              [page] "{rbx}" (base),
        );
        unreachable;
    }
};

/// Waiting without the firmware's help: the processor's own counter.
pub const Clock = struct {
    per_us: u64,

    /// Measured while boot services still keep time.
    pub fn init(bs: *std.os.uefi.tables.BootServices) Clock {
        const start = rdtsc();
        bs.stall(5000) catch {};
        return .{ .per_us = @max(1, (rdtsc() - start) / 5000) };
    }

    pub fn wait(self: Clock, us: u64) void {
        const until = rdtsc() + us * self.per_us;
        while (rdtsc() < until) asm volatile ("pause");
    }
};

/// This CPU's local interrupt controller, which also wakes the others.
pub const Apic = struct {
    base: u64,
    x2: bool,

    pub fn init() Apic {
        const v = rdmsr(0x1b);
        wrmsr(0x1b, v | 1 << 11);
        return .{ .base = v & 0xffff_f000, .x2 = v >> 10 & 1 != 0 };
    }

    pub fn id(self: Apic) u32 {
        return if (self.x2) self.read(0x20) else self.read(0x20) >> 24;
    }

    fn read(self: Apic, reg: u32) u32 {
        if (self.x2) return @truncate(rdmsr(0x800 + reg / 16));
        return @as(*volatile u32, @ptrFromInt(self.base + reg)).*;
    }

    fn write(self: Apic, reg: u32, value: u32) void {
        if (self.x2) return wrmsr(0x800 + reg / 16, value);
        @as(*volatile u32, @ptrFromInt(self.base + reg)).* = value;
    }

    fn send(self: Apic, to: u32, command: u32) void {
        if (self.x2) return wrmsr(0x830, @as(u64, to) << 32 | command);
        self.write(0x310, to << 24);
        self.write(0x300, command);
        for (0..1_000_000) |_| {
            if (self.read(0x300) & 1 << 12 == 0) break;
            asm volatile ("pause");
        }
    }

    /// On, with every interrupt it makes itself switched off.
    pub fn quiet(self: Apic) void {
        self.write(0x80, 0);
        const most = self.read(0x30) >> 16 & 0xff;
        // Timer, LINT0, LINT1, error; and where there: performance, thermal, machine check.
        for ([_]struct { u32, u32 }{ .{ 0x320, 0 }, .{ 0x350, 0 }, .{ 0x360, 0 }, .{ 0x370, 3 }, .{ 0x340, 4 }, .{ 0x330, 5 }, .{ 0x2f0, 6 } }) |lvt| {
            if (most < lvt[1]) continue;
            const v = self.read(lvt[0]);
            if (maskable(v)) self.write(lvt[0], v | 1 << 16);
        }
        self.write(0xf0, 0x1ff);
    }
};

/// Delivery modes fixed, lowest priority, NMI and ExtINT: what's the firmware's own (SMI) stays.
fn maskable(entry: u32) bool {
    return switch (entry >> 8 & 7) {
        0, 1, 4, 7 => true,
        else => false,
    };
}

/// Switches off everything an I/O interrupt controller would send.
pub fn quietIoApic(base: u64) void {
    const select: *volatile u32 = @ptrFromInt(base);
    const window: *volatile u32 = @ptrFromInt(base + 0x10);
    select.* = 1;
    const last = window.* >> 16 & 0xff;
    for (0..last + 1) |i| {
        select.* = @intCast(0x10 + i * 2);
        const v = window.*;
        if (maskable(v)) window.* = v | 1 << 16;
    }
}

pub fn quietPic() void {
    serial.outb(0x21, 0xff);
    serial.outb(0xa1, 0xff);
}

const Cpuid = struct { eax: u32, edx: u32 };

fn cpuid(leaf: u32) Cpuid {
    var eax: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("cpuid"
        : [a] "={eax}" (eax),
          [d] "={edx}" (edx),
        : [l] "{eax}" (leaf),
          [s] "{ecx}" (@as(u32, 0)),
        : .{ .rbx = true, .rcx = true });
    return .{ .eax = eax, .edx = edx };
}

fn rdtsc() u64 {
    var lo: u32 = undefined;
    var hi: u32 = undefined;
    asm volatile ("rdtsc"
        : [l] "={eax}" (lo),
          [h] "={edx}" (hi),
    );
    return @as(u64, hi) << 32 | lo;
}

fn rdmsr(msr: u32) u64 {
    var lo: u32 = undefined;
    var hi: u32 = undefined;
    asm volatile ("rdmsr"
        : [l] "={eax}" (lo),
          [h] "={edx}" (hi),
        : [m] "{ecx}" (msr),
    );
    return @as(u64, hi) << 32 | lo;
}

fn wrmsr(msr: u32, value: u64) void {
    asm volatile ("wrmsr"
        :
        : [m] "{ecx}" (msr),
          [l] "{eax}" (@as(u32, @truncate(value))),
          [h] "{edx}" (@as(u32, @truncate(value >> 32))),
    );
}
