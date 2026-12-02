/* SPDX-License-Identifier: GPL-3.0-or-later */
static volatile unsigned value;
__attribute__((noinline)) void
line_work(void)
{
#line 101 "line-fixture.c"
  __asm__ volatile (".global pd_line_a\npd_line_a:");
  value += 17;
#line 201 "line-fixture.c"
  __asm__ volatile (".global pd_line_b\npd_line_b:");
  value *= 31;
}
int main(void) { line_work(); return 0; }

/* A caller return PC sits at the next source-line boundary. The byte just
   before it must resolve to the call-site line. NOP is portable to our
   native x86_64/aarch64 test builds. */
#line 301 "line-fixture.c"
__attribute__((noinline,used)) void pd_caller_marker(void) {
  __asm__ volatile("nop");
#line 401 "line-fixture.c"
  __asm__ volatile(".globl pd_return_pc\npd_return_pc: nop");
}
