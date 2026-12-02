/* SPDX-License-Identifier: GPL-3.0-or-later */
/* A static inline defined in a header, like TRChildStyle in Trellis's
   TRNode+Internal.h.  Built by clang at -O2 with DWARF 5, its two inlined
   copies interleave, so each gets a DW_AT_ranges list: binutils
   addr2line 2.44 then drops this frame and names its line after the
   caller.  */
extern int style_storage(int direction);
static inline int
child_style(int x)
{
  int s = x * 3;
  s += style_storage(x & 1);
  return s;
}
