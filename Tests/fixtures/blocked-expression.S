/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Force a real DW_CFA_def_cfa_expression, on an isolated metadata page. */
.text
.globl pd_expression_frame
.type pd_expression_frame,@function
pd_expression_frame:
.cfi_startproc
pushq %rbp
.cfi_def_cfa_offset 16
.cfi_offset %rbp,-16
movq %rsp,%rbp
/* CFA = DW_OP_breg6 (RBP) +16, encoded in two expression bytes. */
.cfi_escape 0x0f, 0x02, 0x76, 0x10
call *%rdi
leave
.cfi_def_cfa %rsp,8
ret
.cfi_endproc
.size pd_expression_frame,.-pd_expression_frame
.section .eh_frame,"a",@progbits
.balign 4096
.section .note.GNU-stack,"",@progbits
