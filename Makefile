# Build and test the standalone C parser. Use rake compile for the Ruby extension.
LRAMA   ?= bundle exec lrama
CC      ?= cc
CFLAGS  ?= -std=c11 -Wall -Wextra -Wno-unused-parameter -g -O1
SRC_DIR := ext/ori
BUILD   := build

export LANG := C.UTF-8

.PHONY: check all parser grammar diagram clean asan

all: $(BUILD)/ori_parse

# Run in ext/ori so the generated parser includes "parser.h" by its relative path.
$(SRC_DIR)/parser.c $(SRC_DIR)/parser.h: $(SRC_DIR)/parser.y
	cd $(SRC_DIR) && $(LRAMA) -W -e --header=parser.h -o parser.c \
	  --report=states,lookaheads,solved,cex --report-file=../../$(BUILD)/parser.output parser.y

parser: $(SRC_DIR)/parser.c

check: $(BUILD)/ori_parse grammar
	cp test/fixtures/sentences.txt $(BUILD)/sentences.txt
	set -e; for file in test/fixtures/ok/*.ori test/fixtures/ok/*/*.ori test/fixtures/v1/*.ori test/fixtures/newlines.ori; do \
	  printf '+ '; $(BUILD)/ori_parse --sentence "$$file"; \
	done >> $(BUILD)/sentences.txt
	$(LRAMA) interpret --assert --no-eof --show-cst --format=json $(SRC_DIR)/parser.y \
	  $(BUILD)/sentences.txt > $(BUILD)/sentences.jsonl
	$(BUILD)/ori_parse --tokens test/fixtures/newlines.ori > $(BUILD)/newlines.tsv
	cut -f1,2 $(BUILD)/newlines.tsv | diff -u test/snapshots/newlines.tokens -
	$(BUILD)/ori_parse -q --trace test/fixtures/newlines.ori 2> $(BUILD)/parser.trace
	grep -Fq 'binary +' $(BUILD)/parser.trace

grammar: | $(BUILD)
	$(LRAMA) -W --report=all --report-file=$(BUILD)/grammar.output \
	  --graph-snapshot=$(BUILD)/parser.json -o /dev/null $(SRC_DIR)/parser.y
	$(LRAMA) --only-preprocess $(SRC_DIR)/parser.y > $(BUILD)/expanded.y
	$(LRAMA) diff --lookaheads --exit-code $(BUILD)/parser.json $(BUILD)/expanded.y
	$(LRAMA) diff --new-lr-type=ielr --exit-code $(BUILD)/parser.json $(SRC_DIR)/parser.y

$(BUILD):
	mkdir -p $(BUILD)

$(SRC_DIR)/parser.c: | $(BUILD)

$(BUILD)/ori_parse: $(SRC_DIR)/parser.c $(SRC_DIR)/lexer.c $(SRC_DIR)/ast.c $(SRC_DIR)/ast.h $(SRC_DIR)/node_kinds.def tools/ori_parse.c | $(BUILD)
	$(CC) $(CFLAGS) -DORI_YYDEBUG=1 -I$(SRC_DIR) -o $@ $(SRC_DIR)/parser.c $(SRC_DIR)/lexer.c $(SRC_DIR)/ast.c tools/ori_parse.c

# Check the parser with AddressSanitizer and UndefinedBehaviorSanitizer.
asan: $(SRC_DIR)/parser.c | $(BUILD)
	$(CC) $(CFLAGS) -fsanitize=address,undefined -fno-omit-frame-pointer -I$(SRC_DIR) \
	  -o $(BUILD)/ori_parse_asan $(SRC_DIR)/parser.c $(SRC_DIR)/lexer.c $(SRC_DIR)/ast.c tools/ori_parse.c

diagram: | $(BUILD)
	$(LRAMA) --diagram=$(BUILD)/grammar.html -o /dev/null $(SRC_DIR)/parser.y
	test -s $(BUILD)/grammar.html

clean:
	rm -rf $(BUILD) $(SRC_DIR)/parser.c $(SRC_DIR)/parser.h
