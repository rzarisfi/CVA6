# =============================================================================
# File:        test_lsu_stress_32.S
# Target:      OpenHW CVA6 (CV32A6_IMAC_SV32, HPDCACHE_WT)
# Description: Heavy LSU Microarchitecture Stress Suite (100% Spike + Verilator)
#   STRESS-1: Non-Blocking Load Misses (ldbuf_q=2, MSHR 1x2), ldbuf_full block,
#             Hit-under-Miss, and Out-of-Order ALU racing ahead of slow RAM
#   STRESS-2: Write-Through No-Write-Allocate + Store Buffer (4+4) & wbuf (8)
#             saturation -> triggers WAIT_STORE_READY under slow AXI RAM
#   STRESS-3: 8-Way D-Cache Thrashing & Conflict Eviction (10 pages, 4KB stride)
#   STRESS-4: Back-to-back Sub-Word Partial Overwrite (sw -> sb -> sh -> lw)
#   STRESS-5: Mid-flight Speculative Load/Store Flush (WAIT_FLUSH + spec_queue)
#   STRESS-6: Hardware Misaligned Load/Store Trap Handler (mcause 4 & 6 + mret)
# =============================================================================

.section .data
.align 6
.global tohost
tohost:   .dword 0

.global fromhost
fromhost: .dword 0

.section .text
.global _start

_start:
    # Base addresses in cached RAM (16 MB at 0x8000_0000 .. 0x80FF_FFFF)
    li   s0, 0x80002000         # Warm scratchpad region
    li   s1, 0x80010000         # Thrashing region (10 pages, stride 4KB)

    # Seed known values in 4 cold cache lines for STRESS-1
    li   t0, 0x10000001
    li   t1, 0x20000002
    li   t2, 0x30000003
    li   t3, 0x40000004
    li   a0, 0x80005000
    li   a1, 0x80006000
    li   a2, 0x80007000
    li   a3, 0x80008000
    sw   t0, 0(a0)              # Cold WT No-Write-Alloc -> goes to RAM only
    sw   t1, 0(a1)
    sw   t2, 0(a2)
    sw   t3, 0(a3)

    # Warm one line at s0 (0x80002000) so it is guaranteed Cache Hit later
    li   t4, 0xCAFE0001
    sw   t4, 0(s0)
    fence rw, rw                # Drain all seed stores to RAM
    lw   t5, 0(s0)              # Read-Allocate: brings 0x80002000 into D-Cache!

    # =========================================================================
    # STRESS-1: Non-Blocking Load Misses (ldbuf_q=2) + Hit-under-Miss
    # =========================================================================
    # 1A) 3 back-to-back Cold Load Misses:
    #     Load #1 -> ldbuf[0]/MSHR[0], Load #2 -> ldbuf[1]/MSHR[1] (Non-Blocking)
    #     Load #3 -> stalls on ldbuf_full until Load #1 returns!
    lw   s2, 0(a0)              # Cold Miss #1 -> 0x10000001
    lw   s3, 0(a1)              # Cold Miss #2 -> 0x20000002 (Miss-under-Miss!)
    lw   s4, 0(a2)              # Cold Miss #3 -> 0x30000003 (Blocks on ldbuf_full)
    add  s5, s2, s3             # 0x30000003
    add  s5, s5, s4             # 0x60000006

    # 1B) Hit-under-Miss + OoO ALU Race:
    lw   s6, 0(a3)              # Slow Cold Miss #4 -> 0x40000004 (waits on RAM)
    lw   s7, 0(s0)              # Fast Cache Hit -> 0xCAFE0001 (Hit-under-Miss!)
    addi t0, s7, 1              # Independent ALU finishes while s6 waits
    addi t1, t0, 2              # Independent ALU finishes while s6 waits
    xor  t2, t1, s7             # Independent ALU
    add  s8, s6, s7             # Synchronizes on slow Load Miss s6

    # =========================================================================
    # STRESS-2: Store Buffer (4+4) + wbuf (8) Saturation -> WAIT_STORE_READY
    # =========================================================================
    # 14 back-to-back stores to 14 distinct cold cache lines (stride = 0x100)
    # Prevents wbuf coalescing and forces full back-pressure under slow RAM!
    li   a4, 0x80020000
    li   t0, 0xAA000001
    li   t1, 14
    mv   t2, a4
st_flood_loop:
    sw   t0, 0(t2)              # WT No-Write-Alloc -> fills store_buffer + wbuf
    addi t0, t0, 1
    addi t2, t2, 0x100          # Next cache line (no coalescing)
    addi t1, t1, -1
    bne  t1, zero, st_flood_loop

    # Verify first, middle (#7), and last (#14) stored words
    lw   s9,  0(a4)             # Must be 0xAA000001
    li   t3,  0x600
    add  t4,  a4, t3
    lw   s10, 0(t4)             # Must be 0xAA000007
    li   t3,  0xD00
    add  t4,  a4, t3
    lw   s11, 0(t4)             # Must be 0xAA00000E

    # =========================================================================
    # STRESS-3: 8-Way D-Cache Thrashing & Conflict Eviction (10 Pages, 4KB)
    # =========================================================================
    # All 10 addresses map to the EXACT SAME Cache Set (Set 0)!
    # Pages 1..8 fill all 8 ways; Pages 9..10 force evictions & refills.
    li   t0, 1
    li   t1, 10
    mv   t2, s1                 # 0x80010000
    li   t3, 0x1000             # 4 KB stride (same VIPT index)
thrash_write:
    sw   t0, 0(t2)
    addi t0, t0, 1
    add  t2, t2, t3
    addi t1, t1, -1
    bne  t1, zero, thrash_write

    fence rw, rw
    # Pass 1: Load all 10 pages (Read-Allocate fills 8 ways + evicts 2 ways)
    li   t4, 0                  # Running sum (1+2+...+10 = 55 = 0x37)
    li   t1, 10
    mv   t2, s1
thrash_read1:
    lw   t5, 0(t2)
    add  t4, t4, t5
    add  t2, t2, t3
    addi t1, t1, -1
    bne  t1, zero, thrash_read1

    # Pass 2: Re-read first 2 evicted pages to force Conflict Miss & Refill!
    lw   t5, 0(s1)              # Page 1 (evicted) -> must be 1
    add  t6, s1, t3
    lw   t6, 0(t6)              # Page 2 (evicted) -> must be 2
    add  t4, t4, t5             # 55 + 1 = 56
    add  t4, t4, t6             # 56 + 2 = 58 (0x3A)

    # =========================================================================
    # STRESS-4: Sub-Word Partial Overwrite & Store-Buffer Hazard Chain
    # =========================================================================
    li   a5, 0x80002100
    li   t0, 0x11223344
    li   t1, 0xAA
    li   t2, 0xBBCC
    sw   t0, 0(a5)              # [3:0] = 11 22 33 44
    sb   t1, 1(a5)              # [1]   = AA -> 11 22 AA 44
    sh   t2, 2(a5)              # [3:2] = BB CC -> BB CC AA 44
    lw   a6, 0(a5)              # Immediate LW -> WAIT_PAGE_OFFSET -> 0xBBCCAA44!

    # =========================================================================
    # STRESS-5: Mid-Flight Speculative Load/Store Flush (WAIT_FLUSH)
    # =========================================================================
    li   t0, 0x0000BEEF
    sw   t0, 16(a5)             # Safe value at 0x80002110
    li   t1, 100
    li   t2, 7
    div  t3, t1, t2             # Slow divider delays branch resolution!
    li   t4, 0xDEADDEAD
    bne  t3, zero, flush_ok     # Taken branch; shadow ops flushed mid-flight!
    sw   t4, 16(a5)             # Poison store -> wiped from speculative_queue
    lw   t5, 0(a0)              # Speculative load -> wiped via WAIT_FLUSH
    sw   t4, 20(a5)             # Poison store -> wiped from speculative_queue
flush_ok:
    lw   a7, 16(a5)             # Must remain 0x0000BEEF

    # =========================================================================
    # STRESS-6: Hardware Misaligned Load & Store Traps (mcause 4 & 6)
    # =========================================================================
    la   t0, trap_handler
    csrw mtvec, t0              # Direct mode trap handler
    li   s2, 0                  # Last mcause recorded by handler
    li   s3, 0                  # Last mtval  recorded by handler
    li   s4, 0                  # Total traps handled

    .option push
    .option norvc               # Force 4-byte instructions so mepc += 4 is exact
    lw   t5, 1(s0)              # Misaligned Load at 0x80002001 -> mcause = 4
    mv   s5, s2                 # s5 = 4 (LD_ADDR_MISALIGNED)
    mv   s6, s3                 # s6 = 0x80002001

    sw   t0, 2(s0)              # Misaligned Store at 0x80002002 -> mcause = 6
    mv   s7, s2                 # s7 = 6 (ST_ADDR_MISALIGNED)
    mv   s8, s3                 # s8 = 0x80002002
    .option pop

    # =========================================================================
    # Clean Exit for Spike & Verilator Co-Simulation
    # =========================================================================
    la   t0, tohost
    li   t1, 1
    sw   t1, 0(t0)

done_loop:
    j    done_loop

# =============================================================================
# M-Mode Trap Handler (Records mcause & mtval, skips 4-byte faulting instr)
# =============================================================================
.align 2
trap_handler:
    csrr s2, mcause             # Capture exception cause (4=LD, 6=ST)
    csrr s3, mtval              # Capture faulting virtual address
    addi s4, s4, 1              # Increment trap counter
    csrr t6, mepc
    addi t6, t6, 4              # Advance past 32-bit faulting instruction
    csrw mepc, t6
    mret
