CC      ?= gcc
CFLAGS  ?= -std=c11 -O2 -g -Wall -Wextra -Wshadow -Wpedantic -ffile-prefix-map=$(CURDIR)=.
# Input is untrusted binary data, so the sanitiser build is a first-class
# target, not an afterthought: ASan catches the out-of-bounds read a missing
# length check would otherwise hide, UBSan catches the shift/overflow paths in
# LEB128 and the line-program arithmetic.
ASAN    = -fsanitize=address,undefined -fno-omit-frame-pointer -O1 -g

all: dbginfo

dbginfo: dbginfo.c
	$(CC) $(CFLAGS) -o $@ $<

# The sanitiser build carries -DDBGINFO_SECTION_COPY, so the whole suite runs
# once with every .debug_* section in its own exactly sized allocation. The
# release build keeps the sections as pointers into the file, which is what
# makes the flag worth having: speed in one build, section boundaries the
# sanitizer can see in the other, instead of trading one for the other
# quietly. Output is byte-identical both ways.
dbginfo-asan: dbginfo.c
	$(CC) -std=c11 -Wall -Wextra $(ASAN) -DDBGINFO_SECTION_COPY -o $@ $<

# The gate runs BEFORE the suite, so that make stops on it rather than running
# 118 checks whose sanitizer coverage is in doubt, and so that the suite's own
# total is still the last line of the output: commitq reports the last line.
test: dbginfo
	@$(MAKE) --no-print-directory overread
	@$(MAKE) --no-print-directory secread
	./t/run.sh

# A buffer larger than its data turns the sanitizer off. read_file trims the
# whole-file buffer down to the exact length for exactly that reason, and this
# target asserts the consequence instead of trusting it: the same source with a
# deliberate read one byte past the end of the file must be REPORTED. Untrimmed
# the buffer doubles, so that read lands tens of kilobytes inside a live
# allocation, ASan is silent, and a clean test-asan run would say nothing about
# any of the lengths this program takes out of the DWARF sections themselves.
overread: dbginfo.c dbginfo
	@$(CC) -std=c11 -Wall -Wextra $(ASAN) -DDBGINFO_PLANT_OVERREAD \
	  -o dbginfo-probe dbginfo.c
	@if ASAN_OPTIONS=detect_leaks=0 ./dbginfo-probe --sections ./dbginfo 2>&1 \
	    | grep -q 'runtime error\|Sanitizer'; then \
	  echo '[overread] the sanitizer sees the end of the file buffer'; \
	else \
	  echo 'FAIL [overread] a read one byte past the end of the file is'; \
	  echo '      invisible: read_file returned a buffer larger than the'; \
	  echo '      file, so the sanitizer is switched off over every length'; \
	  echo '      this program reads out of the DWARF sections'; \
	  rm -f dbginfo-probe; exit 1; \
	fi
	@rm -f dbginfo-probe

# The end of a SECTION is a different claim from the end of the file, and the
# trim above says nothing about it: every section is a pointer into the one
# allocation holding the file, so a read walking off .debug_info into
# .debug_abbrev stays inside a live object. -DDBGINFO_SECTION_COPY gives each
# .debug_* section its own exactly sized allocation and this gate asserts the
# consequence: a deliberate read one byte past the end of .debug_info must be
# REPORTED. The same plant without the flag is silent, measured, which is the
# whole reason the flag exists.
secread: dbginfo.c dbginfo
	@$(CC) -std=c11 -Wall -Wextra $(ASAN) -DDBGINFO_SECTION_COPY \
	  -DDBGINFO_PLANT_SECTION_OVERREAD -o dbginfo-secprobe dbginfo.c
	@if ASAN_OPTIONS=detect_leaks=0 ./dbginfo-secprobe --info ./dbginfo 2>&1 \
	    | grep -q 'runtime error\|Sanitizer'; then \
	  echo '[secread] the sanitizer sees the end of .debug_info'; \
	else \
	  echo 'FAIL [secread] a read one byte past the end of .debug_info is'; \
	  echo '      invisible: the section is a pointer into the file buffer,'; \
	  echo '      so the read lands in the next section and inside the same'; \
	  echo '      live allocation, and no length taken out of the DWARF data'; \
	  echo '      is policed by anything but our own cursor'; \
	  rm -f dbginfo-secprobe; exit 1; \
	fi
	@rm -f dbginfo-secprobe

# exitcode=42 is load-bearing: ASan's default exit status on a report is 1,
# which is also our own "malformed input" status, so without it the harness
# would wave a real memory error through as a clean diagnostic.
test-asan: dbginfo-asan
	ASAN_OPTIONS=detect_leaks=1:exitcode=42 \
	UBSAN_OPTIONS=print_stacktrace=1:halt_on_error=1 \
	DD=$(CURDIR)/dbginfo-asan ./t/run.sh

clean:
	rm -f dbginfo dbginfo-asan dbginfo-probe dbginfo-secprobe

.PHONY: all test test-asan overread secread clean
