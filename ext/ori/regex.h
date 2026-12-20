#ifndef ORI_REGEX_H
#define ORI_REGEX_H

#include <stddef.h>

/* A regular expression engine that runs in time linear in the input (Pike's VM over a Thompson
   NFA, with the leftmost-first priorities of a backtracking engine). It has no backreferences,
   lookaround, atomic groups or possessive quantifiers. It depends only on the C library so that
   the C runtime can use it outside Ruby. */
typedef struct ori_regex ori_regex;

/* Returns NULL and writes a message to err when the pattern cannot be compiled. */
ori_regex *ori_regex_compile(const char *src, size_t len, char *err, size_t errlen);
void ori_regex_free(ori_regex *re);

/* Matches at exactly pos. Returns the end of the match, or -1. *lo and *hi bound the bytes the
   match read; *hi is len + 1 when the end of the text decided the result. */
long ori_regex_match(const ori_regex *re, const char *text, size_t len, size_t pos, size_t *lo, size_t *hi);

#endif
