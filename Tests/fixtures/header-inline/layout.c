/* SPDX-License-Identifier: GPL-3.0-or-later */
#include "style.h"
static inline int
layout_flex(int x)
{
  return child_style(x) + child_style(x + 1);
}
__attribute__((noinline)) int
layout_node(int x)
{
  return layout_flex(x) * 2;
}
int main(int argc, char **argv) { (void)argv; return layout_node(argc) & 1; }
