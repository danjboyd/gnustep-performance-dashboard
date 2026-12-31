# Local issue draft: Windows thrown-object lifetime

Repository: https://github.com/gnustep/libobjc2

Proposed title: **MSYS2 clang64: manually owned thrown objects remain undeallocated after catches and joins on v2.3 and master**

Status: local review draft. The proposed body has been filed for review; no
upstream post or code submission has been made. The prose below is the proposed report; the illustration is kept in
`Tests/standalone/exception-lifetime-mrc.m` for local review, not attached to an
upstream report without a separate decision.

## Proposed report

A standalone manual-retain/release illustration observes thrown root-class
objects and their owned payloads still undeallocated after catch scopes,
balanced allocation owners, autorelease pools, caller frames and joined worker
threads have ended on MSYS2 clang64. It links libobjc, libc++, pthreads and
platform libraries, with no Foundation or application/test-framework link.
The same illustration deallocates all observed objects and payloads on Linux
x86_64 and aarch64. This reports a bounded lifetime difference, not a claim
that the objects can never be released or that a particular component causes it.

### Tested versions and environment

On 2026-12-31, the Windows observation reproduced with:

- MSYS2 packaged libobjc2 **2.3-1**;
- an unmodified source build of **v2.3**, commit
  `e877e782fb965c4e870d2ecf6aff58dddc6290ae`;
- an unmodified source build of **master**, commit
  `82affec66250e86bb204b41e1bf9a6a6aecbf022`.

The compiler was MSYS2 Clang **23.1.8** (package 23.1.8-2), targeting
`x86_64-w64-windows-gnu`, with GNUstep 2.0 ABI, Objective-C exceptions,
optimization and manual reference counting; ARC was explicitly disabled.
The C++ runtime packages were libc++ / libc++-runtime **23.1.8-1** and
winpthreads **14.0.0.r861.g1ab7bf398-1**. The fresh runtimes were configured
Release, strict Apple compatibility ON, tests OFF, versioned DLL name and
MinGW-compatible exception handling, each in a separate temporary prefix.
Their source trees remained clean before and after building. Nothing replaced
the packaged runtime or modified upstream source.

Each executable ran beside its intended DLL. Both the class-lookup and retain
function providers resolved to that prefix's `libobjc-4.6.dll`. The loaded DLL
hashes were checked against the collected binaries:

| Runtime | Loaded DLL SHA256 |
|---|---|
| MSYS2 2.3-1 | `5c5a123b0fd54b3079abe1903b1b0ac6c254144ba59dc05a548a51d78590e996` |
| Source v2.3 | `caaf159ace075642bb010547436f993fe131372ffaf60d2e66a2e2b3a497b68d` |
| Source master | `0ae803282dd2c99634b2689181b275dc0f665cfec95fce00c413add7892fa92d` |

The executable import tables contain libobjc, libwinpthread, libc++ and
Windows/CRT imports; there is no Foundation, Performance Dashboard or
unit-test-framework dependency. Foundation was installed in the environment
for other checks but is not a link input to this illustration.

### Illustration and observation

The illustration defines a small independent root class using the runtime's
allocation, retain, release, autorelease and disposal APIs. A thrown subclass
owns one separately counted payload and releases it from its deallocator.
It uses no ARC, properties, weak references, object literals or dot syntax.
Only plain counter values are observed, so the measurement adds no retained
object observer.

In the simplest case, allocate the root-class subclass with one manual owner,
throw it directly, catch it with a typed catch, confirm its payload is valid,
then release the allocation owner exactly once. The exception helper returns;
its pools and caller's pool are drained before the final counters are read.
The autoreleased-factory variants give back the allocation owner at pool
drain instead, without an additional manual release.

Eight cases are measured: a directly thrown owned object, one rethrow, two
rethrows, a generic-id catch, an autoreleased factory object, an owned rethrow
on a worker, a subsequent directly thrown owned object, and an autoreleased
factory object on another worker. Both workers are joined before the parent
observes their final counters. A ninth, unthrown object/payload pair is the
manual-ownership control.

| Platform/runtime | Eight thrown objects and payloads, final deallocation count per pair | Unthrown control |
|---|---|---|
| Windows packaged 2.3-1 | 0 for each object and payload | 1 each |
| Windows fresh source v2.3 | 0 for each object and payload | 1 each |
| Windows fresh source master | 0 for each object and payload | 1 each |
| Linux x86_64 selected v2.3 SDK | 1 for each object and payload | 1 each |
| Linux aarch64 selected v2.3 SDK | 1 for each object and payload | 1 each |

Every catch verified its live object/payload. Both pthread creation and join
calls returned zero; the worker pools had ended before the parent observations.
All control-validity checks passed. No assertion was weakened to turn a
retention observation into a lifetime pass: execution success means the
illustration's controls were valid, while deallocation counts are its result.
Linux used Clang 18.1.3. Those controls do not isolate compiler, C++ runtime or
operating-system differences.

The expected lifetime is that temporary ownership needed for throwing and
catching ends once catches, manual allocation owners and relevant pools have
ended. The illustration excludes Foundation-specific object behavior and
application/test-framework ownership; it does not identify the retaining
implementation component or prove permanent retention. No fix is suggested.

### Prior reports and package review

Related history reviewed includes the open, unmerged
[PR #138](https://github.com/gnustep/libobjc2/pull/138), which discusses ARC and
Objective-C++ exception tests and historical Windows/SEH failures; closed
[issue #222](https://github.com/gnustep/libobjc2/issues/222), an older access
violation with comments describing Clang fixes; merged MinGW work in
[PR #267](https://github.com/gnustep/libobjc2/pull/267) and
[PR #278](https://github.com/gnustep/libobjc2/pull/278); and closed, unmerged
[PR #279](https://github.com/gnustep/libobjc2/pull/279). This plain Objective-C
manual-ownership illustration has no crash and does not establish the same
cause as those reports. Searches of open/closed issues and PRs, and the
exception-file history through the tested master, did not establish an exact
duplicate; this is not a guarantee that no differently worded report exists.

The inspected MSYS2 2.3-1 recipe uses the v2.3 archive plus upstream commit
`0e027650d960626b2119efabaebde20bb003a3db`, removing its CI-workflow hunk so the
remaining change is in `Test/FastPathAlloc.m`. No exception-runtime patch is
declared there. The fresh unmodified source observations do not depend on
that test patch. This is recipe inspection, not a bitwise reconstruction of
the packaged DLL.

### Evidence and portability

Execution and provider/build evidence was collected in Performance Dashboard
CI run **53021017823**, source revision
`0303222739349500417be3d44e8d5e5e8b0b0ff3`. The local review packet includes the
full logs, binary hashes, import tables, controls and source identities.
The illustration's canonical LF SHA256 is
`c20be04d7d4bca343328a7de804fb2955d77b4598c972d8da6c019cd1a3064f5`;
Windows checkout CRLF SHA256 is
`f09663bde721fda279183f2e5babe519f5468636709b0ec88e3557ae9b317d20`.
Line-ending conversion was verified against the committed source.

The exact project GCC syntax checker passes this illustration with GCC
**13.3.0**, including its rejecting-canary check. GCC's warning for an
intentionally standalone root class is marked locally around that root
class only; all other checker diagnostics remain enabled. This is a
syntax-only compatibility result, **not GCC execution of the lifetime test**.
The executables above were built and run with Clang.

No patch or suggested runtime fix accompanies this report. The illustration
(about 230 lines, a single .m file, written as an illustration of the problem
and not as a proposed change) is available on request.

Investigated, reproduced and written up with AI assistance (OpenAI Codex, reviewed by Anthropic Claude).

## Local policy and review notes (not part of proposed upstream body)

**Upstream policy:** reviewed [our policy](../upstream-policy.md), GNUstep's
[POLICY_AI.md](https://github.com/gnustep/apps-gorm/blob/master/POLICY_AI.md)
(previously inspected blob `99564c1f2631992f3eef00d02bc7c2472bbf0708`), and the
libobjc2 repository at the tested master. No CONTRIBUTING, CLA, code-of-conduct
or issue-template file was found in that inspected tree. The project policy
requires libobjc2 reports only, no code of ours, current-master reproduction,
a GCC-clean local illustration, a truthful AI disclosure and Daniel's exact
review before any upstream send. These runs close the previous ARC/GCC and
Foundation-link gaps. They do not replace Daniel's review or approval.

The lead owns issue triage and any `upstream.propose`. No proposal or contact
has been made by this agent. Do not send this local review section or the
illustration/source packet as the proposed issue body. No runtime patch,
contributor sign-off or claim that Daniel tested it is included.
