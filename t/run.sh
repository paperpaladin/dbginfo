#!/bin/sh
# Oracle harness. readelf is the authority; we compare extracted facts, never
# raw text, because the two output formats have nothing in common.
#
# Checks per test binary:
#   cu_names   - the DW_AT_name of every compilation unit
#   die_shape  - the ordered list of (depth, DW_TAG_*) over the whole DIE tree
#   die_names  - the multiset of (DW_TAG_*, DW_AT_name) over the whole DIE tree
#   line_rows  - the multiset of (file, line, address) from the line program
#   line_stmt  - the is_stmt flag per row (end_sequence rows excluded, see below)
#   abbrev     - every abbreviation declaration in .debug_abbrev, in order:
#                table offset, code, tag, has-children, and the (attribute,
#                form, implicit_const) list
# Then a robustness sweep: truncations, byte corruption, and non-ELF input must
# exit cleanly rather than crash, hang, or read out of bounds.
set -u

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
DD=${DD:-$root/dbginfo}
work=$(mktemp -d)
# Every diagnostic this program prints, collected from every invocation below,
# so that the set of error paths the suite actually executes can be compared
# against the set the source contains. sqlr found 40 of its 68 error paths
# compiled, reachable and never once run by 11,982 invocations; nothing here
# read our stderr at all.
diag="$work/diag.log"
trap 'rm -rf "$work"' EXIT HUP INT TERM

# Two pass counters, because part of the corpus is whatever this machine
# happens to have installed and part of it is built here from source in this
# file. g++, clang, gcc's -gdwarf64 and the wild binary found under /usr/bin
# are all host state: on a machine with none of them the suite used to print a
# smaller number with nothing to say that it had. That is the defect classv and
# zstdf both had, and the repair that worked there is this one. The headline is
# the figure a fresh clone reproduces anywhere gcc exists; the host's own
# contribution prints on a line of its own.
#
# Failures are NOT split. A host input that disagrees with readelf is a
# failure of this program and belongs in the headline, red where anyone can
# see it.
pass=0
fail=0
hpass=0
hfail=0
corerng=0        # address ranges readelf found in the fixtures built here
agree=0          # core checks that compared a fact of ours against readelf's
hagree=0         # the same, for the host inputs
host_now=0        # set while a host-dependent input is being checked
# The figure a clone reproduces, written down so the two counters can be gated
# against each other. 6 core fixtures x 22 checks, plus 5 for abbrevsyn, plus 4
# for the two nested-base fixtures, plus 6 robustness checks, plus 4 harness self-checks, plus the self-run against a
# mute tool, plus the host and agreement totals, plus this check itself. If a host input's passes ever leak
# into the core counter, or a check is added to a core fixture without the
# arithmetic being redone, this goes red.
core_expected=266
ok()   { if [ "$host_now" -eq 1 ]; then hpass=$((hpass+1)); else pass=$((pass+1)); fi
         printf 'ok   %s\n' "$*"; }
bad()  { fail=$((fail+1))
         if [ "$host_now" -eq 1 ]; then hfail=$((hfail+1)); fi
         printf 'FAIL %s\n' "$*"; }

: > "$diag"
export DBGINFO_DIAG="$diag"
[ -x "$DD" ] || { echo "no dbginfo binary at $DD (run make)"; exit 1; }
command -v readelf >/dev/null || { echo "readelf not found; no oracle"; exit 1; }

# ---------------------------------------------------------------- fixtures
mkdir -p "$work/src"
cat > "$work/src/pt.h" <<'EOF'
struct Pt { int x, y; };
static inline int pt_sum(struct Pt p) { return p.x + p.y; }
EOF
cat > "$work/src/lib.c" <<'EOF'
#include "pt.h"
int helper(struct Pt *p, double d) { return pt_sum(*p) + (int)d; }
EOF
cat > "$work/src/main.c" <<'EOF'
#include "pt.h"
extern int helper(struct Pt *, double);
enum Colour { RED, GREEN, BLUE };
typedef struct Pt Point;
union U { long l; char c[8]; };
static const char *msg = "hello";
int arr[4] = { 1, 2, 3, 4 };
unsigned long long big = 1ULL << 40;
static int bump(int *p) { return ++*p; }
int main(void)
{
	Point p = { 1, 2 };
	enum Colour c = BLUE;
	union U u = { .l = 7 };
	int n = 0;
	for (int i = 0; i < 3; i++)
		n += bump(&i) + arr[i];
	return helper(&p, 2.5) + c + (int)u.c[0] + (int)msg[0] + n + (int)big;
}
EOF
cat > "$work/src/tiny.c" <<'EOF'
int main(void) { return 0; }
EOF

# build is always called as `add "$(build ...)"`, and command substitution
# runs in a SUBSHELL -- so `fail=$((fail+1))` here incremented a copy and was
# discarded. A compiler that could not build a fixture printed FAIL to stderr
# and the suite exited 0 with that producer silently untested, its name
# missing from $bins and skipped by the `[ -n "$b" ] || continue` below.
#
# The filesystem crosses the subshell boundary, so the failure is recorded
# there and the parent checks it after all the builds.
: > "$work/build.failures"

build() {   # build NAME CC FLAGS...
	name=$1; shift
	if "$@" -o "$work/$name" 2>"$work/$name.cc.log"; then
		echo "$name"
	else
		printf 'FAIL could not build %s:\n' "$name" >&2
		sed 's/^/    /' "$work/$name.cc.log" >&2
		echo "$name" >> "$work/build.failures"
	fi
}

bins=""
hostbins=""
add()  { bins="$bins $1"; }
hadd() { hostbins="$hostbins $1"; }
S="$work/src"
add "$(build g5     gcc -g        -O0 "$S/main.c" "$S/lib.c")"
add "$(build g4     gcc -gdwarf-4 -O0 "$S/main.c" "$S/lib.c")"
add "$(build g5opt  gcc -g        -O2 "$S/main.c" "$S/lib.c")"
add "$(build g4opt  gcc -gdwarf-4 -O2 "$S/main.c" "$S/lib.c")"
add "$(build g3     gcc -gdwarf-3 -O0 "$S/main.c" "$S/lib.c")"
add "$(build tiny   gcc -g        -O0 "$S/tiny.c")"
# -gdwarf64 (gcc 11+) is the only easy way to get 64-bit DWARF, where every
# unit length and section offset widens to 8 bytes. Skip it if gcc is older.
if gcc -gdwarf64 -c -o /dev/null -x c /dev/null 2>/dev/null; then
	hadd "$(build d64 gcc -g -gdwarf64 -O0 "$S/main.c" "$S/lib.c")"
else
	printf 'SKIP this gcc has no -gdwarf64, so 64-bit DWARF is untested here\n'
fi
if command -v g++ >/dev/null; then
	# C++ is the stress case: ~1200 named DIEs, templates, namespaces,
	# inheritance, DW_AT_specification, and a line table spanning headers.
	cat > "$work/src/cls.cpp" <<'CPP'
#include <string>
#include <vector>
namespace N { template <class T> struct Box { T v; T get() const { return v; } }; }
struct Base { virtual ~Base() {} virtual int f() { return 1; } };
struct Der : Base { int f() override { return 2; } };
int main()
{
	N::Box<int> b{3};
	std::vector<int> v{1, 2};
	std::string s = "x";
	Der d;
	return b.get() + v[0] + (int)s.size() + d.f();
}
CPP
	hadd "$(build cpp5 g++ -g -O0 "$S/cls.cpp")"
else
	printf 'SKIP no g++, so templates, namespaces and DW_AT_specification are\n'
	printf '     untested here\n'
fi
if command -v clang >/dev/null; then
	# clang is worth a row of its own: it is the producer that actually uses
	# DW_FORM_strx*/addrx*, which gcc only emits for split DWARF.
	hadd "$(build c5 clang -g -O0 "$S/main.c" "$S/lib.c")"
else
	printf 'SKIP no clang, so DW_FORM_strx/addrx, the str_offsets_base\n'
	printf '     prescan and DW_LNCT_MD5 in the file table are untested\n'
	printf '     here: gcc emits none of them\n'
fi

# A hand-assembled .debug_abbrev, and nothing else in the file.
#
# gcc and clang both number their abbreviation codes 1..n in declaration
# order, so on compiler output "the code we read" and "the index of this
# declaration" are the same number and a reader that printed the index would
# agree with readelf everywhere. Mutating the printed code to the loop index
# survived the whole suite until this fixture existed. DWARF puts no such
# requirement on a producer: the codes here are 5 then 2.
#
# It is also the only place the unknown-code paths are reached without the
# wild binary, which is whatever the machine happens to ship: an attribute in
# the vendor range, a tag in the vendor range, a form that is simply not
# allocated, and a negative DW_FORM_implicit_const. Assembling the bytes is
# the only way to get them, since no compiler emits a code it has no name for.
cat > "$work/src/abbrev.s" <<'ASM'
	.section	.debug_abbrev,"",@progbits
	.uleb128 5		/* code 5, declared first */
	.uleb128 0x11		/* DW_TAG_compile_unit */
	.byte	1		/* has children */
	.uleb128 0x03		/* DW_AT_name */
	.uleb128 0x08		/* DW_FORM_string */
	.uleb128 0x3f01		/* vendor attribute, named by neither tool */
	.uleb128 0x0b		/* DW_FORM_data1 */
	.uleb128 0x3e		/* DW_AT_encoding */
	.uleb128 0x21		/* DW_FORM_implicit_const */
	.sleb128 -3		/* ... with a negative value */
	.uleb128 0
	.uleb128 0
	/* code 2 again, padded to 25 bytes: a run of 0x80 continuation bytes
	 * carrying no payload is a legal if pointless ULEB128, and readelf
	 * reads it. dbginfo had a ceiling at nineteen bytes and refused the
	 * whole table. */
	.byte 0x82,0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x80
	.byte 0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x80,0x80
	.byte 0x00
	.uleb128 0x4201		/* vendor tag */
	.byte	0		/* no children */
	.uleb128 0x49		/* DW_AT_type */
	.uleb128 0x13		/* DW_FORM_ref4 */
	.uleb128 0x66		/* DW_AT_elemental */
	.uleb128 0x2e		/* unallocated form */
	.uleb128 0
	.uleb128 0
	.byte	0		/* end of table */
ASM
abbrev_only=$(build abbrevsyn gcc -c "$S/abbrev.s")

# A second hand-assembled fixture, for a unit-level attribute carried by a
# DIE that is not the unit's root.
#
# DW_AT_str_offsets_base describes the unit: every DW_FORM_strx index in it is
# an offset from that base. DWARF5 puts it on the root DIE and no compiler
# emits a second one, so nothing in the corpus can say what happens when one
# turns up deeper in the tree, and we were resolving indexed strings through
# whichever base the walk had last passed. readelf scans the unit, warns, and
# uses the LAST base declared anywhere in it for every DIE including the ones
# before the declaration. That is a rule attached to a location, run instead
# wherever the attribute code appeared, which is what classv was found doing
# at all four of its attribute-table levels.
#
# Two copies with the pair of base values reversed, because a reader that took
# the innermost base rather than the last one agrees with the first fixture and
# not the second: 8 then 12 must resolve index 0 to "beta" everywhere, 12 then
# 8 to "alpha" everywhere.
cat > "$S/base.in" <<'ASM'
	.section	.debug_str,"MS",@progbits,1
.Lalpha: .asciz "alpha"
.Lbeta:  .asciz "beta"
.Lgamma: .asciz "gamma"

	.section	.debug_str_offsets,"",@progbits
	.long	16			/* unit_length */
	.short	5			/* version */
	.short	0			/* padding */
	.long	.Lalpha - .debug_str	/* [0] at offset 8 */
	.long	.Lbeta  - .debug_str	/* [1] at offset 12 */
	.long	.Lgamma - .debug_str	/* [2] at offset 16 */

	.section	.debug_abbrev,"",@progbits
	.uleb128 1
	.uleb128 0x11		/* DW_TAG_compile_unit */
	.byte	1
	.uleb128 0x03		/* DW_AT_name */
	.uleb128 0x25		/* DW_FORM_strx1 */
	.uleb128 0x72		/* DW_AT_str_offsets_base */
	.uleb128 0x17		/* DW_FORM_sec_offset */
	.uleb128 0
	.uleb128 0
	.uleb128 2
	.uleb128 0x13		/* DW_TAG_structure_type */
	.byte	1
	.uleb128 0x03
	.uleb128 0x25
	.uleb128 0x72		/* the unit's attribute, on a nested DIE */
	.uleb128 0x17
	.uleb128 0
	.uleb128 0
	.uleb128 3
	.uleb128 0x34		/* DW_TAG_variable */
	.byte	0
	.uleb128 0x03
	.uleb128 0x25
	.uleb128 0
	.uleb128 0
	.byte	0

	.section	.debug_info,"",@progbits
	.long	.Lcu_end - .Lcu_start
.Lcu_start:
	.short	5		/* version */
	.byte	1		/* DW_UT_compile */
	.byte	8		/* address_size */
	.long	0		/* debug_abbrev_offset */
	.uleb128 1		/* root */
	.byte	0		/*   DW_AT_name = strx1 0 */
	.long	@ROOT@		/*   DW_AT_str_offsets_base */
	.uleb128 2		/* nested structure_type */
	.byte	0		/*   DW_AT_name = strx1 0 */
	.long	@NEST@		/*   a second DW_AT_str_offsets_base */
	.uleb128 3		/* its child */
	.byte	0		/*   DW_AT_name = strx1 0 */
	.uleb128 0		/* end of the structure_type's children */
	.uleb128 0		/* end of the root's children */
.Lcu_end:
ASM
gen_base() {   # gen_base NAME ROOTBASE NESTEDBASE
	sed -e "s/@ROOT@/$2/" -e "s/@NEST@/$3/" "$S/base.in" > "$S/$1.s"
	build "$1" gcc -c "$S/$1.s"
}
basesyn=$(gen_base basesyn 8 12)
basesyn_rev=$(gen_base basesyn_rev 12 8)

# A third hand-assembled fixture, for DW_FORM_ref_addr.
#
# ref_check resolves a CU-relative reference against the index of DIE offsets
# the prescan builds, and DW_FORM_ref_addr is section-relative and gets no such
# check. That asymmetry was worth looking at as a fix that did not travel, and
# the measurement says otherwise: readelf prints a ref_addr of 0x7fffffff in a
# 45-byte section as <0x7fffffff> and exits 0, so naming it unresolved would be
# us disagreeing with the oracle rather than catching anything.
#
# What was wrong is that no fixture built here contained a ref_addr at all. gcc
# emits it only across CUs and neither multi-CU fixture here has a cross-unit
# reference, so the form was reached by the wild binary alone, which is
# whatever third-party file this machine ships. That is coverage arriving with
# the machine, and it is what this fixture replaces: one reference that lands
# on a DIE and one that points past the end of the section, both of which both
# tools have to print the same way.
cat > "$S/ref.s" <<'ASM'
	.section	.debug_abbrev,"",@progbits
	.uleb128 1
	.uleb128 0x11		/* DW_TAG_compile_unit */
	.byte	1
	.uleb128 0x03		/* DW_AT_name */
	.uleb128 0x08		/* DW_FORM_string */
	.uleb128 0
	.uleb128 0
	.uleb128 2
	.uleb128 0x34		/* DW_TAG_variable */
	.byte	0
	.uleb128 0x03
	.uleb128 0x08
	.uleb128 0x49		/* DW_AT_type */
	.uleb128 0x10		/* DW_FORM_ref_addr, section-relative */
	.uleb128 0
	.uleb128 0
	.uleb128 3
	.uleb128 0x24		/* DW_TAG_base_type */
	.byte	0
	.uleb128 0x03
	.uleb128 0x08
	.uleb128 0
	.uleb128 0
	.byte	0

	.section	.debug_info,"",@progbits
	.long	.Lrcu_end - .Lrcu_start
.Lrcu_start:
	.short	5		/* version */
	.byte	1		/* DW_UT_compile */
	.byte	8		/* address_size */
	.long	0		/* debug_abbrev_offset */
	.uleb128 1
	.asciz	"refsyn"
	.uleb128 2
	.asciz	"good"
	.long	.Lrbase - .debug_info	/* resolves to the base_type below */
	.uleb128 2
	.asciz	"bad"
	.long	0x7fffffff		/* past the end of the section */
.Lrbase:
	.uleb128 3
	.asciz	"int"
	.uleb128 0
.Lrcu_end:
ASM
refsyn=$(build refsyn gcc -c "$S/ref.s")

# ---------------------------------------------------------------- extractor
cat > "$work/cmp.py" <<'PY'
import os, re, subprocess, sys
from collections import Counter

elf = sys.argv[1]
name = sys.argv[2]
dd = sys.argv[3]
# "abbrev" restricts the run to the .debug_abbrev comparison, for a fixture
# that is nothing but a hand-assembled abbrev section.
only_abbrev = len(sys.argv) > 4 and sys.argv[4] == "abbrev"

# The subject's stderr was discarded here. It is appended to the diagnostic
# log instead, so a refusal printed during an ordinary comparison counts as an
# error path the suite reached.
diaglog = os.environ.get("DBGINFO_DIAG")

def run(cmd):
    p = subprocess.run(cmd, capture_output=True, text=True)
    if diaglog and p.stderr:
        with open(diaglog, "a") as f:
            f.write(p.stderr)
    return p.stdout, p.returncode

# The oracle's own exit status and stderr were both discarded here. A readelf
# that printed the correct answer and then died -- a wrapper calling the real
# one and then exiting 1 with a message on stderr -- scored 11 of 11 passes on
# every fixture, because the only thing read was stdout. Measured, not
# reasoned about: that is the same defect gitobj had in its 1498-object sweep.
#
# Every readelf invocation goes through here now, the faults are collected, and
# oracle_clean reports them as a check of its own. It is a claim about the
# authority rather than about DWARF, so it is counted separately from the
# comparisons it guards.
oracle_faults = []
oracle_runs = 0

def oracle(args):
    global oracle_runs
    p = subprocess.run(["readelf"] + args + [elf], capture_output=True, text=True)
    oracle_runs += 1
    err = p.stderr.strip()
    if p.returncode != 0 or err:
        oracle_faults.append("readelf %s exited %d%s" % (
            " ".join(args), p.returncode,
            (", stderr: " + err.splitlines()[0]) if err else ""))
    return p.stdout

# ---- the ELF section header table, from both tools
#
# --sections is one of the four things the contract says this program prints
# and nothing compared it to anything. The oracle is readelf -S -W, which the
# sweeps in this file already use for their own purposes.
#
# Index, name and sh_size. The type and the flags are left out because readelf
# renders them as names and letters (NOBITS, "WA") and we print the raw
# numbers, so comparing them would need a table of binutils spellings on this
# side, most of whose entries no fixture would reach. Said in the README
# rather than guessed at.
#
# It disagreed on the first run: readelf has .bss at 8 bytes and we printed 0.
# sh_size as declared and the bytes of the file a section occupies are
# different numbers for SHT_NOBITS and for a truncated header, and --sections
# was printing the second under the name of the first.
def readelf_sections():
    out = oracle(["-S", "-W"])
    recs = []
    for ln in out.splitlines():
        m = re.match(r"\s*\[\s*(\d+)\]\s(.*?)\s+(\S+)\s+([0-9a-f]{16})"
                     r"\s+([0-9a-f]+)\s+([0-9a-f]+)\s", ln)
        if m:
            recs.append("[%d] %s size=%d"
                        % (int(m.group(1)), m.group(2), int(m.group(6), 16)))
    return recs

def mine_sections():
    out, rc = run([dd, "--sections", elf])
    recs = []
    for ln in out.splitlines():
        m = re.match(r"\s*\[\s*(\d+)\]\s+(.*?)\s*type=0x([0-9a-f]+)"
                     r"\s+flags=0x([0-9a-f]+)\s+size=(\d+)\s*$", ln)
        if m:
            recs.append("[%d] %s size=%d"
                        % (int(m.group(1)), m.group(2), int(m.group(5))))
    return recs, rc

# ---- readelf --debug-dump=Ranges
# At -O2 a function's code is discontiguous and DW_AT_ranges replaces
# DW_AT_low_pc/high_pc, so the offset alone says nothing about where the
# function lives. readelf dumps the whole section as a table of resolved
# absolute addresses; we print the expanded list beside each DW_AT_ranges
# value. What is compared is the multiset of (begin, end) pairs.
#
# The base-address and end-of-list lines are not pairs and are skipped on both
# sides: readelf prints "(base address)" where the second column is the only
# address, and an empty range gets a "(start == end)" suffix which is a remark
# rather than a third field.
def readelf_ranges():
    out = oracle(["--debug-dump=Ranges"])
    recs = []
    for ln in out.splitlines():
        m = re.match(r"\s*[0-9a-f]{8} ([0-9a-f]+) ([0-9a-f]+)\s*(\(start"
                     r" == end\))?\s*$", ln)
        if m:
            recs.append("0x%x-0x%x" % (int(m.group(1), 16),
                                       int(m.group(2), 16)))
    return sorted(recs)

def mine_ranges():
    out, rc = run([dd, "--info", elf])
    recs = []
    for ln in out.splitlines():
        if "DW_AT_ranges" not in ln:
            continue
        for a_, b_ in re.findall(r"\[0x([0-9a-f]+)-0x([0-9a-f]+)\]", ln):
            recs.append("0x%x-0x%x" % (int(a_, 16), int(b_, 16)))
    return sorted(recs), rc

# ---- readelf --debug-dump=info
# binutils still prints the DWARF3-era short spellings for two tags. That is a
# naming difference between two renderers of the same byte, not a disagreement
# about a fact, so normalise it and keep comparing the facts.
TAG_ALIAS = {
    "DW_TAG_template_type_param": "DW_TAG_template_type_parameter",
    "DW_TAG_template_value_param": "DW_TAG_template_value_parameter",
}

# The DIE tree, as the ordered list of (depth, tag) both tools print. A
# pre-order walk plus a depth per node determines the tree exactly, so this is
# the shape and not a summary of it.
#
# die_names below compares a MULTISET of (tag, name) over the DIEs that have a
# name, which is one level below the structure that gives a DIE its meaning: a
# DW_TAG_formal_parameter belongs to a subprogram and a DW_TAG_member belongs
# to a struct, and the multiset is identical whether or not they do. Measured,
# not reasoned about: printing every DIE at depth 1, so that the whole tree is
# flattened into one list of siblings, left the suite at 155 passed, 0 failed.
# Nothing read the depth column. The same plant also hid an unnamed DIE being
# dropped, which type_targets catches only for the unnamed DIEs some
# DW_AT_type points at; a DW_TAG_lexical_block is pointed at by nothing.
#
# readelf writes the null DIE that closes each level as "Abbrev Number: 0"
# with no tag, and we do not print it at all. It carries no information the
# depth sequence does not, so the regex below skips it on both sides.
def readelf_info():
    out = oracle(["--debug-dump=info"])
    dies, cus, shape = [], [], []
    tag = None
    for ln in out.splitlines():
        m = re.match(r"\s*<(\d+)><[0-9a-f]+>:\s+Abbrev Number:\s+\d+\s+\((\S+)\)", ln)
        if m:
            tag = TAG_ALIAS.get(m.group(2), m.group(2))
            shape.append("%s %s" % (m.group(1), tag))
            continue
        m = re.match(r"\s*<[0-9a-f]+>\s+(DW_AT_\w+)\s*:\s*(.*)$", ln)
        if m and m.group(1) == "DW_AT_name" and tag:
            v = m.group(2).strip()
            # strp/line_strp/strx values are prefixed with their provenance,
            # e.g. "(indirect string, offset: 0x4c): main".
            if v.startswith("("):
                v = v.split("): ", 1)[1] if "): " in v else v
            dies.append((tag, v))
            if tag == "DW_TAG_compile_unit":
                cus.append(v)
    return cus, dies, shape

# ---- our own --info
def mine_info():
    out, rc = run([dd, "--info", elf])
    dies, cus, shape = [], [], []
    tag = None
    for ln in out.splitlines():
        m = re.match(r"<(\d+)><0x[0-9a-f]+> (\S+)", ln)
        if m:
            tag = m.group(2)
            shape.append("%s %s" % (m.group(1), tag))
            continue
        m = re.match(r"\s+(DW_AT_\w+) = (.*)$", ln)
        if m and m.group(1) == "DW_AT_name" and tag:
            v = m.group(2)
            if v.startswith('"') and v.endswith('"'):
                v = v[1:-1]
            dies.append((tag, v))
            if tag == "DW_TAG_compile_unit":
                cus.append(v)
    return cus, dies, shape, rc

# ---- subprogram address ranges, from both tools
#
# low_pc/high_pc is the other half of what a debugger needs from .debug_info,
# and until now we printed it with nothing checking it. Both tools render the
# raw value, and in DWARF 4 and later high_pc is a *length* rather than an
# address, so what is compared is what both of them actually print rather than
# a sum one of us computed.
#
# A subprogram with no address -- a declaration, or the abstract root of an
# inlined function -- is recorded as "-" rather than skipped. Dropping them
# would let a tool that invents an address for a declaration pass.
def addr_triples(text, die_re, attr_re, unquote):
    out = []
    tag = None
    cur = {}

    def flush():
        if tag == "DW_TAG_subprogram":
            out.append("%s %s %s" % (cur.get("DW_AT_name", "-"),
                                     cur.get("DW_AT_low_pc", "-"),
                                     cur.get("DW_AT_high_pc", "-")))

    for ln in text.splitlines():
        m = re.match(die_re, ln)
        if m:
            flush()
            tag = TAG_ALIAS.get(m.group(1), m.group(1))
            cur = {}
            continue
        m = re.match(attr_re, ln)
        if m and tag:
            k, v = m.group(1), m.group(2).strip()
            if k in ("DW_AT_name", "DW_AT_low_pc", "DW_AT_high_pc"):
                cur[k] = unquote(v)
    flush()
    return sorted(out)

RE_DIE = r"\s*<\d+><[0-9a-f]+>:\s+Abbrev Number:\s+\d+\s+\((\S+)\)"
RE_DIE_OFF = r"\s*<\d+><([0-9a-f]+)>:\s+Abbrev Number:\s+\d+\s+\((\S+)\)"
MY_DIE_OFF = r"<\d+><0x([0-9a-f]+)> (\S+)"
RE_ATTR = r"\s*<[0-9a-f]+>\s+(DW_AT_\w+)\s*:\s*(.*)$"
MY_DIE = r"<\d+><0x[0-9a-f]+> (\S+)"
MY_ATTR = r"\s+(DW_AT_\w+) = (.*)$"

def strip_readelf(v):
    # strp/line_strp/strx values carry their provenance: "(indirect string,
    # offset: 0x57): main".
    if v.startswith("(") and "): " in v:
        v = v.split("): ", 1)[1]
    return v.strip()

def strip_ours(v):
    return v[1:-1] if v.startswith('"') and v.endswith('"') else v

def readelf_subs():
    out = oracle(["--debug-dump=info"])
    return addr_triples(out, RE_DIE, RE_ATTR, strip_readelf)

def mine_subs():
    out, _ = run([dd, "--info", elf])
    return addr_triples(out, MY_DIE, MY_ATTR, strip_ours)

# ---- DW_AT_type reference targets, resolved to the DIE each one names
#
# Both tools print a reference as a section offset, so comparing the printed
# numbers would ask whether the two agree about an offset and not whether the
# offset lands on the same DIE. DW_FORM_ref4 is CU-relative and
# DW_FORM_ref_addr is section-relative, and in the first CU of a file the two
# readings are the same number: a reader that never added the CU base would
# agree with readelf on every single-CU fixture here and go wrong on the
# second CU of every multi-CU link. So each reference is resolved through the
# offsets that tool itself printed, and what is compared is the tag and the
# name of the DIE it lands on.
def type_edges(text, die_re, attr_re, unquote):
    index, edges = {}, []
    off, tag, name, tgt = None, None, "-", None

    def flush():
        if off is None:
            return
        index[off] = (tag, name)
        if tgt is not None:
            edges.append((off, tgt))

    for ln in text.splitlines():
        m = re.match(die_re, ln)
        if m:
            flush()
            off = int(m.group(1), 16)
            tag = TAG_ALIAS.get(m.group(2), m.group(2))
            name, tgt = "-", None
            continue
        m = re.match(attr_re, ln)
        if m and off is not None:
            k, v = m.group(1), unquote(m.group(2).strip())
            if k == "DW_AT_name":
                name = v
            elif k == "DW_AT_type":
                # readelf brackets a CU-relative reference, <0x4d>, and prints
                # a DW_FORM_ref8 bare, 0x75, which is the form -gdwarf64 uses
                # for the same thing. Both are section offsets and the
                # brackets are rendering; d64 is the only input here that
                # shows the difference, and without it this comparison
                # reported that readelf had no references at all.
                mm = re.match(r"<?0x([0-9a-f]+)>?$", v)
                if mm:
                    tgt = int(mm.group(1), 16)
    flush()
    out = []
    for src, t in edges:
        stag, sname = index[src]
        ttag, tname = index.get(t, ("?", "?"))
        out.append("%s %s -> %s %s" % (stag, sname, ttag, tname))
    return sorted(out)

def readelf_types():
    return type_edges(oracle(["--debug-dump=info"]), RE_DIE_OFF, RE_ATTR,
                      strip_readelf)

def mine_types():
    out, _ = run([dd, "--info", elf])
    return type_edges(out, MY_DIE_OFF, MY_ATTR, strip_ours)

# ---- enumerated attribute values
#
# Four attributes hold a code out of a closed set, and readelf prints both the
# number and a name for it: "DW_AT_language : 29 (C11)". dbginfo printed the
# number alone until this landed, and nothing compared the number either, so
# the whole of DW_AT_encoding was unchecked.
#
# dbginfo prints the spec's identifier, DW_LANG_C11, because that is what it
# prints for every other code. readelf prints prose. The fold below is keyed on
# the PROSE and not on the number, which is the point: a wrong number-to-name
# entry in dbginfo.c cannot satisfy it by agreeing with itself, because this
# side never sees dbginfo's table. Prose with no entry here comes out as
# UNFOLDED and fails loudly rather than matching, and a value readelf cannot
# name itself ("Unknown: 0x...") compares as "-" against our bare number.
#
# 17 values are reached by this corpus; the entries beyond them are from the
# DWARF 5 tables and unverified, on both sides.
ENUM_ATTRS = ("DW_AT_language", "DW_AT_encoding", "DW_AT_inline",
              "DW_AT_virtuality")
PROSE = {
    ("DW_AT_language", "ANSI C"): "DW_LANG_C89",
    ("DW_AT_language", "C"): "DW_LANG_C",
    ("DW_AT_language", "C++"): "DW_LANG_C_plus_plus",
    ("DW_AT_language", "ANSI C99"): "DW_LANG_C99",
    ("DW_AT_language", "C11"): "DW_LANG_C11",
    ("DW_AT_language", "C17"): "DW_LANG_C17",
    ("DW_AT_language", "C++11"): "DW_LANG_C_plus_plus_11",
    ("DW_AT_language", "C++14"): "DW_LANG_C_plus_plus_14",
    ("DW_AT_language", "C++17"): "DW_LANG_C_plus_plus_17",
    ("DW_AT_language", "C++20"): "DW_LANG_C_plus_plus_20",
    ("DW_AT_language", "Go"): "DW_LANG_Go",
    ("DW_AT_language", "Rust"): "DW_LANG_Rust",
    ("DW_AT_encoding", "address"): "DW_ATE_address",
    ("DW_AT_encoding", "boolean"): "DW_ATE_boolean",
    ("DW_AT_encoding", "complex float"): "DW_ATE_complex_float",
    ("DW_AT_encoding", "float"): "DW_ATE_float",
    ("DW_AT_encoding", "signed"): "DW_ATE_signed",
    ("DW_AT_encoding", "signed char"): "DW_ATE_signed_char",
    ("DW_AT_encoding", "unsigned"): "DW_ATE_unsigned",
    ("DW_AT_encoding", "unsigned char"): "DW_ATE_unsigned_char",
    ("DW_AT_encoding", "decimal float"): "DW_ATE_decimal_float",
    ("DW_AT_encoding", "unicode string"): "DW_ATE_UTF",
    ("DW_AT_inline", "not inlined"): "DW_INL_not_inlined",
    ("DW_AT_inline", "inlined"): "DW_INL_inlined",
    ("DW_AT_inline", "declared as inline but ignored"):
        "DW_INL_declared_not_inlined",
    ("DW_AT_inline", "declared as inline and inlined"):
        "DW_INL_declared_inlined",
    ("DW_AT_virtuality", "none"): "DW_VIRTUALITY_none",
    ("DW_AT_virtuality", "virtual"): "DW_VIRTUALITY_virtual",
    ("DW_AT_virtuality", "pure virtual"): "DW_VIRTUALITY_pure_virtual",
}

def fold_prose(at, v):
    m = re.match(r"(0x[0-9a-f]+|\d+)\s*(?:\((.*)\))?$", v)
    if not m:
        return "UNPARSED " + v
    num = int(m.group(1), 0)
    prose = m.group(2)
    if prose is None or prose.startswith(("Unknown", "User")):
        return "%d -" % num
    nm = PROSE.get((at, prose))
    return "%d %s" % (num, nm if nm else "UNFOLDED:" + prose)

def fold_ours(at, v):
    m = re.match(r"(0x[0-9a-f]+|\d+)(?: \((\S+)\))?$", v)
    if not m:
        return "UNPARSED " + v
    return "%d %s" % (int(m.group(1), 0), m.group(2) or "-")

def enum_vals(text, die_re, attr_re, unquote, fold):
    out = []
    tag = None
    for ln in text.splitlines():
        m = re.match(die_re, ln)
        if m:
            tag = TAG_ALIAS.get(m.group(1), m.group(1))
            continue
        m = re.match(attr_re, ln)
        if m and tag and m.group(1) in ENUM_ATTRS:
            out.append("%s %s %s"
                       % (tag, m.group(1), fold(m.group(1),
                                                unquote(m.group(2)))))
    return sorted(out)

def readelf_enums():
    return enum_vals(oracle(["--debug-dump=info"]), RE_DIE, RE_ATTR,
                     strip_readelf, fold_prose)

def mine_enums():
    out, _ = run([dd, "--info", elf])
    return enum_vals(out, MY_DIE, MY_ATTR, strip_ours, fold_ours)

# ---- the abbreviation tables, from both tools
#
# Every other check in this file reads .debug_abbrev indirectly: a tag or a
# form decoded wrongly here comes out as a wrong tag name or a wrong attribute
# value downstream. Indirectly is not the same as checked, though -- an
# attribute whose form we mis-size but whose value nothing compares (anything
# that is not DW_AT_name or a pc) disappears, and a table we skip entirely
# vanishes with it, because nothing counts the tables.
#
# Both tools walk the section from offset 0 to the end, so the record list is
# compared in order rather than as a set: the sequence of codes within a table
# and the sequence of tables within the section are themselves facts.
#
# Two renderer differences are normalised, neither of them about a byte:
# binutils' DWARF3-era short tag spellings (TAG_ALIAS, shared with the DIE
# comparison above), and the way the two tools spell a code they do not know
# -- readelf writes "Unknown AT value: 2905", we write
# "DW_AT_unknown_0x2905". The wild Go binary has 2905 in it, so this is a
# case the corpus reaches, not a precaution.
def abbrev_records(text, tab_re, decl_re, attr_prefix):
    recs = []
    off = None
    indecl = False
    for ln in text.splitlines():
        # readelf writes a code it has no name for as three words, with a
        # different first word for the vendor range ("Unknown AT value: 3f01",
        # "User TAG value: 0x4201"); we write one word. Fold readelf's spelling
        # to ours before anything is matched or split. Our own output contains
        # neither phrase, so this runs over both and changes only one.
        ln = re.sub(r"(?:Unknown|User) (TAG|AT|FORM) value: (?:0x)?([0-9a-f]+)",
                    r"DW_\1_unknown_0x\2", ln)
        m = re.match(tab_re, ln)
        if m:
            off = int(m.group(1), 0)
            indecl = False
            continue
        m = re.match(decl_re, ln)
        if m:
            tag = TAG_ALIAS.get(m.group(2), m.group(2))
            kids = "children" if m.group(3) in ("children", "has children") \
                   else "nochildren"
            recs.append("@0x%x [%s] %s %s" % (off, m.group(1), tag, kids))
            indecl = True
            continue
        if not indecl or not ln.strip():
            continue
        l = re.sub(r"(DW_AT|DW_FORM) value: (\d+)", r"\1_value_\2", ln)
        p = l.split()
        if len(p) < 2 or not p[0].startswith(attr_prefix):
            recs.append("UNPARSED " + ln)
            continue
        if p[0] == "DW_AT_value_0":      # the end-of-declaration terminator
            continue
        # DW_FORM_implicit_const prints its value as "DW_FORM_implicit_const: 1"
        recs.append("    %s %s%s" % (p[0], p[1].rstrip(":"),
                                     (": " + p[2]) if len(p) > 2 else ""))
    return recs

def readelf_abbrev():
    out = oracle(["--debug-dump=abbrev"])
    return abbrev_records(out,
                          r"\s*Number TAG \((0x[0-9a-f]+|\d+)\)",
                          r"\s+(\d+)\s+(\S+)\s+\[(no children|has children)\]\s*$",
                          "DW_AT")

def mine_abbrev():
    out, rc = run([dd, "--abbrev", elf])
    return abbrev_records(out,
                          r"table @(0x[0-9a-f]+) ",
                          r"  \[(\d+)\] (\S+) \[(children|no children)\]\s*$",
                          "DW_AT"), rc

# ---- readelf --debug-dump=decodedline
# Row layout: "file  line  0xaddr  [view]  [x]". The trailing x is the Stmt
# column; a numeric last field is the View column, meaning is_stmt is clear.
def readelf_lines():
    out = oracle(["--debug-dump=decodedline"])
    rows, stmt = [], []
    for ln in out.splitlines():
        m = re.match(r"^(\S+)\s+(\d+|-)\s+(0x[0-9a-f]+)", ln)
        if not m:
            continue
        f, l, a = m.group(1), m.group(2), m.group(3)
        rows.append((f, l, int(a, 16)))
        if l != "-":
            stmt.append((f, l, int(a, 16), ln.split()[-1] == "x"))
    return rows, stmt

def mine_lines():
    out, rc = run([dd, "--line", elf])
    rows, stmt = [], []
    for ln in out.splitlines():
        m = re.match(r"\s+row file=(\S+) line=(\S+) addr=(0x[0-9a-f]+) col=\d+ stmt=(\d)", ln)
        if not m:
            continue
        f, l, a, s = m.group(1), m.group(2), int(m.group(3), 16), m.group(4) == "1"
        rows.append((f, l, a))
        # readelf leaves the Stmt column blank on end_sequence rows regardless
        # of the register, so comparing it there would compare formatting, not
        # facts. We still print the register; we just do not score it.
        if l != "-":
            stmt.append((f, l, a, s))
    return rows, stmt, rc

# How many of this run's checks put a fact we printed beside the same fact
# from readelf. Counted here, at the call, rather than inferred from the check
# names in the shell: a comparison swapped for a floor keeps its name and its
# ok line, so the name cannot tell them apart.
agreements = 0

# ---- the line-table directory and file tables, from both tools
#
# readelf prints basenames in decodedline, so until now nothing here had read
# a directory index at all. The oracle is --debug-dump=rawline, which prints
# both tables of every line unit with their entry numbers and each file's
# directory index.
#
# The entry numbers are compared and not just the names, because DWARF 5
# renumbered both tables and the base is the thing most likely to be wrong.
# It was: for DWARF 2-4 we labelled the first directory [0] where its index is
# 1, so a file row saying dir=1 pointed at an entry the printed table did not
# have.
#
# One rendering is folded, the DWARF 2-4 file entry 0, which is the CU's own
# name rather than a row of the table. readelf does not print it; we print it
# as a placeholder so that the numbering a reader sees is the numbering the
# rows use.
# The join is compared as well as the two tables, and readelf's own entry
# numbers are what make that cheap: rawline prints the DWARF index of each
# directory, so a file entry's index can be looked up in readelf's table
# directly, with no base arithmetic on this side at all. Ours has to apply the
# base, which is where the off-by-one fixed in the listing would have been
# reintroduced.
#
# The join rule is shared between the two sides and so is not under test here:
# an absolute file name stands alone, index 0 in DWARF 2-4 means the CU's
# compilation directory and is not in the table, anything else is directory,
# slash, name. What is under test is which directory goes with which file.
def readelf_linehdr():
    out = oracle(["--debug-dump=rawline"])
    recs, unit, mode = [], -1, None
    dirs = {}
    for ln in out.splitlines():
        if re.match(r"\s+Offset:\s+\S+\s*$", ln):
            unit += 1
            mode = None
            dirs = {}
            continue
        if "The Directory Table" in ln:
            mode = "dir"
            continue
        if "The File Name Table" in ln:
            mode = "file"
            continue
        if "Line Number Statements" in ln:
            mode = None
            continue
        if not mode:
            continue
        p = ln.strip().split("\t")
        if len(p) < 2 or not p[0].isdigit():
            continue
        nm = strip_readelf(p[-1])
        if mode == "dir":
            dirs[p[0]] = nm
            recs.append("u%d dir [%s] %s" % (unit, p[0], nm))
        else:
            # clang emits DW_LNCT_MD5 and readelf puts the checksum in the
            # same tab-separated field as the directory index, space
            # separated. It used to be dropped here, the one fact in these
            # two tables readelf had and we did not.
            #
            # The two renderings disagree, and a third oracle settles which
            # is which: readelf prints 0x26c0113b2c8bdf9b550f5ebac1530842
            # for main.c, we print 420853c1ba5e0f559bdf8b2c3b11c026, and
            # `md5sum main.c` is the second of those. readelf renders a
            # DW_FORM_data16 as one little-endian integer, so its 16 bytes
            # come out in reverse storage order. Fold readelf's spelling to
            # storage order rather than ours to readelf's, because md5sum is
            # the authority for which way round an MD5 goes and neither of
            # these two tools is.
            f = p[1].split()
            md5 = "-"
            if len(f) > 1 and f[1].startswith("0x"):
                h = f[1][2:]
                md5 = "".join(reversed([h[i:i + 2]
                                        for i in range(0, len(h), 2)]))
            d = dirs.get(f[0], "")
            path = nm if (nm.startswith("/") or not d) else d + "/" + nm
            recs.append("u%d file [%s] dir=%s md5=%s %s path=%s"
                        % (unit, p[0], f[0], md5, nm, path))
    return recs

def mine_linehdr():
    out, rc = run([dd, "--line-headers", elf])
    recs, unit, mode, ver = [], -1, None, 0
    for ln in out.splitlines():
        m = re.match(r"line unit @\S+ .* version=(\d+) ", ln)
        if m:
            unit += 1
            mode = None
            ver = int(m.group(1))
            continue
        if ln.strip() == "directories:":
            mode = "dir"
            continue
        if ln.strip() == "files:":
            mode = "file"
            continue
        if mode == "dir":
            m = re.match(r"\s+\[(\d+)\] (.*)$", ln)
            if m:
                recs.append("u%d dir [%s] %s" % (unit, m.group(1), m.group(2)))
            else:
                mode = None
        elif mode == "file":
            m = re.match(r"\s+\[(\d+)\] dir=(\d+) "
                         r"(?:md5=0x([0-9a-f]{32}) )?(.*) path=(.*)$", ln)
            if not m:
                mode = None
            elif ver >= 5 or m.group(1) != "0":
                recs.append("u%d file [%s] dir=%s md5=%s %s path=%s"
                            % (unit, m.group(1), m.group(2),
                               m.group(3) or "-", m.group(4), m.group(5)))
    return recs, rc

def report(check, a, b, kind="set"):
    global agreements
    agreements += 1
    if a == b:
        print("ok   %s %s (%d %s)" % (name, check, len(a) if hasattr(a, "__len__") else 0, kind))
        return 0
    print("FAIL %s %s" % (name, check))
    if isinstance(a, list) and isinstance(b, list):
        ca, cb = Counter(a), Counter(b)
        miss = list((ca - cb).elements())[:8]
        extra = list((cb - ca).elements())[:8]
        if miss:
            print("       readelf has, we do not: %r" % (miss,))
        if extra:
            print("       we have, readelf does not: %r" % (extra,))
        print("       counts: readelf=%d ours=%d" % (len(a), len(b)))
    else:
        print("       readelf=%r" % (a,))
        print("       ours   =%r" % (b,))
    return 1

rabbrev = readelf_abbrev()
mabbrev, marc = mine_abbrev()
if not only_abbrev:
    rcus, rdies, rshape = readelf_info()
    mcus, mdies, mshape, mrc = mine_info()
    rrows, rstmt = readelf_lines()
    mrows, mstmt, mlrc = mine_lines()
    rhdr = readelf_linehdr()
    mhdr, mhrc = mine_linehdr()
    rsubs, msubs = readelf_subs(), mine_subs()
    rtypes, mtypes = readelf_types(), mine_types()
    renums, menums = readelf_enums(), mine_enums()
    rsecs = readelf_sections()
    msecs, msrc = mine_sections()
    rrngs = readelf_ranges()
    mrngs, mrrc = mine_ranges()

# Two empty lists are equal, so every comparison in this file needs a floor
# beside it or "readelf said nothing" is indistinguishable from "readelf said
# the same thing". Only two of the six comparisons had one. Measured on a
# binary compiled without -g: six of the eleven checks passed, abbrev and
# cu_names and die_names and subprogram_pcs and line_rows and line_stmt all
# agreeing about nothing, with only the two existing floors objecting.
#
# Every fixture here is a real binary with debug information in it, so an
# empty list from readelf means the extractor broke, the file is the wrong
# one, or the oracle is not running.
def floor(check, got, what):
    if not got:
        print("FAIL %s %s (readelf found no %s)" % (name, check, what))
        return 1
    print("ok   %s %s (%d)" % (name, check, len(got)))
    return 0

# What readelf says this fixture CONTAINS, as distinct from what the two tools
# agree about. Every tag in the DIE tree and every form in the abbrev tables,
# emitted for the shell to collect across the fixtures built here and check
# against a list written down there. Taken off the oracle's output, never off
# dbginfo's: a required-construct list read from the subject is a tautology,
# which is how 45 of zstdf's 128 requirements got to be ones.
if not only_abbrev:
    seen = set(x.split(" ", 1)[1] for x in rshape)
    for rec in rabbrev:
        parts = rec.split()
        if len(parts) >= 2 and parts[0].startswith("DW_AT_") \
           and parts[1].startswith("DW_FORM_"):
            # The attribute name as well as the form, so a construct that is
            # an attribute rather than a tag or a form can be required too.
            seen.add(parts[0])
            # DW_FORM_implicit_const carries its value, so the record reads
            # "DW_FORM_implicit_const: 1" and the colon is part of the token.
            seen.add(parts[1].rstrip(":"))
    for c in sorted(seen):
        print("construct %s" % c)

bad = 0
if marc != 0:
    print("FAIL %s abbrev_exit (dbginfo --abbrev exited %d)" % (name, marc)); bad += 1
else:
    print("ok   %s abbrev_exit" % name)
bad += report("abbrev", rabbrev, mabbrev, "declaration lines")
bad += floor("abbrev_nonempty", rabbrev, "abbrev declarations")
# The run count is checked against a literal, not just the faults, because
# "no fault" and "no oracle" were the same result here: an oracle() that
# returned an empty answer without invoking readelf printed
# "ok g5 oracle_clean (0 readelf runs, exit 0, stderr empty)" on all eleven
# inputs. The floors turned that run red, but this line is the one making the
# claim about the authority and it was agreeing with nothing. 6 runs for a
# full comparison -- abbrev, info four times, decodedline, rawline, -S,
# Ranges -- and 1 for the abbrev-only fixture.
want_runs = 1 if only_abbrev else 9
if oracle_faults:
    print("FAIL %s oracle_clean (%s)" % (name, "; ".join(oracle_faults[:3])))
    bad += 1
elif oracle_runs != want_runs:
    print("FAIL %s oracle_clean (readelf ran %d times, expected %d)"
          % (name, oracle_runs, want_runs))
    bad += 1
else:
    print("ok   %s oracle_clean (%d readelf runs, exit 0, stderr empty)"
          % (name, oracle_runs))
if only_abbrev:
    print("agree %d" % agreements)
    sys.exit(1 if bad else 0)

if mrc != 0:
    print("FAIL %s info_exit (dbginfo --info exited %d)" % (name, mrc)); bad += 1
else:
    print("ok   %s info_exit" % name)
if mlrc != 0:
    print("FAIL %s line_exit (dbginfo --line exited %d)" % (name, mlrc)); bad += 1
else:
    print("ok   %s line_exit" % name)
if mhrc != 0:
    print("FAIL %s line_headers_exit (dbginfo --line-headers exited %d)"
          % (name, mhrc)); bad += 1
else:
    print("ok   %s line_headers_exit" % name)
bad += report("cu_names", rcus, mcus, "CUs")
bad += floor("cu_names_nonempty", rcus, "compilation units")
bad += report("die_shape", rshape, mshape, "DIEs in tree order")
bad += floor("die_shape_nonempty", rshape, "DIEs")
bad += report("die_names", sorted(rdies), sorted(mdies), "named DIEs")
bad += floor("die_names_nonempty", rdies, "named DIEs")
bad += report("subprogram_pcs", rsubs, msubs, "subprograms")
bad += floor("subprogram_pcs_nonempty", rsubs, "subprograms")
bad += report("line_rows", rrows, mrows, "rows")
bad += floor("line_rows_nonempty", rrows, "line-table rows")
bad += report("line_stmt", rstmt, mstmt, "rows")
bad += floor("line_stmt_nonempty", rstmt, "is_stmt rows")
bad += report("line_headers", rhdr, mhdr, "table entries")
bad += floor("line_headers_nonempty", rhdr, "directory or file entries")
bad += report("type_targets", rtypes, mtypes, "DW_AT_type edges")
bad += floor("type_targets_nonempty", rtypes, "DW_AT_type references")
bad += report("enum_values", renums, menums, "enumerated values")
bad += floor("enum_values_nonempty", renums, "enumerated attribute values")
if msrc != 0:
    print("FAIL %s sections_exit (dbginfo --sections exited %d)" % (name, msrc))
    bad += 1
else:
    print("ok   %s sections_exit" % name)
bad += report("sections", rsecs, msecs, "section headers")
bad += floor("sections_nonempty", rsecs, "section headers")
if mrrc != 0:
    print("FAIL %s ranges_exit (dbginfo --info exited %d)" % (name, mrrc))
    bad += 1
# Nothing is blanked on a failed run. Setting both sides aside so that the
# comparison "does not count" makes them equal, and a crashed tool then reads
# as agreement: the first version of this did exactly that and the self-check
# below caught it, with no FAIL from ranges against a tool that cannot run.
bad += report("ranges", rrngs, mrngs, "address ranges")
# No floor here. A fixture at -O0 has no DW_AT_ranges at all, so there is
# nothing for one to stand on, and a floor keyed on this fixture's own
# contents would be a required list read off the subject. The non-emptiness is
# a global claim instead: the shell totals the counts printed above across the
# fixtures built here and gates them against a literal, which is the only
# place the arithmetic can be written down once.
print("agree %d" % agreements)
sys.exit(1 if bad else 0)
PY

# One binary from the wild, if the system ships one: our own fixtures are all
# gcc/clang on tiny C, and a third-party producer at scale (Go, Rust, a
# distro package) exercises tag/attribute codes and line tables we would never
# generate ourselves. It is the strongest oracle here -- on this machine it is
# a Go binary with 80 CUs and 41409 named DIEs, against 85 assertions total --
# and it used to be skipped SILENTLY when nothing suitable was installed,
# which meant the output looked the same whether the best test in the suite
# ran or not. Said out loud now, either way.
wild=""
for cand in $(grep -lsa -m1 '\.debug_info' /usr/bin/* /usr/lib/debug/* 2>/dev/null | head -20); do
	[ -f "$cand" ] || continue
	line=$(readelf -S -W "$cand" 2>/dev/null | grep ' \.debug_info ') || continue
	[ -n "$line" ] || continue
	# "C" in the flags column means SHF_COMPRESSED. This used to be handed to
	# objcopy --decompress-debug-sections first, because the program refused
	# such a file and said so; it is read directly now, which is one fewer
	# tool between the file and the oracle and makes the most common real
	# shape of debug info a first-class input here.
	cp "$cand" "$work/wild" 2>/dev/null || continue
	wild="wild"
	echo "--- wild binary: $cand"
	break
done
if [ -z "$wild" ]; then
	printf 'SKIP no third-party binary with an uncompressed .debug_info found\n'
	printf '     under /usr/bin or /usr/lib/debug, so the only oracle that is\n'
	printf '     not our own gcc/clang output did not run.\n'
fi

echo "--- oracle: readelf --debug-dump=info / =decodedline"
# Every fixture that failed to build, counted in the parent where the
# counter survives.
nbuildfail=$(wc -l < "$work/build.failures")
if [ "$nbuildfail" -gt 0 ]; then
	printf 'FAIL %s fixture(s) did not build: %s\n' "$nbuildfail" \
		"$(tr '\n' ' ' < "$work/build.failures")"
	fail=$((fail + nbuildfail))
fi

host_list="$hostbins $wild"
: > "$work/constructs"
for b in $bins $abbrev_only $hostbins $wild; do
	[ -n "$b" ] || continue
	mode=""
	[ "$b" = "$abbrev_only" ] && mode="abbrev"
	# A diagnostic provoked by a host input is host state: the wild binary
	# making us print something a clone never sees would move the reached
	# set with the machine. Only the fixtures this file compiles feed the
	# log, which leaves a path reachable from the wild binary alone
	# counted as unreached, the safe direction.
	dlog="$diag"
	case " $host_list " in *" $b "*) dlog="" ;; esac
	out=$(DBGINFO_DIAG="$dlog" python3 "$work/cmp.py" "$work/$b" "$b" "$DD" $mode 2>"$work/cmp.err")
	rc=$?
	ncmp=$(printf '%s\n' "$out" | sed -n 's/^agree \([0-9]*\)$/\1/p')
	[ -n "$ncmp" ] || ncmp=0
	# The ranges comparison has no per-fixture floor, because an -O0
	# fixture holds no DW_AT_ranges and there is nothing for one to stand
	# on. The counts are totalled here instead and gated once below.
	nrng=$(printf '%s\n' "$out" \
		| sed -n 's/^ok  *[^ ]* ranges (\([0-9]*\) address ranges)$/\1/p')
	[ -n "$nrng" ] || nrng=0
	case " $host_list " in
	*" $b "*) ;;
	*)        corerng=$((corerng + nrng)) ;;
	esac
	printf '%s\n' "$out" | grep -v -e '^agree ' -e '^construct '
	# Only the fixtures this file compiles count towards the required
	# constructs. The host inputs would supply coverage a clone does not
	# have, which is the defect itself with an extra step.
	case " $host_list " in
	*" $b "*) ;;
	*) printf '%s\n' "$out" | sed -n 's/^construct //p' \
		>> "$work/constructs" ;;
	esac
	nok=$(printf '%s\n' "$out" | grep -c '^ok  ')
	nbad=$(printf '%s\n' "$out" | grep -c '^FAIL')
	case " $host_list " in
	*" $b "*) host_now=1 ;;
	*)        host_now=0 ;;
	esac
	case " $host_list " in
	*" $b "*) hpass=$((hpass + nok)); hfail=$((hfail + nbad))
	          hagree=$((hagree + ncmp)) ;;
	*)        pass=$((pass + nok)); agree=$((agree + ncmp)) ;;
	esac
	fail=$((fail + nbad))
	# A harness cannot otherwise tell a run that checked everything from a
	# run that checked part of it. The guard below only ever noticed a run
	# that produced NOTHING, so a cmp.py that stopped emitting four of its
	# checks for one binary was invisible: the totals moved and nothing
	# compared them to anything. The expected count is a literal here.
	want=29
	[ -n "$mode" ] && want=4
	if [ "$((nok + nbad))" -eq "$want" ]; then
		ok "$b check_count ($want, $ncmp of them against readelf)"
	else
		bad "$b check_count: ran $((nok + nbad)) checks, expected $want"
	fi
	host_now=0
	# cmp.py's status was discarded and its traceback goes to stderr, so a
	# Python exception -- readelf absent, a regex that stopped matching a
	# format change, an IndexError -- produced empty stdout, added ZERO
	# passes and ZERO failures, and the whole check block for that binary
	# vanished with the suite still green.
	#
	# The first version of this guard fired on `rc != 0` alone, and cmp.py
	# exits 1 for an ordinary disagreement too. So every real failure was
	# counted twice and printed a second line saying cmp.py "exited 1 and
	# produced 11 checks", which is the guard contradicting itself: it had
	# produced checks. Caught by a planted mutation here, which reported 20
	# failures for 10 broken fixtures. What is actually wrong is a run that
	# produced no checks at all, or one that died partway through: nonzero
	# status with no FAIL line of its own to explain it.
	if [ "$((nok + nbad))" -eq 0 ] || { [ "$rc" -ne 0 ] && [ "$nbad" -eq 0 ]; }; then
		printf 'FAIL cmp.py on %s exited %s and produced %s checks\n' \
			"$b" "$rc" "$((nok + nbad))"
		sed 's/^/    /' "$work/cmp.err" | head -5
		fail=$((fail + 1))
	fi
done

# The fixtures' CONTENT, against a list written down here. Nothing pinned it.
# `main.c` was written with an enum, a union, a typedef, an array, a 64-bit
# constant, a nested lexical block and a static inline function in it precisely
# so that the comparisons above would have those constructs to compare, and
# every comparison agrees just as well over a fixture that has none of them:
# cutting main.c down to a struct and one call left the suite at 167 passed, 0
# failed. Measured. The count of fixtures was gated three different ways and
# their content not at all, which is zstdf's Huffman depths and jrnl's missing
# constructs in a different format.
#
# The list is required, not descriptive: it names what the sources were written
# to reach, and a gcc that stops emitting one of them turns this red and says
# which. Both sides come off readelf -- the tags from its DIE dump, the forms
# from its abbrev dump -- because a requirement read off the subject's own
# output is satisfied by construction.
#
# The denominator is the number of entries in the list, counted here rather
# than taken from the number that matched, because a total that is also its own
# denominator cannot report a discrepancy: that is how jrnl's duplicated
# requirement was counted twice and read as one more check. The duplicate is
# checked for directly as well.
REQUIRED="DW_AT_language DW_AT_encoding DW_AT_inline DW_AT_ranges \
DW_TAG_compile_unit DW_TAG_structure_type DW_TAG_member \
DW_TAG_base_type DW_TAG_pointer_type DW_TAG_const_type DW_TAG_typedef \
DW_TAG_enumeration_type DW_TAG_enumerator DW_TAG_union_type \
DW_TAG_array_type DW_TAG_subrange_type DW_TAG_subprogram \
DW_TAG_formal_parameter DW_TAG_variable DW_TAG_lexical_block \
DW_TAG_inlined_subroutine \
DW_FORM_addr DW_FORM_block1 DW_FORM_data1 DW_FORM_data4 DW_FORM_data8 \
DW_FORM_exprloc DW_FORM_flag DW_FORM_flag_present DW_FORM_implicit_const \
DW_FORM_line_strp DW_FORM_ref4 DW_FORM_sec_offset DW_FORM_string \
DW_FORM_strp"
nreq=0
for c in $REQUIRED; do nreq=$((nreq+1)); done
nuniq=$(printf '%s\n' $REQUIRED | sort -u | wc -l)
cmissing=""
for c in $REQUIRED; do
	grep -qx "$c" "$work/constructs" || cmissing="$cmissing $c"
done
nmissing=0
for c in $cmissing; do nmissing=$((nmissing+1)); done
if [ "$nreq" -ne "$nuniq" ]; then
	bad "required constructs: the list names $nreq entries and only" \
	    "$nuniq distinct ones, so one of them is satisfied twice"
elif [ "$nmissing" -ne 0 ]; then
	bad "required constructs: $nmissing of $nreq are in no fixture built" \
	    "here, by readelf's own dump:$cmissing"
else
	ok "required constructs ($nreq of $nreq reached by the fixtures built here)"
fi

# The floor the per-fixture ranges comparison does not carry. Two empty lists
# are equal, so an extractor that quietly stopped matching readelf's Ranges
# table would leave every fixture agreeing about nothing and only this line
# would notice. 6 from g5opt and 6 from g4opt, one DWARF 5 .debug_rnglists and
# one DWARF 4 .debug_ranges, measured and written down rather than counted
# from what matched.
if [ "$corerng" -eq 12 ]; then
	ok "ranges floor ($corerng address ranges over the fixtures built here)"
else
	bad "ranges floor: readelf found $corerng address ranges in the" \
	    "fixtures built here, expected 12"
fi

# ------------------------------------------------------- robustness sweep
# Truncation is the cheapest fuzzer there is and it hits every length field in
# the format. A clean run means: exit status 0 or 1 (our own diagnostics), no
# signal (>=128 would be SIGSEGV/SIGABRT), and no timeout (124 would mean we
# found a loop that does not advance).
echo "--- robustness: truncation / corruption / non-ELF"
victim="$work/g5"
[ -f "$victim" ] || victim="$work/tiny"
size=$(wc -c < "$victim")
crashes=0
tried=0
errored=0
step=$(( size / 200 ))
[ "$step" -lt 1 ] && step=1
n=1
while [ "$n" -lt "$size" ]; do
	head -c "$n" "$victim" > "$work/trunc.bin"
	for flag in --info --line-headers --abbrev --all; do
		tried=$((tried+1))
		timeout 10 "$DD" $flag "$work/trunc.bin" >/dev/null 2>>"$diag"
		rc=$?
		[ "$rc" -eq 1 ] && errored=$((errored+1))
		if [ "$rc" -gt 1 ]; then
			crashes=$((crashes+1))
			[ "$crashes" -le 5 ] && \
			  echo "       trunc $n bytes $flag -> exit $rc"
		fi
	done
	n=$((n + step))
done
if [ "$crashes" -ne 0 ]; then
	bad "truncation sweep: $crashes of $tried runs crashed or hung"
elif [ "$errored" -eq 0 ]; then
	# A sweep where nothing is rejected is a sweep that proves nothing.
	bad "truncation sweep: no prefix was rejected; the sweep is vacuous"
else
	ok "truncation sweep ($tried runs over $((size / step + 1)) prefixes, \
$errored rejected, 0 crashed or hung)"
fi

# An accepted mutant is a claim that there was nothing to object to, and this
# sweep had no way to check that claim: 213 of its 410 runs exited 0 and were
# counted only as "did not crash". A bound with that much room under it is
# where a defect sits, which is what classv found when a real verifier bug
# arrived as one more false accept inside its allowance. So every accept is
# classified by the oracle's own diagnosis instead: readelf is asked about the
# same mutant, and where readelf objects, our own output has to name something
# it could not decode. A shrunk .debug_str does name it, once per string
# ("<unresolved DW_FORM_strp 0x50: bad .debug_str offset>"), and that family is
# the artefact of a deliberate choice. A line unit left 3 bytes short of a
# header did not, and that is the defect this found.
#
# It takes a mutant and our output, not a section and a size, because the same
# question belongs to every sweep here and the first version of it could only
# be asked of one. tarx repaired an accept direction in four places and left
# the fifth; the shape to look for is the shape, not the call site that was
# named last time.
classify_accept() {   # MUTANT OUR_OUTPUT FLAG -> ca_obj, ca_silent, ca_reason
	ca_obj=0
	ca_silent=0
	ca_reason=
	dumps='--debug-dump=info'
	[ "$3" = "--all" ] && \
	  dumps='--debug-dump=info --debug-dump=rawline --debug-dump=abbrev'
	ca_dump=
	for d in $dumps; do
		if ! readelf "$d" "$1" >/dev/null 2>"$work/re.err" \
		   || [ -s "$work/re.err" ]; then
			ca_obj=1
			ca_dump=$d
			ca_reason=$(head -1 "$work/re.err")
			break
		fi
	done
	[ "$ca_obj" -eq 1 ] || return 0
	# Which of our diagnostics counts depends on which dump objected. The
	# first version of this accepted ANY of them for ANY objection, which
	# is a rule applied a level too high: shrinking .debug_str prints one
	# "unresolved DW_FORM_strp" per string, and that answered an objection
	# from the line-table dump just as well as one about a string. A second
	# defect in the same mutant was masked by the first mutant's own
	# diagnosis. The section readelf complained about and the section we
	# named have to be the same section.
	case "$ca_dump" in
	*rawline) pat='^dbginfo: line unit @\|^dbginfo: \.debug_line:\|unresolved DW_LNCT_path\|unresolved file index' ;;
	*abbrev)  pat='bad abbrev table' ;;
	*)        pat='^dbginfo: CU @\|^dbginfo: \.debug_info:\|unresolved DW_FORM\|rest of CU skipped\|cannot decode' ;;
	esac
	grep -q "$pat" "$2" && return 0
	ca_silent=1
	return 0
}

# Byte corruption. Random file offsets mostly land in machine code the parser
# never reads, so the offsets come from inside the DWARF sections themselves:
# that reliably produces absurd unit lengths, undeclared abbrev codes, bogus
# string offsets and nonsense line opcodes.
offs=$(python3 - "$victim" <<'PY'
import re, subprocess, sys
out = subprocess.run(["readelf", "-S", "-W", sys.argv[1]],
                     capture_output=True, text=True).stdout
res = []
for name, _addr, off, size in re.findall(
        r"\[\s*\d+\]\s+(\.debug_\w+)\s+\S+\s+([0-9a-f]+)\s+([0-9a-f]+)\s+([0-9a-f]+)",
        out):
    o, n = int(off, 16), int(size, 16)
    if n:
        res += [o + (i * 7919) % n for i in range(70)]
print(" ".join(str(x) for x in res))
PY
)
corrupt=0
ctried=0
cerr=0
cacc=0
cobj=0
csilent=0
for off in $offs; do
	python3 -c '
import sys
d = bytearray(open(sys.argv[1], "rb").read())
o = int(sys.argv[2])
for k in range(o, min(o + 3, len(d))):
    d[k] = 0xff
open(sys.argv[3], "wb").write(d)' "$victim" "$off" "$work/corrupt.bin"
	for flag in --info --all; do
		ctried=$((ctried+1))
		timeout 10 "$DD" $flag "$work/corrupt.bin" \
			>"$work/corrupt.out" 2>"$work/corrupt.err"
		rc=$?
		cat "$work/corrupt.err" >> "$diag"
		cat "$work/corrupt.err" >> "$work/corrupt.out"
		[ "$rc" -eq 1 ] && cerr=$((cerr+1))
		if [ "$rc" -gt 1 ]; then
			corrupt=$((corrupt+1))
			[ "$corrupt" -le 5 ] && echo "       corrupt @$off $flag -> exit $rc"
		elif [ "$rc" -eq 0 ]; then
			cacc=$((cacc+1))
			classify_accept "$work/corrupt.bin" \
				"$work/corrupt.out" "$flag"
			cobj=$((cobj+ca_obj))
			csilent=$((csilent+ca_silent))
			[ "$ca_silent" -eq 1 ] && [ "$csilent" -le 5 ] && \
			  printf '       corrupt @%s %s: exit 0 and nothing named; readelf says %s\n' \
				"$off" "$flag" "$ca_reason"
		fi
	done
done
if [ "$ctried" -eq 0 ]; then
	bad "corruption sweep produced no mutants (readelf -S parse failed?)"
elif [ "$corrupt" -eq 0 ] && [ "$cerr" -eq 0 ]; then
	bad "corruption sweep: no mutant was rejected; the sweep is vacuous"
elif [ "$corrupt" -eq 0 ]; then
	ok "corruption sweep ($ctried runs inside .debug_* sections, \
$cerr rejected, 0 crashed or hung)"
else
	bad "corruption sweep: $corrupt of $ctried runs crashed or hung"
fi

# The same question as the shrink sweep's, asked of the other sweep that has
# accepts. 644 of its 840 runs exited 0 and nothing looked at any of them: the
# classification was written for the shrink sweep and did not travel, which is
# what tarx did with an accept direction repaired in four places out of five.
# readelf objects to 32 of the accepts, every one of them now naming something
# in our output. Before the five repairs below it objected to 44 and 20 were
# silent, in five families: a malformed extended line op (9), a null DIE
# closing a child list that was never opened (4), a .debug_line_str offset past
# the end of the section (3), a CU-relative reference landing on no DIE (2),
# and a reference into the middle of another DIE, which readelf reports as the
# abbreviation it finds there (2).
if [ "$csilent" -ne 0 ]; then
	bad "corruption accepts: $csilent of the $cacc accepted mutants" \
	    "dropped something readelf objects to, with nothing in our" \
	    "output naming it"
elif [ "$cobj" -eq 0 ]; then
	bad "corruption accepts: readelf objected to none of the $cacc" \
	    "accepted mutants, so nothing here classified anything"
else
	ok "corruption accepts classified ($cacc accepted, readelf objects to \
$cobj of them, each named in our output)"
fi

# The sweep above samples. 70 offsets per section at a fixed stride is the same
# 70 offsets however often it runs, which is what tarx found when a fixed seed
# over 3.5 per cent of an archive kept reporting the same 3.5 per cent. So the
# same mutation is also applied to EVERY byte of every .debug_* section of the
# smallest fixture, where exhaustive is 389 offsets rather than 17000, and the
# claim of being exhaustive is checked against the section sizes rather than
# asserted. It found a defect the strided sweep had not: three bytes of 0xff
# over the CU version field give version 65535, which dbginfo took the DWARF5
# branch on and printed a header and a DIE tree for, while readelf said "CU at
# offset 0 contains corrupt or unsupported version number: 65535".
# dump_line_prog had refused an unsupported line-unit version since the day it
# was written; dump_cu had no version check at all.
exvictim="$work/tiny"
if [ ! -f "$exvictim" ]; then
	bad "exhaustive corruption sweep: no tiny fixture to corrupt"
else
mkdir -p "$work/ex"
cat > "$work/exgen.py" <<'EXPY'
import re, subprocess, sys
# argv: VICTIM [OUTDIR]. With an outdir it writes one mutant per byte of every
# .debug_* section and prints how many; without one it prints the number of
# bytes those sections hold, which is what exhaustive has to mean.
victim = sys.argv[1]
outdir = sys.argv[2] if len(sys.argv) > 2 else None
out = subprocess.run(["readelf", "-S", "-W", victim],
                     capture_output=True, text=True).stdout
want = (".debug_info", ".debug_abbrev", ".debug_line", ".debug_str",
        ".debug_line_str")
secs = [(nm, int(o, 16), int(sz, 16)) for nm, o, sz in re.findall(
        r"\[\s*\d+\]\s+(\.debug_\w+)\s+\S+\s+\S+\s+([0-9a-f]+)\s+([0-9a-f]+)",
        out) if nm in want]
if outdir is None:
    print(sum(sz for _nm, _o, sz in secs))
    sys.exit(0)
d = bytearray(open(victim, "rb").read())
n = 0
for nm, o, sz in secs:
    for i in range(sz):
        m = bytearray(d)
        for k in range(o + i, min(o + i + 3, len(m))):
            m[k] = 0xff
        open("%s/%s-%05d.bin" % (outdir, nm[7:], i), "wb").write(m)
        n += 1
print(n)
EXPY
exbytes=$(python3 "$work/exgen.py" "$exvictim" "$work/ex")
# What exhaustive means here, taken from the section headers rather than from
# the number of files that turned up. A generator producing half the mutants
# would otherwise report half a sweep as a whole one.
exwant=$(python3 "$work/exgen.py" "$exvictim")
exrun=0
exrej=0
excrash=0
exacc=0
exobj=0
exsilent=0
for f in "$work/ex"/*.bin; do
	for flag in --info --all; do
		exrun=$((exrun+1))
		timeout 10 "$DD" $flag "$f" >"$work/ex.out" 2>"$work/ex.err"
		rc=$?
		cat "$work/ex.err" >> "$diag"
		cat "$work/ex.err" >> "$work/ex.out"
		if [ "$rc" -eq 1 ]; then
			exrej=$((exrej+1))
		elif [ "$rc" -gt 1 ]; then
			excrash=$((excrash+1))
			[ "$excrash" -le 5 ] && \
			  echo "       $(basename "$f") $flag -> exit $rc"
		else
			exacc=$((exacc+1))
			classify_accept "$f" "$work/ex.out" "$flag"
			exobj=$((exobj+ca_obj))
			exsilent=$((exsilent+ca_silent))
			[ "$ca_silent" -eq 1 ] && [ "$exsilent" -le 5 ] && \
			  printf '       %s %s: exit 0 and nothing named; readelf says %s\n' \
				"$(basename "$f")" "$flag" "$ca_reason"
		fi
	done
done
if [ "$excrash" -ne 0 ]; then
	bad "exhaustive corruption sweep: $excrash of $exrun runs crashed or hung"
elif [ "$exbytes" != "$exwant" ]; then
	bad "exhaustive corruption sweep: $exbytes mutants for $exwant bytes of" \
	    ".debug_* section, so it is not exhaustive"
elif [ "$exrej" -eq 0 ]; then
	bad "exhaustive corruption sweep: nothing was rejected; it is vacuous"
else
	ok "exhaustive corruption sweep ($exrun runs, one per byte of the \
$exwant bytes of .debug_* in tiny, $exrej rejected, 0 crashed or hung)"
fi
if [ "$exsilent" -ne 0 ]; then
	bad "exhaustive corruption accepts: $exsilent of the $exacc accepted" \
	    "mutants dropped something readelf objects to, with nothing in" \
	    "our output naming it"
elif [ "$exobj" -eq 0 ]; then
	bad "exhaustive corruption accepts: readelf objected to none of the" \
	    "$exacc accepted mutants, so nothing here classified anything"
else
	ok "exhaustive corruption accepts classified ($exacc accepted, readelf \
objects to $exobj of them, each named in our output)"
fi
rm -rf "$work/ex"
fi

# Truncating the whole file never reaches the DWARF decoders, because the
# section header table lives at EOF and every prefix dies in the ELF layer
# first. To actually exercise "unit length runs past the end of the section",
# "truncated DIE" and "truncated line program", shrink sh_size in place and
# leave the rest of the file intact.
cat > "$work/shrink.py" <<'PY'
import struct, sys
# argv: FILE SECTION (size | NEWSIZE OUT). "size" just reports sh_size, so the
# shell does not have to parse readelf -S (whose field layout shifts with the
# section index width, and whose hex sizes mawk cannot convert).
path, want = sys.argv[1], sys.argv[2]
mode = sys.argv[3]
report = mode == "size"
tails = mode == "tails"
newsize = 0 if report or tails else int(mode)
out = None if report or tails else sys.argv[4]
d = bytearray(open(path, "rb").read())
shoff, = struct.unpack_from("<Q", d, 0x28)
shentsize, shnum, shstrndx = struct.unpack_from("<HHH", d, 0x3a)
def shdr(i):
    return struct.unpack_from("<IIQQQQ", d, shoff + i * shentsize)
stroff = shdr(shstrndx)[4]
for i in range(shnum):
    nameoff, _t, _f, _a, off, size = shdr(i)
    end = d.index(b"\0", stroff + nameoff)
    if d[stroff + nameoff:end].decode() == want:
        if report:
            print(size)
        elif tails:
            # The end of every complete unit in the section. A section ending
            # one to three bytes after one of these holds a unit header too
            # short to read, and the 41 even steps above land there about
            # never: on this corpus not once, so the defect the sweep's
            # accepts were hiding was unreachable from the sweep.
            p, res = 0, []
            while p + 4 <= size:
                ul = struct.unpack_from("<I", d, off + p)[0]
                hdr = 4
                if ul == 0xffffffff:
                    if p + 12 > size:
                        break
                    ul = struct.unpack_from("<Q", d, off + p + 4)[0]
                    hdr = 12
                if ul == 0 or ul >= size:
                    break
                p += hdr + ul
                if 0 < p < size - 3:
                    res += [p + 1, p + 2, p + 3]
            print(" ".join(str(x) for x in res))
        else:
            struct.pack_into("<Q", d, shoff + i * shentsize + 0x20, newsize)  # sh_size
            open(out, "wb").write(d)
        sys.exit(0)
sys.exit(2)   # section absent: caller skips
PY
secs=0
serr=0
scrash=0
stried=0
sacc=0
sobj=0
ssilent=0
for sec in .debug_info .debug_abbrev .debug_line .debug_str .debug_line_str; do
	orig=$(python3 "$work/shrink.py" "$victim" "$sec" size) || continue
	[ -n "$orig" ] && [ "$orig" -gt 0 ] || continue
	secs=$((secs+1))
	sizes=""
	k=0
	while [ "$k" -le 40 ]; do
		sizes="$sizes $(( orig * k / 40 ))"
		k=$((k+1))
	done
	# Plus the sizes that leave a tail of one to three bytes after a
	# complete unit, read out of the section itself. Those are the mutants
	# the even steps cannot produce, and the only ones that reach the
	# "unit header too short to read" path at all.
	case "$sec" in
	.debug_info|.debug_line)
		sizes="$sizes $(python3 "$work/shrink.py" "$victim" "$sec" tails)" ;;
	esac
	for ns in $sizes; do
		python3 "$work/shrink.py" "$victim" "$sec" "$ns" "$work/shrunk.bin" || break
		for flag in --info --all; do
			stried=$((stried+1))
			timeout 10 "$DD" $flag "$work/shrunk.bin" \
				>"$work/shrunk.out" 2>"$work/shrunk.err"
			rc=$?
			cat "$work/shrunk.err" >> "$diag"
			cat "$work/shrunk.err" >> "$work/shrunk.out"
			[ "$rc" -eq 1 ] && serr=$((serr+1))
			if [ "$rc" -gt 1 ]; then
				scrash=$((scrash+1))
				[ "$scrash" -le 5 ] && \
				  echo "       $sec shrunk to $ns $flag -> exit $rc"
			elif [ "$rc" -eq 0 ]; then
				sacc=$((sacc+1))
				classify_accept "$work/shrunk.bin" \
					"$work/shrunk.out" "$flag"
				sobj=$((sobj+ca_obj))
				ssilent=$((ssilent+ca_silent))
				[ "$ca_silent" -eq 1 ] && [ "$ssilent" -le 5 ] && \
				  printf '       %s shrunk to %s %s: exit 0 and nothing named; readelf says %s\n' \
					"$sec" "$ns" "$flag" "$ca_reason"
			fi
		done
	done
done
if [ "$stried" -eq 0 ]; then
	bad "section-shrink sweep found no .debug_* sections to shrink"
elif [ "$scrash" -ne 0 ]; then
	bad "section-shrink sweep: $scrash of $stried runs crashed or hung"
elif [ "$serr" -eq 0 ]; then
	bad "section-shrink sweep: nothing was rejected; the sweep is vacuous"
else
	ok "section-shrink sweep ($stried runs over $secs sections, \
$serr rejected, 0 crashed or hung)"
fi
if [ "$ssilent" -ne 0 ]; then
	bad "shrink accepts: $ssilent of the $sacc accepted mutants dropped" \
	    "something readelf objects to, with nothing in our output naming it"
elif [ "$sobj" -eq 0 ]; then
	bad "shrink accepts: readelf objected to none of the $sacc accepted" \
	    "mutants, so nothing here classified anything"
else
	ok "shrink accepts classified ($sacc accepted, readelf objects to \
$sobj of them, each named in our output)"
fi

# ------------------------------- structure-aware mutation of the unit headers
# The three sweeps above are byte-level: truncate the file, or write 0xff over
# three bytes at a time. That cannot produce the values a producer bug or a
# hostile file would actually carry, because 0xff runs give 0xffffffff or a
# number with a zero byte in it: "the declared length plus one", "version 1",
# "address_size 16" and "opcode_base 13" are all out of their reach. This sweep
# reads the unit headers and replaces one named field at a time with a value
# from a table.
#
# It is the first half of the structure-aware fuzzer Milestone 3 asks for, and
# it takes no seed. A seeded sample has to prove the seed is not ignored, which
# derx found its own determinism check failing to do; an enumeration of a table
# has nothing to ignore, and the count of mutants is a fact the shell can check
# against the files on disk.
cat > "$work/fuzz.py" <<'FZPY'
import struct, sys

victim, outdir = sys.argv[1], sys.argv[2]
d = bytearray(open(victim, 'rb').read())
shoff, = struct.unpack_from('<Q', d, 0x28)
shent, shnum, shstrndx = struct.unpack_from('<HHH', d, 0x3a)
stroff, = struct.unpack_from('<Q', d, shoff + shstrndx * shent + 0x18)


def sname(i):
    o, = struct.unpack_from('<I', d, shoff + i * shent)
    return d[stroff + o:d.index(b'\0', stroff + o)].decode()


sec = {}
for i in range(shnum):
    o, sz = struct.unpack_from('<QQ', d, shoff + i * shent + 0x18)
    sec[sname(i)] = (o, sz)
n = 0


def emit(tag, off, width, value):
    """One mutant: `width` bytes at file offset `off` set to `value`."""
    global n
    b = bytearray(d)
    struct.pack_into({1: '<B', 2: '<H', 4: '<I'}[width], b, off,
                     value & (2 ** (8 * width) - 1))
    if bytes(b) == bytes(d):
        return          # the field already holds that value: not a mutant
    open('%s/%s-%03d.bin' % (outdir, tag, n), 'wb').write(bytes(b))
    n += 1


def units(name, least):
    """(file offset, declared length) for every unit in a section."""
    o, sz = sec.get(name, (0, 0))
    pos = 0
    while pos + least <= sz:
        ulen, = struct.unpack_from('<I', d, o + pos)
        if ulen == 0 or ulen >= 0xfffffff0:
            break
        yield o + pos, ulen
        pos += 4 + ulen


LEN = [0, 1, 7, 0x7ffffff0]
VER = [0, 1, 6, 0xffff]
SMALL = [0, 1, 16, 0xff]
abbrev_size = sec.get('.debug_abbrev', (0, 0))[1]

for uoff, ulen in units('.debug_info', 11):
    for v in LEN + [ulen + 1, ulen - 1, sec['.debug_info'][1]]:
        emit('info-len', uoff, 4, v)
    ver, = struct.unpack_from('<H', d, uoff + 4)
    for v in VER:
        emit('info-ver', uoff + 4, 2, v)
    if ver >= 5:
        # DWARF5 put unit_type and address_size before the abbrev offset.
        for v in SMALL + [2, 4, 6]:
            emit('info-ut', uoff + 6, 1, v)
        for v in SMALL:
            emit('info-addrsz', uoff + 7, 1, v)
        abb, dieoff = uoff + 8, uoff + 12
    else:
        for v in SMALL:
            emit('info-addrsz', uoff + 10, 1, v)
        abb, dieoff = uoff + 6, uoff + 10
    for v in [0xffffffff, abbrev_size, 1]:
        emit('info-abbrevoff', abb, 4, v)
    for v in [0, 0xff, 2]:
        emit('info-code', dieoff, 1, v)     # the root DIE's abbrev code

for uoff, ulen in units('.debug_line', 15):
    for v in LEN + [ulen + 1, ulen - 1, sec['.debug_line'][1]]:
        emit('line-len', uoff, 4, v)
    ver, = struct.unpack_from('<H', d, uoff + 4)
    for v in VER:
        emit('line-ver', uoff + 4, 2, v)
    # DWARF5 inserts address_size and segment_selector_size before
    # header_length; the fields after it are in the same order either way.
    hl = uoff + (8 if ver >= 5 else 6)
    if ver >= 5:
        for v in SMALL:
            emit('line-addrsz', uoff + 6, 1, v)
    for v in [0, 1, 0xffffffff, ulen]:
        emit('line-hlen', hl, 4, v)
    for v in SMALL:
        emit('line-mininst', hl + 4, 1, v)
    base = hl + 4 + (1 if ver >= 4 else 0) + 1      # max_ops, default_is_stmt
    for v in SMALL:
        emit('line-linerange', base + 1, 1, v)
    for v in SMALL + [13, 2]:
        emit('line-opcodebase', base + 2, 1, v)

print(n)
FZPY
fzvictim="$work/tiny"
mkdir -p "$work/fz"
fzwant=$(python3 "$work/fuzz.py" "$fzvictim" "$work/fz")
fzrun=0
fzrej=0
fzcrash=0
fzacc=0
fzobj=0
fzsilent=0
for f in "$work/fz"/*.bin; do
	for flag in --info --all; do
		fzrun=$((fzrun+1))
		timeout 10 "$DD" $flag "$f" >"$work/fz.out" 2>"$work/fz.err"
		rc=$?
		cat "$work/fz.err" >> "$diag"
		cat "$work/fz.err" >> "$work/fz.out"
		if [ "$rc" -eq 1 ]; then
			fzrej=$((fzrej+1))
		elif [ "$rc" -gt 1 ]; then
			fzcrash=$((fzcrash+1))
			[ "$fzcrash" -le 5 ] && \
			  echo "       $(basename "$f") $flag -> exit $rc"
		else
			fzacc=$((fzacc+1))
			classify_accept "$f" "$work/fz.out" "$flag"
			fzobj=$((fzobj+ca_obj))
			fzsilent=$((fzsilent+ca_silent))
			[ "$ca_silent" -eq 1 ] && [ "$fzsilent" -le 5 ] && \
			  printf '       %s %s: exit 0 and nothing named; readelf says %s\n' \
				"$(basename "$f")" "$flag" "$ca_reason"
		fi
	done
done
# A generator that wrote the victim unchanged, or the same mutant twice, would
# make this sweep agree with a clean file and call it a pass. Both are checked
# here rather than trusted: every mutant differs from the victim, no two are
# equal, and there are as many files as the generator says it wrote.
fznfile=$(ls "$work/fz" | wc -l)
fzdistinct=$(md5sum "$work/fz"/*.bin | awk '{print $1}' | sort -u | wc -l)
fzvsum=$(md5sum < "$fzvictim" | awk '{print $1}')
fzsame=$(md5sum "$work/fz"/*.bin | awk '{print $1}' | grep -c "$fzvsum")
if [ "$fznfile" -ne "$fzwant" ]; then
	bad "unit-header sweep: $fznfile mutants on disk, generator wrote" \
	    "$fzwant"
elif [ "$fzdistinct" -ne "$fznfile" ]; then
	bad "unit-header sweep: $fznfile mutants, only $fzdistinct distinct," \
	    "so the same header value is being tested twice"
elif [ "$fzsame" -ne 0 ]; then
	bad "unit-header sweep: $fzsame mutants are byte-identical to the" \
	    "victim, so the sweep is partly running against a clean file"
else
	ok "unit-header sweep mutants ($fznfile, all distinct and none equal \
to the file they come from)"
fi
if [ "$fzcrash" -ne 0 ]; then
	bad "unit-header sweep: $fzcrash of $fzrun runs crashed or hung"
elif [ "$fzrej" -eq 0 ]; then
	bad "unit-header sweep: no mutant was rejected; the sweep is vacuous"
else
	ok "unit-header sweep ($fzrun runs over $fznfile mutated header \
fields, $fzrej rejected, 0 crashed or hung)"
fi
if [ "$fzsilent" -ne 0 ]; then
	bad "unit-header accepts: $fzsilent of the $fzacc accepted mutants" \
	    "dropped something readelf objects to, with nothing in our" \
	    "output naming it"
else
	ok "unit-header accepts classified ($fzacc accepted, readelf objects \
to $fzobj of them, each named in our output)"
fi

# ----------------------------- structure-aware mutation of the DIE stream
# The other half of Milestone 3's fuzzer. The unit-header sweep above knows
# where the header fields are because their offsets are fixed; the DIE stream
# has no such layout, since each DIE's length depends on the abbreviation it
# names, so finding the DIEs means decoding the stream.
#
# The offsets come from READELF, not from us. dbginfo prints them too and that
# is exactly why they cannot be used: a sweep whose targets are read off the
# subject tests the places the subject already agrees about. readelf names
# every DIE as "<depth><offset>: Abbrev Number: N" and every attribute as
# "<offset>   DW_AT_x", both section-relative, which is the whole layout this
# sweep needs and none of it ours.
#
# Enumerated, not seeded, for the same reason as the header sweep: a seeded
# sample has to prove the seed is not ignored.
cat > "$work/diefuzz.py" <<'DFPY'
import re, struct, sys

victim, dump, outdir = sys.argv[1], sys.argv[2], sys.argv[3]
d = bytearray(open(victim, 'rb').read())
shoff, = struct.unpack_from('<Q', d, 0x28)
shent, shnum, shstrndx = struct.unpack_from('<HHH', d, 0x3a)
stroff, = struct.unpack_from('<Q', d, shoff + shstrndx * shent + 0x18)
info = None
for i in range(shnum):
    o, = struct.unpack_from('<I', d, shoff + i * shent)
    if d[stroff + o:d.index(b'\0', stroff + o)] == b'.debug_info':
        info, = struct.unpack_from('<Q', d, shoff + i * shent + 0x18)
assert info is not None, 'no .debug_info'

# Both lists are sets, and the attribute offsets have the DIE offsets removed
# from them. DW_FORM_flag_present occupies no bytes, so readelf prints the same
# offset for the flag and for whatever follows it: in `tiny` that is
# "<2f> DW_AT_external" and "<2f> DW_AT_name" for two attributes, and
# "<4c> DW_AT_call_all_calls" sharing an offset with the DIE that starts at
# 0x4c. Without the dedup the sweep wrote the same mutant three times, which
# the distinctness check below reported the moment this went in: 34 mutants,
# 31 distinct.
dies, attrs = set(), set()
for ln in open(dump):
    m = re.match(r'\s*<\d+><([0-9a-f]+)>:\s*Abbrev Number:\s*(\d+)', ln)
    if m:
        if int(m.group(2)) != 0:
            dies.add(int(m.group(1), 16))
        continue
    m = re.match(r'\s*<([0-9a-f]+)>\s+DW_AT_\w+\s*:', ln)
    if m:
        attrs.add(int(m.group(1), 16))
attrs -= dies
dies, attrs = sorted(dies), sorted(attrs)
assert dies and attrs, 'readelf named no DIEs or no attributes'

n = 0


def emit(tag, off, value):
    global n
    b = bytearray(d)
    b[off] = value
    if bytes(b) == bytes(d):
        return
    open('%s/%s-%03d.bin' % (outdir, tag, n), 'wb').write(bytes(b))
    n += 1


# An abbreviation code is a LEB128 and every code in these fixtures is one
# byte. 0 ends a child list, which is wrong wherever a DIE was expected; 1 and
# 2 name a different abbreviation, so the tag and the whole attribute list
# change under a stream that was laid out for another one; 0x7f is a code no
# table declares; 0xff is a continuation byte, which makes the code run into
# the bytes of the DIE's own first attribute.
for off in dies:
    for v in (0, 1, 2, 0x7f, 0xff):
        emit('die-code', info + off, v)

# The first byte of each attribute's value. For a strp or sec_offset that is
# the low byte of an offset, for a data1 the whole value, for an exprloc the
# block length. One byte, because the width is a property of the form and
# reading the form off our own output is the thing this sweep avoids.
for off in attrs:
    emit('die-attr', info + off, 0xff)

print(n)
DFPY
dfvictim="$work/tiny"
mkdir -p "$work/df"
readelf --debug-dump=info "$dfvictim" > "$work/df.dump" 2>/dev/null
# The generator asserts that readelf named some DIEs and some attributes, and
# a failed generator must not read as a sweep of nothing: with its DIE regex
# broken it printed no count, the mutant-count check compared 0 against an
# empty string and said ok, and the glob below iterated once over a filename
# that does not exist. Both are closed here.
if ! dfwant=$(python3 "$work/diefuzz.py" "$dfvictim" "$work/df.dump" \
		"$work/df" 2>"$work/df.gen.err"); then
	bad "DIE-stream sweep: the generator failed:" \
	    "$(tail -1 "$work/df.gen.err")"
	dfwant=-1
fi
dfrun=0
dfrej=0
dfcrash=0
dfacc=0
dfobj=0
dfsilent=0
for f in "$work/df"/*.bin; do
	[ -e "$f" ] || continue		# an unexpanded glob is not a mutant
	for flag in --info --all; do
		dfrun=$((dfrun+1))
		timeout 10 "$DD" $flag "$f" >"$work/df.out" 2>"$work/df.err"
		rc=$?
		cat "$work/df.err" >> "$diag"
		cat "$work/df.err" >> "$work/df.out"
		if [ "$rc" -eq 1 ]; then
			dfrej=$((dfrej+1))
		elif [ "$rc" -gt 1 ]; then
			dfcrash=$((dfcrash+1))
			[ "$dfcrash" -le 5 ] && \
			  echo "       $(basename "$f") $flag -> exit $rc"
		else
			dfacc=$((dfacc+1))
			classify_accept "$f" "$work/df.out" "$flag"
			dfobj=$((dfobj+ca_obj))
			dfsilent=$((dfsilent+ca_silent))
			[ "$ca_silent" -eq 1 ] && [ "$dfsilent" -le 5 ] && \
			  printf '       %s %s: exit 0 and nothing named; readelf says %s\n' \
				"$(basename "$f")" "$flag" "$ca_reason"
		fi
	done
done
dfnfile=$(ls "$work/df" | wc -l)
dfncode=$(ls "$work/df" | grep -c '^die-code-' || true)
dfnattr=$(ls "$work/df" | grep -c '^die-attr-' || true)
dfdistinct=$(md5sum "$work/df"/*.bin | awk '{print $1}' | sort -u | wc -l)
dfvsum=$(md5sum < "$dfvictim" | awk '{print $1}')
dfsame=$(md5sum "$work/df"/*.bin | awk '{print $1}' | grep -c "$dfvsum")
if [ "$dfnfile" -ne "$dfwant" ]; then
	bad "DIE-stream sweep: $dfnfile mutants on disk, generator wrote" \
	    "$dfwant"
elif [ "$dfdistinct" -ne "$dfnfile" ]; then
	bad "DIE-stream sweep: $dfnfile mutants, only $dfdistinct distinct," \
	    "so the same byte is being tested twice"
elif [ "$dfsame" -ne 0 ]; then
	bad "DIE-stream sweep: $dfsame mutants are byte-identical to the" \
	    "victim, so the sweep is partly running against a clean file"
else
	ok "DIE-stream sweep mutants ($dfnfile, all distinct and none equal \
to the file they come from)"
fi
if [ "$dfcrash" -ne 0 ]; then
	bad "DIE-stream sweep: $dfcrash of $dfrun runs crashed or hung"
elif [ "$dfrej" -eq 0 ]; then
	bad "DIE-stream sweep: no mutant was rejected; the sweep is vacuous"
else
	ok "DIE-stream sweep ($dfrun runs over $dfnfile mutated abbrev codes \
and attribute bytes, $dfrej rejected, 0 crashed or hung)"
fi
if [ "$dfsilent" -ne 0 ]; then
	bad "DIE-stream accepts: $dfsilent of the $dfacc accepted mutants" \
	    "dropped something readelf objects to, with nothing in our" \
	    "output naming it"
else
	ok "DIE-stream accepts classified ($dfacc accepted, readelf objects \
to $dfobj of them, each named in our output)"
fi
# A total is not a gate. Deleting the abbrev-code half of the generator left
# this sweep reporting 18 mutants instead of 31 and 2 rejections instead of
# 28, and the suite stayed at 263 passed, 0 failed: nothing compared either
# number to anything, which is the arithmetic behind vtparse's 15 absent
# assertions making a count fall by 14. The two halves are counted separately
# now, each against a floor, with the measured value printed beside it because
# a passing run cannot otherwise see a floor at all. The floors are low on
# purpose: the exact counts follow gcc's layout of tiny.c and a literal would
# break on another gcc, while a half going missing takes its count to zero.
if [ "$dfncode" -lt 10 ] || [ "$dfnattr" -lt 10 ]; then
	bad "DIE-stream halves: $dfncode abbrev-code mutants and $dfnattr" \
	    "attribute-byte mutants, floors 10 and 10; a half of the" \
	    "generator has gone missing and the total alone cannot say so"
else
	ok "DIE-stream halves ($dfncode abbrev-code and $dfnattr \
attribute-byte mutants, floors 10 and 10)"
fi

# Garbage that is not an ELF file at all, plus an ELF with no debug info.
: > "$work/empty"
printf 'not an elf, just text\n' > "$work/text"
head -c 4096 /dev/urandom > "$work/random"
printf '\177ELF\002\001\001' > "$work/stub"
gcc -x c -o "$work/nodebug" - <<'EOF' 2>/dev/null
int main(void) { return 0; }
EOF
junk_ok=1
njunk=0
accepted=0
for j in empty text random stub nodebug; do
	[ -f "$work/$j" ] || continue
	njunk=$((njunk+1))
	timeout 10 "$DD" --all "$work/$j" >/dev/null 2>>"$diag"
	rc=$?
	if [ "$rc" -gt 1 ]; then
		echo "       $j -> exit $rc"
		junk_ok=0
	elif [ "$rc" -eq 0 ]; then
		# Exit 0 means we read the file and had nothing to object to,
		# which for a file that is not an ELF at all is a wrong answer
		# rather than a diagnostic. None of these five is parseable:
		# four are malformed and the fifth has no .debug_abbrev.
		echo "       $j -> exit 0, accepted with no diagnostic"
		accepted=$((accepted+1))
	fi
done
njunk=$((njunk+1))
timeout 10 "$DD" --all "$work/does-not-exist" >/dev/null 2>>"$diag"
[ $? -eq 1 ] || junk_ok=0
# Two literals, because this line forbade without requiring. It asserted only
# that nothing exited above 1, so a refusal silently becoming an acceptance
# passed it: making the bad-magic path print its message and exit 0 left the
# suite reporting 118 passed, 0 failed. A refusal and a wrong answer are
# different results. The count is the other half: an input that failed to be
# created, or was dropped from the list, used to leave the same reassuring
# sentence behind. 6 is five files plus the path that does not exist.
if [ "$njunk" -ne 6 ]; then
	bad "non-ELF inputs: $njunk of 6 were available to run"
elif [ "$accepted" -ne 0 ]; then
	bad "non-ELF inputs: $accepted of $njunk exited 0 instead of refusing"
elif [ "$junk_ok" -eq 1 ]; then
	ok "non-ELF and missing-debug-info inputs all refuse, exit 1 ($njunk inputs)"
else
	bad "non-ELF input did not error cleanly"
fi

# Usage errors. The contract says exit 2 for one of these and nothing read that
# status: 1 and 2 are different answers, and a usage error that exits 1 is
# indistinguishable from a file that failed to parse. Both of the diagnostics
# on this path were in the written-down unreached set, which is how the gap was
# found. There is no outside authority for our own option spelling, so these
# compare against the contract in PLAN.md rather than against readelf.
ufile="$work/${bins%% *}"
[ -f "$ufile" ] || ufile="$work/tiny"
uout=$("$DD" --nope "$ufile" 2>&1 >/dev/null); urc=$?
if [ "$urc" -eq 2 ] && printf '%s\n' "$uout" | grep -q 'unknown option --nope'; then
	ok "usage: an unknown option exits 2 and names the option"
else
	bad "usage: --nope exited $urc, saying: $(printf '%s\n' "$uout" | head -1)"
fi
printf '%s\n' "$uout" >> "$diag"
uout=$("$DD" "$ufile" "$ufile" 2>&1 >/dev/null); urc=$?
if [ "$urc" -eq 2 ] && printf '%s\n' "$uout" | grep -q 'only one FILE'; then
	ok "usage: two FILE arguments exit 2 and say so"
else
	bad "usage: two files exited $urc, saying: $(printf '%s\n' "$uout" | head -1)"
fi
printf '%s\n' "$uout" >> "$diag"
uout=$("$DD" 2>&1 >/dev/null); urc=$?
if [ "$urc" -eq 2 ] && printf '%s\n' "$uout" | grep -q '^usage: dbginfo'; then
	ok "usage: no argument exits 2 with the usage text on stderr"
else
	bad "usage: no argument exited $urc, saying: $(printf '%s\n' "$uout" | head -1)"
fi
# --help is not an error: the text goes to stdout and the status is 0, which is
# the opposite claim and the one a shell pipeline depends on.
uout=$("$DD" --help 2>"$work/help.err"); urc=$?
if [ "$urc" -eq 0 ] && [ ! -s "$work/help.err" ] && \
   printf '%s\n' "$uout" | grep -q '^usage: dbginfo'; then
	ok "usage: --help exits 0 with the text on stdout and nothing on stderr"
else
	bad "usage: --help exited $urc with $(wc -c < "$work/help.err") bytes" \
	    "on stderr"
fi

# A 128-byte ELF declaring 1048576 section headers. The bound that used to stop
# this was shnum > 1<<20, a count against a made-up ceiling, and this file is
# under it: the xmalloc that follows took 50 MB of resident memory, measured
# with /usr/bin/time, before the first header was read and found truncated.
# readelf applies the bound that matters, which needs no constant, and says so
# on stderr: "Reading 4194240 bytes extends past end of file for section
# headers".
#
# Two checks, because the oracle objecting to the fixture and our own refusal
# are different claims, and the refusal is checked on its MESSAGE: the old code
# exited 1 too, one allocation later.
cat > "$work/shdrbomb.py" <<'SBPY'
import struct, sys
d = bytearray(128)
d[0:4] = b"\x7fELF"
d[4] = 2          # ELFCLASS64
d[5] = 1          # little-endian
d[6] = 1          # EV_CURRENT
struct.pack_into("<Q", d, 0x28, 64)               # e_shoff
struct.pack_into("<HHH", d, 0x3a, 64, 0xffff, 0)  # shentsize, shnum, shstrndx
struct.pack_into("<Q", d, 64 + 0x20, 1 << 20)     # extended count in shdr 0
open(sys.argv[1], "wb").write(d)
SBPY
python3 "$work/shdrbomb.py" "$work/shdrbomb"
readelf -S -W "$work/shdrbomb" >/dev/null 2>"$work/shdrbomb.err"
if grep -q 'extends past end of file for section headers' \
	"$work/shdrbomb.err"; then
	ok "shdrbomb oracle (readelf: the header table extends past end of file)"
else
	bad "shdrbomb oracle: readelf did not object to a 128-byte file with" \
	    "1048576 section headers, so the fixture no longer reaches the case"
fi
sbout=$("$DD" --sections "$work/shdrbomb" 2>&1)
sbrc=$?
printf '%s\n' "$sbout" >> "$diag"
if [ "$sbrc" -ne 1 ]; then
	bad "shdrbomb refused: exit $sbrc on a 128-byte file declaring 1048576" \
	    "section headers"
elif ! printf '%s\n' "$sbout" | grep -q 'does not fit in a 128-byte file'; then
	bad "shdrbomb refused: refused for another reason, so the size bound" \
	    "did not run: $(printf '%s\n' "$sbout" | head -1)"
else
	ok "shdrbomb refused (by the table not fitting the file, not by a ceiling)"
fi

# ------------------------------------- malformed ELF headers, hand-built
# Eleven diagnostics the reachability check found unreached are answered here.
# Nine are header refusals: no fixture in this file has an EI_CLASS neither of
# the two defined values, or header fields read at the wrong offsets or in the
# wrong byte order, or stops inside the ELF header, or has no section headers,
# or has a .debug_info that is compressed or claims more bytes than the file
# holds. The corruption sweeps only ever touch the
# .debug_* sections, and the truncation sweep cuts the file off at the end, so
# the header fields themselves were never wrong in any input. The other two
# are a reserved unit length in each of the two sections that hold units.
#
# Each one is tiny with a few bytes patched. The claim is in two halves: we
# refuse with the message for that field rather than for something else, and
# readelf gets no compilation unit out of the same file. readelf is silent on
# stderr for one of the nine (e_shoff zeroed, where it simply reports no
# sections), so "readelf objects" is not the uniform test and "readelf reads no
# CU" is.
mkdir -p "$work/elfmut"
cat > "$work/elfmut.py" <<'PY'
import struct, sys

src, out = sys.argv[1], sys.argv[2]
d = bytearray(open(src, 'rb').read())
shoff, = struct.unpack_from('<Q', d, 0x28)
shent, shnum, shstrndx = struct.unpack_from('<HHH', d, 0x3a)
stroff, = struct.unpack_from('<Q', d, shoff + shstrndx * shent + 0x18)


def name(i):
    o, = struct.unpack_from('<I', d, shoff + i * shent)
    return d[stroff + o:d.index(b'\0', stroff + o)].decode()


sec = dict((name(i), shoff + i * shent) for i in range(shnum))
info = sec['.debug_info']


def write(n, f):
    b = bytearray(d)
    f(b)
    open(out + '/' + n, 'wb').write(bytes(b))


# A 64-bit file relabelled as 32-bit. Not a refusal on EI_CLASS any more:
# e_shoff is read from 0x20, which in a 64-bit header is e_phoff and is 0 in a
# relocatable object, so the file declares no section headers. readelf makes
# nothing of it either.
write('class32', lambda b: b.__setitem__(4, 1))        # EI_CLASS = ELFCLASS32
write('badclass', lambda b: b.__setitem__(4, 3))       # EI_CLASS, neither
# EI_DATA = ELFDATA2MSB on a file whose bytes are little-endian. Big-endian is
# read now, so this is no longer a refusal on EI_DATA: every multi-byte field
# in the header comes out byte-swapped and e_shoff lands past the end of the
# file, which is the same thing readelf makes of it.
write('bigendian', lambda b: b.__setitem__(5, 2))      # EI_DATA = ELFDATA2MSB
write('noshdr', lambda b: b.__setitem__(slice(0x28, 0x30), b'\0' * 8))
write('shentsize', lambda b: struct.pack_into('<H', b, 0x3a, 32))
# e_shnum = 0xffff means the real count is in section header 0 (ELF gABI), and
# a table that starts 8 bytes from the end cannot hold that header.
write('extnum', lambda b: (struct.pack_into('<Q', b, 0x28, len(b) - 8),
                           struct.pack_into('<H', b, 0x3c, 0xffff)))
write('compressed', lambda b: struct.pack_into(
    '<Q', b, info + 8, struct.unpack_from('<Q', b, info + 8)[0] | 0x800))
write('bigsize', lambda b: struct.pack_into('<Q', b, info + 0x20, len(b) * 2))
# Stops inside the 64-byte ELF header, which no truncation prefix in the sweep
# above does either: that sweep steps by size/200 over a 17000-byte file.
open(out + '/trunchdr', 'wb').write(bytes(d[:32]))

# 0xfffffff0 to 0xfffffffe as a unit length are reserved values, and 0xffffffff
# is the one that means 64-bit DWARF. The corruption sweeps write 0xff over
# three bytes at a time, which gives 0xffffffff or a value with a zero byte in
# it, so a reserved length is one of the few shapes they cannot produce.
for secname, out_name in (('.debug_info', 'resinfo'),
                          ('.debug_line', 'resline')):
    b = bytearray(d)
    off, = struct.unpack_from('<Q', b, sec[secname] + 0x18)
    struct.pack_into('<I', b, off, 0xfffffff0)
    open(out + '/' + out_name, 'wb').write(bytes(b))

# One byte: a LEB128 continuation byte as the last byte of .debug_info, so the
# abbreviation code of the last DIE runs off the end of the section. The
# exhaustive sweep writes 0xff over three bytes at a time and spills the other
# two into whatever section the linker put next, which here is .debug_abbrev:
# the abbrev dump then objects first and this path never prints. A sweep whose
# window is wider than one byte cannot reach the last byte of a section
# cleanly.
b = bytearray(d)
off, size = struct.unpack_from('<QQ', b, info + 0x18)
b[off + size - 1] = 0xff
open(out + '/dieeof', 'wb').write(bytes(b))
PY
if python3 "$work/elfmut.py" "$work/tiny" "$work/elfmut"; then
	pcu=$(readelf --debug-dump=info "$work/tiny" 2>/dev/null \
		| grep -c 'Compilation Unit @')
	if [ "$pcu" -gt 0 ]; then
		ok "elfhdr oracle (readelf reads $pcu compilation unit(s) from the \
unpatched file all ten are built from)"
	else
		bad "elfhdr oracle: readelf reads no compilation unit from the" \
		    "unpatched fixture, so every check below would pass for" \
		    "the wrong reason"
	fi
	for spec in \
	  "class32 1 no section headers" \
	  "badclass 1 unknown ELF class (EI_CLASS=3)" \
	  "bigendian 1 does not fit in a" \
	  "trunchdr 1 truncated ELF header" \
	  "noshdr 1 no section headers" \
	  "shentsize 1 implausible e_shentsize 32" \
	  "extnum 1 truncated section header 0" \
	  "compressed 1 compression type 80, only zlib (1) is supported" \
	  "bigsize 0 extends past end of file, treating as empty"; do
		mname=${spec%% *}; mrest=${spec#* }
		mwant=${mrest%% *}; mmsg=${mrest#* }
		mout=$(timeout 10 "$DD" --all "$work/elfmut/$mname" 2>&1 >/dev/null)
		mrc=$?
		printf '%s\n' "$mout" >> "$diag"
		mcu=$(readelf --debug-dump=info "$work/elfmut/$mname" 2>/dev/null \
			| grep -c 'Compilation Unit @')
		if [ "$mrc" -ne "$mwant" ]; then
			bad "elfhdr $mname: exit $mrc, expected $mwant:" \
			    "$(printf '%s\n' "$mout" | head -1)"
		elif ! printf '%s\n' "$mout" | grep -q "$mmsg"; then
			bad "elfhdr $mname: answered for another reason, so that" \
			    "field's check did not run:" \
			    "$(printf '%s\n' "$mout" | head -1)"
		elif [ "$mcu" -ne 0 ]; then
			bad "elfhdr $mname: readelf still reads $mcu compilation" \
			    "unit(s) from it, so refusing it is our disagreement" \
			    "with readelf rather than a malformed file"
		else
			ok "elfhdr $mname (exit $mwant, $mmsg; readelf reads no" \
			   "compilation unit either)"
		fi
	done
	# A reserved unit length, one per section that has units in it. The
	# oracle is a different readelf dump for each, and neither is the "no
	# compilation unit" test above: a reserved length in .debug_line
	# leaves the info dump reading its CU perfectly well. readelf warns and
	# exits nonzero on the dump that reads the broken section.
	for spec in "resinfo info CU @0x0: reserved length" \
	            "resline rawline line unit @0x0: reserved length" \
	            "dieeof info truncated DIE at"; do
		mname=${spec%% *}; mrest=${spec#* }
		mdump=${mrest%% *}; mmsg=${mrest#* }
		mout=$(timeout 10 "$DD" --all "$work/elfmut/$mname" 2>&1 >/dev/null)
		mrc=$?
		printf '%s\n' "$mout" >> "$diag"
		readelf "--debug-dump=$mdump" "$work/elfmut/$mname" \
			>/dev/null 2>"$work/elfmut/$mname.re"
		rerc=$?
		if [ "$rerc" -eq 0 ] && [ ! -s "$work/elfmut/$mname.re" ]; then
			bad "elfhdr $mname oracle: readelf --debug-dump=$mdump" \
			    "read it without complaint, so a reserved length is" \
			    "not what makes this file malformed"
		elif [ "$mrc" -ne 1 ]; then
			bad "elfhdr $mname: exit $mrc, expected 1:" \
			    "$(printf '%s\n' "$mout" | head -1)"
		elif ! printf '%s\n' "$mout" | grep -q "$mmsg"; then
			bad "elfhdr $mname: refused for another reason:" \
			    "$(printf '%s\n' "$mout" | head -1)"
		else
			ok "elfhdr $mname (exit 1, $mmsg; readelf --debug-dump=\
$mdump objects too)"
		fi
	done
else
	bad "elfhdr: could not build the eleven patched ELF files"
fi

# The nested unit-level attribute, against readelf. Two checks, because the
# oracle objecting to the fixture and the two tools resolving the same strings
# are different claims: readelf warns about the duplicate base, and a run where
# it stopped warning would mean the fixture had stopped being malformed.
for bs in $basesyn $basesyn_rev; do
	[ -n "$bs" ] || continue
	readelf --debug-dump=info "$work/$bs" >"$work/$bs.re" 2>"$work/$bs.err"
	rerc=$?
	rn=$(sed -n 's/.*DW_AT_name *: (indexed string: [0-9]*): //p' \
		"$work/$bs.re" | tr '\n' ' ')
	# Both exit statuses are read. The first draft of this check took the
	# oracle's stdout and the subject's stdout and compared the two name
	# lists alone, which is the shape gitobj's 1498-object sweep had for as
	# long as it existed: a tool that prints the right answer and then dies
	# counts as agreement. readelf exits 0 here and warns on stderr, which
	# is what the first branch below requires, and dbginfo must exit 0 too.
	"$DD" --info "$work/$bs" >"$work/$bs.mine" 2>>"$diag"
	mrc=$?
	mn=$(sed -n 's/^    DW_AT_name = "\(.*\)"$/\1/p' "$work/$bs.mine" \
		| tr '\n' ' ')
	if [ "$rerc" -ne 0 ]; then
		bad "$bs oracle (readelf exited $rerc on the fixture)"
	elif ! grep -q 'multiple str_offsets_base' "$work/$bs.err"; then
		bad "$bs oracle (readelf did not object to the second" \
		    "str_offsets_base; the fixture no longer reaches the case)"
	elif [ "$(printf '%s' "$rn" | wc -w)" -ne 3 ]; then
		bad "$bs oracle (readelf resolved $(printf '%s' "$rn" | wc -w)" \
		    "indexed names, expected 3)"
	else
		ok "$bs oracle (readelf warns about the duplicate base and" \
		   "resolves 3 indexed names)"
	fi
	if [ "$mrc" -ne 0 ]; then
		bad "$bs names: dbginfo exited $mrc"
	elif [ "$rn" = "$mn" ]; then
		ok "$bs names ($rn, both tools exit 0)"
	else
		bad "$bs names: readelf [$rn] ours [$mn]"
	fi
done

# DW_FORM_ref_addr, including one that points past the end of .debug_info.
# Two claims: readelf still finds both references in the fixture, and the two
# tools print the same pair. The second is what pins the asymmetry with
# ref_check as deliberate: readelf prints the dangling one bare and so do we.
if [ -n "$refsyn" ]; then
	readelf --debug-dump=info "$work/$refsyn" >"$work/refsyn.re" \
		2>"$work/refsyn.err"
	rerc=$?
	rt=$(sed -n 's/.*DW_AT_type *: *//p' "$work/refsyn.re" | tr -d ' ' \
		| tr '\n' ' ')
	"$DD" --info "$work/$refsyn" >"$work/refsyn.mine" 2>>"$diag"
	mrc=$?
	mt=$(sed -n 's/^ *DW_AT_type = *//p' "$work/refsyn.mine" | tr -d ' ' \
		| tr '\n' ' ')
	nrt=$(printf '%s' "$rt" | wc -w)
	if [ "$rerc" -ne 0 ] || [ -s "$work/refsyn.err" ]; then
		bad "refsyn oracle (readelf exited $rerc," \
		    "$(wc -c < "$work/refsyn.err") bytes on stderr)"
	elif [ "$nrt" -ne 2 ]; then
		bad "refsyn oracle: readelf found $nrt DW_AT_type values," \
		    "expected 2, so the fixture no longer holds a ref_addr" \
		    "that resolves and one that does not"
	else
		ok "refsyn oracle (readelf reads both ref_addr values: $rt)"
	fi
	if [ "$mrc" -ne 0 ]; then
		bad "refsyn refs: dbginfo exited $mrc"
	elif [ "$rt" = "$mt" ]; then
		ok "refsyn refs ($rt both tools, exit 0 each)"
	else
		bad "refsyn refs: readelf [$rt] ours [$mt]"
	fi
else
	bad "refsyn: the hand-assembled ref_addr fixture did not build"
fi

# ----------------------------------------- the same DWARF in both byte orders
# Every fixture above is little-endian, because gcc on this machine emits
# nothing else, and until now the program refused anything that was not:
# EI_DATA != 1 was a refusal, so the whole of rd_fixed had one byte order and
# no input could say whether that was a choice or an assumption.
#
# The fixture is written here rather than compiled, because a big-endian
# object needs a cross compiler and the suite must not need one. The DWARF is
# described once and emitted twice, in the two byte orders, so the two files
# hold the same facts and readelf has to read the same values out of both.
# That pair is what makes the comparison worth anything: a reader that swaps
# the ELF header and not the DWARF, or the other way round, agrees with
# readelf on one file and not the other, and a generator that quietly wrote
# the same bytes twice fails the third check rather than agreeing twice about
# nothing.
cat > "$work/endian.py" <<'ENPY'
import struct, sys, zlib

out, cls, order = sys.argv[1], int(sys.argv[2]), sys.argv[3]
# SHF_COMPRESSED, written here rather than taken from gcc -gz=zlib so that the
# fixture needs no compiler feature and no linker. The compressed form of a
# section is an Elf32_Chdr or Elf64_Chdr, which differ by a reserved word and
# by field width, followed by a zlib stream; sh_size is then the compressed
# length. Both Chdr layouts are reached because the caller asks for one of
# each class.
COMPRESS = len(sys.argv) > 4 and sys.argv[4] == 'z'
SHF_COMPRESSED = 0x800
# 'r' adds a DW_AT_ranges on the root DIE and a .debug_rnglists holding one
# DW_RLE_offset_pair. The root already carries DW_AT_low_pc, and an
# offset_pair is read relative to it, so the two absolute addresses readelf
# prints are the only place that rule is visible: every fixture gcc builds
# here puts DW_AT_ranges on a CU with no low_pc at all.
RANGES = len(sys.argv) > 4 and sys.argv[4] == 'r'
# "bad" is little-endian bytes under an EI_DATA the gABI does not define.
# readelf reads such a file as little-endian, silently, exiting 0, so it is
# here to hold a refusal out rather than to provoke one.
E = '>' if order == 'be' else '<'
EI_DATA = {'le': 1, 'be': 2, 'bad': 3}[order]
ASZ = 4 if cls == 32 else 8
LOW_PC = 0x11223344 if ASZ == 4 else 0x1122334455667788


def u8(v):  return struct.pack('B', v)
def u16(v): return struct.pack(E + 'H', v)
def u32(v): return struct.pack(E + 'I', v)
def u64(v): return struct.pack(E + 'Q', v)
def word(v): return u32(v) if ASZ == 4 else u64(v)


def uleb(v):
    b = b''
    while True:
        c = v & 0x7f
        v >>= 7
        b += u8(c | (0x80 if v else 0))
        if not v:
            return b


# .debug_str, with each offset taken as the string goes in.
strs, stroff = b'', {}
for s in ('dbginfo endian fixture', 'endian.c', 'subject', 'long int'):
    stroff[s] = len(strs)
    strs += s.encode() + b'\0'

# code, tag, has-children, [(attribute, form)]. Between them these reach a
# 2-byte, a 4-byte and an 8-byte field, which is the whole point: data1 and
# the LEB128 codes read the same either way round and prove nothing.
ROOT = [(0x25, 0x0e), (0x03, 0x0e), (0x13, 0x05), (0x11, 0x01)]
if RANGES:
    ROOT.append((0x55, 0x17))                  # DW_AT_ranges, sec_offset
ABBREV = [
    (1, 0x11, 1, ROOT),
    (2, 0x34, 0, [(0x03, 0x0e), (0x3b, 0x05), (0x49, 0x13)]),
    (3, 0x24, 0, [(0x03, 0x0e), (0x0b, 0x0b), (0x3e, 0x0b)]),
]
abbrev = b''
for code, tag, kids, attrs in ABBREV:
    abbrev += uleb(code) + uleb(tag) + u8(kids)
    for a, f in attrs:
        abbrev += uleb(a) + uleb(f)
    abbrev += uleb(0) + uleb(0)
abbrev += uleb(0)

# The variable's DW_FORM_ref4 names the base_type, whose offset depends on the
# size of the variable DIE, so the body is laid out rather than guessed at.
hdr_len = 4 + 2 + 1 + 1 + 4      # length, version, unit_type, addr_size, abbrev
cu = uleb(1) + u32(stroff['dbginfo endian fixture']) \
     + u32(stroff['endian.c']) + u16(29) + word(LOW_PC)
# The list starts straight after the 12-byte .debug_rnglists header, and the
# two offsets are deliberately not round so that a reader taking the base from
# the ELF class or from zero cannot land on the same answer by accident.
RNG_OFF, RNG_LO, RNG_HI = 12, 0x10, 0x20
rnglists = b''
if RANGES:
    cu += u32(RNG_OFF)
    body_r = u16(5) + u8(ASZ) + u8(0) + u32(0) \
        + u8(0x04) + uleb(RNG_LO) + uleb(RNG_HI) + u8(0x00)
    rnglists = u32(len(body_r)) + body_r
base_at = hdr_len + len(cu) + len(uleb(2) + u32(0) + u16(0) + u32(0))
cu += uleb(2) + u32(stroff['subject']) + u16(4660) + u32(base_at)
cu += uleb(3) + u32(stroff['long int']) + u8(ASZ) + u8(0x05)  # DW_ATE_signed
cu += uleb(0)
body = u16(5) + u8(1) + u8(ASZ) + u32(0) + cu
info = u32(len(body)) + body

SECS = [('', 0, b''), ('.debug_abbrev', 1, abbrev), ('.debug_info', 1, info),
        ('.debug_str', 1, strs)]
if RANGES:
    SECS.append(('.debug_rnglists', 1, rnglists))
SECS.append(('.shstrtab', 3, b''))
shstr, shname = b'', {}
for n, _, _ in SECS:
    shname[n] = len(shstr)
    shstr += n.encode() + b'\0'
SECS[-1] = ('.shstrtab', 3, shstr)

EHSIZE = 52 if cls == 32 else 64
SHENTSIZE = 40 if cls == 32 else 64
def squeeze(name, data):
    if not COMPRESS or not name.startswith('.debug_'):
        return data, 0
    chdr = u32(1)                              # ELFCOMPRESS_ZLIB
    if cls == 64:
        chdr += u32(0)                         # ch_reserved
    chdr += word(len(data)) + word(1)          # ch_size, ch_addralign
    return chdr + zlib.compress(data, 9), SHF_COMPRESSED


pos, placed = EHSIZE, []
for n, t, data in SECS:
    data, fl = squeeze(n, data)
    placed.append((n, t, 0 if not n else pos, data, fl))
    if n:
        pos += len(data)
shoff = (pos + 7) & ~7

d = bytearray()
d += b'\x7fELF' + u8(1 if cls == 32 else 2) + u8(EI_DATA) + u8(1) + b'\0' * 9
# ET_REL, and a machine that really is this class and byte order, so that
# readelf's own header dump is self-consistent and the file is not a thing no
# linker would ever produce: i386, x86-64, PowerPC, S/390.
MACH = {(32, 'le'): 3, (64, 'le'): 62, (32, 'be'): 20, (64, 'be'): 22}
d += u16(1) + u16(MACH[(cls, 'be' if order == 'be' else 'le')]) + u32(1)
d += word(0) + word(0) + word(shoff) + u32(0)
d += u16(EHSIZE) + u16(32 if cls == 32 else 56) + u16(0) + u16(SHENTSIZE) \
     + u16(len(SECS)) + u16(len(SECS) - 1)
assert len(d) == EHSIZE, len(d)
for n, t, off, data, fl in placed:
    if n:
        d += data
d += b'\0' * (shoff - len(d))
for n, t, off, data, fl in placed:
    h = u32(shname[n]) + u32(t) + word(fl) + word(0)
    h += word(off) + word(len(data) if n else 0)
    h += u32(0) + u32(0) + word(1) + word(0)
    assert len(h) == SHENTSIZE, len(h)
    d += h
open(out, 'wb').write(bytes(d))
ENPY

# Both dumps reduced to the same list of facts. readelf writes an attribute's
# value with a prefix naming where the string came from and a parenthesised
# spelling of an enumerated code; we write neither, and the two formats have
# nothing else in common. What is compared is the (tag, attribute, value)
# sequence, so a DIE in the wrong place or an attribute read off by one fails
# rather than being normalised away.
cat > "$work/endiancmp.py" <<'ENCPY'
import re, sys


def norm(v):
    v = v.strip()
    # Our DW_AT_ranges value is followed by the expanded list, which readelf
    # prints in a dump of its own. The pairs are compared there; here the
    # value is the section offset both tools print.
    v = re.sub(r'\s*\[0x[0-9a-f]+-0x[0-9a-f]+\]', '', v)
    v = re.sub(r'^\((?:indirect |indexed )?(?:line )?string[^)]*\):\s*', '', v)
    if len(v) > 1 and v[0] == '"' and v[-1] == '"':
        v = v[1:-1]
    return re.split(r'[\t ]*\(', v)[0].strip()


def readelf(path):
    out = []
    for l in open(path):
        m = re.match(r'\s*(Length|Version|Abbrev Offset|Pointer Size):\s*'
                     r'(\S+)', l)
        if m:
            out.append('cu %s %d' % (m.group(1).split()[0].lower(),
                                     int(m.group(2), 0)))
            continue
        m = re.match(r'\s*<\d+><[0-9a-f]+>:\s*Abbrev Number:\s*\d+\s*'
                     r'\((DW_TAG_\w+)\)', l)
        if m:
            out.append('tag ' + m.group(1))
            continue
        m = re.match(r'\s*<[0-9a-f]+>\s+(DW_AT_\w+)\s*:\s*(.*)', l)
        if m:
            out.append('%s %s' % (m.group(1), norm(m.group(2))))
    return out


def ours(path):
    out = []
    for l in open(path):
        m = re.match(r'CU @\S+ len=(\S+) version=(\d+) \S+ abbrev_off=(\S+) '
                     r'addr_size=(\d+)', l)
        if m:
            for k, v in zip(('length', 'version', 'abbrev', 'pointer'),
                            m.groups()):
                out.append('cu %s %d' % (k, int(v, 0)))
            continue
        m = re.match(r'\s*<\d+><0x[0-9a-f]+>\s*(DW_TAG_\w+)', l)
        if m:
            out.append('tag ' + m.group(1))
            continue
        m = re.match(r'\s*(DW_AT_\w+)\s*=\s*(.*)', l)
        if m:
            out.append('%s %s' % (m.group(1), norm(m.group(2))))
    return out


a = readelf(sys.argv[1]) if sys.argv[3] == 'readelf' else ours(sys.argv[1])
b = readelf(sys.argv[2]) if sys.argv[4] == 'readelf' else ours(sys.argv[2])
if a != b:
    for i in range(max(len(a), len(b))):
        x = a[i] if i < len(a) else '<end>'
        y = b[i] if i < len(b) else '<end>'
        if x != y:
            print('first difference at fact %d: [%s] vs [%s]' % (i, x, y))
            break
    sys.exit(1)
# The fixture is fixed, so the count is a literal rather than a floor: an
# attribute dropped from both sides at once is a shrinking agreement, which a
# floor set below it cannot see. The caller says which literal, because the
# ranges variant carries one attribute more.
want = int(sys.argv[5]) if len(sys.argv) > 5 else 17
if len(a) != want:
    print('%d facts, not the %d the fixture holds' % (len(a), want))
    sys.exit(1)
print('%d facts' % len(a))
ENCPY

for ec in 64 32; do
    for eo in le be bad; do
	ef="endian$ec$eo"
	python3 "$work/endian.py" "$work/$ef" "$ec" "$eo" || {
		bad "$ef: the generator did not write the fixture"
		continue
	}
	readelf --debug-dump=info "$work/$ef" \
		>"$work/$ef.re" 2>"$work/$ef.err"
	erc=$?
	ecu=$(grep -c 'Compilation Unit @' "$work/$ef.re")
	if [ "$erc" -ne 0 ] || [ -s "$work/$ef.err" ]; then
		bad "$ef oracle: readelf exited $erc with" \
		    "$(wc -c < "$work/$ef.err") bytes on stderr, so the" \
		    "fixture is malformed rather than merely of this class" \
		    "and byte order"
		continue
	elif [ "$ecu" -ne 1 ]; then
		bad "$ef oracle: readelf read $ecu compilation units," \
		    "expected 1"
		continue
	else
		ok "$ef oracle (readelf reads one CU, silent on stderr)"
	fi
	"$DD" --info "$work/$ef" >"$work/$ef.mine" 2>>"$diag"
	emrc=$?
	ediff=$(python3 "$work/endiancmp.py" "$work/$ef.re" \
		"$work/$ef.mine" readelf ours 2>&1)
	if [ "$emrc" -ne 0 ]; then
		bad "$ef: dbginfo exited $emrc"
	elif [ -n "${ediff##*facts}" ] || [ -z "$ediff" ]; then
		bad "$ef: $ediff"
	else
		agree=$((agree + 1))
		ok "$ef ($ediff agree with readelf, exit 0)"
	fi
    done
    # Without this the two halves above could each agree with readelf about a
    # different unit, which is what a generator writing little-endian bytes
    # under a big-endian ELF header would produce.
    epair=$(python3 "$work/endiancmp.py" "$work/endian${ec}le.re" \
	"$work/endian${ec}be.re" readelf readelf 2>&1)
    if [ -n "${epair##*facts}" ] || [ -z "$epair" ]; then
	bad "endian$ec pair: readelf reads different DWARF out of the two" \
	    "fixtures, so they are not the same unit in two byte orders:" \
	    "$epair"
    else
	ok "endian$ec pair (readelf reads the same $epair from both byte" \
	   "orders)"
    fi
done

# SHF_COMPRESSED, which was a refusal until zlib was linked. Go and Rust ship
# debug info this way by default, so the most interesting real input was the
# one we declined. One fixture per ELF class, because the compression header
# is 12 bytes in a 32-bit object and 24 in a 64-bit one: the second has a
# reserved word the first has not, and a reader that used one layout for both
# would read ch_size out of the wrong place.
#
# The content is the same unit as the fixtures above, so the third check is
# the one that matters: our own answer has to be identical compressed and not,
# all 17 facts of it, which no comparison against readelf alone establishes.
for zspec in "64 le" "32 be"; do
	zc=${zspec% *}; zo=${zspec#* }
	zf="zlib$zc$zo"
	python3 "$work/endian.py" "$work/$zf" "$zc" "$zo" z || {
		bad "$zf: the generator did not write the fixture"
		continue
	}
	zrline=$(readelf -S -W "$work/$zf" 2>/dev/null | grep ' \.debug_info ')
	readelf --debug-dump=info "$work/$zf" >"$work/$zf.re" 2>"$work/$zf.err"
	zrc=$?
	zcu=$(grep -c 'Compilation Unit @' "$work/$zf.re")
	if ! printf '%s' "$zrline" | grep -q ' C  '; then
		bad "$zf oracle: readelf does not report .debug_info as" \
		    "compressed, so the fixture is not the case it is for"
		continue
	elif [ "$zrc" -ne 0 ] || [ -s "$work/$zf.err" ] || [ "$zcu" -ne 1 ]; then
		bad "$zf oracle: readelf exited $zrc with" \
		    "$(wc -c < "$work/$zf.err") bytes on stderr and $zcu" \
		    "compilation units, so it cannot inflate the fixture either"
		continue
	else
		ok "$zf oracle (readelf reports .debug_info compressed and" \
		   "still reads one CU)"
	fi
	"$DD" --info "$work/$zf" >"$work/$zf.mine" 2>>"$diag"
	zmrc=$?
	zdiff=$(python3 "$work/endiancmp.py" "$work/$zf.re" "$work/$zf.mine" \
		readelf ours 2>&1)
	if [ "$zmrc" -ne 0 ]; then
		bad "$zf: dbginfo exited $zmrc"
	elif [ -n "${zdiff##*facts}" ] || [ -z "$zdiff" ]; then
		bad "$zf: $zdiff"
	else
		agree=$((agree + 1))
		ok "$zf ($zdiff agree with readelf, exit 0)"
	fi
	zsame=$(python3 "$work/endiancmp.py" "$work/endian$zc$zo.mine" \
		"$work/$zf.mine" ours ours 2>&1)
	if [ -n "${zsame##*facts}" ] || [ -z "$zsame" ]; then
		bad "$zf: our own answer differs compressed and uncompressed," \
		    "so inflating the section changed the parse: $zsame"
	else
		ok "$zf matches the uncompressed fixture ($zsame, ours both" \
		   "times)"
	fi
done

# The base address a range list is read against, which no fixture gcc builds
# here holds. At -O2 gcc puts DW_AT_ranges on a CU with no DW_AT_low_pc and
# emits DW_RLE_base_address entries, so the rule "the base is the root DIE's
# low_pc" was exercised only by this machine's Go binary: forcing that base to
# 0 left all six core fixtures green and failed `wild` alone, measured. That
# is coverage arriving with the machine.
#
# This fixture holds it instead. The root carries DW_AT_low_pc
# 0x1122334455667788 and a DW_AT_ranges pointing at one DW_RLE_offset_pair of
# 0x10 and 0x20, so readelf prints two absolute addresses that exist only if
# the base came from the unit.
rngf="$work/rngsyn"
if python3 "$work/endian.py" "$rngf" 64 le r; then
	readelf --debug-dump=info "$rngf" >"$rngf.re" 2>"$rngf.err"
	rgrc=$?
	readelf --debug-dump=Ranges "$rngf" >"$rngf.rng" 2>>"$rngf.err"
	rgrc2=$?
	rgpair=$(sed -n 's/^ *[0-9a-f]\{8\} \([0-9a-f]*\) \([0-9a-f]*\) *$/0x\1-0x\2/p' \
		"$rngf.rng" | tr '\n' ' ')
	if [ "$rgrc" -ne 0 ] || [ "$rgrc2" -ne 0 ] || [ -s "$rngf.err" ]; then
		bad "rngsyn oracle: readelf exited $rgrc/$rgrc2 with" \
		    "$(wc -c < "$rngf.err") bytes on stderr"
	elif [ "$rgpair" != "0x1122334455667798-0x11223344556677a8 " ]; then
		bad "rngsyn oracle: readelf resolved the offset pair to" \
		    "[$rgpair], not to the root's low_pc plus 0x10 and 0x20," \
		    "so the fixture does not reach the rule it is for"
	else
		ok "rngsyn oracle (readelf resolves the pair against the" \
		   "root's DW_AT_low_pc: $rgpair)"
	fi
	"$DD" --info "$rngf" >"$rngf.mine" 2>>"$diag"
	rgmrc=$?
	rgmine=$(sed -n 's/.*DW_AT_ranges = [^ ]* \[\(.*\)\]$/\1/p' "$rngf.mine")
	rgdiff=$(python3 "$work/endiancmp.py" "$rngf.re" "$rngf.mine" \
		readelf ours 18 2>&1)
	if [ "$rgmrc" -ne 0 ]; then
		bad "rngsyn: dbginfo exited $rgmrc"
	elif [ -n "${rgdiff##*facts}" ] || [ -z "$rgdiff" ]; then
		bad "rngsyn: $rgdiff"
	else
		agree=$((agree + 1))
		ok "rngsyn ($rgdiff agree with readelf, exit 0)"
	fi
	if [ "$rgmine" != "0x1122334455667798-0x11223344556677a8" ]; then
		bad "rngsyn base: we expanded the offset pair to [$rgmine]," \
		    "where readelf has 0x1122334455667798-0x11223344556677a8:" \
		    "the base address did not come from the root's low_pc"
	else
		agree=$((agree + 1))
		ok "rngsyn base (offset pair resolved against the root's" \
		   "low_pc, same two addresses as readelf)"
	fi
else
	bad "rngsyn: the generator did not write the ranges fixture"
fi

# Four ways a compressed section can be wrong that no sweep above produces:
# the corruption sweeps only touch the .debug_* bytes of an uncompressed
# fixture, and this file had no compressed fixture at all until now. Each is
# three bytes patched over zlib64le, and the claim is the usual pair: we refuse
# for that reason rather than another, and readelf cannot read the section
# either.
cat > "$work/zbad.py" <<'ZBPY'
import struct, sys

src, out = sys.argv[1], sys.argv[2]
d = bytearray(open(src, 'rb').read())
shoff, = struct.unpack_from('<Q', d, 0x28)
shent, shnum, shstrndx = struct.unpack_from('<HHH', d, 0x3a)
stroff, = struct.unpack_from('<Q', d, shoff + shstrndx * shent + 0x18)
info = None
for i in range(shnum):
    o, = struct.unpack_from('<I', d, shoff + i * shent)
    if d[stroff + o:d.index(b'\0', stroff + o)] == b'.debug_info':
        info = shoff + i * shent
assert info is not None
off, size = struct.unpack_from('<QQ', d, info + 0x18)


def write(n, f):
    b = bytearray(d)
    f(b)
    open(out + '/' + n, 'wb').write(bytes(b))


# sh_size of 3, which cannot hold even the first field of an Elf64_Chdr.
write('ztrunc', lambda b: struct.pack_into('<Q', b, info + 0x20, 3))
# ch_size of 0: nothing to inflate into, and a zero-byte allocation is the
# same blindness in miniature as a buffer larger than its data.
write('zsize', lambda b: struct.pack_into('<Q', b, off + 8, 0))
# One byte of the deflate stream, past the Elf64_Chdr and past the two-byte
# zlib header, so it is the compressed data rather than the framing.
write('zjunk', lambda b: b.__setitem__(off + 24 + 4, b[off + 24 + 4] ^ 0xff))
# ch_size 64 bytes larger than the stream really inflates to. zlib says Z_OK
# to this and reports the shorter length, so without the demand that the two
# agree we would parse a section whose last 64 bytes were never written: a
# buffer larger than its data, allocated by us, out of a number in the file.
write('zbig', lambda b: struct.pack_into(
    '<Q', b, off + 8, struct.unpack_from('<Q', b, off + 8)[0] + 64))
ZBPY
if python3 "$work/zbad.py" "$work/zlib64le" "$work/elfmut"; then
	for zspec in "ztrunc truncated compression header" \
	             "zsize implausible decompressed size 0" \
	             "zjunk zlib refused the stream" \
	             "zbig zlib refused the stream"; do
		zbn=${zspec%% *}; zbm=${zspec#* }
		zbout=$(timeout 10 "$DD" --all "$work/elfmut/$zbn" 2>&1 >/dev/null)
		zbrc=$?
		printf '%s\n' "$zbout" >> "$diag"
		readelf --debug-dump=info "$work/elfmut/$zbn" \
			>"$work/elfmut/$zbn.re" 2>/dev/null
		zbcu=$(grep -c 'Compilation Unit @' "$work/elfmut/$zbn.re")
		if [ "$zbrc" -ne 1 ]; then
			bad "zbad $zbn: exit $zbrc, expected 1:" \
			    "$(printf '%s\n' "$zbout" | head -1)"
		elif ! printf '%s\n' "$zbout" | grep -q "$zbm"; then
			bad "zbad $zbn: refused for another reason, so that" \
			    "check did not run:" \
			    "$(printf '%s\n' "$zbout" | head -1)"
		elif [ "$zbcu" -ne 0 ]; then
			bad "zbad $zbn: readelf still reads $zbcu compilation" \
			    "unit(s), so refusing it is our disagreement with" \
			    "readelf rather than a broken stream"
		else
			ok "zbad $zbn (exit 1, $zbm; readelf reads no" \
			   "compilation unit either)"
		fi
	done
else
	bad "zbad: could not build the four broken compressed fixtures"
fi
# ------------------------------- the two claims the program makes about itself
# Found by reading the source rather than by a failing check, which is the
# point of the pair below. dbginfo.c opened with "parse ELF64 + DWARF 4/5" and
# "no libelf, no libdwarf, no zlib", and usage() ended with "DWARF 2-5, 64-bit
# little-endian ELF", all of which had been false for several commits: the
# program reads ELF32, reads both byte orders, and links zlib. Nothing in this
# file read the help text past its exit status, and nothing read the
# dependency list at all. That is the shape cmark's README had for months.
#
# The help text is checked against what the program ACCEPTS, not against a
# literal: each fixture that is accepted contributes the tokens for its class
# and byte order, and every one of those has to appear in the text. So support
# that grows without the text following it fails here, which is the direction
# that misleads whoever runs --help.
helpout=$("$DD" --help 2>/dev/null)
hneed=""
for hspec in "endian64le ELF64 little-endian" "endian32le ELF32 little-endian" \
             "endian64be ELF64 big-endian" "endian32be ELF32 big-endian"; do
	hf=${hspec%% *}; hrest=${hspec#* }
	if "$DD" --info "$work/$hf" >/dev/null 2>&1; then
		hneed="$hneed $hrest"
	fi
done
hmissing=""
for ht in $hneed; do
	case "$helpout" in
	*"$ht"*) ;;
	*) hmissing="$hmissing $ht" ;;
	esac
done
if [ -z "$hneed" ]; then
	bad "help text: no class-and-byte-order fixture was accepted, so the" \
	    "text was compared against nothing"
elif [ -n "$hmissing" ]; then
	bad "help text: the program accepts input the text does not name:" \
	    "$(printf '%s' "$hmissing" | tr ' ' '\n' | sort -u | tr '\n' ' ')" \
	    "is missing from --help"
else
	ok "help text (names every class and byte order the program accepts:\
$(printf '%s' "$hneed" | tr ' ' '\n' | sort -u | tr '\n' ' '))"
fi

# "No libelf, no libdwarf" is the first claim in dbginfo.c and the contract in
# PLAN.md, and it was never read. zlib is linked on purpose and named; a DWARF
# or ELF library would mean the program is not decoding the bytes itself,
# which is the whole premise.
if ! command -v ldd >/dev/null; then
	printf 'SKIP no ldd, so the "no libelf, no libdwarf" claim in\n'
	printf '     dbginfo.c went unchecked\n'
elif ! lddout=$(ldd "$DD" 2>&1); then
	bad "dependencies: ldd failed on $DD, so the claim that no DWARF or" \
	    "ELF library is linked was not checked"
else
	lddbad=$(printf '%s\n' "$lddout" \
		| grep -oE 'lib(elf|dwarf|dw|bfd|zstd)[-.][^ ]*' | sort -u \
		| tr '\n' ' ')
	if [ -n "$lddbad" ]; then
		bad "dependencies: $DD links $lddbad, so \"no libelf, no" \
		    "libdwarf\" is not true of this build"
	else
		ok "dependencies (no libelf, libdwarf, libdw, libbfd or" \
		   "libzstd linked)"
	fi
fi

# --------------------------------------------- the harness's own assertions
# Every green line above is a claim that an assertion ran and agreed. Nothing
# in the file could tell that apart from an assertion that no longer fires at
# all: derx broke its harness twenty ways and ten of them left the suite
# reporting a full pass. So three of the comparator's own assertions are run
# here against inputs chosen to make them fail, and each has to produce FAIL
# lines or this goes red.
# The exit status is read as well as the FAIL lines, because they are two
# separate claims and a harness mutation can break either. Forcing cmp.py to
# exit 0 unconditionally left the suite reporting a full pass until this line
# existed: the only consumer of that status is a guard that reads it when
# there are no FAIL lines, which on a green run is never.
# A minimum count is not enough on its own, which is the arithmetic behind a
# drifting total: vtparse had 15 absent assertions make its count fall by 14.
# Measured here too. Neutering three of the six floors, so that they print
# their ok line and check nothing, leaves exactly 6 FAIL against a minimum of
# 6, and the suite reports 120 passed, 0 failed with half the floors gone.
# check_count cannot see it either, since the lines are still printed. So each
# assertion this exercises is named, and its absence is the failure.
selfcheck() {   # selfcheck NAME MIN_FAILS REQUIRED_NAMES CMD...
	nm=$1; minf=$2; need=$3; shift 3
	out=$("$@" 2>/dev/null)
	rc=$?
	n=$(printf '%s\n' "$out" | grep -c '^FAIL')
	missing=""
	for w in $need; do
		printf '%s\n' "$out" | grep -Eq "^FAIL [^ ]+ $w( |\$)" \
			|| missing="$missing $w"
	done
	if [ -n "$missing" ]; then
		bad "$nm: no FAIL from$missing;" \
		    "$(echo $missing | wc -w) of the assertions it exercises" \
		    "have stopped firing"
	elif [ "$n" -lt "$minf" ]; then
		bad "$nm: produced $n FAIL, expected at least $minf;" \
		    "the assertion it exercises has stopped firing"
	elif [ "$rc" -eq 0 ]; then
		bad "$nm: printed $n FAIL and still exited 0"
	else
		ok "$nm ($n FAIL, exit $rc, at least $minf," \
		   "$(echo $need | wc -w) named)"
	fi
}
# The eleven floors and the eleven comparisons they sit beside, by name.
# sections_nonempty is deliberately not in FLOORS: every fixture here is a real
# ELF with a section header table, so nothing available to this file can make
# that floor fire. It is there against the oracle disappearing, not against two
# empty lists agreeing, and it is unwatched. Said rather than counted.
FLOORS="abbrev_nonempty cu_names_nonempty die_shape_nonempty \
die_names_nonempty subprogram_pcs_nonempty line_rows_nonempty \
line_stmt_nonempty line_headers_nonempty type_targets_nonempty \
enum_values_nonempty"
CMPS="abbrev cu_names die_shape die_names subprogram_pcs line_rows line_stmt \
line_headers type_targets enum_values sections ranges"
# g5opt rather than g5, because the ranges comparison has nothing to compare
# on a fixture built at -O0: with no DW_AT_ranges in it both sides are empty,
# the comparison agrees, and an assertion that cannot be made to fail cannot
# be shown to fire. The two self-checks below said so the moment ranges joined
# the list, which is what they are for.
selfvictim="$work/g5opt"
[ -f "$selfvictim" ] || selfvictim="$work/g5"
[ -f "$selfvictim" ] || selfvictim="$work/tiny"

# The floors, against a binary compiled with no debug information at all.
# readelf exits 0 on it and prints almost nothing, so every comparison agrees
# about an empty set: six of the eleven checks passed before the floors
# existed. All nine floors plus the three exit checks must object.
if [ -f "$work/nodebug" ]; then
	selfcheck harness_floors_fire 10 "$FLOORS" \
		python3 "$work/cmp.py" "$work/nodebug" selftest-nodebug "$DD"
else
	bad "harness_floors_fire: no nodebug fixture to run it against"
fi

# report(), against a stand-in for dbginfo that prints nothing and exits 0.
# readelf has plenty to say about g5, so all six comparisons must disagree.
printf '#!/bin/sh\nexit 0\n' > "$work/mute"
chmod +x "$work/mute"
selfcheck harness_report_fires 12 "$CMPS" \
	python3 "$work/cmp.py" "$selfvictim" selftest-mute "$work/mute"

# The three exit-status checks, against a stand-in that prints nothing and
# exits 1. The mute stub above exits 0, so nothing there could see
# abbrev_exit, info_exit or line_exit stop firing, and forcing mine_abbrev to
# report 0 whatever dbginfo did survived the whole suite. Six comparisons
# disagree and all three exit checks must object: nine.
printf '#!/bin/sh\nexit 1\n' > "$work/dead"
chmod +x "$work/dead"
selfcheck harness_exit_checks_fire 17 \
	"abbrev_exit info_exit line_exit line_headers_exit sections_exit \
ranges_exit $CMPS" \
	python3 "$work/cmp.py" "$selfvictim" selftest-dead "$work/dead"

# oracle_clean, against a readelf that answers correctly and then dies. This
# is the one that found nothing wrong with eleven of eleven checks before the
# status was read at all.
real_readelf=$(command -v readelf)
mkdir -p "$work/badoracle"
cat > "$work/badoracle/readelf" <<SH
#!/bin/sh
$real_readelf "\$@"
r=\$?
case "\$*" in *--debug-dump=*) echo 'readelf: internal error' >&2; exit 1;; esac
exit \$r
SH
chmod +x "$work/badoracle/readelf"
selfcheck harness_oracle_fires 1 oracle_clean \
	env PATH="$work/badoracle:$PATH" \
	python3 "$work/cmp.py" "$selfvictim" selftest-oracle "$DD"

# A directory and /dev/zero-ish input: no reason to crash on either.
timeout 10 "$DD" --info "$root" >/dev/null 2>>"$diag"
rc=$?
if [ "$rc" -le 1 ]; then ok "directory argument errors cleanly"
else bad "directory argument -> exit $rc"; fi

# ------------------------------------------ the error paths the suite reached
# Every refusal this program can print is a format string in dbginfo.c, and
# until now nothing read our stderr: the sweeps sent it to /dev/null or folded
# it into the output they grepped for one pattern, and cmp.py threw it away.
# So the number of error paths compiled in, reachable, and never executed by
# any of the ~3800 invocations above was unknown. sqlr asked the same question
# of itself and found 40 of its 68 unreached.
#
# The answer here was 24 of 44. The unreached set is written down below rather
# than allowed as a fraction, so an error path added without an input that
# reaches it fails this check, and a path that starts being reached fails it
# too, as a list that has gone stale.
cat > "$work/diagcheck.py" <<'PY'
import re, sys

src = open(sys.argv[1]).read()
log = open(sys.argv[2]).read()

# Written down, not counted. Each of these is an error path in dbginfo.c that
# nothing in this file executes; the reason is beside it. A new one has to be
# added here deliberately, which is the point.
EXPECTED_UNREACHED = {
    # No input can exhaust memory on purpose, and a fixture that could would
    # be a fixture about malloc rather than about DWARF.
    "dbginfo: out of memory": "no input exhausts malloc",
    "dbginfo: %s: file too large": "needs a file above half of size_t",
    # Everything else this list used to hold has an input now: nine patched
    # ELF headers, two reserved unit lengths, a LEB128 continuation byte at the
    # end of .debug_info, three usage errors, and five refusals that were
    # deleted because no input could reach them.
}

# Diagnostics are die() and fprintf(stderr, ...). Adjacent string literals are
# concatenated, and a PRI* macro between two of them is part of a conversion.
# Two call sites with the same text are one error path here, which is why the
# five out-of-memory deaths count once.
CALL = re.compile(r'\b(die|fprintf)\s*\(')


def literals(text):
    out = []
    i, depth = 0, 1
    while i < len(text) and depth:
        c = text[i]
        if c == '"':
            j = i + 1
            buf = ""
            while text[j] != '"':
                if text[j] == '\\':
                    buf += {'n': '\n', 't': '\t', '"': '"', '\\': '\\'}.get(
                        text[j + 1], text[j + 1])
                    j += 2
                else:
                    buf += text[j]
                    j += 1
            out.append(buf)
            i = j + 1
            continue
        if c in '([':
            depth += 1
        elif c in ')]':
            depth -= 1
            if not depth:
                break
        elif c == ',' and depth == 1 and out:
            break           # the format argument ends here
        elif c.isalnum() or c == '_':
            k = i
            while k < len(text) and (text[k].isalnum() or text[k] == '_'):
                k += 1
            if out and text[i:k].startswith('PRI'):
                out.append('\x01')
            i = k
            continue
        i += 1
    return "".join(out)


# The two sanitizer probes print to stderr and are not error paths.
plant, on = set(), 0
for n, line in enumerate(src.splitlines(), 1):
    if line.startswith('#ifdef DBGINFO_PLANT_'):
        on = 1
    elif on and line.startswith('#endif'):
        on = 0
    elif on:
        plant.add(n)

diags, seen = [], set()
for m in CALL.finditer(src):
    line = src.count('\n', 0, m.start()) + 1
    if line in plant:
        continue
    rest = src[m.end():]
    if m.group(1) == 'fprintf':
        if not rest.lstrip().startswith('stderr'):
            continue
        rest = rest[rest.index('stderr') + len('stderr'):]
    fmt = literals(rest)
    if not fmt:
        continue
    if m.group(1) == 'die':
        fmt = 'dbginfo: ' + fmt      # die() writes the prefix itself
    fmt = fmt.replace('\n', ' ').strip()
    if fmt in seen:
        continue
    seen.add(fmt)
    # The key is the text as it appears in the source, with the marker for a
    # PRI* macro dropped so that "0x%" PRIx64 reads as "0x%". Keeping the
    # marker in it was the first version's bug: every entry written down
    # below was reported missing from dbginfo.c, because the invisible
    # separator was part of the string being looked up.
    diags.append((line, fmt.replace('\x01', ''), fmt))

CONV = re.compile(r'%[#0-9+\-. ]*(?:\x01|(?:hh|h|ll|l|z|j|t)?[a-zA-Z%])')

reached, unreached = [], []
lines = log.splitlines()
for line, key, fmt in diags:
    # The whole line has to match, not part of it. A message is one line of
    # stderr, and an unanchored pattern lets a short diagnostic claim a line
    # printed by a longer one that starts the same way.
    rx = re.compile('[^\n]*'.join(re.escape(p) for p in CONV.split(fmt)))
    (reached if any(rx.fullmatch(l) for l in lines) else unreached).append(
        (line, key))

bad = []
for line, fmt in unreached:
    if fmt not in EXPECTED_UNREACHED:
        bad.append("dbginfo.c:%d is never executed by this suite and is not "
                   "in the written-down set: %s" % (line, fmt))
by_text = dict((k, l) for l, k, _ in diags)
for fmt in EXPECTED_UNREACHED:
    if fmt not in by_text:
        bad.append("the written-down set names a diagnostic that is not in "
                   "dbginfo.c any more: %s" % fmt)
    elif fmt in dict((f, l) for l, f in reached):
        bad.append("dbginfo.c:%d is reached now and still written down as "
                   "unreached: %s" % (by_text[fmt], fmt))
for b in bad:
    print("FAIL " + b)
print("%d %d %d" % (len(reached), len(diags), len(bad)))
PY
dr=$(python3 "$work/diagcheck.py" "$root/dbginfo.c" "$diag")
drbad=$(printf '%s\n' "$dr" | grep '^FAIL ' || true)
[ -z "$drbad" ] || printf '%s\n' "$drbad" | sed 's/^FAIL /       /'
set -- $(printf '%s\n' "$dr" | tail -1)
if [ "${3:-1}" -ne 0 ]; then
	bad "diagnostics reached: $1 of $2, and the unreached set is not the" \
	    "one written down (see above)"
elif [ "$1" -eq 0 ]; then
	bad "diagnostics reached: 0 of $2, so no invocation above fed the log"
else
	ok "diagnostics reached ($1 of $2 error paths in dbginfo.c; the \
$(($2 - $1)) unreached are written down with a reason each)"
fi

# ------------------------------------------- this file against a broken tool
# The reporting path of this file -- counting the comparator's FAIL lines,
# adding them to the failure counter, and the final test of that counter -- is
# consulted only when something has already gone wrong, so no green run can
# say anything about it. Measured: three separate mutations of it, with nbad
# forced to 0, with the addition to fail dropped, and with the final
# [ "$fail" -eq 0 ] replaced by true, each left the suite reporting a full
# pass and exiting 0. The last of those three would let any red tree commit.
#
# So the whole file runs itself once more with a stand-in for dbginfo that
# prints nothing and exits 0, and has to come out red. It is required to fail
# by counting rather than by dying: a nonzero status AND a nonzero failure
# count on its own summary line.
if [ "${DBGINFO_INNER:-0}" != 1 ]; then
	inner=$(DBGINFO_INNER=1 DD="$work/mute" "$0" 2>&1)
	irc=$?
	ilast=$(printf '%s\n' "$inner" | grep '^[0-9]* passed, [0-9]* failed$' \
		| tail -1)
	ifail=$(printf '%s\n' "$ilast" | sed -n 's/.* \([0-9]*\) failed$/\1/p')
	[ -n "$ifail" ] || ifail=0
	if [ "$irc" -eq 0 ]; then
		bad "self_run_goes_red: this file reported '$ilast' and exited 0" \
		    "against a tool that prints nothing"
	elif [ "$ifail" -eq 0 ]; then
		bad "self_run_goes_red: nonzero exit but '$ilast'; it failed by" \
		    "dying rather than by counting"
	else
		ok "self_run_goes_red (against a mute tool: $ilast, exit $irc)"
	fi
fi

# The host counter had nothing reading it but the line that prints it, so the
# arithmetic on that side of the split was ungated: `core total` watches `pass`
# and would not notice host checks being counted nowhere at all. Each input
# accounts for 29 checks, the comparator's 28 plus the `check_count` line
# beside them, so the gate is on checks rather than on passes and an ordinary
# disagreement with readelf does not fail it a second time. A clone with no
# host inputs expects 0 of them, which is the case this has to stay quiet for.
nhost=0
for b in $host_list; do nhost=$((nhost+1)); done
if [ "$((hpass + hfail))" -eq "$((nhost * 30))" ]; then
	ok "host total ($nhost host inputs, $((nhost * 30)) checks)"
else
	bad "host total: $nhost host inputs accounted for $((hpass + hfail))" \
	    "checks, expected $((nhost * 30))"
fi

# What the headline is not. sqlr found 52 of its 194 "agreements with SQLite"
# never invoked the program under test at all: they were preconditions on the
# oracle, counted as agreements. The answer here is worth printing rather than
# leaving to be assumed. 55 of the core checks put a fact we printed beside the
# same fact from readelf: nine comparisons on each of the six fixtures built
# here, plus the one abbrevsyn can make. The other 112 read readelf alone (the
# nine floors and oracle_clean), or dbginfo alone (its four exit statuses and
# the sweeps), or neither (check_count, the two totals, the nested-base pair,
# and this file checking itself). All of them can fail and several have; none of them is an agreement
# with readelf.
#
# The host side is 9 per input rather than a literal, because all four host
# inputs are real binaries and a clone has none of them.
if [ "$agree" -eq 83 ] && [ "$hagree" -eq "$((nhost * 12))" ]; then
	ok "agreement count ($agree core, $hagree host)"
else
	bad "agreement count: $agree core and $hagree host checks compared a" \
	    "fact against readelf, expected 83 and $((nhost * 12))"
fi

# Gate the two counters against each other. The literal above is the number
# this file expects to produce from inputs it builds itself, so a host input
# counted in the wrong column, or a new check on a core fixture, moves one side
# of this and not the other.
if [ "$((pass + 1))" -eq "$core_expected" ]; then
	ok "core total ($core_expected checks from inputs built here)"
else
	bad "core total: counted $((pass + 1)), expected $core_expected"
fi

# Printed whether or not the host contributed anything, and never folded into
# the headline. A clone on a machine with only gcc and no third-party binary
# with debug info in it prints 0 here, and the two lines together say so.
echo
printf 'plus %d passed from inputs this machine happens to have:%s\n' \
	"$hpass" "$(for b in $host_list; do printf ' %s' "$b"; done)"
printf 'of which %d and %d compare a fact against readelf; the rest read one\n' \
	"$agree" "$hagree"
printf 'tool alone, sweep for crashes, or check this file\n'
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
