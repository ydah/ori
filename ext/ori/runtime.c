/* The C runtime: a PEG machine over grammars compiled to .orib, which runs the same instructions
   as peg_vm.c without Ruby, and the syntax tree builder of lib/ori/cst.rb. It parses for the tree
   only: actions are not run, and a failed parse is not repaired by automatic recovery. */
#include "ori.h"
#include "regex.h"

#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define FAIL (-1L)
#define ABORT (-2L)

enum { SEC_STRINGS = 1, SEC_PROGRAMS, SEC_CALLS, SEC_RULES, SEC_META, SEC_TOOLS };
enum { CALL_RULE, CALL_PARAM, CALL_ANY, CALL_EOF };
enum { RULE_TOKEN = 1, RULE_MEMO = 2, RULE_RECURSIVE = 4 };
/* Kinds and labels the runtime names itself, in the order lib/ori/peg/orib.rb writes them */
enum { K_WHITESPACE, K_TRIVIA, K_REGEX, K_CHAR, K_SKIPPED, K_ERROR, K_MISSING, K_END, K_ANY, K_COUNT };
enum { EV_OPEN, EV_CLOSE, EV_TOKEN, EV_TRIVIA };

typedef struct { uint8_t op; uint32_t a, b, c; } inst;
typedef struct { inst *code; uint32_t len; } program;
typedef struct { int32_t key; uint32_t program; } call_arg;
typedef struct { uint8_t kind; uint32_t index, argc; call_arg *args; } call;
typedef struct { uint32_t name, program, nparams; uint8_t flags; } rule;

struct ori_grammar {
  char **strings;
  uint32_t *lengths;
  uint32_t nstrings;
  uint32_t *stripped; /* kind with any __suffix of a generated rule removed */
  bool *token_rule;   /* whether a string names a token rule */
  program *programs;
  uint32_t nprograms;
  call *calls;
  uint32_t ncalls;
  rule *rules;
  uint32_t nrules;
  int32_t skip, word;
  uint32_t kinds[K_COUNT];
  ori_regex **regexes; /* compiled on first use, per string */
};

/* ---- loading ---- */

typedef struct { const uint8_t *p, *end; bool bad; } reader;

static uint32_t u32(reader *r) {
  if (r->end - r->p < 4) { r->bad = true; return 0; }
  uint32_t v = r->p[0] | r->p[1] << 8 | r->p[2] << 16 | (uint32_t)r->p[3] << 24;
  r->p += 4;
  return v;
}

static uint8_t u8(reader *r) {
  if (r->p >= r->end) { r->bad = true; return 0; }
  return *r->p++;
}

static void set_error(ori_error *err, int code, const char *message) {
  if (!err) return;
  err->code = code;
  snprintf(err->message, sizeof(err->message), "%s", message);
}

void ori_grammar_free(ori_grammar *g) {
  if (!g) return;
  for (uint32_t i = 0; i < g->nstrings; i++) {
    free(g->strings[i]);
    if (g->regexes) ori_regex_free(g->regexes[i]);
  }
  for (uint32_t i = 0; i < g->nprograms; i++) free(g->programs[i].code);
  for (uint32_t i = 0; i < g->ncalls; i++) free(g->calls[i].args);
  free(g->strings);
  free(g->lengths);
  free(g->stripped);
  free(g->token_rule);
  free(g->regexes);
  free(g->programs);
  free(g->calls);
  free(g->rules);
  free(g);
}

static bool valid(ori_grammar *g) {
  for (uint32_t i = 0; i < g->nprograms; i++) {
    for (uint32_t j = 0; j < g->programs[i].len; j++) {
      inst *in = &g->programs[i].code[j];
      switch (in->op) {
      case '|': if (in->a <= j || in->a > g->programs[i].len) return false; break;
      case 'L': case 'K': case 'R': if (in->a >= g->nstrings || in->b >= g->nstrings) return false; break;
      case 'E': if (in->a >= g->nprograms || in->b >= g->nstrings) return false; break;
      case '&': case '!': if (in->a >= g->nprograms || in->b >= g->nstrings) return false; break;
      case '-': if (in->c >= g->nstrings) return false; break;
      case 'C': if (in->a >= g->ncalls) return false; break;
      case 'W': if (in->a >= g->nprograms || in->c >= g->nstrings) return false; break;
      case '(': case '?': case '*': case '+': case 'H':
        if (in->a >= g->nprograms) return false;
        break;
      case 's': case 'S': case '=': case '^': case 'U': case 'V': case 'A': case 'T': case '.': break;
      default: return false;
      }
    }
    if (g->programs[i].len == 0 || g->programs[i].code[g->programs[i].len - 1].op != '.') return false;
  }
  for (uint32_t i = 0; i < g->ncalls; i++) {
    call *c = &g->calls[i];
    if (c->kind == CALL_RULE && c->index >= g->nrules) return false;
    for (uint32_t j = 0; j < c->argc; j++) if (c->args[j].program >= g->nprograms) return false;
  }
  for (uint32_t i = 0; i < g->nrules; i++)
    if (g->rules[i].name >= g->nstrings || g->rules[i].program >= g->nprograms) return false;
  for (int k = 0; k < K_COUNT; k++) if (g->kinds[k] >= g->nstrings) return false;
  if (g->skip >= (int32_t)g->nprograms || g->word >= (int32_t)g->nstrings) return false;
  return true;
}

ori_grammar *ori_grammar_load(const uint8_t *bytes, size_t len, ori_error *err) {
  set_error(err, 0, "");
  reader r = {bytes, bytes + len, false};
  if (len < 20 || memcmp(bytes, "ORIB", 4) != 0) { set_error(err, 1, "not an .orib file"); return NULL; }
  r.p += 4;
  uint32_t major = u32(&r);
  u32(&r); /* minor */
  if (major != ORI_ABI_MAJOR) { set_error(err, 2, "the .orib file was made for another ABI version"); return NULL; }
  r.p += 8; /* hash of the grammar */
  ori_grammar *g = calloc(1, sizeof(ori_grammar));
  g->skip = g->word = -1;
  uint32_t seen = 0;
  while (r.p < r.end && !r.bad) {
    uint32_t type = u32(&r), size = u32(&r);
    if (r.bad || (size_t)(r.end - r.p) < size) { r.bad = true; break; }
    reader s = {r.p, r.p + size, false};
    uint32_t count;
    r.p += size;
    if (type >= SEC_STRINGS && type <= SEC_META) {
      if (seen & (1u << type)) { r.bad = true; break; }
      seen |= 1u << type;
    }
    switch (type) {
    case SEC_STRINGS:
      count = u32(&s);
      if (count > size) { s.bad = true; break; }
      g->nstrings = count;
      g->strings = calloc(g->nstrings, sizeof(char *));
      g->lengths = calloc(g->nstrings, sizeof(uint32_t));
      for (uint32_t i = 0; i < g->nstrings && !s.bad; i++) {
        uint32_t n = u32(&s);
        if ((size_t)(s.end - s.p) < n) { s.bad = true; break; }
        g->strings[i] = malloc(n + 1);
        memcpy(g->strings[i], s.p, n);
        g->strings[i][n] = '\0';
        g->lengths[i] = n;
        s.p += n;
      }
      break;
    case SEC_PROGRAMS:
      count = u32(&s);
      if (count > size) { s.bad = true; break; }
      g->nprograms = count;
      g->programs = calloc(g->nprograms, sizeof(program));
      for (uint32_t i = 0; i < g->nprograms && !s.bad; i++) {
        uint32_t n = u32(&s);
        if ((size_t)(s.end - s.p) < (size_t)n * 13) { s.bad = true; break; }
        g->programs[i].len = n;
        g->programs[i].code = calloc(n ? n : 1, sizeof(inst));
        for (uint32_t j = 0; j < n; j++) {
          inst *in = &g->programs[i].code[j];
          in->op = u8(&s);
          in->a = u32(&s);
          in->b = u32(&s);
          in->c = u32(&s);
        }
      }
      break;
    case SEC_CALLS:
      count = u32(&s);
      if (count > size) { s.bad = true; break; }
      g->ncalls = count;
      g->calls = calloc(g->ncalls, sizeof(call));
      for (uint32_t i = 0; i < g->ncalls && !s.bad; i++) {
        call *c = &g->calls[i];
        c->kind = u8(&s);
        c->index = u32(&s);
        c->argc = u32(&s);
        if ((size_t)(s.end - s.p) < (size_t)c->argc * 8) { s.bad = true; break; }
        c->args = calloc(c->argc ? c->argc : 1, sizeof(call_arg));
        for (uint32_t j = 0; j < c->argc; j++) {
          c->args[j].key = (int32_t)u32(&s);
          c->args[j].program = u32(&s);
        }
      }
      break;
    case SEC_RULES:
      count = u32(&s);
      if (count > size) { s.bad = true; break; }
      g->nrules = count;
      g->rules = calloc(g->nrules ? g->nrules : 1, sizeof(rule));
      for (uint32_t i = 0; i < g->nrules && !s.bad; i++) {
        g->rules[i].name = u32(&s);
        g->rules[i].program = u32(&s);
        g->rules[i].nparams = u32(&s);
        g->rules[i].flags = u8(&s);
      }
      break;
    case SEC_META:
      if (!(seen & (1u << SEC_STRINGS))) { s.bad = true; break; }
      g->skip = (int32_t)u32(&s);
      g->word = (int32_t)u32(&s);
      for (int k = 0; k < K_COUNT; k++) g->kinds[k] = u32(&s);
      g->stripped = calloc(g->nstrings ? g->nstrings : 1, sizeof(uint32_t));
      for (uint32_t i = 0; i < g->nstrings; i++) {
        g->stripped[i] = u32(&s);
        if (g->stripped[i] >= g->nstrings) s.bad = true;
      }
      break;
    default: break; /* sections a reader does not know are skipped */
    }
    if (s.bad) r.bad = true;
  }
  if (r.bad || !g->stripped || !valid(g)) {
    ori_grammar_free(g);
    set_error(err, 3, "the .orib file is damaged");
    return NULL;
  }
  g->token_rule = calloc(g->nstrings, sizeof(bool));
  for (uint32_t i = 0; i < g->nrules; i++) if (g->rules[i].flags & RULE_TOKEN) g->token_rule[g->rules[i].name] = true;
  g->regexes = calloc(g->nstrings, sizeof(ori_regex *));
  return g;
}

int32_t ori_grammar_rule(const ori_grammar *g, const char *name) {
  for (uint32_t i = 0; i < g->nrules; i++)
    if (strcmp(g->strings[g->rules[i].name], name) == 0) return (int32_t)i;
  return -1;
}

const char *ori_grammar_kind_name(const ori_grammar *g, uint32_t kind) {
  return kind < g->nstrings ? g->strings[kind] : NULL;
}

/* ---- parsing ---- */

typedef struct { uint8_t type; uint32_t kind; size_t width; } event;
typedef struct { char code[6]; size_t pos; char *message; } diagnostic;

/* An argument of a parameterized rule: its program, run where the call was written */
typedef struct argument { uint32_t program; const struct argument *env; uint32_t nenv; } argument;
typedef struct { const argument *args; uint32_t nargs; bool skip, cut; } frame;

typedef struct {
  uint32_t rule;
  size_t pos;
  uint8_t flags;
  bool used;
  long end;
  event *events;
  size_t nevents;
  long farthest; /* the farthest failure inside the rule, replayed with the entry */
  uint32_t *expected;
  size_t nexpected;
} memo_entry;

typedef struct {
  const ori_grammar *g;
  const uint8_t *text;
  size_t len;
  event *events;
  size_t nevents, capevents;
  diagnostic *diags;
  size_t ndiags, capdiags;
  long farthest;
  uint32_t *expected;
  size_t nexpected, capexpected;
  bool probing;
  memo_entry *memo;
  size_t capmemo, nmemo;
  uint64_t steps, max_steps, max_memo;
  uint32_t depth, max_depth;
  uintptr_t stack_base;
  size_t max_stack;
  bool stopped; /* a resource limit stopped the parse */
} run;

static void push_event(run *r, uint8_t type, uint32_t kind, size_t width) {
  if (r->nevents == r->capevents) {
    r->capevents = r->capevents ? r->capevents * 2 : 256;
    r->events = realloc(r->events, sizeof(event) * r->capevents);
  }
  r->events[r->nevents++] = (event){type, kind, width};
}

static void add_diagnostic(run *r, const char *code, size_t pos, const char *message) {
  if (r->ndiags == r->capdiags) {
    r->capdiags = r->capdiags ? r->capdiags * 2 : 4;
    r->diags = realloc(r->diags, sizeof(diagnostic) * r->capdiags);
  }
  diagnostic *d = &r->diags[r->ndiags++];
  snprintf(d->code, sizeof(d->code), "%s", code);
  d->pos = pos;
  size_t n = strlen(message) + 1;
  d->message = memcpy(malloc(n), message, n);
}

static void truncate_diags(run *r, size_t n) {
  while (r->ndiags > n) free(r->diags[--r->ndiags].message);
}

static long limit(run *r, const char *code, const char *message, size_t pos) {
  if (!r->stopped) add_diagnostic(r, code, pos, message);
  r->stopped = true;
  return ABORT;
}

static long expected(run *r, size_t pos, uint32_t label) {
  if ((long)pos > r->farthest) {
    r->farthest = (long)pos;
    r->nexpected = 0;
  }
  if ((long)pos == r->farthest) {
    for (size_t i = 0; i < r->nexpected; i++) if (r->expected[i] == label) return FAIL;
    if (r->nexpected == r->capexpected) {
      r->capexpected = r->capexpected ? r->capexpected * 2 : 8;
      r->expected = realloc(r->expected, sizeof(uint32_t) * r->capexpected);
    }
    r->expected[r->nexpected++] = label;
  }
  return FAIL;
}

static long exec(run *r, uint32_t prog, size_t start, frame *outer);
static long apply(run *r, uint32_t rule_index, int builtin, size_t pos, const argument *args, uint32_t nargs, bool skipping);

static uint32_t decode(const uint8_t *s, size_t len, size_t pos, size_t *width) {
  uint8_t c = s[pos];
  int n = c < 0x80 ? 1 : (c >> 5) == 6 ? 2 : (c >> 4) == 14 ? 3 : (c >> 3) == 30 ? 4 : 0;
  if (n == 0 || pos + n > len) { *width = 1; return c; }
  uint32_t cp = n == 1 ? c : n == 2 ? c & 0x1F : n == 3 ? c & 0x0F : c & 0x07;
  for (int i = 1; i < n; i++) {
    if ((s[pos + i] & 0xC0) != 0x80) { *width = 1; return c; }
    cp = (cp << 6) | (s[pos + i] & 0x3F);
  }
  *width = n;
  return cp;
}

static ori_regex *regex_at(run *r, uint32_t index) {
  ori_grammar *g = (ori_grammar *)r->g;
  if (!g->regexes[index]) {
    char err[128];
    g->regexes[index] = ori_regex_compile(g->strings[index], g->lengths[index], err, sizeof(err));
  }
  return g->regexes[index];
}

/* Runs body with a fresh farthest failure and no events or diagnostics kept. */
static long probe(run *r, uint32_t prog, size_t pos, frame *f) {
  long farthest = r->farthest;
  uint32_t *expected = r->expected;
  size_t nexpected = r->nexpected, capexpected = r->capexpected;
  bool probing = r->probing;
  size_t dmark = r->ndiags, emark = r->nevents;
  r->farthest = -1;
  r->expected = NULL;
  r->nexpected = r->capexpected = 0;
  r->probing = true;
  long match = exec(r, prog, pos, f);
  free(r->expected);
  r->farthest = farthest;
  r->expected = expected;
  r->nexpected = nexpected;
  r->capexpected = capexpected;
  r->probing = probing;
  if (r->stopped) return ABORT;
  truncate_diags(r, dmark);
  r->nevents = emark;
  return match == ABORT ? FAIL : match;
}

static bool is_space(uint8_t c) { return c == ' ' || (c >= '\t' && c <= '\r'); }

static size_t skip_trivia(run *r, size_t pos) {
  const ori_grammar *g = r->g;
  if (g->skip < 0) return pos;
  frame f = {NULL, 0, false, false};
  /* The skip program's tokens become trivia; their events are collected inside a probe. */
  size_t nstart = r->nevents;
  long farthest = r->farthest;
  uint32_t *expected = r->expected;
  size_t nexpected = r->nexpected, capexpected = r->capexpected;
  bool probing = r->probing;
  r->farthest = -1;
  r->expected = NULL;
  r->nexpected = r->capexpected = 0;
  r->probing = true;
  event *pieces = NULL;
  size_t npieces = 0;
  for (;;) {
    size_t mark = r->nevents;
    long match = exec(r, (uint32_t)g->skip, pos, &f);
    if (match < 0 || (size_t)match <= pos) break;
    for (size_t i = mark; i < r->nevents; i++) {
      if (r->events[i].type != EV_TOKEN) continue;
      pieces = realloc(pieces, sizeof(event) * (npieces + 1));
      pieces[npieces++] = r->events[i];
    }
    pos = (size_t)match;
  }
  free(r->expected);
  r->farthest = farthest;
  r->expected = expected;
  r->nexpected = nexpected;
  r->capexpected = capexpected;
  r->probing = probing;
  r->nevents = nstart;
  size_t at = pos;
  for (size_t i = 0; i < npieces; i++) at -= pieces[i].width;
  for (size_t i = 0; i < npieces; i++) {
    uint32_t kind = pieces[i].kind;
    if (!g->token_rule[kind]) {
      bool space = true;
      for (size_t j = 0; j < pieces[i].width; j++) space = space && is_space(r->text[at + j]);
      kind = g->kinds[space ? K_WHITESPACE : K_TRIVIA];
    }
    push_event(r, EV_TRIVIA, kind, pieces[i].width);
    at += pieces[i].width;
  }
  free(pieces);
  return pos;
}

static memo_entry *memo_slot(run *r, uint32_t rule_index, size_t pos, uint8_t flags) {
  if (r->nmemo * 2 >= r->capmemo) {
    size_t cap = r->capmemo ? r->capmemo * 2 : 1024;
    memo_entry *table = calloc(cap, sizeof(memo_entry));
    for (size_t i = 0; i < r->capmemo; i++) {
      if (!r->memo[i].used) continue;
      size_t h = (r->memo[i].rule * 31 + r->memo[i].pos * 2654435761u + r->memo[i].flags) & (cap - 1);
      while (table[h].used) h = (h + 1) & (cap - 1);
      table[h] = r->memo[i];
    }
    free(r->memo);
    r->memo = table;
    r->capmemo = cap;
  }
  size_t h = (rule_index * 31 + pos * 2654435761u + flags) & (r->capmemo - 1);
  while (r->memo[h].used && !(r->memo[h].rule == rule_index && r->memo[h].pos == pos && r->memo[h].flags == flags))
    h = (h + 1) & (r->capmemo - 1);
  return &r->memo[h];
}

static void memo_store(run *r, memo_entry *e, long end, size_t from) {
  free(e->events);
  e->end = end;
  e->nevents = r->nevents - from;
  e->events = e->nevents ? malloc(sizeof(event) * e->nevents) : NULL;
  if (e->nevents) memcpy(e->events, r->events + from, sizeof(event) * e->nevents);
}

/* A recursive call at the same position sees the longest successful prefix so far. */
static long memoized(run *r, uint32_t ri, size_t pos, frame *f) {
  const rule *ru = &r->g->rules[ri];
  uint8_t flags = (f->skip ? 1 : 0) | (r->probing ? 2 : 0);
  memo_entry *e = memo_slot(r, ri, pos, flags);
  if (e->used) {
    for (size_t i = 0; i < e->nevents; i++) push_event(r, e->events[i].type, e->events[i].kind, e->events[i].width);
    for (size_t i = 0; i < e->nexpected; i++) expected(r, (size_t)e->farthest, e->expected[i]);
    return e->end;
  }
  e->used = true;
  e->rule = ri;
  e->pos = pos;
  e->flags = flags;
  e->end = FAIL;
  if (++r->nmemo > r->max_memo) return limit(r, "E0902", "the parse stored too many memo entries", pos);
  long outer_farthest = r->farthest;
  uint32_t *outer_expected = r->expected;
  size_t outer_n = r->nexpected, outer_cap = r->capexpected;
  r->farthest = -1;
  r->expected = NULL;
  r->nexpected = r->capexpected = 0;
  long seed = FAIL;
  for (;;) {
    size_t emark = r->nevents;
    long candidate = exec(r, ru->program, pos, f);
    if (candidate == ABORT) { seed = ABORT; break; }
    if (candidate < 0 || (seed >= 0 && candidate <= seed)) { r->nevents = emark; break; }
    seed = candidate;
    e = memo_slot(r, ri, pos, flags);
    memo_store(r, e, seed, emark);
    r->nevents = emark;
    if (!(ru->flags & RULE_RECURSIVE)) break;
  }
  e = memo_slot(r, ri, pos, flags);
  if (seed >= 0)
    for (size_t i = 0; i < e->nevents; i++) push_event(r, e->events[i].type, e->events[i].kind, e->events[i].width);
  else if (seed == FAIL)
    memo_store(r, e, FAIL, r->nevents);
  free(e->expected);
  e->farthest = r->farthest;
  e->expected = r->expected;
  e->nexpected = r->nexpected;
  long inner_farthest = r->farthest;
  r->farthest = outer_farthest;
  r->expected = outer_expected;
  r->nexpected = outer_n;
  r->capexpected = outer_cap;
  for (size_t i = 0; i < e->nexpected; i++) expected(r, (size_t)inner_farthest, e->expected[i]);
  return seed;
}

static long apply(run *r, uint32_t ri, int builtin, size_t pos, const argument *args, uint32_t nargs, bool skipping) {
  char here;
  uintptr_t at = (uintptr_t)&here;
  size_t used = at < r->stack_base ? r->stack_base - at : at - r->stack_base;
  if (r->depth + 1 > r->max_depth || used > r->max_stack)
    return limit(r, "E0903", "the parse nested too deeply", pos);
  r->depth++;
  long match;
  if (builtin == CALL_ANY) {
    if (pos < r->len) {
      size_t width;
      decode(r->text, r->len, pos, &width);
      push_event(r, EV_TOKEN, r->g->kinds[K_CHAR], width);
      match = (long)(pos + width);
    } else {
      match = expected(r, pos, r->g->kinds[K_ANY]);
    }
  } else if (builtin == CALL_EOF) {
    match = pos == r->len ? (long)pos : expected(r, pos, r->g->kinds[K_END]);
  } else {
    const rule *ru = &r->g->rules[ri];
    frame f = {args, nargs, skipping && !(ru->flags & RULE_TOKEN), false};
    size_t start = r->nevents;
    if (!(ru->flags & RULE_TOKEN)) push_event(r, EV_OPEN, ru->name, 0);
    match = (ru->flags & RULE_MEMO) && nargs == 0 ? memoized(r, ri, pos, &f) : exec(r, ru->program, pos, &f);
    if (match == FAIL) {
      r->nevents = start;
    } else if (match == ABORT) {
      /* An aborted parse keeps the events it recorded, as the Ruby session does. */
    } else if (ru->flags & RULE_TOKEN) {
      r->nevents = start;
      push_event(r, EV_TOKEN, ru->name, (size_t)match - pos);
    } else {
      push_event(r, EV_CLOSE, 0, 0);
    }
  }
  r->depth--;
  return match;
}

static long reference(run *r, const call *c, size_t pos, frame *f) {
  if (c->kind == CALL_PARAM) {
    if (c->index >= f->nargs) return FAIL;
    const argument *a = &f->args[c->index];
    frame inner = {a->env, a->nenv, f->skip, false};
    return exec(r, a->program, pos, &inner);
  }
  argument stack_args[8];
  argument *args = c->argc <= 8 ? stack_args : malloc(sizeof(argument) * c->argc);
  for (uint32_t i = 0; i < c->argc; i++) {
    const call_arg *ca = &c->args[i];
    if (ca->key >= 0 && (uint32_t)ca->key < f->nargs) args[i] = f->args[ca->key];
    else if (ca->key >= -1) args[i] = (argument){ca->program, NULL, 0};
    else args[i] = (argument){ca->program, f->args, f->nargs};
  }
  long match = apply(r, c->index, c->kind == CALL_RULE ? -1 : c->kind, pos, args, c->argc, f->skip);
  if (args != stack_args) free(args);
  return match;
}

static long exec(run *r, uint32_t prog, size_t start, frame *outer) {
  const ori_grammar *g = r->g;
  const program *p = &g->programs[prog];
  size_t entry = r->nevents, emark = entry, dmark = r->ndiags;
  frame f = *outer;
  size_t pos = start;
  long next = -1;
  for (uint32_t pc = 0; pc < p->len; pc++) {
    const inst *in = &p->code[pc];
    if (++r->steps > r->max_steps) return limit(r, "E0901", "the parse took too many steps", pos);
    long match = FAIL;
    switch (in->op) {
    case '|':
      next = in->a;
      f = *outer;
      f.cut = false;
      dmark = r->ndiags;
      emark = r->nevents;
      pos = start;
      continue;
    case 's': continue;
    case 'S':
      if (f.skip) pos = skip_trivia(r, pos);
      continue;
    case 'L': {
      uint32_t n = g->lengths[in->a];
      if (pos + n <= r->len && memcmp(r->text + pos, g->strings[in->a], n) == 0) {
        push_event(r, EV_TOKEN, in->a, n);
        pos += n;
        continue;
      }
      expected(r, pos, in->b);
      break;
    }
    case 'K': {
      uint32_t n = g->lengths[in->a];
      if (pos + n <= r->len && memcmp(r->text + pos, g->strings[in->a], n) == 0) {
        size_t lo, hi;
        ori_regex *word = g->word >= 0 ? regex_at(r, (uint32_t)g->word) : NULL;
        long stop = word ? ori_regex_match(word, (const char *)r->text, r->len, pos, &lo, &hi) : -1;
        if (!(stop >= 0 && (size_t)stop - pos > n)) {
          push_event(r, EV_TOKEN, in->a, n);
          pos += n;
          continue;
        }
      }
      expected(r, pos, in->b);
      break;
    }
    case 'R': {
      size_t lo, hi;
      ori_regex *re = regex_at(r, in->a);
      long stop = re ? ori_regex_match(re, (const char *)r->text, r->len, pos, &lo, &hi) : -1;
      if (stop >= 0) {
        push_event(r, EV_TOKEN, g->kinds[K_REGEX], (size_t)stop - pos);
        pos = (size_t)stop;
        continue;
      }
      expected(r, pos, in->b);
      break;
    }
    case '-': {
      if (pos < r->len) {
        size_t width;
        uint32_t cp = decode(r->text, r->len, pos, &width);
        if (in->a == UINT32_MAX || (cp >= in->a && cp <= in->b)) {
          push_event(r, EV_TOKEN, g->kinds[K_CHAR], width);
          pos += width;
          continue;
        }
      }
      expected(r, pos, in->c);
      break;
    }
    case 'C': match = reference(r, &g->calls[in->a], pos, &f); break;
    case '(': case 'H': match = exec(r, in->a, pos, &f); break;
    case 'E':
      /* ponytail: a labeled failure aborts the parse; recovery at its sync point runs only in Ruby */
      match = exec(r, in->a, pos, &f);
      if (match == FAIL) {
        add_diagnostic(r, "E0910", pos, g->strings[in->b]);
        return ABORT;
      }
      break;
    case '?':
      match = exec(r, in->a, pos, &f);
      if (match == FAIL) match = (long)pos;
      break;
    case '&': case '!': {
      long found = probe(r, in->a, pos, &f);
      if (found == ABORT) return ABORT;
      if ((found >= 0) == (in->op == '&')) { match = (long)pos; break; }
      expected(r, pos, in->b);
      break;
    }
    case '*': case '+': case 'W': {
      bool plus = in->op == '+' || (in->op == 'W' && in->b);
      size_t count = 0;
      for (;;) {
        size_t before = r->nevents;
        size_t at = f.skip ? skip_trivia(r, pos) : pos;
        long m = exec(r, in->a, at, &f);
        if (m == ABORT) return ABORT;
        if (m < 0) { r->nevents = before; break; }
        if ((size_t)m <= at) {
          add_diagnostic(r, "E0910", at, "repetition consumed no input");
          return ABORT;
        }
        pos = (size_t)m;
        count++;
      }
      if (plus && count == 0) {
        if (in->op == 'W') expected(r, pos, in->c);
        break;
      }
      continue;
    }
    case '^': f.cut = true; continue;
    case '=': case 'U': case 'V': case 'A': case 'T': continue;
    case '.': return (long)pos;
    default: return ABORT;
    }
    if (match == ABORT) return ABORT;
    if (match >= 0) { pos = (size_t)match; continue; }
    if (next < 0) { r->nevents = entry; return FAIL; }
    if (f.cut) return ABORT;
    truncate_diags(r, dmark);
    r->nevents = emark;
    if (next == (long)p->len) return FAIL;
    pc = (uint32_t)next - 1;
  }
  return ABORT;
}

/* ---- the syntax tree ---- */

typedef struct draft draft;
typedef struct { draft *node; uint32_t kind; size_t start, width; } item;
struct draft { uint32_t kind; item *children; size_t n, cap; bool fresh; };

typedef struct { uint32_t kind; size_t start, end; uint32_t first, count; bool token; } tree_node;

struct ori_tree {
  const ori_grammar *g;
  uint32_t rule;
  char *text;
  size_t len;
  ori_limits limits;
  tree_node *nodes;
  uint32_t nnodes;
  uint32_t *children;
  uint32_t nchildren;
  diagnostic *diags;
  size_t ndiags;
  uint32_t root;
};

static draft *new_draft(uint32_t kind, bool fresh) {
  draft *d = calloc(1, sizeof(draft));
  d->kind = kind;
  d->fresh = fresh;
  return d;
}

static void add_item(draft *d, item it) {
  if (d->n == d->cap) {
    d->cap = d->cap ? d->cap * 2 : 4;
    d->children = realloc(d->children, sizeof(item) * d->cap);
  }
  d->children[d->n++] = it;
}

static void insert_item(draft *d, size_t at, item it) {
  add_item(d, it);
  memmove(d->children + at + 1, d->children + at, sizeof(item) * (d->n - 1 - at));
  d->children[at] = it;
}

static void free_draft(draft *d) {
  for (size_t i = 0; i < d->n; i++) if (d->children[i].node) free_draft(d->children[i].node);
  free(d->children);
  free(d);
}

typedef struct { item *items; size_t n, cap; } items;

static void push_items(items *v, item it) {
  if (v->n == v->cap) {
    v->cap = v->cap ? v->cap * 2 : 8;
    v->items = realloc(v->items, sizeof(item) * v->cap);
  }
  v->items[v->n++] = it;
}

static uint32_t add_node(ori_tree *t, tree_node n) {
  t->nodes = realloc(t->nodes, sizeof(tree_node) * (t->nnodes + 1));
  t->nodes[t->nnodes] = n;
  return t->nnodes++;
}

/* A node, or its only child when the rule just passes another node through */
static uint32_t green(ori_tree *t, item it) {
  if (!it.node) return add_node(t, (tree_node){it.kind, it.start, it.start + it.width, 0, 0, true});
  draft *d = it.node;
  uint32_t *kids = malloc(sizeof(uint32_t) * (d->n ? d->n : 1));
  for (size_t i = 0; i < d->n; i++) kids[i] = green(t, d->children[i]);
  if (d->n == 1 && !t->nodes[kids[0]].token && d->kind != t->g->kinds[K_ERROR]) {
    uint32_t only = kids[0];
    free(kids);
    return only;
  }
  size_t start = d->n ? t->nodes[kids[0]].start : 0, end = start;
  if (d->n) end = t->nodes[kids[d->n - 1]].end;
  uint32_t first = t->nchildren;
  t->children = realloc(t->children, sizeof(uint32_t) * (t->nchildren + d->n + 1));
  memcpy(t->children + first, kids, sizeof(uint32_t) * d->n);
  t->nchildren += (uint32_t)d->n;
  free(kids);
  return add_node(t, (tree_node){t->g->stripped[d->kind], start, end, first, (uint32_t)d->n, false});
}

/* Places empty nodes at the offset where they occur. */
static void fix_empty(ori_tree *t, uint32_t index, size_t at) {
  tree_node *n = &t->nodes[index];
  if (n->token) return;
  if (n->count == 0) { n->start = n->end = at; return; }
  size_t pos = at;
  for (uint32_t i = 0; i < n->count; i++) {
    uint32_t child = t->children[n->first + i];
    fix_empty(t, child, pos);
    pos = t->nodes[child].end;
  }
  t->nodes[index].start = t->nodes[t->children[n->first]].start;
  t->nodes[index].end = pos;
}

static void build_tree(ori_tree *t, const event *events, size_t nevents) {
  const ori_grammar *g = t->g;
  uint32_t kind = g->rules[t->rule].name;
  draft *top = new_draft(kind, true);
  draft **stack = malloc(sizeof(draft *) * (nevents + 1));
  size_t depth = 0;
  stack[depth++] = top;
  items pending = {0};
  draft *owner = NULL;
  size_t owner_at = 0, pos = 0, line_end = SIZE_MAX;
  for (size_t i = 0; i < nevents; i++) {
    const event *e = &events[i];
    switch (e->type) {
    case EV_OPEN: {
      draft *parent = stack[depth - 1];
      draft *d = new_draft(e->kind, true);
      if (parent->fresh) {
        for (size_t j = 0; j < parent->n; j++) add_item(d, parent->children[j]);
        parent->n = 0;
      }
      for (size_t j = 0; j < pending.n; j++) add_item(d, pending.items[j]);
      pending.n = 0;
      add_item(parent, (item){d, 0, 0, 0});
      parent->fresh = false;
      stack[depth++] = d;
      break;
    }
    case EV_CLOSE: {
      draft *d = stack[--depth];
      if (d->fresh) {
        items merged = {0};
        for (size_t j = 0; j < d->n; j++) push_items(&merged, d->children[j]);
        for (size_t j = 0; j < pending.n; j++) push_items(&merged, pending.items[j]);
        free(pending.items);
        pending = merged;
        d->n = 0;
      }
      break;
    }
    case EV_TRIVIA:
      if (owner && line_end == pos) {
        size_t head = e->width;
        bool newline = false;
        for (size_t j = 0; j < e->width; j++) {
          if (t->text[pos + j] == '\n') { head = j + 1; newline = true; break; }
        }
        insert_item(owner, owner_at++, (item){NULL, e->kind, pos, head});
        line_end = newline ? SIZE_MAX : pos + head;
        if (head < e->width) push_items(&pending, (item){NULL, e->kind, pos + head, e->width - head});
      } else {
        push_items(&pending, (item){NULL, e->kind, pos, e->width});
      }
      pos += e->width;
      break;
    case EV_TOKEN: {
      draft *d = stack[depth - 1];
      for (size_t j = 0; j < pending.n; j++) add_item(d, pending.items[j]);
      pending.n = 0;
      d->fresh = false;
      add_item(d, (item){NULL, e->kind, pos, e->width});
      owner = d;
      owner_at = d->n;
      pos += e->width;
      line_end = pos;
      break;
    }
    }
  }
  for (size_t j = 0; j < pending.n; j++) add_item(top, pending.items[j]);
  free(pending.items);
  free(stack);
  draft *root = top;
  if (top->n == 1 && top->children[0].node && top->children[0].node->kind == kind) {
    root = top->children[0].node;
    top->n = 0;
    free_draft(top);
  }
  if (pos < t->len) {
    draft *error = new_draft(g->kinds[K_ERROR], false);
    add_item(error, (item){NULL, g->kinds[K_SKIPPED], pos, t->len - pos});
    add_item(root, (item){error, 0, 0, 0});
  }
  t->root = green(t, (item){root, 0, 0, 0});
  fix_empty(t, t->root, 0);
  free_draft(root);
}

ori_tree *ori_parse(const ori_grammar *g, uint32_t rule_index, const char *src, size_t len, const ori_limits *limits) {
  if (!g || rule_index >= g->nrules) return NULL;
  ori_tree *t = calloc(1, sizeof(ori_tree));
  t->g = g;
  t->rule = rule_index;
  t->text = malloc(len + 1);
  memcpy(t->text, src, len);
  t->text[len] = '\0';
  t->len = len;
  ori_limits l = {sizeof(ori_limits), 0, 0, 0, 0};
  if (limits) memcpy(&l, limits, limits->size < sizeof(l) ? limits->size : sizeof(l));
  l.size = sizeof(l);
  t->limits = l;

  run r = {0};
  r.g = g;
  r.text = (const uint8_t *)t->text;
  r.len = len;
  r.farthest = -1;
  r.max_steps = l.steps ? l.steps : (1000 * (uint64_t)len > 1000000 ? 1000 * (uint64_t)len : 1000000);
  r.max_memo = l.memo ? l.memo : (32 * (uint64_t)len > 4096 ? 32 * (uint64_t)len : 4096);
#ifdef __EMSCRIPTEN__
  /* WebAssembly frames live on the JavaScript engine's stack, which holds about 1 MiB. */
  r.max_depth = l.depth ? l.depth : 1000;
#else
  r.max_depth = l.depth ? l.depth : 10000;
#endif
  char base;
  r.stack_base = (uintptr_t)&base;
  r.max_stack = l.stack ? l.stack : 4 * 1024 * 1024;
  {
    size_t at = skip_trivia(&r, 0);
    long match = apply(&r, rule_index, -1, at, NULL, 0, g->skip >= 0);
    bool done = false;
    if (match >= 0) {
      size_t stop = skip_trivia(&r, (size_t)match);
      if (stop == len) done = true;
      else expected(&r, stop, g->kinds[K_END]);
    }
    if (!done && !r.stopped && r.ndiags == 0) {
      if (r.farthest < 0) expected(&r, 0, g->rules[rule_index].name);
      size_t size = 16;
      for (size_t i = 0; i < r.nexpected; i++) size += g->lengths[r.expected[i]] + 4;
      char *message = malloc(size);
      strcpy(message, "expected ");
      for (size_t i = 0; i < r.nexpected; i++) {
        if (i) strcat(message, " or ");
        strcat(message, g->strings[r.expected[i]]);
      }
      add_diagnostic(&r, "E0910", (size_t)r.farthest, message);
      free(message);
    }
  }
  build_tree(t, r.events, r.nevents);
  t->diags = r.diags;
  t->ndiags = r.ndiags;
  for (size_t i = 0; i < r.capmemo; i++) {
    free(r.memo[i].events);
    free(r.memo[i].expected);
  }
  free(r.memo);
  free(r.events);
  free(r.expected);
  return t;
}

ori_tree *ori_tree_edit(const ori_tree *t, size_t start, size_t old_len, const char *text, size_t new_len) {
  if (!t || start > t->len || old_len > t->len - start) return NULL;
  size_t len = t->len - old_len + new_len;
  char *edited = malloc(len + 1);
  memcpy(edited, t->text, start);
  memcpy(edited + start, text, new_len);
  memcpy(edited + start + new_len, t->text + start + old_len, t->len - start - old_len);
  /* ponytail: parses the whole text again; the C runtime has no examined ranges in its memo yet */
  ori_tree *result = ori_parse(t->g, t->rule, edited, len, &t->limits);
  free(edited);
  return result;
}

void ori_tree_free(ori_tree *t) {
  if (!t) return;
  for (size_t i = 0; i < t->ndiags; i++) free(t->diags[i].message);
  free(t->diags);
  free(t->nodes);
  free(t->children);
  free(t->text);
  free(t);
}

ori_node ori_tree_root(const ori_tree *t) { return (ori_node){t, t->root}; }
uint32_t ori_node_kind(ori_node n) { return n.tree->nodes[n.index].kind; }
ori_span ori_node_span(ori_node n) { return (ori_span){n.tree->nodes[n.index].start, n.tree->nodes[n.index].end}; }
int ori_node_is_token(ori_node n) { return n.tree->nodes[n.index].token; }
size_t ori_node_child_count(ori_node n) { return n.tree->nodes[n.index].count; }

ori_node ori_node_child(ori_node n, size_t i) {
  const tree_node *node = &n.tree->nodes[n.index];
  return (ori_node){n.tree, i < node->count ? n.tree->children[node->first + i] : n.index};
}

size_t ori_tree_diagnostic_count(const ori_tree *t) { return t->ndiags; }

const char *ori_tree_diagnostic(const ori_tree *t, size_t i, ori_span *span, const char **message) {
  if (i >= t->ndiags) return NULL;
  if (span) *span = (ori_span){t->diags[i].pos, t->diags[i].pos};
  if (message) *message = t->diags[i].message;
  return t->diags[i].code;
}
