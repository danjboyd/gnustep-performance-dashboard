/* dynsym-only - a hot unexported function inside a shared library, for
   naming frames from .dynsym alone.  Built twice by the suite: as
   libdynsymfix.so (unstripped) and stripped of .symtab, then driven by a
   tiny main (DYNSYM_MAIN).  Synthetic data only.  */
#include <stdlib.h>

#ifndef DYNSYM_MAIN
static volatile unsigned long sink;

/* Built with -fno-toplevel-reorder, so this export precedes hidden_spin. */
__attribute__((visibility("default"), noinline)) void
dyn_first(void)
{
  sink++;
}

__attribute__((noinline)) static unsigned long
hidden_spin(unsigned long n)
{
  unsigned long x = 1;
  for (unsigned long i = 0; i < n; i++)
    x = x * 6364136223846793005ul + i;
  return x;
}

__attribute__((visibility("default"))) void
dyn_entry(unsigned long n)
{
  sink += hidden_spin(n);
}
#else
void dyn_entry(unsigned long n);

int
main(int argc, char **argv)
{
  unsigned long rounds = argc > 1 ? strtoul(argv[1], NULL, 10) : 400;
  for (unsigned long r = 0; r < rounds; r++)
    dyn_entry(1000000);
  return 0;
}
#endif
