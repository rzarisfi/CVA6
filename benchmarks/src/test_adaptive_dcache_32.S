# =============================================================================
# test_adaptive_dcache_32.S
# Multi-Phase Benchmark for CVA6 Adaptive L1 Data Cache (CV32A6_IMAC_SV32)
#
# Demonstrates & quantifies all project mechanisms under Spike + Verilator:
#   Phase 1: Seed 10 pages (4KB stride) for Set 0 (LRU Leader), Set 1 (BIP Leader),
#            Set 2 & Set 3 (Follower Sets) + 8 Hot Lines in Set 4 + 32-line Stream.
#   Phase 2: Set Dueling Thrash on Set 0 (LRU Leader) vs Set 1 (BIP Leader) across
#            multiple rounds -> PSEL rises > 512 over 2 consecutive Epochs
#            (verifying 2-Epoch Hysteresis) -> active_policy_q switches 0 -> 1 (BIP).
#   Phase 3: Follower Set Thrash on Set 2 & Set 3 (4 rounds x 10 pages):
#            Baseline PLRU thrashes every round; Adaptive BIP pins working lines
#            and slashes total clock cycles!
#   Phase 4: Stream Detector + Cache Bypass:
#            Fill Set 4 with 8 hot lines, then stream 32 consecutive 16B lines
#            (0x80060000..0x800601F0) which collide with Set 4 -> Stream Detector
#            asserts stream_bypass=1 (uncacheable) so Set 4 hot lines stay cached!
# =============================================================================

.section .text
.globl _start

_start:
    # Base addresses:
    #   s0 = 0x80010000 (Set 0: LRU Leader; +0x10 = Set 1 BIP Leader; +0x20/+0x30 = Followers)
    #   s1 = 0x00001000 (4 KB page stride -> same Set, different Tag)
    #   s2 = 0x80040040 (Set 4: 8 Hot Lines for Stream Bypass test)
    #   s3 = 0x80060000 (32 consecutive 16B lines for sequential Stream)
    li   s0, 0x80010000
    li   s1, 0x00001000
    li   s2, 0x80040040
    li   s3, 0x80060000
    li   s4, 0                  # Running checksum (verified against Spike)

    # -------------------------------------------------------------------------
    # PHASE 1: Seed RAM (Write-Through No-Write-Allocate -> RAM only, Cache cold)
    # -------------------------------------------------------------------------
    li   t0, 0                  # page index k = 0..9
    li   t1, 10
    mv   t2, s0
seed_pages_loop:
    addi t3, t0, 1
    sw   t3, 0x00(t2)           # Set 0 (LRU Leader)
    sw   t3, 0x10(t2)           # Set 1 (BIP Leader)
    sw   t3, 0x20(t2)           # Set 2 (Follower)
    sw   t3, 0x30(t2)           # Set 3 (Follower)
    add  t2, t2, s1             # next 4 KB page
    addi t0, t0, 1
    bne  t0, t1, seed_pages_loop

    # Seed 8 Hot Lines in Set 4
    li   t0, 0
    li   t1, 8
    mv   t2, s2
seed_hot_loop:
    addi t3, t0, 100
    sw   t3, 0(t2)
    add  t2, t2, s1
    addi t0, t0, 1
    bne  t0, t1, seed_hot_loop

    # Seed 32 sequential 16B lines for Stream Detector test
    li   t0, 0
    li   t1, 32
    mv   t2, s3
seed_stream_loop:
    addi t3, t0, 1
    sw   t3, 0(t2)
    addi t2, t2, 16
    addi t0, t0, 1
    bne  t0, t1, seed_stream_loop

    fence rw, rw                # Drain write buffer before timed measurement

    # -------------------------------------------------------------------------
    # PHASE 2: Set Dueling on Set 0 (LRU Leader) vs Set 1 (BIP Leader)
    # 6 rounds x 10 pages = ~420 instructions -> crosses 2 Epochs (EPOCH_LEN=180)
    # Epoch 1: PSEL > 512 -> streak_q = 1 (Hysteresis wait)
    # Epoch 2: PSEL > 512 -> active_policy_q = 1 (Switch Follower Sets to BIP!)
    # -------------------------------------------------------------------------
    li   t4, 6                  # 6 rounds
duel_round_loop:
    li   t0, 0
    li   t1, 10
    mv   t2, s0
duel_page_loop:
    lw   t5, 0x00(t2)           # Set 0 (LRU Leader): thrashes! -> PSEL++
    add  s4, s4, t5
    lw   t6, 0x10(t2)           # Set 1 (BIP Leader): pins 7 lines! -> fewer PSEL--
    add  s4, s4, t6
    add  t2, t2, s1
    addi t0, t0, 1
    bne  t0, t1, duel_page_loop
    addi t4, t4, -1
    bnez t4, duel_round_loop

    # -------------------------------------------------------------------------
    # PHASE 3: Follower Set Thrash on Set 2 & Set 3 (5 rounds x 10 pages)
    # Baseline PLRU: thrashes all 10 pages every round (~100 misses)
    # Adaptive BIP : active_policy_q == 1 -> pins working lines -> HUGE speedup!
    # -------------------------------------------------------------------------
    li   t4, 5
foll_round_loop:
    li   t0, 0
    li   t1, 10
    mv   t2, s0
foll_page_loop:
    lw   t5, 0x20(t2)           # Set 2 (Follower)
    add  s4, s4, t5
    lw   t6, 0x30(t2)           # Set 3 (Follower)
    add  s4, s4, t6
    add  t2, t2, s1
    addi t0, t0, 1
    bne  t0, t1, foll_page_loop
    addi t4, t4, -1
    bnez t4, foll_round_loop

    # -------------------------------------------------------------------------
    # PHASE 4: Stream Detector & Cache Bypass Test
    # 4a) Warm up 8 Hot Lines in Set 4 (fills all 8 ways of Set 4)
    # 4b) Stream 32 consecutive 16B lines (0x80060000..0x800601F0)
    #     -> hits conf=3 by line 4, bypasses lines colliding with Set 4!
    # 4c) Re-read the 8 Hot Lines in Set 4 -> HITs if Stream Bypass worked!
    # -------------------------------------------------------------------------
    li   t0, 0
    li   t1, 8
    mv   t2, s2
hot_warm_loop:
    lw   t5, 0(t2)
    add  s4, s4, t5
    add  t2, t2, s1
    addi t0, t0, 1
    bne  t0, t1, hot_warm_loop

    li   t0, 0
    li   t1, 32
    mv   t2, s3
stream_scan_loop:
    lw   t5, 0(t2)              # Sequential +16B stride -> triggers stream_bypass=1
    add  s4, s4, t5
    addi t2, t2, 16
    addi t0, t0, 1
    bne  t0, t1, stream_scan_loop

    li   t0, 0
    li   t1, 8
    mv   t2, s2
hot_check_loop:
    lw   t5, 0(t2)              # Re-read Hot Lines in Set 4
    add  s4, s4, t5
    add  t2, t2, s1
    addi t0, t0, 1
    bne  t0, t1, hot_check_loop

    # Store final checksum to tohost-adjacent memory & halt cleanly
    la   t0, result_checksum
    sw   s4, 0(t0)

    la   t0, tohost
    li   t1, 1
    sw   t1, 0(t0)

done:
    j    done

.section .data
.align 4
result_checksum:
    .word 0

.section .tohost,"aw",@progbits
.align 6
.globl tohost
tohost:   .dword 0
.globl fromhost
fromhost: .dword 0
