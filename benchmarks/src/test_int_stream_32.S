.section .text.init
.globl _start
_start:
    li s1, 0x1000
    li s2, 0x80040040      # Set 4: 8 Hot lines
    li s3, 0x80060000      # Contiguous int[128] array (4B stride = 32 lines)
    li s4, 0
    li t0, 0; li t1, 8; mv t2, s2
1:  addi t3, t0, 100; sw t3, 0(t2); add t2, t2, s1; addi t0, t0, 1; bne t0, t1, 1b
    li t0, 0; li t1, 128; mv t2, s3
2:  addi t3, t0, 1; sw t3, 0(t2); addi t2, t2, 4; addi t0, t0, 1; bne t0, t1, 2b
    fence rw, rw
    li t0, 0; li t1, 8; mv t2, s2
3:  lw t5, 0(t2); add s4, s4, t5; add t2, t2, s1; addi t0, t0, 1; bne t0, t1, 3b
    li t0, 0; li t1, 128; mv t2, s3
4:  lw t5, 0(t2); add s4, s4, t5; addi t2, t2, 4; addi t0, t0, 1; bne t0, t1, 4b
    li t0, 0; li t1, 8; mv t2, s2
5:  lw t5, 0(t2); add s4, s4, t5; add t2, t2, s1; addi t0, t0, 1; bne t0, t1, 5b
    la t0, res; sw s4, 0(t0)
    la t0, tohost; li t1, 1; sw t1, 0(t0)
done: j done
.section .data
.align 4
res: .word 0
.section .tohost, "aw", @progbits
.align 6
.globl tohost
tohost: .dword 0
.globl fromhost
fromhost: .dword 0
