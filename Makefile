SPINEL_DIR ?= $(HOME)/src/spinel
SPINEL     ?= $(SPINEL_DIR)/bin/spinel
PRISM_INC  ?= $(SPINEL_DIR)/vendor/prism/include
PRISM_LIB  ?= $(SPINEL_DIR)/build/libprism.a
CC         ?= cc

SRCS = munagi.rb $(wildcard lib/munagi/*.rb)
OBJS = build/schemafile.o build/db.o

.PHONY: all clean test test-oss coverage demo

all: munagi

build/schemafile.o: ext/schemafile.c
	@mkdir -p build
	$(CC) -O2 -I$(PRISM_INC) -c $< -o $@

build/db.o: ext/db.c
	@mkdir -p build
	$(CC) -O2 -c $< -o $@

munagi: $(SRCS) $(OBJS)
	$(SPINEL) munagi.rb -o $@ $(foreach o,$(OBJS),--link $(o)) --link $(PRISM_LIB) --link -ldl

test: munagi
	./test/run.rb

# Downloads the db/schema.rb of the applications in test/oss.
test-oss: munagi
	./test/oss.rb

clean:
	rm -rf build munagi munagi-cov

# Records demo.gif and demo.mp4 for the README with vhs. See demo.tape.
demo: munagi
	vhs demo.tape

# Coverage build: compile the C that Spinel generates with --coverage. The
# #line directives that -g adds map the counts back to the Ruby sources.
COV_DIR  = build/cov
COV_OBJS = $(COV_DIR)/munagi.o $(COV_DIR)/schemafile.o $(COV_DIR)/db.o

$(COV_DIR)/schemafile.o: ext/schemafile.c
	@mkdir -p $(COV_DIR)
	$(CC) -O0 --coverage -I$(PRISM_INC) -c $< -o $@

$(COV_DIR)/db.o: ext/db.c
	@mkdir -p $(COV_DIR)
	$(CC) -O0 --coverage -c $< -o $@

$(COV_DIR)/munagi.o: $(SRCS)
	@mkdir -p $(COV_DIR)
	$(SPINEL) munagi.rb -c -g --force -o $(COV_DIR)/munagi.c
	$(CC) -O0 -w --coverage $$($(SPINEL) munagi.rb --print-build | \
	  awk '$$1 == "cflag" || $$1 == "define" { print $$2 } $$1 == "include" { print "-I" $$2 }') \
	  -c $(COV_DIR)/munagi.c -o $@

munagi-cov: $(COV_OBJS)
	$(CC) --coverage -o $@ $(COV_OBJS) $(PRISM_LIB) \
	  $$($(SPINEL) munagi.rb --print-build | awk '$$1 == "runtime" || $$1 == "link" || $$1 == "lib" { print $$2 }') -ldl

coverage: munagi-cov
	rm -f $(COV_DIR)/*.gcda
	MUNAGI=./munagi-cov ./test/run.rb
	./test/gcov.sh $(COV_DIR)
