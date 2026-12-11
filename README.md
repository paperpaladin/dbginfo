# dbginfo

A single-file C11 program that reads ELF section headers, either class and
either byte order, and decodes DWARF 2 through 5 debug information:
compilation units, abbreviation tables, the DIE tree with attribute values,
the address ranges a `DW_AT_ranges` points at, and the line-number program.
No libelf and no libdwarf. zlib is linked, for `SHF_COMPRESSED` sections and
nothing else.

```
$ cat hello.c
int gv = 3;
int add(int a, int b) { return a + b; }
int main(void) { return add(gv, 1); }

$ gcc -g -O0 -o hello hello.c && dbginfo --info hello | head -12
== .debug_info (158 bytes) ==
CU @0x0 len=0x9a version=5 unit_type=DW_UT_compile abbrev_off=0x0 addr_size=8 dwarf32
<0><0xc> DW_TAG_compile_unit (abbrev 2) [children]
    DW_AT_producer = "GNU C17 14.2.0 -mtune=generic -march=x86-64 -g -O0 -fasynchronous-unwind-tables"
    DW_AT_language = 29 (DW_LANG_C11)
    DW_AT_name = "hello.c"
    DW_AT_comp_dir = "/tmp"
    DW_AT_low_pc = 0x1129
    DW_AT_high_pc = 0x2c
    DW_AT_stmt_list = 0x0
<1><0x2e> DW_TAG_variable (abbrev 3)
    DW_AT_name = "gv"
    DW_AT_decl_file = 1

$ dbginfo --line hello
== .debug_line (89 bytes) ==
line unit @0x0 len=0x55 version=5 addr_size=8 seg_sel=0 min_inst=1 max_ops=1 default_is_stmt=1 line_base=-5 line_range=14 opcode_base=13
  row file=hello.c line=2 addr=0x1129 col=23 stmt=1
  row file=hello.c line=2 addr=0x1133 col=34 stmt=1
  row file=hello.c line=2 addr=0x113b col=39 stmt=1
  row file=hello.c line=3 addr=0x113d col=16 stmt=1
  row file=hello.c line=3 addr=0x1141 col=25 stmt=1
  row file=hello.c line=3 addr=0x1153 col=37 stmt=1
  row file=hello.c line=- addr=0x1155 col=37 stmt=1 end_sequence
```

```
usage: dbginfo [--sections] [--abbrev] [--info] [--line]
                 [--line-headers] [--all] FILE
```

## Why this exists

DWARF is the format every debugger, profiler and crash reporter on Linux
depends on, and it is usually consumed through libdwarf or gdb, which means
very few people have ever watched the bytes. Writing the decoder is the only
way to find out which parts of the format are genuinely hard (the line-number
state machine, DWARF 5's indirect string tables) and which only look hard (the
DIE tree, a flat stream with an implicit depth counter).

It is also an exercise in parsing hostile input. A debug section is
attacker-controlled data in any tool that reads crash dumps from strangers, and
"I added a bounds check where it seemed necessary" is not a defence. So every
read in this program goes through one cursor with a sticky error flag, and
`make test` throws ~2000 truncated and corrupted mutants at it per run.

## The oracle

`readelf` is the authority. binutils' DWARF reader is decades old and was
written independently. Where we disagree, we are wrong.

`t/run.sh` compiles fixtures with `gcc -g`, `gcc -gdwarf-4`, `gcc -gdwarf-3`,
`gcc -gdwarf64`, `g++ -g` and `clang -g` at `-O0` and `-O2`, finds a system
binary with debug info if one exists, then for each one extracts and compares:

| fact | from readelf | from us |
|---|---|---|
| compilation unit names | `--debug-dump=info` | `--info` |
| (`DW_TAG_*`, `DW_AT_name`) over the whole DIE tree | `--debug-dump=info` | `--info` |
| (name, `DW_AT_low_pc`, `DW_AT_high_pc`) per subprogram | `--debug-dump=info` | `--info` |
| every abbreviation declaration: offset, code, tag, children, (attribute, form, implicit value) | `--debug-dump=abbrev` | `--abbrev` |
| (file, line, address) per line-table row | `--debug-dump=decodedline` | `--line` |
| is_stmt per row | `--debug-dump=decodedline` | `--line` |
| the directory and file tables per line unit: entry number, directory index, MD5, name, and the directory joined to the name | `--debug-dump=rawline` | `--line-headers` |
| the DIE each `DW_AT_type` names, by tag and name, resolved through each tool's own offsets | `--debug-dump=info` | `--info` |

2778 abbreviation declaration lines across the eleven binaries agree with
binutils. The number is here because the commit that added the comparison
claimed 2673 in its message, a figure written down rather than measured; the
suite prints the per-binary counts and they add up to 2778. Those last two
rows used to sit below this paragraph, outside the table, so markdown
rendered them as a stray line of pipes.

The last row is the newest and it found a bug on the first run. `decodedline`
prints basenames, so nothing here had ever read a directory index. DWARF 2-4
number the directory table from 1, with index 0 meaning the compilation
directory, which is not in the table at all; DWARF 5 numbers it from 0 and
puts the compilation directory in entry 0. We stored the entries from 0 in
both cases and printed the storage index, so under `-gdwarf-4` and
`-gdwarf-3` a file row saying `dir=1` pointed at a line labelled `[0]`, and
the wild Go binary had the same off-by-one across 2264 entries. The file
table was already right, because it pads index 0. Reverting the one-line fix
gives `FAIL g4 line_headers`, `g4opt`, `g3` and `wild`.

`DW_LNCT_MD5` was the one fact in these two tables readelf had and we had
not: clang records the checksum of every source file it compiled, readelf
prints it, and we read past it, so the column was dropped before comparing.
It is read and printed now, and the comparison covers it.

The two renderings disagreed, and the interesting part is that neither tool
could settle it. readelf prints `0x26c0113b2c8bdf9b550f5ebac1530842` for
`main.c`; we print `420853c1ba5e0f559bdf8b2c3b11c026`, the same sixteen bytes
in the opposite order. `md5sum main.c` is the second of the two, so readelf is
rendering a `DW_FORM_data16` as one little-endian integer and we are printing
the bytes as stored. The harness folds readelf's spelling to storage order,
not ours to readelf's, on that measurement rather than on preference. Two
mutations were watched: printing our bytes in readelf's order and not reading
`DW_LNCT_MD5` at all each give `FAIL c5 line_headers`.

gcc emits no MD5, so this column exists only where clang is installed, and
the `SKIP` line for a machine without clang says so.

The join is compared too, directory text prepended to the file name, printed
as a `path=` field per file entry. readelf's own entry numbers are what make
that cheap: `rawline` prints the DWARF index of each directory, so a file
entry's index can be looked up in readelf's table with no base arithmetic on
that side at all, while ours has to apply the base. Which is exactly where the
off-by-one fixed in the listing would have come back: indexing `dirs[]` with
the raw value, one loop below the comment explaining why that is wrong, gives
`FAIL g4 line_headers`, `g4opt`, `g3` and `wild`, the same four inputs the
original bug failed. The fix not travelling is a shape worth more attention
than the bug: `zipc` had a buffer sized exactly in one function and rounded up
two functions away.

The join rule itself is shared between the two sides and so is not under test:
an absolute file name stands alone, index 0 in DWARF 2-4 means the CU's
compilation directory and is not in the table, anything else is directory,
slash, name. What is under test is which directory goes with which file. An
independent join would need a reader that is not binutils; `decodedline` does
print joined paths in its `CU:` headers, but which of the two forms it prints
depends on a heuristic of its own, so comparing against it would be comparing
renderings.

Beside each of those eight comparisons is a floor asserting readelf found
something to compare, because two empty lists are equal and the comparison
cannot tell "readelf said the same thing" from "readelf said nothing". Only
abbrev and subprogram_pcs had one. Measured on a binary compiled without
`-g`, where `readelf --debug-dump=info` exits 0 and prints almost nothing:
six of the eleven checks passed, agreeing about nothing, and the two existing
floors were the only objection. There are eight floors now.

Separately, `oracle_clean` reads readelf's exit status and its stderr, which
were both discarded. A wrapper that calls the real readelf, prints its
correct output and then exits 1 with a message on stderr scored 11 of 11 on
every fixture and the suite reported `118 passed, 0 failed`. The same wrapper
now gives `158 passed, 11 failed`. "The oracle disagreed", "the oracle had
nothing to say" and "the oracle died" are three different results and each
has its own line.

`oracle_clean` also counts readelf's invocations against a literal, 5 for a
full comparison and 1 for the abbrev-only fixture, because "no fault" and "no
oracle" were otherwise the same result. An `oracle()` returning an empty
answer without running readelf at all printed `ok g5 oracle_clean (0 readelf
runs, exit 0, stderr empty)` on all eleven inputs. The floors turned that run
red, but the line making the claim about the authority was agreeing with
nothing; it now reads `FAIL g5 oracle_clean (readelf ran 0 times, expected
5)`.

The comparison is on extracted facts as multisets, never on raw text. Those
two formats share nothing, and diffing them would measure formatting. The
abbreviation comparison is the one ordered list rather than a multiset,
because the order of codes within a table and of tables within the section
are facts in themselves.

Two normalisations are applied, neither about a byte. Binutils still prints
the DWARF 3 short form for two tags (`DW_TAG_template_type_param` for
`DW_TAG_template_type_parameter`). And where a code has no name, readelf
writes three words with a different first one for the vendor range
(`Unknown AT value: 3f01`, `User TAG value: 0x4201`) against our
`DW_AT_unknown_0x3f01`. The fold runs in one direction only: a code we name
and readelf does not is a disagreement and fails.

The oracle has already earned its keep. It caught dbginfo resolving clang's
*second* compilation unit's strings against the *first* unit's
`DW_AT_str_offsets_base`, because clang emits `DW_AT_name` as
`DW_FORM_strx1` before it declares the base. Every function and variable name
in that CU was wrong, and nothing about the output looked wrong - the strings
were real strings, just the neighbouring ones. The fix is a prescan of the root
DIE for the bases before decoding any attribute.

```
$ make test
cc -std=c11 -O2 -g -Wall -Wextra -Wshadow -Wpedantic -o dbginfo dbginfo.c
[overread] the sanitizer sees the end of the file buffer
[secread] the sanitizer sees the end of .debug_info
./t/run.sh
--- wild binary: /usr/bin/host-spawn
--- oracle: readelf --debug-dump=info / =decodedline
ok   g5 sections (36 section headers)
ok   g5 info_exit
ok   g5 line_exit
ok   g5 cu_names (2 CUs)
ok   g5 die_shape (54 DIEs in tree order)
ok   g5 die_names (42 named DIEs)
ok   g5 line_rows (42 rows)
ok   g5 line_stmt (40 rows)
ok   g5 type_targets (36 DW_AT_type edges)
ok   g5 enum_values (12 enumerated values)
ok   g4 info_exit
ok   g4 line_exit
ok   g4 cu_names (2 CUs)
ok   g4 die_shape (54 DIEs in tree order)
ok   g4 die_names (42 named DIEs)
ok   g4 line_rows (42 rows)
ok   g4 line_stmt (40 rows)
ok   g5opt info_exit
ok   g5opt line_exit
ok   g5opt cu_names (2 CUs)
ok   g5opt die_shape (59 DIEs in tree order)
ok   g5opt die_names (42 named DIEs)
ok   g5opt line_rows (40 rows)
ok   g5opt line_stmt (38 rows)
ok   g4opt info_exit
ok   g4opt line_exit
ok   g4opt cu_names (2 CUs)
ok   g4opt die_shape (59 DIEs in tree order)
ok   g4opt die_names (42 named DIEs)
ok   g4opt line_rows (40 rows)
ok   g4opt line_stmt (38 rows)
ok   g3 info_exit
ok   g3 line_exit
ok   g3 cu_names (2 CUs)
ok   g3 die_shape (54 DIEs in tree order)
ok   g3 die_names (42 named DIEs)
ok   g3 line_rows (42 rows)
ok   g3 line_stmt (40 rows)
ok   tiny info_exit
ok   tiny line_exit
ok   tiny cu_names (1 CUs)
ok   tiny die_shape (3 DIEs in tree order)
ok   tiny die_names (3 named DIEs)
ok   tiny line_rows (4 rows)
ok   tiny line_stmt (3 rows)
ok   d64 info_exit
ok   d64 line_exit
ok   d64 cu_names (2 CUs)
ok   d64 die_shape (54 DIEs in tree order)
ok   d64 die_names (42 named DIEs)
ok   d64 line_rows (42 rows)
ok   d64 line_stmt (40 rows)
ok   cpp5 info_exit
ok   cpp5 line_exit
ok   cpp5 cu_names (1 CUs)
ok   cpp5 die_shape (3208 DIEs in tree order)
ok   cpp5 die_names (1213 named DIEs)
ok   cpp5 line_rows (354 rows)
ok   cpp5 line_stmt (301 rows)
ok   c5 info_exit
ok   c5 line_exit
ok   c5 cu_names (2 CUs)
ok   c5 die_shape (52 DIEs in tree order)
ok   c5 die_names (40 named DIEs)
ok   c5 line_rows (41 rows)
ok   c5 line_stmt (39 rows)
ok   wild info_exit
ok   wild line_exit
ok   wild cu_names (80 CUs)
ok   wild die_shape (60512 DIEs in tree order)
ok   wild die_names (41409 named DIEs)
ok   wild line_rows (122180 rows)
ok   wild line_stmt (119084 rows)
--- robustness: truncation / corruption / non-ELF
ok   truncation sweep (804 runs over 201 prefixes, 804 rejected, 0 crashed or hung)
ok   corruption sweep (840 runs inside .debug_* sections, 208 rejected, 0 crashed or hung)
ok   corruption accepts classified (632 accepted, readelf objects to 32 of them, each named in our output)
ok   exhaustive corruption sweep (780 runs, one per byte of the 390 bytes of .debug_* in tiny, 196 rejected, 0 crashed or hung)
ok   exhaustive corruption accepts classified (584 accepted, readelf objects to 48 of them, each named in our output)
ok   section-shrink sweep (422 runs over 5 sections, 206 rejected, 0 crashed or hung)
ok   shrink accepts classified (216 accepted, readelf objects to 143 of them, each named in our output)
ok   unit-header sweep mutants (59, all distinct and none equal to the file they come from)
ok   unit-header sweep (118 runs over 59 mutated header fields, 68 rejected, 0 crashed or hung)
ok   unit-header accepts classified (50 accepted, readelf objects to 6 of them, each named in our output)
ok   non-ELF and missing-debug-info inputs all refuse, exit 1 (6 inputs)
ok   usage: an unknown option exits 2 and names the option
ok   usage: two FILE arguments exit 2 and say so
ok   usage: no argument exits 2 with the usage text on stderr
ok   usage: --help exits 0 with the text on stdout and nothing on stderr
ok   shdrbomb oracle (readelf: the header table extends past end of file)
ok   shdrbomb refused (by the table not fitting the file, not by a ceiling)
ok   elfhdr oracle (readelf reads 1 compilation unit(s) from the unpatched file all ten are built from)
ok   elfhdr class32 (exit 1, no section headers; readelf reads no compilation unit either)
ok   elfhdr badclass (exit 1, unknown ELF class (EI_CLASS=3); readelf reads no compilation unit either)
ok   elfhdr bigendian (exit 1, only little-endian ELF supported; readelf reads no compilation unit either)
ok   elfhdr trunchdr (exit 1, truncated ELF header; readelf reads no compilation unit either)
ok   elfhdr noshdr (exit 1, no section headers; readelf reads no compilation unit either)
ok   elfhdr shentsize (exit 1, implausible e_shentsize 32; readelf reads no compilation unit either)
ok   elfhdr extnum (exit 1, truncated section header 0; readelf reads no compilation unit either)
ok   elfhdr compressed (exit 1, compression type 80, only zlib (1) is supported; readelf reads no compilation unit either)
ok   elfhdr bigsize (exit 0, extends past end of file, treating as empty; readelf reads no compilation unit either)
ok   elfhdr resinfo (exit 1, CU @0x0: reserved length; readelf --debug-dump=info objects too)
ok   elfhdr resline (exit 1, line unit @0x0: reserved length; readelf --debug-dump=rawline objects too)
ok   elfhdr dieeof (exit 1, truncated DIE at; readelf --debug-dump=info objects too)
ok   basesyn oracle (readelf warns about the duplicate base and resolves 3 indexed names)
ok   basesyn names (beta beta beta , both tools exit 0)
ok   refsyn oracle (readelf reads both ref_addr values: <0x27> <0x7fffffff> )
ok   refsyn refs (<0x27> <0x7fffffff>  both tools, exit 0 each)
ok   endian64le oracle (readelf reads one CU, silent on stderr)
ok   endian64le (17 facts agree with readelf, exit 0)
ok   endian64be oracle (readelf reads one CU, silent on stderr)
ok   endian64be (17 facts agree with readelf, exit 0)
ok   endian64bad oracle (readelf reads one CU, silent on stderr)
ok   endian64bad (17 facts agree with readelf, exit 0)
ok   endian64 pair (readelf reads the same 17 facts from both byte orders)
ok   endian32le oracle (readelf reads one CU, silent on stderr)
ok   endian32le (17 facts agree with readelf, exit 0)
ok   endian32be oracle (readelf reads one CU, silent on stderr)
ok   endian32be (17 facts agree with readelf, exit 0)
ok   endian32bad oracle (readelf reads one CU, silent on stderr)
ok   endian32bad (17 facts agree with readelf, exit 0)
ok   endian32 pair (readelf reads the same 17 facts from both byte orders)
ok   zlib64le oracle (readelf reports .debug_info compressed and still reads one CU)
ok   zlib64le (17 facts agree with readelf, exit 0)
ok   zlib64le matches the uncompressed fixture (17 facts, ours both times)
ok   zlib32be oracle (readelf reports .debug_info compressed and still reads one CU)
ok   zlib32be (17 facts agree with readelf, exit 0)
ok   zlib32be matches the uncompressed fixture (17 facts, ours both times)
ok   zbad ztrunc (exit 1, truncated compression header; readelf reads no compilation unit either)
ok   zbad zsize (exit 1, implausible decompressed size 0; readelf reads no compilation unit either)
ok   zbad zjunk (exit 1, zlib refused the stream; readelf reads no compilation unit either)
ok   zbad zbig (exit 1, zlib refused the stream; readelf reads no compilation unit either)
ok   DIE-stream sweep mutants (31, all distinct and none equal to the file they come from)
ok   DIE-stream sweep (62 runs over 31 mutated abbrev codes and attribute bytes, 28 rejected, 0 crashed or hung)
ok   DIE-stream accepts classified (34 accepted, readelf objects to 8 of them, each named in our output)
ok   DIE-stream halves (13 abbrev-code and 18 attribute-byte mutants, floors 10 and 10)
ok   help text (names every class and byte order the program accepts: big-endian ELF32 ELF64 little-endian )
ok   dependencies (no libelf, libdwarf, libdw, libbfd or libzstd linked)
ok   harness_floors_fire (15 FAIL, exit 1, at least 10, 10 named)
ok   harness_report_fires (12 FAIL, exit 1, at least 12, 12 named)
ok   harness_exit_checks_fire (18 FAIL, exit 1, at least 17, 18 named)
ok   harness_oracle_fires (1 FAIL, exit 1, at least 1, 1 named)
ok   directory argument errors cleanly
ok   diagnostics reached (40 of 42 error paths in dbginfo.c; the 2 unreached are written down with a reason each)
ok   self_run_goes_red (against a mute tool: 142 passed, 169 failed, exit 1)
ok   host total (4 host inputs, 120 checks)
ok   agreement count (83 core, 48 host)
ok   required constructs (35 of 35 reached by the fixtures built here)
ok   ranges floor (12 address ranges over the fixtures built here)
ok   rngsyn oracle (readelf resolves the pair against the root's DW_AT_low_pc: 0x1122334455667798-0x11223344556677a8 )
ok   rngsyn (18 facts agree with readelf, exit 0)
ok   rngsyn base (offset pair resolved against the root's low_pc, same two addresses as readelf)
ok   core total (266 checks from inputs built here)

plus 120 passed from inputs this machine happens to have: d64 cpp5 c5 wild
of which 83 and 48 compare a fact against readelf; the rest read one
tool alone, sweep for crashes, or check this file
266 passed, 0 failed
```

Two numbers, and which one is which matters more than either. 386 checks ran.
266 of them come from inputs this file builds from source, and that is the
headline, because it is the figure a fresh clone reproduces on any machine
with gcc. The other 120 come from four inputs that are host state: `-gdwarf64`
needs gcc 11, `cpp5` needs g++, `c5` needs clang, and `wild` is whatever
third-party binary with debug info the machine happens to ship. Each of the
four prints a `SKIP` naming what went untested when it is absent, and the
`plus` line is printed whether the host contributed 120 or 0.

It used to be one number. On a machine with only gcc, the same suite printed
`105 passed, 0 failed` against this machine's 169, measured by forcing the
four conditions false; 48 of the 64 missing checks went without a word, since
only the wild row had a skip message. That is 38 per cent of the headline
arriving with the host, which is what `classv` and `zstdf` were each found
doing.

Re-measured on a fresh clone with the four conditions forced false, after the
figures moved: `266 passed, 0 failed`, the same headline as here, with
`host total (0 host inputs, 0 checks)`, a `plus` line reading 0, and four
`SKIP` lines naming 64-bit DWARF, templates and `DW_AT_specification`,
`DW_FORM_strx`/`addrx` with the `str_offsets_base` prescan, and the
third-party producer. A clone with all four present prints the 266 and 120 in
the transcript above. `core total` gates the two counters against each other against a
literal written beside them in `t/run.sh`: deleting the line that routes a
host input's passes into the host counter gives `FAIL core total: counted 238,
expected 155`, measured when those were the figures.

`host total` is the other side of that gate, and it was missing. Nothing read
the host counter except the line that prints it, so `core total`, which
watches the core counter, could not see host checks being counted in neither
column. Deleting the increment that routes them left `118 passed, 0 failed`
with 64 checks accounted for nowhere and the `plus` line quietly reading 4.
The gate counts checks rather than passes, 29 per input, so an ordinary
disagreement with readelf does not fail it a second time; the same mutation
now gives `FAIL host total: 4 host inputs accounted for 4 checks, expected
88`, measured when the host contributed 88. On a clone with no g++, no clang, no gcc 11 and no third-party binary it
expects 0 of them and says so.

A third number says what the headline is not. Of the 266 core checks, 83 put
a fact dbginfo printed beside the same fact from readelf: eleven comparisons on
each of the six fixtures built here, plus the one `abbrevsyn` can make and the
six the class-and-byte-order fixtures make. The
other 183 read readelf alone (the eleven floors, `oracle_clean`, the
required-construct list and the two oracle preconditions), or dbginfo
alone (its four exit statuses and the three sweeps), or both without comparing
a fact (the shrink-accept classification, which asks readelf whether it
objects to the same mutant, and the nested-base pair), or neither
(`check_count`, the two totals, this file running itself against a mute
tool, and the diagnostic-reachability check). Every one of them can fail and several have, but none of them is an
agreement with readelf, and `266 passed` should not be read as 266 of those.
`sqlr` is where this question comes from: 52 of its 194 "agreements with
SQLite" turned out never to invoke the program under test at all.

The count is taken in `report()`, at the call, rather than from the check
names in the shell, because a comparison swapped for a floor keeps its name
and its `ok` line. Measured: replacing the `cu_names` comparison with a floor
of the same name leaves every `check_count` line reporting its full count and
gives `FAIL agreement count: 31 core and 20 host checks compared a fact
against readelf, expected 37 and 24`, measured when those were the figures.

The four `harness_` lines run the comparator's own assertions against inputs
chosen to make them fail, and each requires a minimum number of `FAIL` lines,
a nonzero exit status, and a `FAIL` from every assertion it names. The floors go against a binary compiled
without `-g`; `report` goes against a stand-in for dbginfo that prints nothing
and exits 0; the three exit-status checks go against one that prints nothing
and exits 1; `oracle_clean` goes against a readelf that answers correctly and
then dies. They are there because a green line is a claim that an assertion
ran and agreed, and nothing else in the file can tell that from an assertion
that no longer fires.

The names are required because the minimum count was not enough by itself.
Neutering three of the six floors, so that each printed its `ok` line and
checked nothing, left exactly 6 `FAIL` against a minimum of 6: the suite
reported `120 passed, 0 failed` with half the floors gone, and `check_count`
could not see it either, because the lines were still being printed. That is
the arithmetic `vtparse` was found doing, where 15 absent assertions made its
total fall by 14. With the six named, the same mutation gives `FAIL
harness_floors_fire: no FAIL from die_names_nonempty line_rows_nonempty
line_stmt_nonempty`.

Each per-binary block is also counted against a literal, 28 checks for a real
binary and 4 for the abbrev-only fixture, with the number of those that are
readelf comparisons printed beside it. The guard that was there before only
noticed a comparator run that produced *nothing*, so one that quietly stopped
emitting four of its checks moved the totals and nothing compared the
totals to anything.

`DW_AT_type` was printed and unchecked, and the gap was the one the plan
named: `DW_FORM_ref4` is CU-relative and `DW_FORM_ref_addr` is
section-relative, so in the first CU of a file the two readings are the same
number. Dropping the CU base from `ref4` altogether now fails `g5`, `g4`,
`g5opt`, `g4opt`, `g3` and `c5` on `type_targets` and nothing else: not
`die_names`, not `cu_names`, not one other check in the suite, which is what
"would pass every test we have now" meant in practice. `tiny` and `cpp5` have
one CU each and so cannot see it, and the Go binary uses `DW_FORM_ref_addr`
for its 36262 type references and cannot either.

What is compared is the DIE each reference names, by tag and name, resolved
through the offsets that tool itself printed. Comparing the printed offsets
would ask whether the two tools agree about a number rather than whether the
number lands on the same DIE.

One rendering is folded, on readelf's side: it brackets a CU-relative
reference, `<0x4d>`, and prints a `DW_FORM_ref8` bare, `0x75`, which is the
form `-gdwarf64` uses for the same thing. Without the fold the comparison
reported that readelf had no references at all in `d64`, which is how the
difference was found: a floor beside a comparison, objecting on the first run.

Nothing pinned what the fixtures contain. `main.c` was written with an enum, a
union, a typedef, an array, a 64-bit constant, a nested lexical block and a
`static inline` function in it so that the comparisons would have those
constructs to compare, and every comparison agrees just as well over a fixture
holding none of them. Cutting `main.c` down to a struct and one call left the
suite at `167 passed, 0 failed`, measured: the number of fixtures is gated
three ways and their content was not gated at all. That is `zstdf`'s four
Huffman depths and `jrnl`'s construct list in a different format.

`required constructs` is a list of 34 names written down in `t/run.sh`: the
tags, forms and enumerated attributes the fixture sources were written to reach, each of which must
appear in readelf's own dump of some fixture this file builds. Both sides come
off readelf, the tags from its DIE dump and the forms from its abbrev dump,
because a requirement read off the subject's output is satisfied by
construction, which is how 45 of `zstdf`'s 128 turned out to be tautologies.
The host inputs are excluded on purpose: coverage arriving with `clang` or
with whatever Go binary the machine ships is the defect with an extra step.
The reduced `main.c` now gives `FAIL required constructs: 8 of 34 are in no
fixture built here, by readelf's own dump: DW_TAG_const_type DW_TAG_typedef
DW_TAG_enumeration_type ...`. The denominator counts the entries in the list
rather than the names that matched, and the list is checked for a repeated
name, because a total that is also its own denominator cannot report a
discrepancy: adding a second `DW_TAG_member` gives `FAIL required constructs:
the list names 35 entries and only 34 distinct ones`.

The DIE tree's shape was the second thing printed and unchecked, and it was a
rule applied one level below where it belongs. `die_names` compares a multiset
of (tag, name) pairs over the DIEs that have a name, and a multiset has no
parents in it: a `DW_TAG_formal_parameter` belongs to a subprogram and a
`DW_TAG_member` belongs to a struct, and the multiset is the same whether or
not they do. Printing every DIE at depth 1, flattening the whole tree into one
list of siblings, left the suite at `155 passed, 0 failed`. Nothing read the
depth column at all.

`die_shape` compares the ordered list of (depth, tag) that both tools print,
which for a pre-order walk determines the tree exactly rather than summarising
it. The flattening mutation now fails it on all ten inputs. It also covers the
DIEs with no name, which were 19103 of the Go binary's 60512 and previously
reachable only where some `DW_AT_type` happened to point at one: dropping
every `DW_TAG_lexical_block` fails `die_shape` on nine inputs and
`subprogram_pcs` on only the one where a dropped block changes a subprogram's
attribute list. readelf writes the null DIE closing each level as
`Abbrev Number: 0` with no tag and we do not print it at all; it says nothing
the depth sequence does not, so both sides skip it.

`--sections` is one of the four things the contract says this program prints
and nothing compared it to anything, with `readelf -S -W` sitting right there
and already used elsewhere in `t/run.sh` for its own purposes. Asked for the
first time, the two tools disagreed: readelf has `.bss` at 8 bytes and dbginfo
printed 0. `sh_size` as the header declares it and the number of bytes of the
file a section occupies are different numbers for `SHT_NOBITS`, which has a
size and no file bytes, and for a truncated header, which declares more than
the file holds. `--sections` was printing the second under the name of the
first. Both are kept now and the declared one is what prints. Reverting it
fails `sections` on all ten inputs.

What is compared is the index, the name and `sh_size`. The type and the flags
are left out: readelf renders them as names and letters, `NOBITS` and `WA`,
where dbginfo prints the raw numbers, so comparing them would need a table of
binutils spellings on the harness side whose entries no fixture would reach.

`sections_nonempty` is the one floor the `harness_floors_fire` self-check does
not name, because every fixture here is a real ELF with a section header table
and nothing available can make that floor fire. It guards against the oracle
disappearing rather than against two empty lists agreeing, and it is
unwatched.

Four attributes hold a code out of a closed set, and until now dbginfo printed
the number alone where readelf prints `29 (C11)`. Rendering them was a non-goal
and is now done for `DW_AT_language`, `DW_AT_encoding`, `DW_AT_inline` and
`DW_AT_virtuality`. The number was not compared either, so the whole of
`DW_AT_encoding` was a value nothing looked at.

dbginfo prints the spec's identifier, `DW_LANG_C11`, because identifiers are
what it prints for every other code; readelf prints prose. `enum_values`
compares the pair (number, identifier) and the fold from readelf's prose to the
identifier is keyed on the prose, not on the number. That is the whole point of
keying it that way: dbginfo's own table is never consulted on this side, so a
wrong entry in it fails instead of agreeing with itself. Changing `0x1d` from
`DW_LANG_C11` to `DW_LANG_C99` fails `g5`, `g5opt`, `tiny` and `d64`, and
removing the encoding table altogether fails eleven checks. Prose with no fold
entry comes out as `UNFOLDED:` and the comparison says so rather than matching;
a value readelf cannot name itself compares as `-` against our bare number.

17 values are reached by this corpus and are the only ones verified. The rest
of both tables are off the DWARF 5 lists and unverified, and a producer that
emits one is a red run naming the value rather than a quiet guess.

The first run of it found the rendering in one branch and not the other. g++
writes `DW_AT_inline` as `DW_FORM_implicit_const`, which decodes to a signed
value and takes a different arm of `print_val` from the unsigned one gcc's
`DW_FORM_data1` takes, so the name appeared for gcc at `-O2` and never for g++:
`FAIL cpp5 enum_values`, eight values where readelf had a name and dbginfo had
`-`. A fix that did not travel as far as the next case label.

Nothing here is checked against itself. That was audited rather than assumed,
after `derx` found three stdin assertions comparing `derx` with `derx` and
`vtparse` found the one file in its suite that the subject had written. Every
invocation of dbginfo in `t/run.sh` is either inside `cmp.py`, where the
answer is compared against readelf, or a sweep and a junk input, where the
only thing read is an exit status, or the two nested-base fixtures, which go
against readelf as well. No check takes a dbginfo run as the expected value,
and no fixture is produced by dbginfo: gcc, g++, clang and gas write all
thirteen, and the wild binary comes off the machine. `make overread` does feed
dbginfo its own binary, but the verdict there comes from the sanitizer rather
than from the output.

What the audit did find was in the nested-base check written an hour earlier.
It compared readelf's name list with dbginfo's and read neither exit status,
so either tool could have printed the right answer and then died. That is the
defect `gitobj` had in its 1498-object sweep for as long as the sweep existed.
Both statuses are read now, and both halves were watched: a wrapper that
passes dbginfo's output through and exits 1 gives `FAIL basesyn names: dbginfo
exited 1`, and one that does the same to readelf gives `FAIL basesyn oracle
(readelf exited 1 on the fixture)`.

`DW_AT_str_offsets_base` is where a rule was being applied at the wrong
level. It describes the unit: every `DW_FORM_strx` index in that unit is an
offset from it. DWARF 5 attaches it to the unit's root DIE, and dbginfo
prescanned the root for it and then also picked it up again wherever the
attribute code turned up during the walk, which means a copy on a nested DIE
rebased every indexed string after it. No compiler emits a second one, so
nothing in the corpus could say what the right answer is.

readelf can. On a hand-assembled CU carrying a second `str_offsets_base` on a
nested `DW_TAG_structure_type`, readelf warns `CU @ 0 has multiple
str_offsets_base values 0x8 and 0xc` and then resolves every indexed string in
the unit, the root's own name included, through the last of the two. We printed
`alpha` for two DIEs and `beta` for the third where readelf prints `beta`
three times. The prescan now covers the whole unit and takes the last value,
and `DW_AT_addr_base` is read the same way; the fixture reaches only the
`str_offsets_base` half.

The fixture is built twice with the two base values swapped, because a reader
that took the innermost base rather than the last one agrees with the first
copy and not the second. Both mutants were watched: the root-only prescan
gives `FAIL basesyn names: readelf [beta beta beta ] ours [alpha alpha alpha
]`, and the positional capture as it stood gives `ours [alpha alpha beta ]`.
Each fixture contributes two checks, one that readelf still objects to the
duplicate, since a fixture that stopped being malformed would stop testing
anything, and one that the three resolved names agree.

The three sweeps used to score a mutant on two questions: did it crash, and
was at least one mutant rejected. Everything else was an accept, 213 of the
section-shrink sweep's 410 runs, counted as "did not crash" and looked at no
further. A bound with that much room under it is where a defect sits, which is
what happened to `classv` when a real verifier bug arrived as one more false
accept inside its allowance. Each accept is now classified by the oracle's own
diagnosis: readelf is asked about the same mutant, and where readelf objects,
dbginfo's own output has to name something it could not decode. Shrinking
`.debug_str` is the benign family, 37 accepts where every unreadable string
prints as `<unresolved DW_FORM_strp 0x50: bad .debug_str offset>`.

One was not benign. Shrinking `.debug_line` to 116 bytes leaves the second of
two line units three bytes short of a header; readelf exits 1 saying the length
field is wrong and the section too small, and dbginfo printed the first unit,
exited 0, and said nothing about the second. The loop condition is
`r.pos + 4 <= size`, so a tail shorter than a unit header was never looked at,
and `dump_info` had the same condition over `.debug_info`. Both report the tail
and exit 1 now.

And then it did not travel. The classification was written for the
section-shrink sweep and the corruption sweep beside it kept the old defect:
644 of its 840 runs exited 0 and nothing looked at any of them. `tarx` repaired
an accept direction in four places out of five, and this is the same miss one
repository over. Both sweeps share one `classify_accept` now, which takes a
mutant and our output rather than a section and a size, because the first
version of it could only be asked about one sweep.

readelf objected to 44 of those accepts and 20 were silent, in five families,
each a real thing dbginfo printed over rather than named:

- nine where a `DW_LNE` extended opcode has a length that does not fit the
  unit. `dump_line` broke out of its opcode loop there with no diagnostic, so
  the rows before the bad opcode printed and the rest of the program
  disappeared.
- four where a null DIE arrives at depth 0 and so closes a child list nothing
  opened. readelf calls it a bogus end-of-siblings marker; dbginfo skipped it
  and carried on printing what followed as part of the tree.
- three where a `DW_FORM_line_strp` in a line unit's directory or file table
  points past the end of `.debug_line_str`. `read_form` has named that since
  the day it was written and the entry-table reader did not: the name came out
  as `(none)`, which reads as an entry with no path rather than one we could
  not read. The third instance of a fix that did not travel in this file.
- two where a CU-relative reference lands outside the unit, `0xffff00c6`
  against a unit of `0x1fb`, printed as `<0xffff00c6>` with nothing said.
- two where such a reference lands inside the unit but in the middle of
  another DIE. readelf reports the abbreviation code it finds there, "Unable
  to find entry for abbreviation 114"; dbginfo printed `<0xff>`.

The references need to know where the DIEs in a unit start, and the prescan
that already walks every unit for `DW_AT_str_offsets_base` now records those
offsets as it goes. A CU-relative reference is checked against that index and
renders as `<unresolved DW_FORM_ref4 0xff: no DIE at that offset in this
unit>` when it misses. The index is used only when the prescan reached the end
of the unit, because a short index would reject references that are perfectly
good. A `DW_FORM_ref_addr` is section-relative and may name a DIE in another
unit, so it is not checked this way; nothing checks it at all today. The Go
binary's 36262 type references are all `ref_addr`, which is the measurement
that matters here: the new check is not exercised by the strongest input in
the corpus.

A sixth thing came out of the same five mutants and was not one of the 20,
because the family it belongs to is counted under a different diagnosis: a row
whose `file` register names no entry in the unit's file table printed as
`file=?`. It says `<unresolved file index 1>` now.

With all five answered the corruption sweep reports `632 accepted, readelf
objects to 32 of them, each named in our output`, and reverting the lot gives
`FAIL corruption accepts: 20 of the 644 accepted mutants dropped something
readelf objects to, with nothing in our output naming it`.

The two figures in that line move with the length of the directory the suite
runs in, because the fixtures are compiled without `-ffile-prefix-map` and the
build directory goes into `tiny`'s `.debug_line_str`. 390 bytes here, 387 from
a shorter path. What is gated is that the mutant count equals the byte count,
not either number on its own.

Three bounds in dbginfo.c compared a count against an offset, which is a
threshold whose slack is whatever the offset happens to be. The worst was the
section header table: `shnum > 1 << 20`, a made-up ceiling, and a 128-byte ELF
declaring 1048576 section headers passed it, after which `xmalloc` took 50 MB
of resident memory before the first header was read and found truncated,
measured with `/usr/bin/time`. readelf applies the bound that needs no
constant, that the table has to fit in the file, and says `Reading 4194240
bytes extends past end of file for section headers`. With the same bound here
that file is refused at 1.3 MB of resident memory. The check is on the refusal
MESSAGE rather than the exit status, since the old code also exited 1, one
allocation later.

That last sentence used to quote the measurement `FAIL shdrbomb refused:
refused for another reason, so the size bound did not run: truncated section
header 1`, and it no longer reproduces: the per-header truncation refusal it
names has since been deleted, the fit bound making it unreachable. Re-measured
rather than left as a quotation, reverting the bound to `shnum > 1<<20` now
gives `FAIL shdrbomb refused: exit 0 on a 128-byte file declaring 1048576
section headers`. The failure is worse than it was, an accepted file instead of
a refusal for the wrong reason, and that is the honest reading of deleting a
backstop: the fit bound is the only thing standing there now, and this check is
what holds it.

The other two are the DWARF 5 line header's directory and file entry counts,
compared against `unit_end`, an absolute offset into `.debug_line`. Each entry
needs at least one byte, so the bound is the bytes left in the unit. No defect
was hiding behind either: the loop terminated on the cursor running out and
reported it. What the tightening changes is the verdict on two of the
exhaustive sweep's mutants, which move from accepted-with-a-diagnostic to
refused, which is what readelf does with them.

Which of dbginfo's diagnostics counts as an answer was itself a rule applied a
level too high. The first version accepted any of them for any objection, so
shrinking `.debug_str`, which prints one `unresolved DW_FORM_strp` per string,
answered an objection from the line-table dump as well as one about a string:
a second defect in the same mutant would have been masked by the first's own
diagnosis. `classify_accept` records which dump objected and requires a
diagnosis about that section. Nothing new came out of the tightening, which is
the result rather than a reassurance, and the three patterns were checked for
being load-bearing one at a time by replacing each with one that cannot match:
the line-table pattern gives 4, 16 and 9 silent accepts across the three
sweeps and the `.debug_info` pattern gives 28, 34 and 134.

The `.debug_abbrev` pattern gives none, so no input in this corpus reaches it.
The reason is the order: when three bytes of corruption make the abbrev dump
object, the info dump has already objected to the same mutant, and
`classify_accept` stops at the first. It is a branch nothing here exercises and
it is written down rather than counted.

Both of those sweeps sample. The corruption sweep takes 70 offsets per section
at a fixed stride, which is the same 70 offsets however often it runs, and the
truncation sweep takes 201 prefixes of a 17000-byte file. `tarx` found the
same thing in its own sweep, where a fixed seed over 3.5 per cent of an archive
went on reporting that 3.5 per cent, and its answer was to add an exhaustive
sweep over a small input instead of a sampled one over a large input. So the
same three-byte mutation is applied to every byte of every `.debug_*` section
of `tiny`, where exhaustive is 390 offsets. The claim of being exhaustive is
checked rather than asserted: the number of mutants has to equal the number of
bytes those sections hold, read from the section headers, or the sweep says it
is not exhaustive.

It found a defect in its first run. Three bytes of 0xff over the CU version
field give version 65535, dbginfo took the DWARF 5 branch on it and printed a
unit header and a DIE tree, and readelf says `CU at offset 0 contains corrupt
or unsupported version number: 65535`. `dump_line_prog` has refused an
unsupported line-unit version since the day it was written, in the same words
the fix now uses, and `dump_cu` had no version check at all: the fourth fix in
this repository that did not travel. The strided sweep could not see it,
partly because it runs on `g5` and not on `tiny`, and partly because landing
on the two bytes of a version field is what a stride of 7919 is unlikely to
do.

The classification was vacuous when first written, which is the part worth
keeping. The sweep shrinks each section to 41 even fractions of its size, and
none of those 41 leaves a tail of one to three bytes, so reverting the fix left
the new check green on 139. The sizes now include the end of every complete
unit plus one, two and three bytes, read out of the section itself, and the
same revert gives `FAIL shrink accepts: 9 of the 225 accepted mutants dropped
something readelf objects to, with nothing in our output naming it`.

### The error paths the suite never ran

Everything above is about accepting input. The other half of the contract is
refusing it, and until the check described here existed nothing in the suite
read dbginfo's stderr at all: the sweeps sent it to `/dev/null` or folded it
into the one file they grepped for a single pattern, and `cmp.py` collected
the subject's output and threw its diagnostics away.

So the suite now collects every line dbginfo writes to stderr, over all of the
roughly 3800 invocations in a run, and compares that against the diagnostics
the source contains. The format strings are read out of `dbginfo.c` with a
small parser: `die(...)` and `fprintf(stderr, ...)`, adjacent literals
concatenated, a `PRI*` macro between two of them treated as part of the
conversion, the two sanitizer probes excluded because they are not error
paths. Two call sites with identical text count once, which is why the five
`out of memory` deaths are one entry.

38 of 40 are reached. The 2 that are not are written down in `t/run.sh` with
a reason each, rather than allowed as a fraction, so an error path added
without an input that reaches it turns the suite red, and a path that starts
being reached turns it red too, as a list that has gone stale. Measured both
ways: a planted `die()` on an `e_shentsize` value no fixture uses gives
`dbginfo.c:656 is never executed by this suite and is not in the
written-down set`, and disabling the two lines that make `cmp.py` append the
subject's stderr gives `22 of 44` with `no .debug_info section` and `no
.debug_line section` named as the paths that stopped being covered.

Five of the forty-four were not untested but unreachable, and are gone. A
third arm printing "DWARF version not supported" for a version below 2 sat
under a check that already refuses anything outside 2 to 5, left behind when
that check was added by the exhaustive corruption sweep. The other two were
the "made no progress" guards on the two unit loops: each unit's length field
is read before anything else and the cursor lands past it on success, so both
loops advance by at least four bytes by construction. Argued and then
measured, because an argument of that shape has been wrong here before: with
all three bodies replaced by `abort()` the whole suite ran green, so no input
among the roughly 3800 reaches any of them. Two comments naming the invariant
stand where the guards were.

The other two came out of trying to build inputs for them. A per-section-header
truncation refusal cannot fire, because the bound above it requires
`shnum * shentsize` to fit between `e_shoff` and the end of the file while
`e_shentsize` is at least 64 and a header read takes 0x30 bytes. And the line
program had two checks on the same quantity fifty lines apart: an extended
opcode's length is already required to fit the unit, so the later test for its
end exceeding the unit is that same sum compared again. Both were replaced by
`abort()` and the whole suite ran green before either was deleted. 39
diagnostics now, 37 of them reached, and the two that are not need a file
above 2 GiB or a failed `malloc`.

Eight of them were header refusals, and no input in the suite had ever had a
wrong ELF header: the corruption sweeps only touch the `.debug_*` sections and
the truncation sweep cuts the file off at the end, so `e_ident`, `e_shoff`,
`e_shentsize` and a section header's own `sh_size` and `sh_flags` were correct
in every one of the roughly 3800 mutants. Nine copies of `tiny` with a few
bytes patched reach all nine: an `EI_CLASS` of 1 and of 3, an `EI_DATA` of 2
over little-endian bytes, a file that stops inside the 64-byte header,
`e_shoff` zeroed, `e_shentsize` set to 32, extended numbering pointing 8 bytes
from the end of the file, and `.debug_info` with `SHF_COMPRESSED` set and with
a `sh_size` twice the length of the file.

The claim for each has two halves: we answer for that field rather than for
something else, and readelf reads no compilation unit out of the same file.
"readelf objects" is not the uniform test, because for `e_shoff` zeroed
readelf exits 0 and reports no sections without a word on stderr. Measured by
mutation: making `rd_fixed` ignore the file's byte order leaves the
`bigendian` fixture read as little-endian and accepted, `FAIL elfhdr
bigendian: exit 0, expected 1`, and dropping the flag that marks a section as
extending past the end of the file gives `FAIL elfhdr bigsize: answered for
another reason`.

Two more came from a reserved unit length, 0xfffffff0, written over the first
four bytes of `.debug_info` in one fixture and of `.debug_line` in the other.
The corruption sweeps cannot produce that shape: they write 0xff over three
bytes at a time, which gives either 0xffffffff, the value that selects 64-bit
DWARF, or a length with a zero byte in it. The oracle is a different readelf
dump for each file, and the "no compilation unit" test above does not apply to
the second, since a reserved length in `.debug_line` leaves the info dump
reading its CU perfectly well. Changing `>=` to `>` at that boundary is what
these two catch: both files then refuse with "length runs past end of" instead,
which is the same exit status and the wrong reason.

The twelfth file is one byte different from `tiny`: 0xff as the last byte of
`.debug_info`, so the last DIE's abbreviation code is a LEB128 continuation
byte running off the end of the section. We say "truncated DIE at 0x53" and
readelf says "end of data encountered whilst reading LEB". The exhaustive
sweep ought to have reached this and cannot: it writes 0xff over three bytes
at a time and the other two spill into whatever section the linker put next,
which here is `.debug_abbrev`, so the abbrev dump objects first and the DIE
walk never runs. A sweep whose window is wider than one byte cannot reach the
last byte of a section cleanly, which is worth knowing about the other two
sweeps as well.

Dropping that diagnostic and breaking out of the DIE loop in silence gives
exit 0 on a file readelf refuses, `FAIL elfhdr dieeof: exit 0, expected 1`,
which is the one thing the hard invariant forbids outright.

Two of the eight could not be told apart at first. `truncated section header
%` and `truncated section header 0` are the same sentence with a value
substituted, so every line the second printed matched the first's pattern,
and the first was reported as reached by a fixture that cannot reach it. The
per-header message is worded `section header %" PRIu64 " is truncated` now,
with the conversion in the middle rather than at the end, and the matcher
requires the whole line rather than a prefix of it. A format string ending in
a conversion is a prefix pattern, which is worth knowing before writing
another check of this kind.

Two of the twenty it first reported unreached were the usage errors, where the
gap was not coverage but a status: `--nope`, two FILE arguments and no
argument at all each exit 2 by the contract, and 1 and 2 are different
answers, since a usage error exiting 1 cannot be told from a file that failed
to parse. Four checks now, one of them for `--help`, which makes the opposite
claim: exit 0 with the text on stdout and nothing on stderr. Mutating the
three `return 2` statements to `return 1` and sending the help text to stderr
fails all four.

Diagnostics provoked by the four host inputs do not count. A wild binary that
makes us print something a clone never sees would move the reached set with
the machine, which is the defect `classv` and `zstdf` were each found having
one step on. The consequence is that a path reachable only from the wild
binary reads as unreached here, which is the safe direction.

The first version of this check reported every written-down entry as missing
from `dbginfo.c`. The key it looked them up by still held the invisible
separator standing in for a `PRI*` macro, so no entry could match the text a
human had typed.

### Mutating a field instead of a byte

The three sweeps above are byte-level. Truncation cuts the file off, and the
other two write 0xff over three bytes at a time, which can only ever produce
0xffffffff or a number with a zero byte in it. So the values a producer bug or
a hostile file would actually carry were out of reach: the declared length plus
one, version 1, `address_size` 16, `opcode_base` 13. A fourth sweep reads the
unit headers of `.debug_info` and `.debug_line` and replaces one named field at
a time with a value off a table, 59 mutants over `tiny`, 118 runs.

It takes no seed. A seeded sample has to prove the seed is not being ignored,
which is the check `derx` found passing while `--seed` was unwired, and an
enumeration of a table has nothing to ignore. What it has instead is a claim
about its own mutants: all 59 differ from the file they come from and no two
are equal. A generator writing the victim unchanged would otherwise make the
sweep agree with a clean file and call that a pass, and that is what happens
when one byte of the generator is changed: `59 mutants, only 1 distinct` and
`no mutant was rejected; the sweep is vacuous`, while the accept classification
goes on reporting 118 accepts and no objection.

It found a defect on its first run. `DW_UT` unit types 0, 16 and 255 were all
accepted in silence, where readelf warns `CU at offset 0 contains corrupt or
unsupported unit type: 16` and carries on dumping the unit. We warn and carry
on too now, rather than refusing a unit the oracle reads. The same mutants also
found the one place in the program that named a code it could not decode
without saying which code it was: `ut_name` returned a bare `DW_UT_unknown`
where `lookup` writes `DW_FORM_unknown_0x2e` and the line program writes
`unknown extended opcode 7`. It is `DW_UT_unknown_0x10` now.

What it does not reach is the DIE stream. An abbrev code inside the tree, a
form's own length and the LEB128 operands of the line program are still
corrupted only byte-wise, and mutating those needs the generator to parse the
abbrev tables rather than read a fixed header layout. The plan item stays open
for that half.

The block above shows 117 of the 341 `ok` lines the suite prints, and only its
total line and the lines it does show are current. The 20 missing from it
first were the `subprogram_pcs` and `subprogram_pcs_nonempty` pairs, one of
each per fixture; the 33 after that were the `abbrev_exit`, `abbrev` and
`abbrev_nonempty` triple for the ten fixtures, plus the three the `abbrevsyn`
fixture contributes on its own; the 51 after that were `oracle_clean` and the
four floors; then 11 for `check_count` per binary; the last 30 are
`line_headers`, `line_headers_nonempty` and `line_headers_exit`, one of each
per fixture. Said here instead of quietly regenerated, because the gap is the
useful fact: a transcript is evidence only for as long as someone re-pastes
it, and ten fixtures times twenty-nine checks, plus five for `abbrevsyn`, plus
four for the two nested-base fixtures, plus two for `refsyn`, plus two for `shdrbomb`, plus twelve for the
patched ELF files, plus four usage checks, plus twelve robustness checks, plus the required-construct list, plus four harness
self-checks, plus the self-run against a mute tool, plus the two totals and
the agreement count, is the arithmetic a reader should be able to do.

`make test-asan` reruns all 341 under `-fsanitize=address,undefined` (also
clean), with `-DDBGINFO_SECTION_COPY` so that every section boundary in that
run is an allocation boundary. `ASAN_OPTIONS=exitcode=42` is load-bearing there: ASan's default exit
status on a report is 1, also our own "malformed input" status, so
without it the harness would wave a real memory error through as a clean
diagnostic.

That clean run used to mean less than it looked. `read_file` grows its buffer
by doubling and returned it untrimmed, so a 17 KB file sat in a 32 KB
allocation and a read one byte past the end of the FILE landed 15 KB inside a
live allocation. ASan saw a legitimate access and said nothing. This is the
worst possible place for it: every length in DWARF comes out of the file
itself, so the one off-by-one most likely to exist here is the one the
sanitizer was switched off for.

It was measured, not reasoned about. A deliberate `e->file[e->flen]` behind
`-DDBGINFO_PLANT_OVERREAD` produced, untrimmed, exactly one line of output -
the probe's own `printf` - and exit 0. With one `realloc` down to `len` after
the read loop the same read is a `heap-buffer-overflow`, `READ of size 1`,
`0 bytes after 16928-byte region`, exit 42.

`make overread` is that probe as a gate, counted separately from the 341
because it is a claim about the sanitizer rather than about DWARF. It is run
by `make test`. Deleting the `realloc` turns it red and leaves the oracle
suite reporting its full total, which is the point: nothing else in
the harness can see the difference between a sanitizer that is watching the
end of the file and one that is not.

The end of a section is a separate claim, and the trim said nothing about it.
The file is one allocation and the sections are pointers into it, so a read
one byte past the end of `.debug_info` lands in whatever section the linker
put next and stays inside the same live object. Measured with a deliberate
`e->info->data[e->info->size]` behind `-DDBGINFO_PLANT_SECTION_OVERREAD`: one
line of probe output, exit 0, nothing from the sanitizer, in a program where
every section length comes out of the file.

`-DDBGINFO_SECTION_COPY` copies each `.debug_*` section into an allocation of
exactly its own size after the section names are resolved, and the same plant
is then `heap-buffer-overflow`, `READ of size 1`, `0 bytes after 35611-byte
region`. Output is byte-identical both ways. `dbginfo-asan` is built with the
flag, so `make test-asan` runs all 341 checks with section boundaries the
sanitizer can see, and `make secread` is the gate, run by `make test`: it
compiles the plant with the copy and fails unless the report arrives. Without
the copy that gate cannot pass, which is the measurement rather than a
decoration. The release build keeps the sections as pointers into the file, so
the speed and the coverage are both kept instead of one being traded away
quietly, which is what `jsonc` does with `-DJSONC_ARENA_DEBUG`.

Those two gates are about whether the sanitizer can see a read. The third is
about whether anyone hears it. UBSan reports and then CONTINUES by default, so
a finding can reach stderr while the program exits 0 and a harness comparing
stdout and exit statuses stays green: `psh` passed a whole suite that way with
"index 16 out of bounds" printed and nothing reading it. `make test-asan` sets
`halt_on_error=1`, and `make ubshalt` is the claim that the setting does what
it says: a deliberate read one past `std_len` in the line-program reader,
which must exit exactly 86. `exitcode=86` is consulted only when UBSan halts,
so 86 separates halting from printing, and dbginfo's own statuses are 0, 1 and
2 while ASan's report here exits 1. Dropping `halt_on_error` from that one line
gives `FAIL [ubshalt] a read one past a fixed array exited 1, not 86`.

That array was 256 bytes and is 255. `opcode_base` comes from `rd_u8`, so it
is at most 255, and the only reads are `std_len[op]` with `op < opcode_base`,
so no input can form an index above 254. The 256th entry was a byte no path
could reach, and a read of a byte like that is a read inside a live object
that no sanitizer can see: the width and the count were both constants and
they did not agree. `vtparse` found the same shape as a guard declining to set
`1u << 16` in a 16-bit mask, where the bit is zero. The gate now reads index
255, which is one past the end only while the array is 255 long, so it makes
the second claim as well: restoring the 256 gives `FAIL [ubshalt] a read one
past a fixed array exited 0, not 86`, measured.

That plant is also the answer to the other half of the buffer question. ASan
cannot see it at all: `std_len` is a local array and the read stays inside the
frame's own object, which is the case `confine` measured and `httpd` was blind
to. Every fixed-size array in dbginfo.c is a local of that kind, and none is a
member of a struct, so there is no `httpd`-shaped buffer here for a sizing fix
to miss. The one allocation that could have been rounded up, the section
table, is `xmalloc(shnum * sizeof *e->sec)` and a planted read at
`e->sec[e->nsec]` is `heap-buffer-overflow` straight away. Both plants were
run rather than reasoned about.

A zero-byte file gets no buffer at all rather than a one-byte one. One spare
byte is the same blindness in miniature, and nothing can read it either way:
the cursor refuses every read at length 0 and `elf_load` dies on the magic
first. `/dev/null` and an empty file both error cleanly under ASan with leak
detection on.

The `wild` row depends on what the machine happens to have installed. Here it
is a Go binary (`/usr/bin/host-spawn`, 80 CUs, 41409 named DIEs, 122180 line
rows). Its debug sections are `SHF_COMPRESSED`: a 507 KB `.debug_info` that
inflates to 1.47 MB, which used to be handed to `objcopy
--decompress-debug-sections` first and is read directly now. It is the
strongest oracle here and the
least reproducible, which is why its 22 checks are in the host counter rather
than the headline. Each fixture contributes 22 checks.

One fixture is not compiled from C at all. `abbrevsyn` is a hand-assembled
`.debug_abbrev` section with nothing else in the file, and it exists because
of a mutant that survived everything else: gcc and clang both number their
abbreviation codes 1..n in declaration order, so a reader that printed the
index of a declaration instead of the code it read agreed with readelf on all
ten real binaries. DWARF imposes no such numbering. The fixture declares code
5 before code 2, and carries the other constructs no compiler will emit on
request: an attribute and a tag in the vendor ranges, a form that is not
allocated at all, and a negative `DW_FORM_implicit_const`. It contributes 5
checks and is the only place the unknown-code paths are reached when no wild
binary is installed.

Its second declaration's code is padded to 25 bytes, which is where a made-up
ceiling turned up. `rd_uleb` refused any LEB128 longer than about nineteen
bytes, `shift > 128`, described in its own comment as "absurd: malformed, not
just large". A padded ULEB128 is a run of 0x80 continuation bytes carrying no
payload, and readelf reads one: at 15, 25, 200 and 2000 bytes it prints
`DW_TAG_compile_unit` for a tag padded that way, ignoring the bits above 64
exactly as we do. We printed `bad abbrev table at 0x0` and exited 1 on the
25-byte one, refusing a table readelf reads, which is the wrong side of the
hard invariant.

The ceiling is gone rather than raised. The loop needs no constant: every pass
consumes a byte and the cursor refuses to read past the end of the section, so
the bound is the section's own length. Restoring the ceiling fails
`abbrevsyn abbrev_exit` and `abbrevsyn abbrev`.

`read_file` had the same shape and a bigger number. It refused any file above
2 GiB, which readelf has no equivalent of, and the suite could not see that
constant at any value it might be given: lowered to 256 KiB, all 220 core
checks still passed and the only input that noticed was the wild binary, which
is whatever third-party file with debug info this machine happens to ship. A
clone without one would not have noticed at all. At 64 KiB the `overread` gate
is what goes red, because its probe reads dbginfo's own 172 KB binary and
never reaches the planted read.

The bound there is now the arithmetic's own, `cap > SIZE_MAX / 2`, since what
must not happen is the capacity doubling past the top of `size_t`. A file
above 2 GiB is still untested: a fixture that size is not something to put in
a suite, so what is established is that the old constant was invisible to
every check and that the new one is the limit of the machine rather than a
guess.

### DW_FORM_ref_addr, and a fix that had nowhere to travel

`ref_check` resolves a CU-relative reference against the index of DIE offsets
the prescan builds, and names it `<unresolved ...>` when the offset lands on no
DIE. `DW_FORM_ref_addr` is section-relative and gets no such check, which
looked like the next instance of a fix that had not travelled. It is not. A
hand-assembled CU whose `DW_AT_type` is a `ref_addr` of `0x7fffffff` in a
45-byte `.debug_info` makes readelf print `<0x7fffffff>` and exit 0, so
checking it would be disagreeing with the oracle rather than catching
something. Nothing to fix, measured rather than argued.

What was wrong is where the form was reached from. gcc emits `ref_addr` only
for a reference that crosses a CU boundary, neither multi-CU fixture here has
one, and the wild binary's 36262 type references are all `ref_addr`. So the
entire form was exercised by whatever third-party binary this machine happens
to ship, which is the coverage-arrives-with-the-machine defect in its usual
shape: a clone without one would have had no `ref_addr` anywhere.

`refsyn` is that fixture, with one reference that lands on a DIE and one that
points past the end of the section, and the check requires both tools to print
the same pair. Applying `ref_check` to `ref_addr` as well, which is the
plausible wrong fix, now fails `refsyn refs` in the core instead of only
`wild type_targets` on a machine that has a wild binary.

Three other pairs were checked for the same shape and were clean. The two
LEB128 readers both had the length ceiling and both were fixed together.
`dump_abbrev`'s tail handling agrees with readelf: shrinking `.debug_abbrev`
by one, two, three and five bytes and running `--abbrev` alone, which the
sweeps cannot do because `--all` lets the info dump object first, gives
"section not zero terminated" from readelf and a refusal from us. And
`print_val` names an enumerated value in both of the arms that can carry one.

### 32-bit and big-endian, with no cross compiler in the suite

Every other fixture here is little-endian, because gcc on this machine emits
nothing else, and `EI_DATA != 1` used to be a refusal. So `rd_fixed` had one
byte order and no input could say whether that was a decision or an
assumption, which is why the item read as blocked on a toolchain.

It is not blocked on one. `clang --target=s390x-linux-gnu -c` compiles a
big-endian object here with nothing downloaded, and `apt-get download
binutils-s390x-linux-gnu libbinutils` plus `dpkg-deb -x` into a scratch
directory gives a working `s390x-linux-gnu-ld` for 1.8 MB and no root,
measured. Neither is used by the suite. A `.o` is the wrong fixture for this
comparison anyway: readelf applies relocations when it dumps a relocatable
object's debug sections and we do not, so `DW_AT_str_offsets_base` reads 0 for
us against readelf's 0x8 on any unlinked object, which is a disagreement about
relocations rather than about byte order.

`t/run.sh` writes the fixture instead. One DWARF 5 compilation unit is
described once and emitted six times, as ELFCLASS32 and ELFCLASS64 in each of
three `EI_DATA` values, reaching a 2-byte `data2`, a 4-byte `strp` and `ref4`,
and a `DW_FORM_addr` of the class's width. `data1` and the LEB128 codes read
the same either way round and prove nothing, so the fixture carries values
whose bytes differ: `DW_AT_low_pc` is 0x1122334455667788 for 64-bit and
0x11223344 for 32-bit, and `DW_AT_decl_line` is 4660.

Two checks per file and one more over each class's pair, because two halves
that each agree with readelf can still be agreeing about different units:
readelf has to read the same 17 facts out of both byte orders. Watched red
both ways.
Making `rd_fixed` ignore the byte order gives `FAIL endian64be: dbginfo exited
1` and, separately, `FAIL elfhdr bigendian: exit 0, expected 1`. Making the
generator write little-endian bytes under both headers gives `FAIL endian64be
oracle: readelf exited 0 with 191 bytes on stderr` and `FAIL endian64 pair:
readelf reads different DWARF out of the two fixtures`. On the class side,
forcing `is32` to 0 fails all three 32-bit files and `elfhdr class32` with it,
and leaving the section header field width at 8 fails the three 32-bit files
alone, which is the narrower of the two mistakes and the one a 64-bit-only
suite could not see.

`EI_CLASS=3` goes the other way from `EI_DATA=3`: readelf exits 0, says
nothing, and reads no compilation unit, so refusing it agrees with the oracle
rather than contradicting it. The header layout of an undefined class is not
something to guess at.

A 32-bit input from a real compiler is not in the suite, for the same
relocation reason. `gcc -m32 -g -c` works on this machine and `dbginfo --info`
reads the result, but it is a `.o`, so readelf resolves its `DW_AT_low_pc`
against `.text` and we print the 0 that is in the file.

The third file in that set is the opposite of a refusal. `EI_DATA=3` is a
value the gABI does not define, and readelf reads such a file as
little-endian, silently, exiting 0: measured, not assumed. So anything that is
not `ELFDATA2MSB` is read as little-endian here, and `endian64bad` is the
input that holds a plausible refusal out. The count of facts is a literal
rather than a floor, because an attribute dropped from both sides at once is a
shrinking agreement that a floor set below it cannot see.

### SHF_COMPRESSED, and the number that must not be trusted

Go and Rust ship debug info compressed by default, and so does `ld
--compress-debug-sections`, so the most interesting real input was the one
this refused. A compressed section's bytes are an `Elf32_Chdr` or
`Elf64_Chdr` followed by a zlib stream, and `sh_size` is the compressed
length. The two header layouts differ by a reserved word and by field width,
which is why there is a fixture of each class: a reader using one layout for
both takes `ch_size` out of the wrong place, which fails `zlib64le` and
leaves `zlib32be` green, measured.

`ch_size` is the declared decompressed length and it is attacker-controlled,
so it is the `shdrbomb` shape again: a number in the file deciding an
allocation. The bound is not a ceiling. The stream has to inflate to exactly
`ch_size`, so a declared size larger than the data produces is a refusal
rather than a short buffer we go on to read out of, and the allocation is
exactly its contents on every path that returns. zlib says `Z_OK` to an
oversized destination and reports the shorter length, so without that demand
the section would be parsed with its tail never written, which is the
buffer-larger-than-its-data shape with the size taken from the input.
`zbad zbig` is that fixture: with the exactness demand dropped it refuses for
another reason entirely, `CU @0x32: version 0 not supported`, having read the
uninitialised bytes.

Four broken compressed fixtures, three bytes patched each, because no sweep
here produces one: `sh_size` of 3, too small for the first field of the
header; `ch_size` of 0; one byte flipped in the deflate stream past the zlib
framing; and `ch_size` 64 bytes too large. Each requires both halves, that we
refuse for that reason rather than another and that readelf reads no
compilation unit out of the same file.

`decl_size` keeps the compressed length on purpose. It is what `readelf -S`
prints and what `--sections` is compared against, and overwriting it with the
inflated size made every compressed section disagree with the oracle about
its own size while the DWARF inside it agreed.

### DW_AT_ranges, expanded, and a rule only the Go binary holds

At -O2 a function's code is discontiguous and `DW_AT_ranges` replaces
`DW_AT_low_pc`/`high_pc`, so the offset on its own says nothing about where
the function lives. DWARF 5 keeps the list in `.debug_rnglists` as tagged
entries; DWARF 2 to 4 keep it in `.debug_ranges` as bare address pairs
terminated by a pair of zeros, with an all-ones first word selecting a new
base address. Both are read here and both are compared against
`readelf --debug-dump=Ranges`, which resolves every entry to an absolute
address: the comparison is the multiset of (begin, end) pairs.

`g5opt` and `g4opt` hold six each, one list per `DW_AT_ranges` attribute in
both, so the comparison is exact rather than a subset. The other four
fixtures are built at -O0 and hold none, which is why the ranges comparison
has no floor beside it: a floor keyed on a fixture's own contents would be a
required list read off the subject. The floor is global instead, 12 over the
fixtures built here, and it is the only line that notices an extractor which
has stopped matching readelf's table. Breaking that regex gives `FAIL ranges
floor: readelf found 0 address ranges in the fixtures built here, expected
12` with every per-fixture comparison still agreeing about nothing.

Two things the self-checks caught while this went in, both worth more than the
feature. The first version set both sides aside when dbginfo had failed to
run, so that the comparison "would not count": that makes them equal, and a
crashed tool then reads as agreement. `harness_exit_checks_fire` reported no
FAIL from `ranges` against a tool that cannot run at all. And the self-check
victim was `g5`, built at -O0, where `ranges` has nothing to compare and
cannot be made to fail, so an assertion that was in the list could not be
shown to fire. It is `g5opt` now.

The base address was where the measurement was uncomfortable. It comes from
the root DIE's `DW_AT_low_pc` and no fixture gcc builds here has one, because
at -O2 gcc puts `DW_AT_ranges` on the CU instead and emits
`DW_RLE_base_address` entries rather than relying on the unit's own address.
Forcing that base to 0 left all six core fixtures green and failed `wild`, the
Go binary, alone. The rule was real, agreed with readelf, and covered by host
state: a clone without a Go binary would not have noticed it being wrong.

`rngsyn` holds it now, written rather than compiled, since nothing on hand
emits the shape. Its root carries `DW_AT_low_pc` 0x1122334455667788 and a
`DW_AT_ranges` pointing at one `DW_RLE_offset_pair` of 0x10 and 0x20, so the
two addresses readelf prints exist only if the base came from the unit. The
same plant now gives `FAIL rngsyn base: we expanded the offset pair to
[0x10-0x20], where readelf has 0x1122334455667798-0x11223344556677a8`, in the
core, on any machine.

Three checks, because readelf resolving the pair as expected is a separate
claim from the two tools agreeing: the oracle check names the two addresses it
requires, so a fixture that stopped reaching the rule fails there rather than
letting the comparison agree about an unresolved offset.

### The DIE stream, mutated at offsets readelf supplies

The unit-header sweep knows where the header fields are because their offsets
are fixed. The DIE stream has no such layout: each DIE's length depends on the
abbreviation it names, so finding the DIEs means decoding the stream, and
dbginfo prints every DIE offset already. That is exactly why they are not used.
A sweep whose targets are read off the subject tests the places the subject
already agrees about.

readelf names every DIE as `<depth><offset>: Abbrev Number: N` and every
attribute as `<offset>   DW_AT_x`, both section-relative, so the oracle
supplies the whole layout. The sweep writes five values over each DIE's
abbreviation code (0 ends a child list where a DIE was expected, 1 and 2 name
a different abbreviation so the tag and the attribute list change under a
stream laid out for another, 0x7f is undeclared, and 0xff is a continuation
byte that runs the code into the DIE's own first attribute) and 0xff over the
first byte of each attribute's value. 31 mutants over `tiny`, 62 runs,
classified through the same `classify_accept` as the other four sweeps.

Three findings, all from the sweep's own guards rather than from the program.

`DW_FORM_flag_present` occupies no bytes, so readelf prints one offset for the
flag and for whatever follows it: `<2f> DW_AT_external` and `<2f> DW_AT_name`
are two attributes at one offset, and `<4c> DW_AT_call_all_calls` shares its
offset with the DIE that starts at 0x4c. The first run wrote the same mutant
three times and the distinctness check said so: 34 mutants, 31 distinct. Both
lists are sets now and the attribute offsets have the DIE offsets removed from
them.

A total is not a gate. Deleting the abbrev-code half of the generator took the
sweep from 31 mutants and 28 rejections to 18 and 2, and the suite stayed at
`263 passed, 0 failed`: nothing compared either number to anything. That is
the arithmetic behind `vtparse`'s 15 absent assertions making a count fall by
14. The two halves are counted separately now, each against a floor of 10 with
its measured value printed beside it, and the floors are deliberately low
because the exact counts follow gcc's layout of `tiny.c` while a half going
missing takes its count to zero.

And a failed generator read as a sweep of nothing. With its DIE regex broken
it printed no count at all, the mutant-count check compared 0 against an empty
string and reported `ok`, and the shell glob iterated once over a filename
that does not exist. The generator's status is read now and the glob is
guarded.

### What the program said about itself

Found by reading the source, not by a failing check, which is the reason the
two checks below now exist. `dbginfo.c` opened with "parse ELF64 + DWARF 4/5"
and "no libelf, no libdwarf, no zlib", and `usage()` ended with "DWARF 2-5,
64-bit little-endian ELF". Every one of those had been false for several
commits: the program reads ELF32, reads both byte orders, and links zlib.
Nothing in the suite read the help text past its exit status, and nothing read
the dependency list at all. `cmark`'s README carried a claim of the same kind
for months.

The help text is checked against what the program ACCEPTS rather than against
a literal. Each of the four class-and-byte-order fixtures that is accepted
contributes the tokens for its class and its byte order, and every token has
to appear in `--help`. Support that grows without the text following it fails
here, which is the direction that misleads whoever runs `--help`: restoring
the old line gives `FAIL help text: the program accepts input the text does
not name: ELF32 ELF64 big-endian is missing from --help`.

The dependency check reads `ldd` and requires no `libelf`, `libdwarf`,
`libdw`, `libbfd` or `libzstd`. zlib is linked on purpose and named in the
claim; a DWARF or ELF library would mean the bytes are not being decoded here,
which is the premise. Widening the pattern to catch `libz` as well gives `FAIL
dependencies: ... links libz.so.1`, measured, so the check is known to fire.
It skips loudly where there is no `ldd`.

## Status

Works, and agrees with readelf on every fact it prints.

Until recently that sentence was weaker than it sounded. The comparison covered
tag and name pairs and line-table rows, and nothing at all checked an address:
every `DW_AT_low_pc` and `DW_AT_high_pc` was printed unverified. Adding one
to every printed address above `0x10` used to pass all 65 assertions. It now
fails 10 of 85.

`high_pc` is compared as the raw value both tools print, which in DWARF 4 and
later is a *length*, not an address. Comparing a computed end address
would have been comparing two sums of the same two numbers, a longer
way of checking nothing.

The abbreviation tables were in the same position until the check above was
written. They are read by everything, so the argument was that a defect there
shows up downstream, and for part of the structure that is true: an abbrev
code read wrongly picks the wrong declaration and the DIE names go wrong.
It is not true of what the table says about attributes nothing else compares.
Printing `[no children]` for every declaration, adding one to every
`DW_FORM_implicit_const` value, and printing a negative implicit value as
unsigned were each invisible to all 85 earlier checks and each fail now.

Supported. DWARF 2, 3, 4 and 5 in `.debug_info` and `.debug_line`. 32-bit
and 64-bit DWARF (`-gdwarf64` verified). `DW_UT_compile`, `DW_UT_partial`,
`DW_UT_type`, `DW_UT_skeleton` headers. All 43 `DW_FORM` codes in DWARF 5,
including `DW_FORM_implicit_const` (which gcc 14 leans on heavily),
`DW_FORM_strx1..4` and `DW_FORM_addrx1..4` resolved through
`.debug_str_offsets` / `.debug_addr`, and `DW_FORM_indirect`. 70 tags and 133
attributes by name. The full line-number program: special opcodes, all twelve
standard opcodes, the four extended opcodes, DWARF 5's `directory_entry_format`
tables, and VLIW `max_ops_per_instruction` address advance. `gcc` and `clang`,
C and C++, `-O0` and `-O2`.

What does not work.

- `.zdebug_*`, the pre-gABI compressed section naming GNU used before
  `SHF_COMPRESSED` existed, is not recognised: those sections are found by
  name and the name is wrong. `SHF_COMPRESSED` itself is read, with zlib.
  `ELFCOMPRESS_ZSTD` is refused and says so, rather than linking libzstd for
  a form neither gcc nor clang defaults to here.
- Split DWARF. `-gsplit-dwarf` gives you the skeleton unit and nothing
  else. We do not follow `DW_AT_dwo_name` into the `.dwo` file, and we do not
  follow `.gnu_debuglink` either. readelf does both, so this is the one case
  where it prints facts we cannot, and the one case excluded from the test
  matrix for that reason.
- 32-bit and big-endian ELF are both read. `EI_CLASS` picks the ELF and
  section header field offsets and widths, `EI_DATA` sets one byte order flag
  before the first multi-byte read, and nothing after that depends on either:
  a unit's address size comes from its own header and always did.
- DWARF expressions are not disassembled. `DW_AT_location` prints
  `9 byte block: 03 10 40 00 ...` where readelf prints `(DW_OP_addr: 4010)`.
  Honest, but less useful.
- Of the eight `DW_RLE` range-list entry kinds, four are reached by the
  fixtures here and verified against readelf: `end_of_list`, `offset_pair`,
  `base_address` and `start_length`. The three indexed kinds go through
  `.debug_addr`, which is what split DWARF produces, and `start_end` appears
  in neither gcc's nor clang's output on this machine. Those four are decoded
  off the DWARF 5 list and are not verified.
- The base address a range list is read against is the root DIE's
  `DW_AT_low_pc`, and the nearest enclosing DIE's `low_pc` is not consulted.
  DWARF 5 section 2.17.3 allows either; readelf uses the unit's, and the two
  agree on everything measured here.
- The section type and flags print as raw numbers, `type=0x8 flags=0x3`, where
  readelf prints `NOBITS` and `WA`. The comparison against `readelf -S -W`
  covers the index, the name and `sh_size` for that reason.
- Enumerated attribute values are named for `DW_AT_language`,
  `DW_AT_encoding`, `DW_AT_inline` and `DW_AT_virtuality` and for nothing
  else, so `DW_AT_accessibility`, `DW_AT_calling_convention`,
  `DW_AT_defaulted`, `DW_AT_endianity`, `DW_AT_identifier_case`,
  `DW_AT_ordering` and `DW_AT_visibility` still print the number alone. Of
  the four, only the 17 values this corpus reaches are verified against
  readelf; the other entries are off the DWARF 5 tables.
- Location and range lists are not expanded. `DW_FORM_loclistx`,
  `DW_FORM_rnglistx`, `DW_AT_ranges` and `DW_AT_location` section offsets print
  the index or offset; `.debug_loclists`, `.debug_rnglists`, `.debug_loc` and
  `.debug_ranges` are never read. On `-O2` output this hides the real address
  ranges of inlined code.
- Section boundaries are allocation boundaries only in the sanitiser build.
  In the release build every `.debug_*` section is a pointer into the one
  allocation holding the file, so a read that walks off `.debug_info` and
  into `.debug_abbrev` stays inside a live object and only the cursor's own
  length check stands there. `-DDBGINFO_SECTION_COPY` gives each section its
  own exactly sized allocation and `dbginfo-asan` carries it, so the whole
  suite runs once that way; `make secread` is the gate.
- Sections we never look at: `.debug_frame`/`.eh_frame` (no CFI
  decoding at all), `.debug_macro`, `.debug_names`, `.debug_pubnames`,
  `.debug_aranges`, `.debug_types`.
- `DW_FORM_strp_sup` / `DW_FORM_ref_sup4` / `DW_FORM_ref_sup8` are skipped
  by the right number of bytes and printed as unresolved: supplementary object
  files are not loaded.
- Unknown codes are named, not hidden. An unrecognised tag, attribute or
  form prints as `DW_TAG_unknown_0x4109` / `DW_FORM_unknown_0x2d`. An unknown
  *form* is fatal for the rest of that CU - we cannot know its length, so we
  print a diagnostic saying the remainder is skipped instead of guessing and
  emitting plausible rubbish. None of the fixtures or the Go binary hit this
  path.
- `DW_AT_str_offsets_base` is assumed to be 8 when a CU declares no base at
  all. The root DIE is prescanned for a real base first, so this only affects
  producers that omit the attribute entirely.
- The line table's file column prints the file-table name, not the directory
  joined to it - matching readelf's `decodedline`, which means our
  directory-index handling is printed but not yet verified by the oracle.

## Design

One file, 1860 lines, of which the tag/attribute/form name tables and their `#define`s
are about a fifth (lines 148-494, 347 lines), this said half, four
layers, each depending only on the one below.

The cursor (`Rd`). A buffer, a length, a position and a sticky error flag.
Every single read of the file goes through it; `rd_take` is the only thing that
turns an offset into a pointer. The flag is sticky so a caller can decode a
whole structure and check once at the end - which is what keeps the error paths
short enough to be right. Nothing in the program indexes the file buffer
directly, and `sec_str` is the only way to obtain a `char *` from a section
(refusing an unterminated string, not over-reading it). That single
chokepoint is why ~2000 mutants per test run produce diagnostics instead of
segfaults.

ELF. The whole file is read into one `malloc` buffer, not `mmap`ed,
specifically so that a truncated file yields our error message instead of
`SIGBUS`. The buffer is `realloc`ed down to the exact file length after the
read loop, because a buffer larger than its data turns the sanitizer off; see
`make overread`. Section headers whose contents fall outside the file are
recorded as empty with a warning, since that is the normal shape of a
truncated object.

DWARF structure. LEB128, abbreviation tables (parsed per CU, looked up by
linear scan - a real CU declares a handful, and a scan is immune to a hostile
table claiming code 2^60), CU headers for both the DWARF 4 and the reshuffled
DWARF 5 layouts, and one `read_form` covering every form. The DIE tree is
walked iteratively with a depth counter, because the tree is already flat in the
byte stream: a hostile file therefore cannot recurse us off the stack.

The line program. A register set and a bytecode interpreter, kept
deliberately close to the spec's own prose so the two can be read side by side.

Every loop advances the cursor by at least one byte or sets the error flag,
which is the invariant that makes "no timeout" provable.

Deliberate shortcuts are marked `shortcut:` in the source, each naming its
ceiling and its upgrade path.

## License

GPL-3.0. See `LICENSE`.
