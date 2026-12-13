SPINEL_DIR ?= $(HOME)/src/spinel
SPINEL     ?= $(SPINEL_DIR)/bin/spinel
PRISM_INC  ?= $(SPINEL_DIR)/vendor/prism/include
PRISM_LIB  ?= $(SPINEL_DIR)/build/libprism.a
CC         ?= cc

SRCS = munagi.rb $(wildcard lib/munagi/*.rb)
OBJS = build/schemafile.o build/db.o

.PHONY: all clean test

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
	./test/run.sh

clean:
	rm -rf build munagi
