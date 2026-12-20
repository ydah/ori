/*
 * lexer.c -- Handwritten lexer for Ori
 *
 * The parser does not pass its state back to the lexer.
 * The lexer uses only previously returned tokens and the delimiter stack for context.
 */
#include <ctype.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include "ast.h"
#include "parser.h"

_Static_assert(sizeof(ORI_YYSTYPE) == sizeof(((ori_lexer *)0)->pend_val), "pend_val must match ORI_YYSTYPE");

#define CUR(lx)     ((lx)->pos < (lx)->len ? (unsigned char)(lx)->src[(lx)->pos] : 0)
#define PEEK(lx, k) ((lx)->pos + (k) < (lx)->len ? (unsigned char)(lx)->src[(lx)->pos + (k)] : 0)

static int is_ident_start(int c) { return isalpha(c) || c == '_' || c >= 0x80; }
static int is_ident_char(int c)  { return isalnum(c) || c == '_' || c >= 0x80; }

/* Tokens that can end a statement at a newline, inspired by Go's semicolon insertion rules. */
static int can_end_stmt(int tok) {
  switch (tok) {
  case LIDENT: case UIDENT: case AT_IDENT: case INT: case FLOAT: case STRING:
  case CHAR: case REGEX: case STR_TAIL: case UNDERSCORE:
  case QUOTE: case QUOTE_TAIL: case HASH_LABEL:
  case KW_TRUE: case KW_FALSE: case KW_RETURN: case KW_BREAK: case KW_CONTINUE:
  case RPAREN: case RBRACKET: case RBRACE: case QUESTION:
    return 1;
  default:
    return 0;
  }
}

/* A line starting with one of these tokens continues the previous line. */
static int is_continuation(int tok) {
  switch (tok) {
  case DOT: case BAR: case PIPEGT: case ANDAND: case OROR: case KW_ELSE:
    return 1;
  default:
    return 0;
  }
}

/* Newlines separate statements only at the top level and inside ordinary braces. */
static int newline_significant(ori_lexer *lx) {
  return lx->depth == 0 || lx->stack[lx->depth - 1] == B_BRACE;
}

static void push(ori_parser *p, int kind, ori_loc loc) {
  ori_lexer *lx = &p->lex;
  if (lx->depth >= (int)(sizeof lx->stack / sizeof lx->stack[0])) {
    ori_diag_add(p, loc, "E0007", "delimiters nested too deeply");
    return;
  }
  lx->stack[lx->depth++] = kind;
}

static int top(ori_lexer *lx) { return lx->depth ? lx->stack[lx->depth - 1] : 0; }
static void pop(ori_lexer *lx) { if (lx->depth) lx->depth--; }

/* Called when the parser inserts a closing delimiter during error recovery. */
void ori_lexer_close_bracket(ori_parser *p) { pop(&p->lex); }

static const struct { const char *word; int tok; } keywords[] = {
  {"as", KW_AS}, {"break", KW_BREAK}, {"continue", KW_CONTINUE}, {"else", KW_ELSE},
  {"enum", KW_ENUM}, {"false", KW_FALSE}, {"fn", KW_FN}, {"for", KW_FOR}, {"if", KW_IF},
  {"import", KW_IMPORT}, {"in", KW_IN}, {"let", KW_LET}, {"match", KW_MATCH},
  {"pub", KW_PUB}, {"return", KW_RETURN}, {"struct", KW_STRUCT}, {"true", KW_TRUE},
  {"var", KW_VAR}, {"while", KW_WHILE},
};

/* Look past spaces and tabs to the next character. */
static int peek_nonblank(ori_lexer *lx, int from) {
  int i = from;
  while (i < lx->len && (lx->src[i] == ' ' || lx->src[i] == '\t')) i++;
  return i < lx->len ? (unsigned char)lx->src[i] : 0;
}

static int keyword_or_ident(ori_parser *p, int start, int end) {
  ori_lexer *lx = &p->lex;
  const char *s = lx->src + start;
  int n = end - start;
  for (size_t i = 0; i < sizeof keywords / sizeof keywords[0]; i++)
    if ((int)strlen(keywords[i].word) == n && memcmp(s, keywords[i].word, (size_t)n) == 0)
      return keywords[i].tok;
  /* Contextual keywords */
  int next = peek_nonblank(lx, end);
  if (n == 7 && memcmp(s, "grammar", 7) == 0 && isupper(next)) return KW_GRAMMAR;
  if (n == 4 && memcmp(s, "type", 4) == 0 && isupper(next)) return KW_TYPE;
  if (n == 4 && memcmp(s, "test", 4) == 0 && next == '"') return KW_TEST;
  if (n == 4 && memcmp(s, "prop", 4) == 0 && next == '"') return KW_PROP;
  if (n == 5 && memcmp(s, "trait", 5) == 0 && isupper(next)) return KW_TRAIT;
  if (n == 4 && memcmp(s, "impl", 4) == 0 && isupper(next)) return KW_IMPL;
  if (n == 4 && memcmp(s, "attr", 4) == 0 && isupper(next)) return KW_ATTR;
  if (n == 7 && memcmp(s, "rewrite", 7) == 0 && isupper(next)) return KW_REWRITE;
  if (n == 7 && memcmp(s, "extends", 7) == 0 && lx->last == UIDENT && lx->last2 == KW_GRAMMAR) return KW_EXTENDS;
  if (top(lx) == B_GRAMMAR) {
    if (n == 4 && memcmp(s, "rule", 4) == 0) return KW_RULE;
    if (n == 5 && memcmp(s, "token", 5) == 0) return KW_TOKEN;
    if (n == 4 && memcmp(s, "skip", 4) == 0) return KW_SKIP;
    if (n == 10 && memcmp(s, "precedence", 10) == 0) return KW_PRECEDENCE;
    if (n == 8 && memcmp(s, "override", 8) == 0) return KW_OVERRIDE;
  }
  if (n == 1 && s[0] == '_') return UNDERSCORE;
  return isupper((unsigned char)s[0]) ? UIDENT : LIDENT;
}

/* Encode one code point as UTF-8. */
static int put_utf8(char *out, unsigned long cp) {
  if (cp < 0x80) { out[0] = (char)cp; return 1; }
  if (cp < 0x800) { out[0] = (char)(0xC0 | (cp >> 6)); out[1] = (char)(0x80 | (cp & 0x3F)); return 2; }
  if (cp < 0x10000) {
    out[0] = (char)(0xE0 | (cp >> 12)); out[1] = (char)(0x80 | ((cp >> 6) & 0x3F));
    out[2] = (char)(0x80 | (cp & 0x3F)); return 3;
  }
  out[0] = (char)(0xF0 | (cp >> 18)); out[1] = (char)(0x80 | ((cp >> 12) & 0x3F));
  out[2] = (char)(0x80 | ((cp >> 6) & 0x3F)); out[3] = (char)(0x80 | (cp & 0x3F)); return 4;
}

/* Decode one escape into buf and return the number of bytes written. */
static int read_escape(ori_parser *p, char *buf) {
  ori_lexer *lx = &p->lex;
  int at = lx->pos;
  lx->pos++; /* '\\' */
  int c = CUR(lx);
  if (lx->pos < lx->len && c != '\n') lx->pos++;
  switch (c) {
  case 'n': buf[0] = '\n'; return 1;
  case 't': buf[0] = '\t'; return 1;
  case 'r': buf[0] = '\r'; return 1;
  case '0': buf[0] = '\0'; return 1;
  case '\\': case '"': case '\'': case '$': buf[0] = (char)c; return 1;
  case 'u':
    if (CUR(lx) == '{') {
      lx->pos++;
      unsigned long cp = 0;
      int start = lx->pos;
      while (isxdigit(CUR(lx))) {
        int d = CUR(lx);
        if (cp <= 0x10ffff) cp = cp * 16 + (isdigit(d) ? d - '0' : tolower(d) - 'a' + 10);
        lx->pos++;
      }
      if (lx->pos > start && CUR(lx) == '}') {
        lx->pos++;
        if (cp <= 0x10ffff && !(cp >= 0xd800 && cp <= 0xdfff)) return put_utf8(buf, cp);
      }
    }
    /* fallthrough */
  default:
    ori_diag_add(p, (ori_loc){at, lx->pos}, "E0003", "unknown escape sequence");
    buf[0] = (char)c;
    return 1;
  }
}

/*
 * Read a string segment. Return STRING or STR_TAIL at a closing quote, STR_HEAD or STR_MID at "${".
 * Set first to 1 when reading just after the opening quote.
 */
/* Reuse a buffer outside the arena for string contents. */
static char *scratch(ori_lexer *lx, int need) {
  if (need > lx->scratch_cap) {
    int cap = lx->scratch_cap ? lx->scratch_cap : 256;
    while (cap < need) cap *= 2;
    lx->scratch = realloc(lx->scratch, (size_t)cap);
    lx->scratch_cap = cap;
  }
  return lx->scratch;
}

static int scan_string_body(ori_parser *p, ORI_YYSTYPE *lval, int start, int first) {
  ori_lexer *lx = &p->lex;
  char *buf = scratch(lx, 64);
  int n = 0;
  for (;;) {
    buf = scratch(lx, n + 8);  /* One escape can produce up to four bytes. */
    int c = CUR(lx);
    if (c == 0 && lx->pos >= lx->len) {
      ori_diag_add(p, (ori_loc){start, lx->pos}, "E0002", "unterminated string literal");
      break;
    }
    if (c == '"') { lx->pos++; break; }
    if (c == '\n') {
      /* Strings cannot span lines. Stop here and resume lexing on the next line. */
      ori_diag_add(p, (ori_loc){start, lx->pos}, "E0002", "unterminated string literal");
      break;
    }
    if (c == '\\') { n += read_escape(p, buf + n); continue; }
    if (c == '$' && PEEK(lx, 1) == '{') {
      lx->pos += 2;
      push(p, B_INTERP, (ori_loc){lx->pos - 2, lx->pos});
      lval->node = ori_leaf_str(p, ORI_STRING, (ori_loc){start, lx->pos}, buf, n);
      return first ? STR_HEAD : STR_MID;
    }
    buf[n++] = (char)c;
    lx->pos++;
  }
  lval->node = ori_leaf_str(p, ORI_STRING, (ori_loc){start, lx->pos}, buf, n);
  return first ? STRING : STR_TAIL;
}

/*
 * Read a quasi-quote body. Unlike strings, quotes may span lines and only \` \$ \\ are escapes.
 * At "${", push B_QINTERP so the matching "}" resumes the quote.
 */
static int scan_quote_body(ori_parser *p, ORI_YYSTYPE *lval, int start, int first) {
  ori_lexer *lx = &p->lex;
  int n = 0;
  char *buf = scratch(lx, 64);
  for (;;) {
    buf = scratch(lx, n + 8);
    int c = CUR(lx);
    if (lx->pos >= lx->len) {
      ori_diag_add(p, (ori_loc){start, lx->pos}, "E0008", "unterminated quasi-quote");
      break;
    }
    if (c == '`') { lx->pos++; break; }
    if (c == '\\' && (PEEK(lx, 1) == '`' || PEEK(lx, 1) == '$' || PEEK(lx, 1) == '\\')) {
      buf[n++] = (char)PEEK(lx, 1);
      lx->pos += 2;
      continue;
    }
    if (c == '$' && PEEK(lx, 1) == '{') {
      lx->pos += 2;
      push(p, B_QINTERP, (ori_loc){lx->pos - 2, lx->pos});
      lval->node = ori_leaf_str(p, ORI_STRING, (ori_loc){start, lx->pos}, buf, n);
      return first ? QUOTE_HEAD : QUOTE_MID;
    }
    buf[n++] = (char)c;
    lx->pos++;
  }
  lval->node = ori_leaf_str(p, ORI_STRING, (ori_loc){start, lx->pos}, buf, n);
  return first ? QUOTE : QUOTE_TAIL;
}

static int scan_number(ori_parser *p, ORI_YYSTYPE *lval, int start) {
  ori_lexer *lx = &p->lex;
  int base = 10, is_float = 0, exponent = 0;
  if (CUR(lx) == '0' && (PEEK(lx, 1) == 'x' || PEEK(lx, 1) == 'b')) {
    base = PEEK(lx, 1) == 'x' ? 16 : 2;
    lx->pos += 2;
  }
  int begin = lx->pos;
  for (;;) {
    int c = CUR(lx);
    if (c == '_' || (base == 16 ? isxdigit(c) : isdigit(c))) { lx->pos++; continue; }
    if (base != 10) break;
    if (c == '.' && !is_float && isdigit(PEEK(lx, 1))) {
      is_float = 1;
      lx->pos++;
      continue;
    }
    if (!exponent && (c == 'e' || c == 'E')) {
      is_float = exponent = 1;
      lx->pos++;
      if (CUR(lx) == '-' || CUR(lx) == '+') lx->pos++;
      continue;
    }
    break;
  }
  char *digits = scratch(lx, lx->pos - begin + 1);
  int n = 0;
  for (int i = begin; i < lx->pos; i++)
    if (lx->src[i] != '_') digits[n++] = lx->src[i];
  digits[n] = '\0';
  ori_loc loc = {start, lx->pos};
  char *end;
  ori_node *node = ori_node_new(p, is_float ? ORI_FLOAT : ORI_INT, loc, 0);
  if (is_float) {
    node->fval = strtod(digits, &end);
  } else {
    /* Allow 2^63 here because the parser handles the minus sign in the minimum Int. */
    errno = 0;
    node->ival = strtoull(digits, &end, base);
    if (errno == ERANGE || node->ival > (UINT64_C(1) << 63))
      ori_diag_add(p, loc, "E0006", "integer literal out of range for Int");
  }
  if (!n || *end) ori_diag_add(p, loc, "E0006", "invalid numeric literal");
  lval->node = node;
  return is_float ? FLOAT : INT;
}

/* Skip whitespace and comments. Return 1 if we crossed a newline. */
static int skip_trivia(ori_parser *p) {
  ori_lexer *lx = &p->lex;
  int crossed = 0;
  for (;;) {
    int c = CUR(lx);
    if (c == ' ' || c == '\t' || c == '\r') { lx->pos++; continue; }
    if (c == '\n') { crossed = 1; lx->pos++; continue; }
    if (c == '/' && PEEK(lx, 1) == '/') {
      while (lx->pos < lx->len && CUR(lx) != '\n') lx->pos++;
      continue;
    }
    if (c == '/' && PEEK(lx, 1) == '*') {
      int start = lx->pos, nest = 0;
      while (lx->pos < lx->len) {
        if (CUR(lx) == '/' && PEEK(lx, 1) == '*') { nest++; lx->pos += 2; continue; }
        if (CUR(lx) == '*' && PEEK(lx, 1) == '/') { lx->pos += 2; if (--nest == 0) break; continue; }
        if (CUR(lx) == '\n') crossed = 1;
        lx->pos++;
      }
      if (nest > 0) ori_diag_add(p, (ori_loc){start, lx->pos}, "E0004", "unterminated comment");
      continue;
    }
    return crossed;
  }
}

static int scan(ori_parser *p, ORI_YYSTYPE *lval, ORI_YYLTYPE *lloc) {
  ori_lexer *lx = &p->lex;
  int start = lx->pos;
  int c = CUR(lx);
  lloc->start = start;

#define RET(tok, adv) do { lx->pos += (adv); lloc->end = lx->pos; lval->op = (tok); return (tok); } while (0)

  if (lx->pos >= lx->len) { lloc->end = start; return END_OF_INPUT; }

  if (isdigit(c)) { int t = scan_number(p, lval, start); lloc->end = lx->pos; return t; }

  /* Pass the contents of a re"..." regex literal through unchanged. */
  if (c == 'r' && PEEK(lx, 1) == 'e' && PEEK(lx, 2) == '"') {
    lx->pos += 3;
    int body = lx->pos;
    while (lx->pos < lx->len && CUR(lx) != '"') { if (CUR(lx) == '\\' && lx->pos + 1 < lx->len) lx->pos++; lx->pos++; }
    int body_end = lx->pos < lx->len ? lx->pos : lx->len;
    if (lx->pos < lx->len) lx->pos++;
    else ori_diag_add(p, (ori_loc){start, lx->pos}, "E0002", "unterminated regular expression literal");
    lval->node = ori_leaf_str(p, ORI_REGEX, (ori_loc){start, lx->pos}, lx->src + body, body_end - body);
    lloc->end = lx->pos;
    return REGEX;
  }

  if (is_ident_start(c)) {
    while (is_ident_char(CUR(lx))) lx->pos++;
    int tok = keyword_or_ident(p, start, lx->pos);
    lloc->end = lx->pos;
    if (tok == LIDENT || tok == UIDENT)
      lval->node = ori_leaf_str(p, ORI_IDENT, *lloc, lx->src + start, lx->pos - start);
    if (tok == UIDENT) lval->node->kind = ORI_CONST;
    return tok;
  }

  if (c == '@' && is_ident_start(PEEK(lx, 1))) {
    lx->pos++;
    while (is_ident_char(CUR(lx))) lx->pos++;
    lloc->end = lx->pos;
    lval->node = ori_leaf_str(p, ORI_MAGIC, *lloc, lx->src + start + 1, lx->pos - start - 1);
    return AT_IDENT;
  }

  if (c == '"') {
    lx->pos++;
    int t = scan_string_body(p, lval, start, 1);
    lloc->end = lx->pos;
    return t;
  }

  if (c == '`') {
    lx->pos++;
    int t = scan_quote_body(p, lval, start, 1);
    lloc->end = lx->pos;
    return t;
  }

  /* Alternative labels such as #Add */
  if (c == '#' && isupper(PEEK(lx, 1))) {
    lx->pos++;
    while (is_ident_char(CUR(lx))) lx->pos++;
    lloc->end = lx->pos;
    lval->node = ori_leaf_str(p, ORI_CONST, *lloc, lx->src + start + 1, lx->pos - start - 1);
    return HASH_LABEL;
  }

  if (c == '\'') {
    lx->pos++;
    char buf[8];
    int n;
    if (CUR(lx) == '\'' || CUR(lx) == '\n' || lx->pos == lx->len) {
      n = 0;
      ori_diag_add(p, (ori_loc){start, lx->pos}, "E0005", "a character literal must contain exactly one character");
    } else if (CUR(lx) == '\\') n = read_escape(p, buf);
    else {
      /* One UTF-8 character */
      int len = 1, b = CUR(lx);
      if (b >= 0xF0) len = 4; else if (b >= 0xE0) len = 3; else if (b >= 0xC0) len = 2;
      for (n = 0; n < len && lx->pos < lx->len; n++) buf[n] = lx->src[lx->pos++];
    }
    if (CUR(lx) == '\'') lx->pos++;
    else ori_diag_add(p, (ori_loc){start, lx->pos}, "E0005", "unterminated character literal");
    lloc->end = lx->pos;
    lval->node = ori_leaf_str(p, ORI_CHAR, *lloc, buf, n);
    return CHAR;
  }

  switch (c) {
  case '(': push(p, B_PAREN, (ori_loc){start, start + 1});   RET(LPAREN, 1);
  case '[': push(p, B_BRACKET, (ori_loc){start, start + 1}); RET(LBRACKET, 1);
  case '{': {
    int kind = (lx->last == UIDENT && (lx->last2 == KW_GRAMMAR || lx->last2 == KW_EXTENDS)) ? B_GRAMMAR : B_BRACE;
    push(p, kind, (ori_loc){start, start + 1});
    RET(LBRACE, 1);
  }
  case ')': pop(lx); RET(RPAREN, 1);
  case ']': pop(lx); RET(RBRACKET, 1);
  case '}':
    if (top(lx) == B_QINTERP) {
      /* Resume reading the quasi-quote after "${...}". */
      pop(lx);
      lx->pos++;
      int t = scan_quote_body(p, lval, start, 0);
      lloc->end = lx->pos;
      return t;
    }
    if (top(lx) == B_INTERP) {
      /* Resume reading the string after "${...}". */
      pop(lx);
      lx->pos++;
      int t = scan_string_body(p, lval, start, 0);
      lloc->end = lx->pos;
      return t;
    }
    pop(lx);
    RET(RBRACE, 1);
  case '=':
    if (PEEK(lx, 1) == '=') RET(EQ, 2);
    if (PEEK(lx, 1) == '>') RET(FAT_ARROW, 2);
    RET(ASSIGN, 1);
  case '!': if (PEEK(lx, 1) == '=') RET(NE, 2); RET(BANG, 1);
  case '<': if (PEEK(lx, 1) == '=') RET(LE, 2); RET(LT, 1);
  case '>': if (PEEK(lx, 1) == '=') RET(GE, 2); RET(GT, 1);
  case '&': if (PEEK(lx, 1) == '&') RET(ANDAND, 2); RET(AMP, 1);
  case '|':
    if (PEEK(lx, 1) == '|') RET(OROR, 2);
    if (PEEK(lx, 1) == '>') RET(PIPEGT, 2);
    RET(BAR, 1);
  case '-':
    if (PEEK(lx, 1) == '>') RET(ARROW, 2);
    if (PEEK(lx, 1) == '=') RET(MINUSEQ, 2);
    RET(MINUS, 1);
  case '+': if (PEEK(lx, 1) == '=') RET(PLUSEQ, 2); RET(PLUS, 1);
  case '.':
    if (PEEK(lx, 1) == '.' && PEEK(lx, 2) == '=') RET(DOTDOTEQ, 3);
    if (PEEK(lx, 1) == '.') RET(DOTDOT, 2);
    RET(DOT, 1);
  case '*': RET(STAR, 1);
  case '/': RET(SLASH, 1);
  case '%': RET(PERCENT, 1);
  case ':': RET(COLON, 1);
  case ';': RET(SEMI, 1);
  case ',': RET(COMMA, 1);
  case '?': RET(QUESTION, 1);
  case '^': RET(CARET, 1);
  default:
    break;
  }
#undef RET
  ori_diag_add(p, (ori_loc){start, start + 1}, "E0001", "invalid character '%c'", c);
  lx->pos++;
  return -1; /* The caller retries. */
}

int ori_yylex(ORI_YYSTYPE *lval, ORI_YYLTYPE *lloc, ori_parser *p) {
  ori_lexer *lx = &p->lex;
  if (lx->has_pending) {
    lx->has_pending = 0;
    memcpy(lval, &lx->pend_val, sizeof *lval);
    *lloc = lx->pend_loc;
    lx->tok_loc = *lloc;
    lx->last2 = lx->last;
    lx->last = lx->pend_tok;
    return lx->pend_tok;
  }
  int nl_at = lx->pos, crossed = 0;
  for (;;) {
    crossed |= skip_trivia(p);
    /* Decide how to handle the newline using the delimiter stack before reading the next token. */
    int significant = crossed && newline_significant(lx);
    ORI_YYSTYPE v;
    memset(&v, 0, sizeof v);
    ORI_YYLTYPE l;
    int tok = scan(p, &v, &l);
    if (tok < 0) continue;
    if (significant && can_end_stmt(lx->last) && !is_continuation(tok)) {
      lx->has_pending = 1;
      lx->pend_tok = tok;
      lx->pend_loc = l;
      memcpy(&lx->pend_val, &v, sizeof v);
      lloc->start = nl_at;
      lloc->end = nl_at;
      lx->tok_loc = *lloc;
      lx->last2 = lx->last;
      lx->last = NL;
      return NL;
    }
    *lval = v;
    *lloc = l;
    lx->tok_loc = l;
    lx->last2 = lx->last;
    lx->last = tok;
    return tok;
  }
}
