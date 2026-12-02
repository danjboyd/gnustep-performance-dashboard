/* SPDX-License-Identifier: GPL-3.0-or-later */
/* alloc-tail - an allocation whose call is the last instruction of its
   function (x86_64).  pd_tail_alloc ends with `call malloc`; the return
   address is therefore the first byte of the next function, pd_after_tail,
   where execution legitimately continues and returns to the caller.  A
   profiler that symbolizes the allocating frame at its return address names
   pd_after_tail; the allocation belongs to pd_tail_alloc.  */
#include <stdio.h>
#include <stdlib.h>

void *pd_tail_box;
extern void pd_tail_alloc(void);

#if defined(__x86_64__)
__asm__(
  ".text\n"
  ".globl pd_tail_alloc\n"
  ".type pd_tail_alloc,@function\n"
  "pd_tail_alloc:\n"
  "  .cfi_startproc\n"
  "  sub $8, %rsp\n"
  "  .cfi_adjust_cfa_offset 8\n"
  "  mov $96, %edi\n"
  "  call malloc@PLT\n"
  "  .cfi_endproc\n"
  ".size pd_tail_alloc, .-pd_tail_alloc\n"
  ".globl pd_after_tail\n"
  ".type pd_after_tail,@function\n"
  "pd_after_tail:\n"
  "  .cfi_startproc\n"
  "  .cfi_def_cfa_offset 16\n"
  "  mov %rax, pd_tail_box(%rip)\n"
  "  add $8, %rsp\n"
  "  .cfi_adjust_cfa_offset -8\n"
  "  ret\n"
  "  .cfi_endproc\n"
  ".size pd_after_tail, .-pd_after_tail\n");
#else
void pd_tail_alloc(void) { pd_tail_box = malloc(96); }
#endif

int
main(void)
{
  pd_tail_alloc();
  printf("tail box %p\n", pd_tail_box);
  return pd_tail_box == NULL;
}
