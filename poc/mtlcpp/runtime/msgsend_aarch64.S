// objc_msgSend for metal-cpp on Linux arm64. metal-cpp casts objc_msgSend to the exact function
// type of each message, so arguments arrive per AAPCS64 with no type information. Save every
// argument register (x0-x8, q0-q7) and the address of the stack-passed arguments into an
// mtlcpp_regs block, let mtlcpp_dispatch decode them with the signature table and write the
// result back into the block, then return it in x0/x1 and q0-q3.

    .text
    .p2align 2

    .globl objc_msgSend
    .type  objc_msgSend, %function
objc_msgSend:
    mov     x9, #0
    b       1f
    .size  objc_msgSend, .-objc_msgSend

    .globl objc_msgSend_stret
    .type  objc_msgSend_stret, %function
objc_msgSend_stret:
    mov     x9, #1
    b       1f
    .size  objc_msgSend_stret, .-objc_msgSend_stret

    // Floating-point results never use this entry on arm64; it exists because the headers name it.
    .globl objc_msgSend_fpret
    .type  objc_msgSend_fpret, %function
objc_msgSend_fpret:
    mov     x9, #0
    b       1f
    .size  objc_msgSend_fpret, .-objc_msgSend_fpret

1:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    sub     sp, sp, #224                // sizeof(mtlcpp_regs)
    stp     x0, x1, [sp, #0]
    stp     x2, x3, [sp, #16]
    stp     x4, x5, [sp, #32]
    stp     x6, x7, [sp, #48]
    stp     x8, x9, [sp, #64]           // x[8], stret
    stp     q0, q1, [sp, #80]
    stp     q2, q3, [sp, #112]
    stp     q4, q5, [sp, #144]
    stp     q6, q7, [sp, #176]
    add     x10, x29, #16               // caller's outgoing stack arguments
    str     x10, [sp, #208]
    mov     x0, sp
    bl      mtlcpp_dispatch
    ldp     x0, x1, [sp, #0]
    ldp     q0, q1, [sp, #80]
    ldp     q2, q3, [sp, #112]
    mov     sp, x29
    ldp     x29, x30, [sp], #16
    ret

    .section .note.GNU-stack,"",%progbits
