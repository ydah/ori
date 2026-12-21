/* Standalone parser driver for testing and fuzzing without Ruby. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "ast.h"
#include "parser.h"

static void line_col(const char *src, int off, int *line, int *col) {
  *line = 1; *col = 1;
  for (int i = 0; i < off; i++) {
    if (src[i] == '\n') { (*line)++; *col = 1; } else (*col)++;
  }
}

int main(int argc, char **argv) {
  int quiet = 0, tokens = 0, sentence = 0;
  const char *path = NULL;
  for (int i = 1; i < argc; i++) {
    if (strcmp(argv[i], "-q") == 0) quiet = 1;
    else if (strcmp(argv[i], "--tokens") == 0) tokens = 1;
    else if (strcmp(argv[i], "--sentence") == 0) sentence = 1;
#if ORI_YYDEBUG
    else if (strcmp(argv[i], "--trace") == 0) ori_yydebug = 1;
#endif
    else path = argv[i];
  }
  if (!path) { fprintf(stderr, "usage: ori_parse [-q] [--tokens|--sentence] [--trace] FILE\n"); return 2; }

  FILE *f = fopen(path, "rb");
  if (!f) { perror(path); return 2; }
  fseek(f, 0, SEEK_END);
  long len = ftell(f);
  fseek(f, 0, SEEK_SET);
  char *src = malloc((size_t)len + 1);
  if (fread(src, 1, (size_t)len, f) != (size_t)len) { perror(path); return 2; }
  src[len] = '\0';
  fclose(f);

  ori_parser p;
  ori_parser_init(&p, src, (int)len);
  if (tokens || sentence) {
    ORI_YYSTYPE v;
    ORI_YYLTYPE l;
    int tok, first = 1;
    while ((tok = ori_yylex(&v, &l, &p)) != END_OF_INPUT) {
      if (sentence) {
        printf("%s%s", first ? "" : " ", ori_token_name(tok));
        first = 0;
        continue;
      }
      int line, col;
      line_col(src, l.start, &line, &col);
      printf("%d:%d\t%s\t%.*s\n", line, col, ori_token_name(tok), l.end - l.start, src + l.start);
    }
    if (sentence) puts(first ? "%empty" : "");
    int status = sentence && p.ndiags ? 1 : 0;
    ori_parser_free(&p);
    free(src);
    return status;
  }
  int rc = ori_parse_source(&p);
  if (!quiet && p.root) ori_dump(p.root, 0, stdout);
  for (int i = 0; i < p.ndiags; i++) {
    int line, col;
    line_col(src, p.diags[i].loc.start, &line, &col);
    fprintf(stderr, "%s:%d:%d: %s: %s\n", path, line, col, p.diags[i].code, p.diags[i].msg);
  }
  int status = (rc != 0 || p.ndiags > 0) ? 1 : 0;
  ori_parser_free(&p);
  free(src);
  return status;
}
