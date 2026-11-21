/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Deny only process_vm_readv in this process and its exec child. No privilege
   escalation: no_new_privs is required before installing the test filter. */
#include <errno.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <stddef.h>
#include <stdlib.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <unistd.h>
int
main(int argc, char **argv)
{
  if (argc < 4) return 2;
  struct sock_filter instructions[] = {
    BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_process_vm_readv, 0, 1),
    BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM),
    BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW)
  };
  struct sock_fprog filter = { sizeof(instructions) / sizeof(instructions[0]), instructions };
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0)
      || prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &filter)) return 3;
  if (argv[1][0] && setenv("LD_PRELOAD", argv[1], 1)) return 4;
  execv(argv[2], argv + 2);
  return 5;
}
