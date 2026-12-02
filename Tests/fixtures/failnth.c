/* failnth - exits 1 on its Nth invocation and 0 otherwise.
   failnth <counter-file> <n>: the counter file holds the invocation count.
   For `record --repeat` failure handling tests.  */
#include <stdio.h>
#include <stdlib.h>

int
main(int argc, char **argv)
{
  if (argc != 3)
    return 2;
  int count = 0;
  FILE *f = fopen(argv[1], "r");
  if (f)
    {
      if (fscanf(f, "%d", &count) != 1)
        count = 0;
      fclose(f);
    }
  count++;
  f = fopen(argv[1], "w");
  if (!f)
    return 2;
  fprintf(f, "%d\n", count);
  fclose(f);
  return count == atoi(argv[2]) ? 1 : 0;
}
