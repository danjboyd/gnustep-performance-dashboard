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
