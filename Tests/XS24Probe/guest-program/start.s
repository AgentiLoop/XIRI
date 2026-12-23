 .set noreorder
 .text
 .globl __start
 .ent __start
__start:
 lui $gp,%hi(_gp)
 addiu $gp,$gp,%lo(_gp)
 lw $a0,0($sp)
 addiu $a1,$sp,4
 sll $a2,$a0,2
 addu $a2,$a2,$a1
 addiu $a2,$a2,4
 lw $t0,%got(_environ)($gp)
 sw $a2,0($t0)
 lw $t0,%got(__Argc)($gp)
 sw $a0,0($t0)
 lw $t0,%got(__Argv)($gp)
 sw $a1,0($t0)
 li $t1,-16
 and $sp,$sp,$t1
 addiu $sp,$sp,-32
 lw $t9,%call16(main_)($gp)
 jalr $t9
 nop
 .end __start
 .bss
 .globl __Argc
 .type __Argc,@object
 .size __Argc,4
__Argc: .space 4
 .globl __Argv
 .type __Argv,@object
 .size __Argv,4
__Argv: .space 4
