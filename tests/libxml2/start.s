@ Where the image starts: ARM, which is how a guest is entered, and then the
@ program, which is Thumb. There is no C library startup to link against.
.text
.syntax unified
.globl _main
.align 2
.arm
_main:
    push {r7, lr}
    blx _guest_main
    mov r0, #0
    pop {r7, pc}
