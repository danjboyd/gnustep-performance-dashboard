/* SPDX-License-Identifier: GPL-3.0-or-later */
static volatile unsigned values[16];
__attribute__((always_inline)) static inline unsigned
forced_inline_accessor(unsigned index)
{
#line 301 "inline-fixture.c"
  __asm__ volatile (".global pd_inline_leaf\npd_inline_leaf:");
  return values[index & 15] + 1;
}
__attribute__((always_inline)) static inline unsigned
inline_middle(unsigned index)
{
#line 401 "inline-fixture.c"
  return forced_inline_accessor(index) * 17;
}
__attribute__((noinline)) unsigned
real_caller(unsigned index)
{
#line 501 "inline-fixture.c"
  unsigned result = inline_middle(index);
  __asm__ volatile (".global pd_outer_leaf\npd_outer_leaf:");
  return result + values[0];
}
int main(void) { return real_caller(3) == 0; }
