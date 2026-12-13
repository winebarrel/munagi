SPINEL_DIR ?= $(HOME)/src/spinel
SPINEL     ?= $(SPINEL_DIR)/bin/spinel
PRISM_INC  ?= $(SPINEL_DIR)/vendor/prism/include
PRISM_LIB  ?= $(SPINEL_DIR)/build/libprism.a
PG_LIBDIR  ?= $(shell pg_config --libdir)
CC         ?= cc

SRCS = munagi.rb $(wildcard lib/munagi/*.rb)

.PHONY: all clean test

all: munagi

build/schemafile.o: ext/schemafile.c
	@mkdir -p build
	$(CC) -O2 -I$(PRISM_INC) -c $< -o $@

munagi: $(SRCS) build/schemafile.o
	LIBRARY_PATH=$(PG_LIBDIR) $(SPINEL) munagi.rb -o $@ --link build/schemafile.o --link $(PRISM_LIB) --link -lpq

test: munagi
	./test/run.sh

clean:
	rm -rf build munagi
