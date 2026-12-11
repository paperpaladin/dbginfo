# PLAN

## Contract

`dbginfo [--sections] [--abbrev] [--info] [--line] [--line-headers] [--all] FILE`
reads an ELF file of either class and either byte order, finds `.debug_info`,
`.debug_abbrev`, `.debug_str`, `.debug_line_str`, `.debug_line` (plus
`.debug_str_offsets`, `.debug_addr`, `.debug_rnglists` and `.debug_ranges`
when present), decompressing any of them that is `SHF_COMPRESSED`, and
prints:

- the ELF section header table (`--sections`),
- every abbreviation table, with tags, attributes, forms and
  `DW_FORM_implicit_const` values (`--abbrev`),
- every compilation unit header and its full DIE tree with decoded attribute
  values (`--info`, the default),
- the line-number program run to completion as `row file=... line=... addr=...`
  (`--line`), optionally with the directory and file tables (`--line-headers`).

Pure C11 in one file, built by gcc with no libraries beyond libc and zlib: no
libelf, no libdwarf, and zlib only for SHF_COMPRESSED sections. Exit 0 on a
clean parse, 1 on a parse error or unreadable input, 2 on a usage error.

## Hard invariant

Every fact we print agrees with `readelf`, and malformed input errors rather
than crashes.

Concretely, and checked by `make test`:

- For every test binary, the set of compilation-unit names, the multiset of
  (`DW_TAG_*`, `DW_AT_name`) pairs over the whole DIE tree, and the multiset of
  (file, line, address, is_stmt) line-table rows are *identical* to the ones
  extracted from `readelf --debug-dump=info` and
  `readelf --debug-dump=decodedline`. Not "similar", identical.
- No input - truncated, byte-corrupted, non-ELF, or a directory - may make
  dbginfo exit with a status above 1, which means no SIGSEGV, no SIGABRT, no
  timeout. Verified over ~2000 mutants per run, and again under
  `-fsanitize=address,undefined`.
- A construct we cannot decode is named in the output (`DW_FORM_unknown_0x...`,
  `<unresolved ... : no .debug_str_offsets>`, "rest of CU skipped"), never
  silently dropped.

## Oracle

Ranked, strongest first:

1. `readelf --debug-dump=info` and `readelf --debug-dump=decodedline` on
   binaries we compile here with `gcc -g`, `gcc -gdwarf-4`, `gcc -gdwarf-3`,
   `gcc -gdwarf64`, `g++ -g` and `clang -g`, at `-O0` and `-O2`. binutils'
   DWARF reader is 25 years old and independently written; where we disagree,
   we are wrong. Facts are extracted from both dumps with python and compared
   as multisets - the two text formats have nothing in common and diffing them
   would only measure formatting.
2. The same oracle on a binary from the wild - the harness looks for a
   system binary with `.debug_info` (here, a Go program with 80 CUs, 41409
   named DIEs and 122180 line rows, decompressed with objcopy first). Our own
   fixtures are all small C. A foreign producer at scale is where the
   assumptions break.
3. The mutation sweeps. Whole-file truncation, 3-byte corruption at strided
   offsets *inside* the `.debug_*` sections, and in-place `sh_size` shrinking of
   each debug section. Each sweep asserts it is non-vacuous (some mutants must
   be rejected) as well as non-fatal.
4. ASan + UBSan (`make test-asan`) running the entire suite, with
   `exitcode=42` so a sanitiser report cannot be mistaken for our own exit 1.
5. valgrind, spot-checked by hand on the C++ and Go binaries.

## Non-goals

- Linking libelf, libdwarf or anything else. zlib is linked, for
  `SHF_COMPRESSED` sections and nothing else; `ELFCOMPRESS_ZSTD` gets a
  refusal rather than libzstd, and `.zdebug_*` is not recognised at all.
- Non-ELF containers (Mach-O, PE).
- Following `DW_AT_dwo_name` into `.dwo` files, or `.gnu_debuglink` into
  separate debug files. readelf does; we print the skeleton unit and stop.
- Expanding `.debug_loclists`, `.debug_loc`, `.debug_frame`, `.debug_macro`,
  `.debug_names`, `.debug_pubnames`. We print the index or section offset that
  points at them. `.debug_rnglists` and `.debug_ranges` are expanded, for
  `DW_AT_ranges`.
- Disassembling DWARF expressions. `DW_AT_location` prints its bytes; readelf
  prints `DW_OP_addr: 4010`.
- Rendering enumerated attribute values other than the four Milestone 2
  names: `DW_AT_accessibility`, `DW_AT_calling_convention`,
  `DW_AT_decimal_sign`, `DW_AT_defaulted`, `DW_AT_endianity`,
  `DW_AT_identifier_case`, `DW_AT_ordering` and `DW_AT_visibility` print the
  number alone.
- Being a library. It is a program that prints text.

## Commit sequence

- [x] ELF64 reader: the bounds-checked cursor and section lookup
      why: every later stage reads untrusted bytes, so the cursor with its
      sticky error flag has to exist before anything that uses it, or the
      error handling gets retrofitted and misses cases.
- [x] LEB128, the DWARF code name tables, and the abbreviation reader
      why: .debug_abbrev is a stream of LEB128 integers and the integers mean
      nothing without the tag/attribute/form tables, so all three land
      together or none of them is testable.
- [x] CU headers (DWARF 2-4), the DIE tree walk, and the constant forms
      why: the tree is flat in the byte stream, so an iterative depth counter
      is both simpler than recursion and immune to a file that nests a
      million DIEs deep.
- [x] String forms: inline, `.debug_str`, `.debug_line_str`
      why: gcc 14 puts the CU name in `.debug_line_str`, so a reader with
      only `DW_FORM_strp` gets no compilation unit name at all.
- [x] Reference forms: CU-relative, section-relative, type signatures
      why: `DW_FORM_ref4` and `DW_FORM_ref_addr` are indistinguishable on a
      single-CU binary and differ on every multi-CU link.
- [x] Block forms: `exprloc`, `block1/2/4`, `block`, `data16`
      why: every subprogram has a `DW_AT_location`, so until these exist
      every CU containing a function ends early.
- [x] DWARF 5 unit headers, unit types, and 64-bit DWARF
      why: gcc 14 emits DWARF 5 by default, so without this the tool refuses
      the output of the compiler it was written with.
- [x] The line-number program: state machine and DWARF 2-4 file tables
      why: the file/line mapping is the half of DWARF people actually use,
      and it has a completely separate oracle.
- [x] DWARF 5 line-table headers: format-described entry tables
      why: DWARF 5 also changed file numbering from 1-based to 0-based, which
      misattributes every row in a multi-file unit without crashing.
- [x] The oracle: extract facts and compare against readelf as multisets
      why: without it, "it looks right" is the only standard available, and
      that standard is how DWARF readers stay quietly wrong for years.
- [x] Indexed and exotic forms: `strx*`, `addrx*`, `loclistx`, `indirect`
      why: clang emits indexed strings by default, so its output has no
      names in it until these exist.
- [x] Oracle: add the clang fixture - red, 52 passed, 2 failed
      why: left as its own commit so the bug the oracle found is visible to
      anyone who bisects here, and so the suite has demonstrated it can fail.
- [x] Fix: prescan the root DIE for `DW_AT_str_offsets_base` / `addr_base`
      why: clang declares the bases *after* the `DW_FORM_strx1` attributes
      that need them, so a single forward pass cannot be correct.
- [x] Robustness sweeps and the ASan/UBSan target
      why: the robustness half of the invariant is not testable by
      inspection, and a sweep that rejects nothing passes while proving
      nothing - hence the non-vacuity assertions.
- [x] Oracle: a binary from the wild, plus the GNU split-DWARF attributes
      why: our fixtures can only contain constructs we thought to write; a
      foreign producer at scale is where the unknown assumption breaks.
- [x] README, then PLAN
      why: written last so the limitations list is observed,
      not guessed at.

### Milestone 1 - the facts we print but do not yet check

- [x] Compare `DW_AT_low_pc` / `DW_AT_high_pc` per subprogram against readelf
      why: addresses are the other half of what a debugger needs, and we print
      them today with nothing checking them.
      done: and "nothing checking them" was the whole finding. The suite
      compared tag/name pairs and line-table rows, so adding one to every
      printed address above 0x10 passed all 65 assertions; it now fails 10 of
      85. high_pc is compared as the raw value both tools print, which in
      DWARF 4 and later is a length, not an address, comparing a
      computed end address would be comparing two sums of the same two
      numbers. A subprogram with no address is recorded as "-",
      not skipped, so a tool that invents an address for a declaration fails
      instead of being ignored, and the comparison asserts a nonzero count
      because two empty lists agree.
- [x] Compare the decoded `--abbrev` output against `readelf --debug-dump=abbrev`
      why: the abbrev table is the one structure every other check depends on,
      and it is currently only tested indirectly.
      done: every declaration in the section, in order, as
      `@offset [code] TAG children` plus one line per (attribute, form,
      implicit_const value), compared as an ordered list because the sequence
      of codes within a table and of tables within the section are facts too.
      Three renderer differences are folded, none about a byte: the two
      DWARF3-era short tag spellings already shared with the DIE comparison,
      and readelf's two multi-word forms for a code it cannot name
      ("Unknown AT value: 3f01", "User TAG value: 0x4201") against our
      `DW_AT_unknown_0x3f01`.
      The surprise was that gcc and clang both number abbreviation codes 1..n
      in declaration order, so printing the loop index instead of the code
      agreed with readelf on all ten binaries and survived. DWARF requires no
      such thing, so the fixture `abbrevsyn` is a hand-assembled
      `.debug_abbrev` and nothing else: codes 5 then 2, a vendor attribute, a
      vendor tag, an unallocated form, and a negative
      `DW_FORM_implicit_const`. It kills that mutant and is the only place the
      unknown-code paths are reached when the machine ships no wild binary.
      Also fixed a harness bug the mutation runs exposed: the guard meant to
      catch a cmp.py crash fired on `rc != 0` alone, and cmp.py exits 1 for an
      ordinary disagreement, so every real failure was counted twice. Ten
      broken fixtures reported 20 failures. 85 -> 118 checks.
- [x] Trim the file buffer to the exact length, and gate it with `make overread`
      why: `read_file` grows by doubling and returned the buffer untrimmed, so
      every DWARF parse ran with up to 2x slack that ASan treats as
      legitimately allocated. A read past the real end of the file was
      invisible, in the one program whose every length comes out of the file
      it is reading. The tenth instance of this shape found in the
      collection.
      done: measured before fixing. A deliberate `e->file[e->flen]` behind
      `-DDBGINFO_PLANT_OVERREAD`, built with `-fsanitize=address,undefined`,
      printed one line (its own probe `printf`) and exited 0. After one
      `realloc` down to `len` the same read is
      `heap-buffer-overflow / READ of size 1 / 0 bytes after 16928-byte
      region`, exit 42. `make overread` compiles the probe and FAILS unless
      the sanitizer reports it; `make test` runs it. Removing the `realloc`
      turns it red while `t/run.sh` still prints `118 passed, 0 failed`, so
      the gate is the only thing in the harness that can see the difference.
      A zero-length file gets no buffer rather than a one-byte one, since one
      spare byte is the same blindness smaller.
      Then the corpus was re-run with the sanitizer able to see the file end,
      looking for a real defect behind the blind spot. Nothing new: the suite
      is clean under `make test-asan` (118), 89 DWARF-bearing binaries from
      the sibling repositories all parse clean, and 3600 mutants over the
      largest of them (1600 random truncations and whole-file bit flips, plus
      2000 bit flips and 0xff/0x00 runs placed inside `.debug_*`) produced
      zero sanitizer reports and zero abnormal exits. The `rd_take`
      chokepoint was holding. The blind spot was real; the bug behind it was
      not there.
- [x] Give each section its own exactly sized allocation under a debug flag
      why: the trim above makes the end of the FILE visible to ASan and
      nothing more. A read that walks off `.debug_info` into `.debug_abbrev`
      is still inside one live allocation, which is the arena problem `jsonc`
      answers with `-DJSONC_ARENA_DEBUG`: copy each section out under a flag,
      run the suite both ways, and the section boundaries become sanitizer
      boundaries. Today only the cursor's length check stands there.
      done: measured first. A deliberate e->info->data[e->info->size] behind
      -DDBGINFO_PLANT_SECTION_OVERREAD printed one line of probe output and
      exited 0 with nothing from the sanitizer, the read having landed in the
      section the linker put next. -DDBGINFO_SECTION_COPY copies each
      .debug_* section into an allocation of exactly its own size once the
      names are resolved, and the same plant is then heap-buffer-overflow,
      READ of size 1, 0 bytes after 35611-byte region. Output is
      byte-identical both ways. dbginfo-asan carries the flag, so make
      test-asan runs the whole suite with section boundaries visible, and
      make secread is the gate, run by make test: without the copy it cannot
      pass. No new checks in t/run.sh, 143 core.
- [x] Compare `DW_AT_type` reference targets, by resolving each reference and
      checking both tools name the same DIE
      why: a CU-relative vs section-relative mix-up in `DW_FORM_ref4` would
      pass every test we have now.
      done: and the why was measured rather than assumed. Dropping the CU
      base from DW_FORM_ref4 fails g5, g4, g5opt, g4opt, g3 and c5 on
      type_targets and nothing else in the suite. tiny and cpp5 have one CU
      each so cannot see it, and the Go binary uses DW_FORM_ref_addr for its
      36262 type references.
      What is compared is the DIE each reference names, by tag and name,
      resolved through the offsets that tool printed itself, because
      comparing the two printed offsets would ask whether the tools agree
      about a number and not whether the number lands on the same DIE.
      One rendering folded on readelf's side: it brackets a CU-relative
      reference, <0x4d>, and prints a DW_FORM_ref8 bare, 0x75, which is what
      -gdwarf64 uses. Without the fold the comparison said readelf had no
      references at all in d64, which is how the difference was found: the
      floor beside the comparison objecting on the first run.
      143 -> 155 core checks, 43 -> 49 of them readelf comparisons, 80 -> 88
      from the host.
- [x] Compare file *paths* (directory joined to file name), not just basenames
      why: readelf prints basenames in `decodedline`, so our directory-index
      handling is currently unverified, and DWARF 5 changed the indexing base.
      landed: the two tables themselves, against
      `readelf --debug-dump=rawline`, which prints the directory table and
      the file table of every line unit with entry numbers and each file's
      directory index. Compared as an ordered list per unit, entry numbers
      included, because the base is the thing most likely to be wrong. It
      was: DWARF 2-4 number the directory table from 1, with index 0 meaning
      the compilation directory and absent from the table, and we stored the
      entries from 0 and printed the storage index. So under -gdwarf-4 and
      -gdwarf-3 a file row saying dir=1 pointed at a line labelled [0], and
      the wild Go binary had it across 2264 entries. One line in dbginfo.c;
      reverting it gives FAIL g4 line_headers, g4opt, g3 and wild. The file
      table was already right because it pads index 0.
      Three checks per binary (line_headers, its floor, and the exit status
      of --line-headers, which was the fourth flag whose status nothing
      read). 120 -> 138 core checks, 68 -> 80 from the host, 43 of 138 are
      now readelf comparisons.
      landed since: DW_LNCT_MD5. clang records the checksum of every source
      file, readelf prints it, we read past it and the column was dropped
      before comparing. It is read and compared now. The two renderings
      disagreed and neither tool could settle it: readelf prints
      0x26c0113b2c8bdf9b550f5ebac1530842 for main.c and we print
      420853c1ba5e0f559bdf8b2c3b11c026, the same bytes reversed, and
      `md5sum main.c` is the second, so readelf renders a DW_FORM_data16 as
      one little-endian integer. The harness folds readelf's spelling to
      storage order on that measurement rather than on preference. gcc emits
      no MD5, so the column exists only where clang is installed and the
      SKIP line says so. Two mutants watched red, our bytes in readelf's
      order and the attribute not read at all, both FAIL c5 line_headers.
      landed since: the join, printed as a path= field per file entry and
      compared. readelf's rawline prints each directory's DWARF index, so its
      side needs no base arithmetic and ours does, and that is where the
      off-by-one fixed in the listing came back: indexing dirs[] with the raw
      value, one loop below the comment saying why that is wrong, fails g4,
      g4opt, g3 and wild, the same four inputs the original bug failed.
      The join rule is shared between the two sides and is not itself under
      test: absolute names stand alone, DWARF 2-4 index 0 means the CU's
      compilation directory and is absent from the table, anything else is
      directory, slash, name. An independent join needs a reader that is not
      binutils; decodedline's CU: headers choose between two forms by a
      heuristic, so comparing against them would compare renderings.
      No new check lines: a wrong join fails line_headers.

### Milestone 1a - the harness, audited against four defects found elsewhere

- [x] Read the oracle's exit status and stderr, and put a floor beside every
      comparison
      why: both halves are the same mistake in two places. `readelf` was
      invoked for stdout alone, so an oracle that printed the right answer
      and then died counted as agreement; and four of the six comparisons
      had no non-vacuity floor, so an oracle with nothing to say counted as
      an oracle that agreed.
      done: measured both. A wrapper calling the real readelf, echoing its
      output and then exiting 1 with a message on stderr scored 11 of 11 on
      every fixture, and the suite printed `118 passed, 0 failed`. Every
      readelf run goes through one `oracle()` helper now, which records a
      fault for a nonzero status or anything on stderr, and `oracle_clean`
      reports it per fixture: the same wrapper gives `158 passed, 11 failed`.
      For the floors, a binary compiled without `-g` run through the
      comparator passed 6 of 11 checks, abbrev and cu_names and die_names and
      subprogram_pcs and line_rows and line_stmt all agreeing about nothing;
      only the two existing floors objected. There are six floors now and the
      same binary fails 10. `oracle_clean` still passes on it, correctly:
      readelf ran and had nothing to report, which is a different result from
      readelf failing and is counted as one. 118 -> 169 checks.
- [x] Split the headline from the passes that arrive with the machine
      why: four of the eleven inputs are host state, not corpus. `-gdwarf64`
      needs gcc 11, `cpp5` needs g++, `c5` needs clang, and `wild` is
      whatever third-party binary with debug info is installed. Only the
      last had a skip message, so a machine missing the other three printed a
      smaller total with nothing in the output saying which checks had not
      run. That is what `classv` and `zstdf` were each found doing.
      done: measured first, by forcing the four conditions false. The old
      suite printed `105 passed, 0 failed` there against 169 here, so 64
      checks and 38 per cent of the headline came from the host, 48 of them
      silently. The headline is now the 106 checks this file builds from
      source, which a clone reproduces on any machine with gcc; the host's
      contribution prints on its own line, 64 here and 0 there, and each of
      the four inputs prints a SKIP naming what went untested. Failures are
      not split: a host input that disagrees with readelf belongs in the
      headline.
      `core total` gates the two counters against a literal written beside
      them, which is also the check that a core fixture cannot gain a check
      without the arithmetic being redone. Watched red by deleting the line
      that routes a host input's passes: `FAIL core total: counted 170,
      expected 106`.
      The last line of output is still exactly `N passed, M failed`, because
      `.portfolio/extract.py` matches it with `re.fullmatch`; the `plus` line
      sits above it and matches no shape that script looks for.
- [x] Run the harness's own assertions against inputs chosen to fail them, and
      count the checks each binary produced against a literal
      why: a green line is a claim that an assertion ran and agreed, and
      nothing in the file could tell that from an assertion that no longer
      fires at all. Both defences are from the `derx` work, where twenty
      harness mutations left ten runs reporting a full pass.
      done: four `harness_` checks. The floors go against a binary compiled
      without `-g`, `report` against a stand-in for dbginfo that prints
      nothing and exits 0, the three exit-status checks against one that
      prints nothing and exits 1, and `oracle_clean` against a readelf that
      answers correctly and then dies. Each requires a minimum number of FAIL
      lines AND a nonzero exit status, which are two separate claims: forcing
      cmp.py to exit 0 unconditionally survived everything else, because the
      only reader of that status is a guard consulted when there are no FAIL
      lines.
      Per-binary check counts against a literal, 16 for a real binary and 4
      for the abbrev-only fixture. The existing guard noticed only a
      comparator run that produced nothing at all. The junk-input line now
      prints how many inputs it had, against a literal of 6, because it used
      to print the same reassuring sentence whether it ran five inputs or one.
      118 core checks, 68 from the host, 186 run.

- [x] Audit the harness against the four remaining defect shapes found in the
      sibling repositories this week
      why: one of the five was found here already (the oracle's exit status
      going unread), which is reason to look for the other four rather than
      reason to assume they are elsewhere. Two empty things comparing clean,
      a counter telling two stories, a skip counted as a pass, and a
      whitelist that forbids without ever requiring.
      done: the junk-input line forbade a crash without ever requiring a
      refusal, so making the bad-magic path exit 0 after printing its message
      left the suite at 118 passed, 0 failed; it counts exit-0 answers now
      and the same binary gives 2 of 6. And the host counter was read by
      nothing but the line that prints it, so deleting the increment that
      routes host checks into it left 64 of them counted in neither column
      with the suite still green; `host total` gates it at 17 checks per
      input. 118 -> 119 core checks.
      And 37 of the 120 core checks are readelf comparisons; the other 83
      read one tool alone, sweep for crashes, or check this file. That is
      sqlr's shape, where 52 of 194 "agreements with SQLite" never ran the
      program under test, and it is now printed and gated rather than
      assumed. Counted in report() at the call: a comparison swapped for a
      floor of the same name keeps its ok line and its check_count, and gives
      31 core instead of 37. 119 -> 120 core checks.
      Six comparisons here DO hold between two near-empty outputs: on a
      binary compiled without -g, readelf exits 0 and prints almost nothing
      and all six agree about nothing, so the floors beside them are the only
      objection. That was already known and is why the floors exist; what was
      not known is that the self-check watching the floors took a minimum
      count. Neutering three of the six left exactly 6 FAIL against a minimum
      of 6 and the suite green on 120. Each harness_ self-check now names the
      assertions it requires a FAIL from.
      And oracle_clean forbade a fault without ever requiring a run, so an
      oracle() that answered nothing without invoking readelf printed "ok g5
      oracle_clean (0 readelf runs, exit 0, stderr empty)" on all eleven
      inputs. It counts the invocations against a literal now, 4 for a full
      comparison and 1 for the abbrev-only fixture.
      All four shapes are answered. No new checks for the last two, so the
      totals stay at 120 core and 68 host.

- [x] Classify the sweeps' accepted mutants by the oracle's diagnosis instead
      of counting them under a bound
      why: each sweep asserted that nothing crashed and that at least one
      mutant was rejected. Everything else was an accept and went unexamined,
      213 of the section-shrink sweep's 410 runs. That is the slack classv's
      fuzz sweep had, where a real verifier defect arrived as one more false
      accept and the allowance absorbed it.
      done: every accept now asks readelf about the same mutant, and where
      readelf objects, our output has to name something it could not decode.
      The benign family is a shrunk .debug_str, where each unreadable string
      prints as "<unresolved DW_FORM_strp 0x50: bad .debug_str offset>". The
      defect was .debug_line shrunk to 116 bytes, leaving the second line unit
      3 bytes short of a header: readelf exits 1 and we printed the first unit
      and exited 0 with no word about the second. The loop condition is
      r.pos + 4 <= size, so a tail shorter than a unit header was never looked
      at, and dump_info had the same condition over .debug_info.
      The check was vacuous when first written and that is the part worth
      keeping: the 41 even shrink fractions never leave a tail of one to three
      bytes, so reverting the fix left it green on 139. The sizes now include
      the end of every complete unit plus one, two and three bytes, taken out
      of the section, and the same revert gives "FAIL shrink accepts: 9 of the
      225 accepted mutants dropped something readelf objects to, with nothing
      in our output naming it". 138 -> 139 core checks.

- [x] Resolve the unit-level bases where they belong, not wherever the
      attribute code appears
      why: DW_AT_str_offsets_base and DW_AT_addr_base describe the unit, and
      we prescanned the root DIE for them and then captured them again at
      every DIE the walk passed. That is a rule the spec attaches to a
      location, run wherever the name appeared, which is what classv was
      found doing at all four of its attribute-table levels; there it caused
      a false reject, here a wrong string.
      done: measured against readelf on a hand-assembled DWARF5 CU with a
      second str_offsets_base on a nested DW_TAG_structure_type. readelf
      warns "CU @ 0 has multiple str_offsets_base values 0x8 and 0xc" and
      resolves every indexed string in the unit through the last of them,
      including the root's own name; we switched base part way down the tree
      and printed "alpha" twice then "beta" for the same index 0. The
      prescan now walks the whole unit and keeps the last value. The fixture
      is built twice with the two values swapped, because a reader taking
      the innermost base rather than the last agrees with one copy and not
      the other. Both mutants watched red. 139 -> 143 core checks.

- [x] Audit the harness for a check whose oracle is the subject
      why: derx found three stdin assertions comparing derx with derx, and
      vtparse found the only file in its suite that the subject itself had
      written. Neither shows up as a failure, so the only way to know is to
      list every invocation and name what judges it.
      done: ruled out. Every dbginfo run in t/run.sh is inside cmp.py, where
      the answer goes against readelf, or a sweep or junk input, where only
      the exit status is read, or the two nested-base fixtures, which go
      against readelf too. No check takes a dbginfo run as its expected
      value, and no fixture is produced by dbginfo: gcc, g++, clang and gas
      write all thirteen and the wild binary comes off the machine.
      make overread does feed dbginfo its own binary, but the verdict there
      comes from the sanitizer, not from the output.
      The audit found a different defect in the nested-base check written
      an hour before it: the two name lists were compared with neither exit
      status read, so either tool could have printed the right answer and
      then died. Both are read now, and both halves watched red with a
      wrapper that passes the output through and exits 1. No new checks.

- [x] Compare the shape of the DIE tree, not only the DIEs that have a name
      why: `die_names` compares a multiset of (tag, name) pairs, which is one
      level below the structure that gives a DIE its meaning. A multiset has
      no parents in it, so a formal parameter hanging off the wrong
      subprogram, or a member outside its struct, is the same multiset.
      done: measured first. Printing every DIE at depth 1, so the whole tree
      is one list of siblings, left the suite at 155 passed, 0 failed; nothing
      read the depth column. `die_shape` compares the ordered list of
      (depth, tag) from both tools, which for a pre-order walk determines the
      tree rather than summarising it, and the same plant now fails all ten
      inputs. It also reaches the DIEs with no name, 19103 of the Go binary's
      60512: dropping every DW_TAG_lexical_block fails die_shape on nine
      inputs, where before it failed only `wild subprogram_pcs`. readelf's
      null DIEs (`Abbrev Number: 0`, no tag) are skipped on both sides,
      carrying nothing the depth sequence does not. 155 -> 167 core checks,
      49 -> 55 of them readelf comparisons, 88 -> 96 from the host.

- [x] Require the fixtures to contain the constructs they were written for
      why: three gates count the fixtures and nothing pins their content. The
      comparisons against readelf agree whatever is in a fixture, so a
      construct leaving `main.c` takes its coverage with it and moves no
      number. zstdf had four Huffman depths covered 667 times over by data
      that was not in the repository, and nothing could notice.
      done: measured. Cutting `main.c` down from an enum, a union, a typedef,
      an array, a 64-bit constant, a nested lexical block and a static inline
      function to a struct and one call left the suite at 167 passed, 0
      failed. `required constructs` names 17 tags and 14 forms in t/run.sh,
      each of which must appear in readelf's dump of some fixture this file
      compiles; the reduced main.c gives "8 of 31 are in no fixture built
      here" and names them. Both sides come off readelf, never off dbginfo,
      and the host inputs do not count towards it: coverage that arrives with
      clang or with the machine's Go binary is the same defect one step on.
      The denominator counts the list's entries rather than the names that
      matched, and a repeat in the list is its own failure, after jrnl's
      duplicated requirement was satisfied twice and read as one more check:
      a second DW_TAG_member gives "the list names 32 entries and only 31
      distinct ones". 167 -> 168 core checks.

- [x] Classify the corruption sweep's accepts too, the way the shrink sweep's
      are
      why: the classification was written for one sweep and the other kept the
      old defect. 644 of the corruption sweep's 840 runs exited 0 and nothing
      looked at any of them. tarx repaired an accept direction in four places
      out of five; grep the file for the shape, not for the call site named
      last time.
      done: both sweeps share one classify_accept, which takes a mutant and
      our output instead of a section and a size. readelf objected to 44 of
      the accepts and 20 were silent, in five families, all five now named:
      a DW_LNE extended opcode whose length does not fit the unit (9, the
      opcode loop broke with no diagnostic and the rest of the program
      vanished); a null DIE at depth 0, closing a child list nothing opened
      (4, readelf calls it a bogus end-of-siblings marker); a
      DW_FORM_line_strp in a line unit's entry tables pointing past
      .debug_line_str (3, where read_form has named this since it was written
      and the entry-table reader printed "(none)"); a CU-relative reference
      outside the unit (2); and one landing in the middle of another DIE (2,
      which readelf reports as the abbreviation code it finds there). The
      prescan records every DIE offset in the unit as it walks, and a
      CU-relative reference is checked against that index, used only when the
      prescan reached the end of the unit. DW_FORM_ref_addr is
      section-relative and is not checked, and the Go binary's 36262 type
      references are all ref_addr, so the strongest input in the corpus does
      not exercise the new check. A row whose file register names no entry
      also stopped printing "file=?". Reverting the five gives
      "FAIL corruption accepts: 20 of the 644 accepted mutants dropped
      something readelf objects to, with nothing in our output naming it".
      168 -> 169 core checks.

- [x] Corrupt every byte of a small input, not every 7919th byte of a large one
      why: the corruption sweep takes 70 offsets per section at a fixed
      stride and the truncation sweep 201 prefixes of a 17000-byte file.
      A fixed sample is the same sample however often it runs, which is what
      tarx found when a seeded 3.5 per cent of an archive went on reporting
      the same 3.5 per cent; its answer was an exhaustive sweep over a small
      input.
      done: the same three-byte mutation over every byte of every .debug_*
      section of tiny, 390 offsets, 780 runs, accepts classified through the
      same classify_accept as the other two sweeps. Being exhaustive is
      checked and not asserted: the mutant count must equal the bytes those
      sections hold, read from the section headers.
      It found a defect on the first run. Three bytes of 0xff over the CU
      version field give version 65535; dbginfo took the DWARF5 branch and
      printed a unit header and a DIE tree, where readelf says "CU at offset
      0 contains corrupt or unsupported version number: 65535".
      dump_line_prog has refused an unsupported line-unit version since the
      day it was written and dump_cu had no version check at all, the fourth
      fix here that did not travel. Reverting it gives "2 of the 582 accepted
      mutants dropped something readelf objects to". 169 -> 171 core checks.

- [x] Require the accept classification to name the section readelf objected to
      why: "did our output name anything" is the rule one level above the one
      that matters. A shrunk .debug_str prints one unresolved string per
      string in it, and that answered an objection from the line-table dump
      as well as an objection about a string, so a second defect in the same
      mutant was masked by the first's own diagnosis.
      done: classify_accept records which dump objected and greps for a
      diagnosis about that section. Nothing new came out of it, which is the
      measurement and not a reassurance. Each of the three patterns was
      checked for being load-bearing by replacing it with one that cannot
      match: the line-table pattern gives 4, 16 and 9 silent accepts across
      the three sweeps, and the .debug_info one gives 28, 34 and 134. The
      .debug_abbrev pattern gives none, because when corruption makes the
      abbrev dump object the info dump has already objected to the same
      mutant and classify_accept stops at the first, so that branch is
      unreached by this corpus and is written down rather than counted.
      No new checks, 183 core.

- [x] Replace the three bounds that compare a count against an offset
      why: a threshold with slack in it is the shape that has hidden real
      defects in five of the nine repositories it was looked for in, and
      three bounds here compare a count against an absolute offset, so the
      slack is whatever that offset happens to be.
      done: the worst was the section header table. shnum > 1<<20 is a
      made-up ceiling, and a 128-byte ELF declaring 1048576 section headers
      passes it: the xmalloc that follows took 50 MB of resident memory,
      measured with /usr/bin/time, before the first header was read and found
      truncated. readelf applies the bound that needs no constant, that the
      table fit in the file, and says "Reading 4194240 bytes extends past end
      of file for section headers". The same bound here refuses that file at
      1.3 MB. Two checks: that readelf objects to the fixture, and that we
      refuse with the size message rather than merely exiting 1, since the
      old code exited 1 too, one allocation later. Reverting gives "FAIL
      shdrbomb refused: refused for another reason, so the size bound did not
      run: truncated section header 1".
      The other two are the DWARF5 line header's directory and file entry
      counts against unit_end. Nothing was hiding behind either, since the
      loop terminated on the cursor running out and said so; the tightening
      moves two of the exhaustive sweep's mutants from accepted-with-a-
      diagnostic to refused, which is what readelf does with them.
      183 -> 185 core checks.

- [x] Compare the ELF section header table against `readelf -S -W`
      why: --sections is one of the four things the contract says this program
      prints and nothing compared it to anything, while the oracle for it is
      already invoked elsewhere in t/run.sh for the sweeps' own purposes.
      That is the same gap DW_AT_type and the DIE tree's shape each turned out
      to have.
      done: and the two tools disagreed on the first run. readelf has .bss at
      8 bytes and we printed 0: sh_size as declared and the bytes of the file
      a section occupies are different numbers for SHT_NOBITS and for a
      truncated header, and --sections printed the second under the name of
      the first. Both are kept now and the declared one prints; reverting
      fails sections on all ten inputs.
      Index, name and sh_size are compared. The type and the flags are not:
      readelf renders them as names and letters where we print raw numbers, so
      comparing them would need a table of binutils spellings most of whose
      entries no fixture would reach. The README says so.
      sections_nonempty is the one floor harness_floors_fire does not name,
      because every fixture here is a real ELF with a section table and
      nothing available can make it fire; it guards against the oracle
      disappearing and is unwatched. Said rather than counted.
      185 -> 203 core checks, 61 -> 67 readelf comparisons, 104 -> 116 host.

- [x] Compare the diagnostics the source contains against the ones a run
      actually prints
      why: `sqlr` read every error-message format string out of its own source
      and found 28 of 68 reached, so forty error paths were compiled,
      reachable and never executed by 11,982 invocations. Nothing here read
      dbginfo's stderr at all: the sweeps discarded it and cmp.py collected
      stdout alone. The refusal half of the invariant was therefore unmeasured
      in a program whose whole input is untrusted.
      done: 24 of 44. Every stderr line from every invocation, about 3800 of
      them, goes into one log, and the format strings come out of dbginfo.c
      with a parser that concatenates adjacent literals and treats a PRI*
      macro between two of them as part of the conversion. The 20 unreached
      are written down in t/run.sh with a reason each rather than allowed as a
      fraction, so an error path with no input fails the suite: a planted
      die() on an unused e_shentsize value gives "dbginfo.c:656 is never
      executed by this suite and is not in the written-down set", and
      disabling cmp.py's capture gives 22 of 44 naming the two paths that
      stopped being covered.
      Three of the twenty are unreachable at any input rather than untested,
      and one is a usage error nothing in the suite provokes; both are items
      of their own below. Diagnostics from the four host inputs are excluded,
      since coverage that arrives with the machine is the defect one step on,
      which leaves a path reachable only from the wild binary reading as
      unreached. 203 -> 204 core checks.

- [x] Check the usage errors and the exit status 2 the contract promises
      why: both diagnostics on that path came out of the reachability check
      above as never executed, and nothing in the suite had ever read an exit
      status of 2. The contract names three statuses and the suite read two of
      them.
      done: four checks. An unknown option, two FILE arguments and no argument
      at all each have to exit 2 and say which of the three it was; --help has
      to exit 0 with the text on stdout and nothing on stderr, which is the
      opposite claim and the one a pipeline depends on. There is no outside
      authority for our own option spelling, so these go against the contract
      rather than against readelf, and the README says so.
      Watched red: the three `return 2` statements changed to `return 1` and
      the help text sent to stderr fail all four, "usage: --nope exited 1" and
      "usage: --help exited 0 with 481 bytes on stderr". 26 of 44 diagnostics
      reached. 204 -> 208 core checks.

- [x] Delete the three diagnostics that no input can reach
      why: the reachability check puts "never executed by this suite" and
      "cannot be executed at all" in the same column, and three of its
      eighteen were the second. sqlr deleted two guards of exactly this shape,
      with the argument and the measurement both recorded.
      done: dump_cu had a third arm printing "DWARF version not supported" for
      a version below 2, under a check that already refuses anything outside 2
      to 5; it was left behind when the exhaustive sweep's version check went
      in, which is the same fix-did-not-travel shape in reverse. The two
      "made no progress" guards on the .debug_info and .debug_line unit loops
      were the others: each unit's length field is read before anything else
      and the cursor lands past it on success, so both loops advance by at
      least four bytes by construction.
      Argued, then measured, since an argument of that shape has been wrong
      here before: with all three bodies replaced by abort() the suite ran
      green, so none of the roughly 3800 invocations reaches any of them.
      Comments naming the invariant stand where the two guards were. 41
      diagnostics now, 26 reached, no change to the 208 checks.

- [x] Hand-build the malformed ELF headers no input in the suite had
      why: eight of the unreached diagnostics were header refusals, and the
      reason is structural rather than an oversight. The corruption sweeps
      mutate the .debug_* sections only and the truncation sweep cuts the file
      off at the end, so e_ident, e_shoff, e_shentsize and a section's own
      sh_size and sh_flags were correct in all ~3800 mutants. The one program
      whose whole input is untrusted had never been given a bad ELF header.
      done: eight copies of tiny with a few bytes patched, built in the
      harness: a 32-bit and a big-endian e_ident, a file that stops inside the
      64-byte header, e_shoff zeroed, e_shentsize 32, extended numbering with
      the table 8 bytes from the end, and .debug_info with SHF_COMPRESSED set
      and with sh_size twice the length of the file. Two claims each: we
      answer for that field and not for another, and readelf reads no
      compilation unit out of the same file, with a ninth check that the
      unpatched fixture does give readelf one. "readelf objects" is not the
      uniform test: for e_shoff zeroed it exits 0 and reports no sections
      silently.
      Watched red: deleting the EI_DATA check leaves a big-endian file parsing
      as little-endian and exiting 0; dropping the flag that marks a section
      as extending past the end of the file loses the warning.
      It also found two diagnostics the reachability check could not tell
      apart. "truncated section header %" and "truncated section header 0"
      are one sentence with a value substituted, so the first was reported
      reached by a fixture that cannot reach it. The per-header one is worded
      with its conversion in the middle now and the matcher requires the whole
      line: a format ending in a conversion is a prefix pattern.
      34 of 41 diagnostics reached. 208 -> 217 core checks.

- [x] Reach the reserved unit lengths, which no sweep can produce
      why: 0xfffffff0 to 0xfffffffe are reserved as a unit length and the
      sweeps cannot write one. They set three bytes to 0xff at a time, which
      gives either 0xffffffff, the value that means 64-bit DWARF, or a length
      with a zero byte in it, so both reserved-length refusals were unreached.
      done: two more patched copies of tiny, 0xfffffff0 over the first four
      bytes of .debug_info in one and of .debug_line in the other. The oracle
      is a different readelf dump per file and not the "no compilation unit"
      test the eight header fixtures share, since a reserved length in
      .debug_line leaves the info dump reading its CU without complaint.
      Watched red by moving the boundary one value: with >= changed to >, both
      files refuse with "length runs past end of" instead, the same exit
      status for the wrong reason, which is exactly what nothing could see
      before. 36 of 41 diagnostics reached. 217 -> 219 core checks.

- [x] Reach the truncated-DIE path, which the sweeps mask rather than miss
      why: the written-down reason for it being unreached was a guess, "the
      abbrev lookup objects first". The real reason turned out to be the
      sweep's mutation window.
      done: one byte, 0xff as the last byte of .debug_info, so the last DIE's
      abbreviation code is a LEB128 continuation byte running off the end of
      the section. We say "truncated DIE at 0x53", readelf says "end of data
      encountered whilst reading LEB".
      The exhaustive sweep covers that byte and still cannot reach it: it
      writes 0xff over three bytes at a time and the other two spill into the
      section the linker put next, .debug_abbrev, whose dump then objects
      first. A sweep whose window is wider than one byte cannot reach the last
      byte of a section cleanly, which applies to the other two sweeps too.
      Watched red by breaking out of the DIE loop in silence instead: exit 0
      on a file readelf refuses, which is what the hard invariant forbids.
      37 of 41 diagnostics reached. 219 -> 220 core checks.

- [x] Delete the two refusals that trying to reach them proved unreachable
      why: both were written down as masked by an earlier check, which is a
      guess about reachability. Building an input for each is what settles it,
      and for these two the attempt ended in an argument that they cannot
      fire.
      done: the per-section-header truncation refusal cannot run, because the
      bound above it requires shnum * shentsize to fit between e_shoff and the
      end of the file while e_shentsize is at least 64 and a header read takes
      0x30 bytes. And dump_line_prog checked the same quantity twice fifty
      lines apart: an extended opcode's length is already required to fit the
      unit, so testing its end against the unit afterwards compares that sum
      with itself.
      Measured before deleting, as with the first three: abort() in place of
      each body left the whole suite green. 39 diagnostics, 37 reached, and
      the two that are not need a file above 2 GiB or a failed malloc. No
      change to the 220 checks.

- [x] Check the remaining made-up ceilings, starting with the LEB128 one
      why: the shnum bound found last session was a count against an absolute
      offset, and that was one of three. The shape has hidden a real defect in
      five of the nine repositories it has been looked for in, so the rest of
      the constants here are worth the same treatment.
      done: rd_uleb and rd_sleb refused any LEB128 longer than about nineteen
      bytes, "shift > 128", which the comment beside it called absurd rather
      than malformed. readelf reads a padded ULEB128 at 15, 25, 200 and 2000
      bytes, printing the tag and ignoring the bits above 64 as we do; we
      printed "bad abbrev table at 0x0" and exited 1 on the 25-byte one. A
      table readelf reads and we refuse is the wrong side of the invariant.
      Both ceilings deleted rather than raised, since the loop needs no
      constant: each pass consumes a byte and the cursor stops at the end of
      the section. abbrevsyn's second declaration now carries a code padded to
      25 bytes, and restoring the ceiling fails abbrevsyn abbrev_exit and
      abbrevsyn abbrev. No new checks, 220.

- [x] Replace read_file's 2 GiB ceiling with the bound the arithmetic needs
      why: the second made-up constant of the same shape, and the one with the
      most slack under it. readelf has no such limit, so a file between 2 GiB
      and whatever this machine can allocate is one we refuse and the oracle
      reads.
      done: measured first, by moving it. At 256 KiB all 220 core checks still
      pass and the only input that notices is the wild binary, which is host
      state, so a clone would not have noticed the constant moving by four
      orders of magnitude. At 64 KiB the overread gate is what goes red, since
      its probe reads dbginfo's own 172 KB binary.
      The bound is cap > SIZE_MAX / 2 now, which is the real one: what must
      not happen is the capacity doubling past the top of size_t. A file above
      2 GiB stays untested, and the README says so rather than implying the
      new bound was exercised. No new checks, 220.

- [x] Look for a fix that did not travel, and give ref_addr a fixture
      why: three instances have been found here already, one of which would
      have come back in new code one loop below the comment explaining why it
      was wrong. The sites worth checking are the ones where the same rule is
      written twice.
      done: four pairs checked, three of them clean. The two LEB128 readers
      both had the length ceiling and both were fixed in the same commit above.
      dump_abbrev's tail handling agrees with readelf, measured by shrinking
      .debug_abbrev by one, two, three and five bytes and running --abbrev
      alone, which is a case the sweeps cannot reach because --all lets the
      info dump object first: readelf says "section not zero terminated" and
      we refuse. print_val names an enumerated value in both arms that can
      carry one.
      The fourth was ref_check being applied to the CU-relative forms and not
      to DW_FORM_ref_addr. Measured instead of assumed: readelf prints a
      ref_addr of 0x7fffffff in a 45-byte .debug_info as <0x7fffffff> and
      exits 0, so checking it would be disagreeing with the oracle. Nothing to
      make travel.
      What was wrong there was the coverage. gcc emits ref_addr only across
      CUs, neither multi-CU fixture here has such a reference, and the wild
      binary's 36262 type references are all ref_addr, so the whole form was
      reached by host state alone. refsyn is a hand-assembled CU with one
      ref_addr that lands on a DIE and one that points past the end of the
      section, both of which both tools must print the same way. Applying
      ref_check to ref_addr, which is the plausible wrong fix, now fails
      refsyn refs in the core rather than only wild type_targets.
      220 -> 222 core checks.

- [x] Gate the UBSan halt flag, and plant the two reads nothing had planted
      why: the over-read gate landed here last session and the question left
      open is the one psh answered elsewhere: a sanitizer finding can be loud
      and still unheard. make test-asan sets halt_on_error=1 and nothing
      checked that it was doing anything.
      done: make ubshalt, run by make test like the other two gates. A read
      one past std_len[256] in the line-program reader must exit exactly 86;
      exitcode=86 is consulted only when UBSan halts, and dbginfo's own
      statuses are 0, 1 and 2 while ASan's report exits 1 here, so 86 can only
      mean a halt. Dropping halt_on_error from that line gives "exited 1, not
      86".
      The same plant settles the buffer question. ASan cannot see it: std_len
      is a local array and the read stays inside the frame's own object, which
      is confine's measured blind case. Every fixed-size array in dbginfo.c is
      a local of that kind and none is a struct member, so there is no
      httpd-shaped buffer here. The one allocation that could have been
      rounded up is the section table, and a planted read at e->sec[e->nsec]
      is heap-buffer-overflow immediately. Both planted rather than argued.
      make test-asan is green at 338 with no runtime-error line in it. No new
      checks in t/run.sh, 222.

- [x] Drop the flag the deleted version branch was the only writer of
      why: deleting that branch left dump_cu with an out-parameter nothing
      assigns, so the build carried a -Wunused-parameter warning and dump_info
      ended in "return !bad" where bad could only be 0. A warning in the build
      is the kind of thing that is read as noise after the second time it
      appears.
      done: the parameter and the local are gone and dump_info returns 1 on
      the path that used to consult it, which is what it already did. No
      behaviour change and no new checks, 222.

- [x] Re-measure the shdrbomb quotation the deletions made stale
      why: the README quoted "refused for another reason ... truncated section
      header 1" as what reverting the section-header fit bound gives, and the
      refusal it names was deleted as unreachable earlier in this session. A
      quoted measurement that no longer reproduces is the shape cmark's README
      had for months.
      done: re-run rather than reworded. Reverting the bound to shnum > 1<<20
      now gives "FAIL shdrbomb refused: exit 0 on a 128-byte file declaring
      1048576 section headers", so the failure mode under a reverted bound is
      an accepted file rather than a refusal for the wrong reason. Written
      down as the worse outcome it is, with the note that the fit bound is now
      the only check standing there. No change to the 225.

- [x] Cut std_len to the width any input can index
      why: vtparse found a guard it could delete without the suite or either
      sanitizer noticing, because the bit it declined to set was 1u << 16 in
      a 16-bit mask. A width and a count both written as constants is the
      shape, and dbginfo had one.
      done: std_len was 256 bytes. opcode_base comes from rd_u8, so it is at
      most 255, and every read is std_len[op] with op < opcode_base, so no
      input can form an index above 254. The 256th entry was a byte no path
      could reach, and a read of such a byte is a read inside a live object
      that no sanitizer can see.
      No new target. The ubshalt plant read sizeof std_len and now reads 255,
      which is one past the end only while the array is 255 long, so the
      existing gate carries the second claim: restoring the 256 gives
      "FAIL [ubshalt] a read one past a fixed array exited 0, not 86".
      Its failure message names both causes now, since one line was
      diagnosing only the first. No behaviour change and no new checks, 240.

- [x] Read the two claims the program makes about itself
      why: zstdf found two refusals whose own comments said they cannot fail,
      with nothing connecting those comments to the coverage question. The
      same question asked of every claim in dbginfo.c found three that were
      simply false.
      done: dbginfo.c opened with "parse ELF64 + DWARF 4/5" and "no libelf,
      no libdwarf, no zlib", and usage() ended with "DWARF 2-5, 64-bit
      little-endian ELF". All three had been false for several commits: the
      program reads ELF32, reads both byte orders and links zlib. Nothing
      read the help text past its exit status and nothing read the dependency
      list at all, which is the shape cmark's README had for months.
      The help text is checked against what the program ACCEPTS, not against
      a literal: each of the four class-and-byte-order fixtures that is
      accepted contributes the tokens for its class and byte order, and every
      one has to appear in --help. Restoring the old line gives "FAIL help
      text: the program accepts input the text does not name: ELF32 ELF64
      big-endian is missing from --help".
      The dependency check reads ldd and forbids libelf, libdwarf, libdw,
      libbfd and libzstd. Widening the pattern to libz as well fires it,
      measured, so it is known not to be a decoration. It skips loudly with
      no ldd.
      The other measurement claims in the file were re-read and all three
      still hold: the two deleted refusals that could not fire and the
      LEB128 bit-width note. 264 -> 266 core checks, no new comparisons.

### Milestone 2 - constructs we currently decline

- [ ] Disassemble DWARF expressions in `DW_AT_location` / `DW_AT_frame_base`
      why: raw bytes are honest but useless, and `DW_OP_addr`/`DW_OP_fbreg`
      cover the overwhelming majority of real operations.
      landed: nothing. measured: the ten fixtures hold 8485 blocks and
      readelf decodes every one of them, so there is no attribute to leave
      out. Not one is a multi-operation expression. The operations are
      DW_OP_call_frame_cfa (3200), DW_OP_addr (581), DW_OP_fbreg (178),
      DW_OP_reg5 and DW_OP_reg17 (8), DW_OP_constu (2), DW_OP_const_type (2),
      plus 4520 zero-length expressions readelf prints as "()".
      remains: two things make the comparison harder than the decoding.
      readelf prints a register's ABI name, "DW_OP_reg5 (rdi)", so a correct
      slice needs the x86-64 DWARF register table keyed on e_machine; 18 of
      its entries were verified here by compiling probes that force values
      into particular registers (0-6, 8-15, 17-19), and 7 and 16 were not.
      And DW_OP_const_type renders as a nested block with readelf's own
      unpadded hex and spacing, "DW_OP_const_type: <0x2a>  8 byte block: 0 0
      0 0 0 0 4 40 ", which is a format string rather than a fact.
      Scoping the comparison by which opcodes we decode would be a required
      list read off the subject, which is the shape to avoid; scoping it by a
      property of the data (one operation, no operand or one scalar) means
      decoding most of the DW_OP table, whose readelf spellings this corpus
      cannot verify. Whichever way, the count of blocks readelf decodes and
      we do not has to be gated against a literal rather than left as an
      allowance.
- [x] Render enumerated attribute values (`DW_AT_language`, `DW_AT_encoding`,
      `DW_AT_inline`, `DW_AT_virtuality`)
      why: cheap name tables, and it makes the dump readable without the spec
      open beside it.
      done: and the number was not compared either, so the whole of
      DW_AT_encoding was a value nothing looked at. dbginfo prints the spec's
      identifier, DW_LANG_C11, because that is what it prints for every other
      code; readelf prints prose. enum_values compares the pair (number,
      identifier), and the fold from readelf's prose to the identifier is
      keyed on the PROSE: dbginfo's table is never consulted on that side, so
      a wrong entry in it fails rather than agreeing with itself. 0x1d
      changed from C11 to C99 fails g5, g5opt, tiny and d64; removing the
      encoding table fails eleven checks. Prose with no fold entry comes out
      as UNFOLDED and says so instead of matching.
      17 values are reached by this corpus and they are the only ones
      verified; the rest of both tables are off the DWARF 5 lists, which the
      README says.
      The first run found the rendering in one branch and not the other. g++
      writes DW_AT_inline as DW_FORM_implicit_const, which decodes to a
      signed value and takes a different arm of print_val from gcc's
      DW_FORM_data1, so the name appeared for gcc at -O2 and never for g++:
      FAIL cpp5 enum_values, eight values where readelf had a name and we had
      "-". A fix that did not travel as far as the next case label.
      The required-construct list gains DW_AT_language, DW_AT_encoding and
      DW_AT_inline, since an attribute name is collected now as well as a tag
      and a form. 171 -> 183 core checks, 55 -> 61 readelf comparisons, 96 ->
      104 from the host.
- [x] Expand `.debug_rnglists` / `.debug_ranges` for `DW_AT_ranges`
      why: optimised and inlined code has discontiguous address ranges, so
      `--O2` output today hides where a function actually lives.
      landed: both sections, compared against readelf --debug-dump=Ranges,
      which resolves every entry to an absolute address. The comparison is
      the multiset of (begin, end) pairs and it is exact rather than a
      subset: g5opt and g4opt hold six each and one list per DW_AT_ranges
      attribute in both.
      No per-fixture floor. Four of the six core fixtures are at -O0 and hold
      no ranges at all, so a floor keyed on a fixture's own contents would be
      a required list read off the subject. The floor is global, 12 over the
      fixtures built here, and breaking the oracle-side regex gives "FAIL
      ranges floor: readelf found 0 ... expected 12" while every per-fixture
      comparison still agrees about nothing.
      Two self-check findings worth more than the feature. The first version
      set both sides aside when dbginfo had failed to run, so the comparison
      "would not count": that makes them equal and a crashed tool reads as
      agreement, which harness_exit_checks_fire reported. And the self-check
      victim was g5, at -O0, where ranges cannot be made to fail, so a named
      assertion could not be shown to fire; it is g5opt now.
      Four of the eight DW_RLE kinds are reached and verified: end_of_list,
      offset_pair, base_address, start_length. The three indexed kinds go
      through .debug_addr, which split DWARF produces, and start_end is in
      neither gcc's nor clang's output here. Those four are decoded off the
      DWARF 5 list and are not verified, which the README says.
      250 -> 257 core checks, 75 -> 81 comparisons, 116 -> 120 host checks.
      then: the base address, in a second commit. It comes from the root
      DIE's DW_AT_low_pc and no fixture gcc builds here has one, because at
      -O2 gcc puts DW_AT_ranges on the CU and emits DW_RLE_base_address
      rather than leaning on the unit's address. Forcing that base to 0 left
      all six core fixtures green and failed the Go binary alone, so the rule
      was covered by host state.
      rngsyn holds it now, written rather than compiled since nothing on hand
      emits the shape: the root carries DW_AT_low_pc 0x1122334455667788 and a
      DW_AT_ranges pointing at one DW_RLE_offset_pair of 0x10 and 0x20, so
      the two addresses readelf prints exist only if the base came from the
      unit. The same plant now gives "FAIL rngsyn base: we expanded the
      offset pair to [0x10-0x20]" in the core, on any machine.
      Three checks, since readelf resolving the pair as expected is a
      separate claim from the two tools agreeing: the oracle check names the
      two addresses it requires, so a fixture that stopped reaching the rule
      fails there rather than letting the comparison agree about an
      unresolved offset. The fact count moved from a literal in the
      comparator to an argument, because this variant carries one attribute
      more and a shared literal would have had to be a floor.
      257 -> 260 core checks, 81 -> 83 comparisons.
- [ ] Follow `DW_AT_dwo_name` into `.dwo` files for split DWARF
      why: `-gsplit-dwarf` currently yields a skeleton unit and nothing else,
      which is the one case where readelf prints facts we cannot.

### Milestone 3 - inputs we reject

- [x] 32-bit and big-endian ELF
      why: the only blockers are the hardcoded `Elf64_Shdr` offsets and the
      little-endian `rd_fixed`; both are parameterisable in an afternoon.
      landed: big-endian. One flag set off EI_DATA before the first
      multi-byte read governs rd_fixed, so the ELF header and the DWARF
      sections are swapped together or not at all. A file-scope global rather
      than a field on Rd: one file is read per invocation and rd_at has
      thirty-odd call sites.
      The item read as blocked on a cross toolchain and was not.
      clang --target=s390x-linux-gnu -c compiles a big-endian object here with
      nothing downloaded, and apt-get download binutils-s390x-linux-gnu plus
      libbinutils, unpacked with dpkg-deb -x, gives a working cross ld for
      1.8 MB and no root. Both were measured and neither is used: readelf
      applies relocations when dumping a relocatable object's debug sections
      and we do not, so an unlinked .o disagrees on DW_AT_str_offsets_base
      (ours 0, readelf's 0x8) whatever its byte order. The suite writes the
      fixture instead, one DWARF 5 unit described once and emitted in both
      byte orders, 17 facts compared against readelf on each plus the pair
      compared against each other. Watched red by making rd_fixed ignore the
      order and by making the generator write one byte order twice.
      A refusal removed rather than added: readelf reads EI_DATA=3 as
      little-endian, silently, exiting 0, so anything but ELFDATA2MSB is read
      that way here and endian64bad is the input that holds the plausible
      refusal out. 40 -> 39 diagnostics, 225 -> 232 core checks, 67 -> 70
      readelf comparisons.
      then: 32-bit, in a second commit, because the ELF32 field offsets and
      widths are a different set from the byte order. EI_CLASS picks the two
      header offsets and one width; nothing after that depends on the class,
      since a unit's address size comes from its own header and always did.
      The generator grew a class argument and the loop runs six files.
      Watched red twice: forcing is32 to 0 fails all three 32-bit files and
      elfhdr class32 with them, and leaving the section-header field width at
      8 fails the three 32-bit files alone, which is the narrower mistake and
      the one a 64-bit-only suite cannot see.
      EI_CLASS=3 goes the other way from EI_DATA=3. readelf exits 0, says
      nothing, and reads no compilation unit from such a file, so refusing it
      agrees with the oracle: the header layout of an undefined class is not
      a thing to guess at. 232 -> 240 core checks, 70 -> 73 comparisons.
      A real 32-bit input is still absent and for the relocation reason, not
      a toolchain one: gcc -m32 -g -c works here and dbginfo reads the result,
      but a .o is where readelf resolves DW_AT_low_pc against .text and we
      print the 0 the file holds.
- [x] `SHF_COMPRESSED` sections via zlib
      why: Go and Rust binaries ship compressed debug info by default, so the
      most interesting real-world input is the one we currently refuse.
      done: zlib, not a bundled inflate. METHOD allows it as the one C
      dependency and 20 lines against several hundred is not a close call.
      Elf32_Chdr and Elf64_Chdr differ by a reserved word and by field width,
      so there is a fixture of each class: one layout used for both takes
      ch_size out of the wrong place, which fails zlib64le and leaves
      zlib32be green, measured.
      ch_size is attacker-controlled and decides an allocation, which is the
      shdrbomb shape again. The bound is not a ceiling: the stream must
      inflate to exactly ch_size. zlib says Z_OK to an oversized destination
      and reports the shorter length, so without that demand the section
      would be parsed with its tail never written, a buffer larger than its
      data with the size taken from the input. zbad zbig is that fixture and
      with the demand dropped it refuses for another reason, "CU @0x32:
      version 0 not supported", having read the uninitialised bytes.
      Four broken compressed fixtures, no sweep here produces one: sh_size of
      3, ch_size of 0, a byte flipped in the deflate stream past the zlib
      framing, and ch_size 64 bytes too large.
      decl_size keeps the COMPRESSED length, because that is what readelf -S
      prints and what --sections is compared against. Overwriting it made
      every compressed section disagree with the oracle about its own size
      while the DWARF inside it agreed.
      The wild binary is read directly now, no objcopy in front of it: a Go
      binary whose .debug_info is 507 KB compressed and 1.47 MB inflated, 80
      CUs and 41409 named DIEs, all 116 host checks still passing. The
      comment that said we refuse to link zlib was in t/run.sh and is gone.
      ELFCOMPRESS_ZSTD is still refused and says so. .zdebug_* is still not
      recognised, because sections are found by name and that name is wrong.
      240 -> 250 core checks, 73 -> 75 comparisons, 39 -> 42 diagnostics with
      40 reached.
- [x] A structure-aware fuzzer over `.debug_info` and `.debug_line`
      why: truncation and strided corruption are blunt; a fuzzer that mutates
      length fields and abbrev codes specifically would find the loop or
      over-read the sweeps have not.
      landed: the unit headers, enumerated rather than seeded. One mutant per
      (unit, field, value) over the unit length, version, unit_type,
      address_size, abbrev offset and root abbrev code in .debug_info, and the
      length, version, address_size, header_length, minimum_instruction_length,
      line_range and opcode_base in .debug_line: 59 mutants over tiny, 118
      runs, accepts classified through the same classify_accept as the other
      three sweeps. No seed, because a seeded sample has to prove the seed is
      not ignored, which is the derx check that passed while --seed was
      unwired; an enumeration has nothing to ignore. The mutants are checked
      instead: all 59 differ from the victim and no two are equal, watched red
      by making the generator write the victim unchanged, which gives "59
      mutants, only 1 distinct" and "the sweep is vacuous" while the accept
      classification happily reports 118 accepts and no objection.
      then: the DIE stream, in a second commit. Its offsets come from readelf,
      never from us: dbginfo prints every DIE offset too, and a sweep whose
      targets are read off the subject tests the places the subject already
      agrees about. readelf names every DIE as "<depth><offset>: Abbrev
      Number: N" and every attribute as "<offset>   DW_AT_x", both
      section-relative, which is the whole layout the sweep needs.
      Five values over each DIE's abbreviation code and 0xff over the first
      byte of each attribute value: 31 mutants over tiny, 62 runs, classified
      through the same classify_accept as the other four sweeps.
      Three findings and all three from the sweep's own guards.
      DW_FORM_flag_present occupies no bytes, so readelf prints one offset for
      the flag and for whatever follows it: "<2f> DW_AT_external" and
      "<2f> DW_AT_name" are two attributes at one offset, and
      "<4c> DW_AT_call_all_calls" shares its offset with the DIE at 0x4c. The
      first run wrote the same mutant three times and the distinctness check
      said so, 34 mutants and 31 distinct. Both lists are sets now, with the
      DIE offsets removed from the attribute offsets.
      A total is not a gate. Deleting the abbrev-code half took the sweep from
      31 mutants and 28 rejections to 18 and 2 and left the suite at 263
      passed, 0 failed, which is vtparse's 15 absent assertions making a count
      fall by 14. The halves are counted separately now, floors of 10 each
      with the measured value printed beside them; the floors are low because
      the exact counts follow gcc's layout of tiny.c.
      And a failed generator read as a sweep of nothing: with its DIE regex
      broken it printed no count, the mutant-count check compared 0 against an
      empty string and said ok, and the glob iterated once over a filename
      that does not exist. The status is read and the glob is guarded.
      260 -> 264 core checks. No new readelf comparisons: a sweep asks whether
      a mutant is refused or classified, not whether a fact agrees.
      It found a defect on the first run. DW_UT unit types 0, 16 and 255 were
      accepted in silence where readelf warns "CU at offset 0 contains corrupt
      or unsupported unit type: 16" and carries on dumping the unit; we warn
      and carry on too now, rather than refusing a unit the oracle reads.
      Reverting gives "6 of the 50 accepted mutants dropped something readelf
      objects to". The same mutants found the one code in the program named
      without its value: ut_name returned a bare DW_UT_unknown where lookup
      writes DW_FORM_unknown_0x2e. 222 -> 225 core checks, 40 diagnostics with
      38 reached.
      remains: the DIE stream rather than the headers. An abbrev code inside
      the tree, a form's own length, and the LEB128 operands of the line
      program are all still reached only by byte corruption, and mutating them
      needs the generator to parse the abbrev tables rather than read a fixed
      header layout.
