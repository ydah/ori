%{
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Locations are byte ranges [start, end). Empty rules use the end of the preceding symbol. */
#define YYLLOC_DEFAULT(Cur, Rhs, N)                     \
  do {                                                  \
    if (N) {                                            \
      (Cur).start = YYRHSLOC(Rhs, 1).start;             \
      (Cur).end   = YYRHSLOC(Rhs, N).end;               \
    } else {                                            \
      (Cur).start = (Cur).end = YYRHSLOC(Rhs, 0).end;   \
    }                                                   \
  } while (0)
#define YYLOCATION_PRINT(File, Loc, p) fprintf(File, "%d-%d", (Loc)->start, (Loc)->end)
#define YYMAXREPAIR(p) ((p)->max_repair)
/* Use the arena for all generated parser allocations, including repair searches (-e), so we can free them together. */
#define YYMALLOC(size) ori_alloc(p, size)
#define YYFREE(ptr) ((void)(ptr))

#define N0(k, l)          ori_node_new(p, ORI_##k, l, 0)
#define N1(k, l, a)       ori_node_new(p, ORI_##k, l, 1, a)
#define N2(k, l, a, b)    ori_node_new(p, ORI_##k, l, 2, a, b)
#define N3(k, l, a, b, c) ori_node_new(p, ORI_##k, l, 3, a, b, c)
#define N4(k, l, a, b, c, d) ori_node_new(p, ORI_##k, l, 4, a, b, c, d)
#define N5(k, l, a, b, c, d, e) ori_node_new(p, ORI_##k, l, 5, a, b, c, d, e)
#define RETAG(node, k)    ((node)->kind = ORI_##k, (node))
%}

%define api.prefix {ori_yy}
%define api.token.raw
%define lr.eliminate-unit-rules
%start program

%code requires {
#include "ast.h"
typedef ori_loc ORI_YYLTYPE;
#define ORI_YYLTYPE_IS_DECLARED 1
}

%code provides {
int  ori_yylex(ORI_YYSTYPE *lval, ORI_YYLTYPE *lloc, ori_parser *p);
void ori_yyerror(ORI_YYLTYPE *lloc, ori_parser *p, const char *msg);
}

%locations
%lex-param   {ori_parser *p}
%parse-param {ori_parser *p}
%expect 0

%union {
  ori_node *node;
  int op;
}

%printer {
  if ($$) {
    const char *op = ori_op_name($$->op);
    fputs(ori_kind_name($$->kind), yyo);
    if (op) fprintf(yyo, " %s", op);
  }
} <node>

/*
 * Assign values and locations to tokens inserted during error recovery (-e) and report each insertion.
 * When recovery inserts a closing delimiter, pop the matching opener so the lexer handles newlines correctly.
 */
%error-token {
  @$ = (ori_loc){ p->lex.tok_loc.start, p->lex.tok_loc.start };
  $$ = ori_node_new(p, ORI_MISSING, @$, 0);
  ori_diag_add(p, @$, "N0101", "inserted %s to continue parsing", yysymbol_name(yykind));
} <node>
%error-token {
  @$ = (ori_loc){ p->lex.tok_loc.start, p->lex.tok_loc.start };
  if (yykind == YYSYMBOL_RPAREN || yykind == YYSYMBOL_RBRACKET || yykind == YYSYMBOL_RBRACE)
    ori_lexer_close_bracket(p);
  ori_diag_add(p, @$, "N0101", "inserted %s to continue parsing", yysymbol_name(yykind));
} <op> NL FAT_ARROW ARROW LPAREN RPAREN LBRACKET RBRACKET LBRACE RBRACE
  COMMA COLON SEMI DOT ASSIGN QUESTION BAR AMP CARET

/* ---- Terminals. Error messages use the aliases verbatim. ---- */
%token END_OF_INPUT 0 "end of input"
%token <node> LIDENT "identifier" UIDENT "type name" AT_IDENT "@name"
%token <node> INT "integer" FLOAT "float" STRING "string" CHAR "char literal" REGEX "regex"
%token <node> STR_HEAD "string start" STR_MID "string middle" STR_TAIL "string end"
%token NL "newline"
%token KW_AS "as" KW_BREAK "break" KW_CONTINUE "continue" KW_ELSE "else" KW_ENUM "enum"
%token KW_FALSE "false" KW_FN "fn" KW_FOR "for" KW_IF "if" KW_IMPORT "import" KW_IN "in"
%token KW_LET "let" KW_MATCH "match" KW_PUB "pub" KW_RETURN "return" KW_STRUCT "struct"
%token KW_TRUE "true" KW_VAR "var" KW_WHILE "while"
/* The lexer recognizes these keywords only in context. */
%token KW_GRAMMAR "grammar" KW_TYPE "type" KW_TEST "test" KW_RULE "rule" KW_TOKEN "token" KW_SKIP "skip"
%token KW_PRECEDENCE "precedence" KW_EXTENDS "extends" KW_OVERRIDE "override" KW_PROP "prop"
%token KW_TRAIT "trait" KW_IMPL "impl" KW_ATTR "attr" KW_REWRITE "rewrite"
/* Alternative labels (#Add) and quasi-quotes (`...${x}...`) */
%token <node> HASH_LABEL "#Label"
%token <node> QUOTE "quote" QUOTE_HEAD "quote start" QUOTE_MID "quote middle" QUOTE_TAIL "quote end"
/* The lexer stores each operator's token number in op. */
%token <op> PLUS "+" MINUS "-" STAR "*" SLASH "/" PERCENT "%" LT "<" GT ">" BANG "!"
%token <op> EQ "==" NE "!=" LE "<=" GE ">=" ANDAND "&&" OROR "||" PIPEGT "|>"
%token <op> DOTDOT ".." DOTDOTEQ "..=" PLUSEQ "+=" MINUSEQ "-="
%token ARROW "->" FAT_ARROW "=>" UNDERSCORE "_"
/* Name punctuation tokens because %error-token does not accept character literals. */
%token LPAREN "(" RPAREN ")" LBRACKET "[" RBRACKET "]" LBRACE "{" RBRACE "}"
%token COMMA "," COLON ":" SEMI ";" DOT "." ASSIGN "=" QUESTION "?" BAR "|" AMP "&" CARET "^"

%nterm <node> program top_item decl
%nterm <node> import_decl module_path import_sel name fn_decl fn_name param
%nterm <node> struct_decl field_decl enum_decl variant variant_field type_decl test_decl let_decl
%nterm <node> type type_path
%nterm <node> block stmt expr unary postfix primary arg string interp_parts lambda
%nterm <node> if_expr match_expr match_arm map_entry
%nterm <node> pattern pattern_alt pattern_primary literal_pat ctor_path pattern_field list_pat_item
%nterm <node> grammar_decl grammar_item attribute rule_head pub_opt
%nterm <node> attrs1 type_param type_bounds trait_decl trait_item fn_sig impl_decl attr_decl rewrite_decl prop_decl
%nterm <node> quote_lit quote_parts quote_pat quote_pat_parts prec_level prec_op override_opt
%nterm <node> peg_choice peg_alts peg_alt peg_seq peg_item peg_prefix peg_labeled peg_postfix peg_primary

/* ---- Precedence increases from top to bottom ---- */
%right FAT_ARROW          /* The body of fn(x) => expr extends as far right as possible. */
%left PIPEGT
%left OROR
%left ANDAND
%nonassoc EQ NE
%nonassoc LT LE GT GE
%nonassoc DOTDOT DOTDOTEQ
%left PLUS MINUS
%left STAR SLASH PERCENT

/* ---- Build semantic values here because the standard option and list rules do not. ---- */
%rule opt(X) <node>
    : %empty   { $$ = NULL; }
    | X        { $$ = $1; }
    ;

%rule seq1(sep, X) <node>
    : X                   { $$ = ori_list1(p, $1, @$); }
    | seq1(sep, X) sep X  { $$ = ori_push(p, $1, $3, @3); }
    ;

/* Possibly empty list with an optional trailing separator */
%rule seq0(sep, X) <node>
    : %empty              { $$ = ori_list(p, @$); }
    | seq1(sep, X) sep?   { $$ = $1; }
    ;

%rule many(X) <node>
    : %empty              { $$ = ori_list(p, @$); }
    | many(X) X           { $$ = ori_push(p, $1, $2, @2); }
    ;

%rule opt_after(prefix, X) <node>
    : %empty                     { $$ = NULL; }
    | preceded(prefix, X)<node>  { $$ = $1; }
    ;

%rule args(X) <node>
    : LPAREN seq0(COMMA, X) RPAREN { $$ = $2; }
    ;

%rule brackets1(X) <node>
    : LBRACKET terminated(seq1(COMMA, X), COMMA?)<node> RBRACKET { $$ = $2; }
    ;

%rule %inline rule_kind <op>
    : KW_RULE  { $$ = KW_RULE; }
    | KW_TOKEN { $$ = KW_TOKEN; }
    ;

%rule %inline assign_op <op>
    : ASSIGN  { $$ = ASSIGN; }
    | PLUSEQ  { $$ = PLUSEQ; }
    | MINUSEQ { $$ = MINUSEQ; }
    ;

%rule %inline unop : MINUS | BANG ;

/* Inline binary operators so each expanded rule inherits the operator token's precedence. */
%rule %inline binop
    : PLUS | MINUS | STAR | SLASH | PERCENT | EQ | NE | LT | LE | GT | GE
    | ANDAND | OROR | PIPEGT | DOTDOT | DOTDOTEQ
    ;

%%

program
    : seq0(term+, top_item)        { p->root = RETAG($1, PROGRAM); $$ = p->root; }
    ;

term  : NL | SEMI ;

/* Newlines or commas separate entries in structs, enums, and match expressions. */
item_sep : COMMA | NL ;

top_item
    : decl                          { $$ = $1; }
    | KW_PUB decl                   { $$ = N1(PUB, @$, $2); }
    | attrs1 decl                   { $$ = N2(ATTRIBUTED, @$, $1, $2); }
    | attrs1 KW_PUB decl            { $$ = N2(ATTRIBUTED, @$, $1, N1(PUB, @$, $3)); }
    | error                         { $$ = N0(ERROR, @$); }
    ;
/* Attributes before a declaration, such as @derive(Eq). A newline may follow each one. */
attrs1
    : attribute NL?                 { $$ = ori_list1(p, $1, @$); }
    | attrs1 attribute NL?          { $$ = ori_push(p, $1, $2, @2); }
    ;

decl
    : import_decl | fn_decl | struct_decl | enum_decl | type_decl
    | let_decl | grammar_decl | test_decl
    | trait_decl | impl_decl | attr_decl | rewrite_decl | prop_decl
    ;

/* ---- import ---- */
import_decl
    : KW_IMPORT module_path opt(import_sel)[selection] opt_after(KW_AS, LIDENT)[alias]
        { $$ = N3(IMPORT, @$, $module_path, $selection, $alias); }
    ;
module_path
    : LIDENT                        { $$ = N1(MODULE_PATH, @$, $1); }
    | module_path SLASH LIDENT        { $$ = ori_push(p, $1, $3, @3); }
    ;
import_sel  : DOT LBRACE seq0(item_sep, name) RBRACE   { $$ = $3; } ;
name : LIDENT | UIDENT ;

/* ---- Functions and methods ---- */
fn_decl
    : KW_FN fn_name opt(brackets1(type_param))[vars] args(param)[params]
      opt_after(ARROW, type)[result] block
        { $$ = N5(FN_DECL, @$, $fn_name, $vars, $params, $result, $block); }
    ;
fn_name
    : LIDENT                        { $$ = $1; }
    | UIDENT DOT LIDENT             { $$ = N2(METHOD_NAME, @$, $1, $3); }
    ;
param : LIDENT opt_after(COLON, type) { $$ = N2(PARAM, @$, $1, $2); } ;
type_param
    : UIDENT                        { $$ = $1; }
    | UIDENT COLON type_bounds      { $$ = N2(TYPE_PARAM, @$, $1, $3); }
    ;
type_bounds
    : type_path                     { $$ = ori_list1(p, $1, @$); }
    | type_bounds PLUS type_path    { $$ = ori_push(p, $1, $3, @3); }
    ;

/* ---- Type definitions ---- */
struct_decl
    : KW_STRUCT UIDENT opt(brackets1(UIDENT))[vars] LBRACE seq0(item_sep, field_decl)[fields] RBRACE
        { $$ = N3(STRUCT_DECL, @$, $UIDENT, $vars, $fields); }
    ;
field_decl : LIDENT COLON type        { $$ = N2(FIELD_DECL, @$, $1, $3); } ;

enum_decl
    : KW_ENUM UIDENT opt(brackets1(UIDENT))[vars] LBRACE seq0(item_sep, variant)[variants] RBRACE
        { $$ = N3(ENUM_DECL, @$, $UIDENT, $vars, $variants); }
    ;
variant
    : UIDENT                                  { $$ = N2(VARIANT, @$, $1, NULL); }
    | UIDENT args(variant_field)              { $$ = N2(VARIANT, @$, $1, $2); }
    ;
variant_field
    : type                          { $$ = N2(VARIANT_FIELD, @$, NULL, $1); }
    | LIDENT COLON type               { $$ = N2(VARIANT_FIELD, @$, $1, $3); }
    ;
type_decl
    : KW_TYPE UIDENT opt(brackets1(UIDENT))[vars] ASSIGN type
        { $$ = N3(TYPE_DECL, @$, $UIDENT, $vars, $type); }
    ;
test_decl : KW_TEST STRING block    { $$ = N2(TEST_DECL, @$, $2, $3); } ;

/* A trait lists method signatures. A body gives the default implementation. */
trait_decl
    : KW_TRAIT UIDENT opt(brackets1(type_param))[vars] LBRACE seq0(term+, trait_item)[items] RBRACE
        { $$ = N3(TRAIT_DECL, @$, $UIDENT, $vars, $items); }
    ;
trait_item
    : fn_sig                        { $$ = $1; }
    | fn_sig block                  { $$ = $1; ori_push(p, $$, $2, @2); $$->kind = ORI_FN_DECL; $$->loc = @$; }
    ;
fn_sig
    : KW_FN LIDENT opt(brackets1(type_param))[vars] args(param)[params] opt_after(ARROW, type)[result]
        { $$ = N4(FN_SIG, @$, $LIDENT, $vars, $params, $result); }
    ;
impl_decl
    : KW_IMPL type[trait] KW_FOR type[target] LBRACE seq0(term+, fn_decl)[fns] RBRACE
        { $$ = N3(IMPL_DECL, @$, $trait, $target, $fns); }
    ;
/* An attribute of a syntax tree node, evaluated lazily and cached per node */
attr_decl
    : KW_ATTR UIDENT DOT LIDENT COLON type ASSIGN expr
        { $$ = N4(ATTR_DECL, @$, $2, $4, $6, $8); }
    ;
/* Rewrite rules have the same shape as match arms. */
rewrite_decl
    : KW_REWRITE UIDENT KW_FOR type LBRACE seq0(item_sep, match_arm)[arms] RBRACE
        { $$ = N3(REWRITE_DECL, @$, $UIDENT, $type, $arms); }
    ;
/* A property test draws values from a generator and runs the block for each one. */
prop_decl
    : KW_PROP STRING KW_FOR pattern KW_IN expr block
        { $$ = N4(PROP_DECL, @$, $STRING, $pattern, $expr, $block); }
    ;
let_decl
    : KW_LET pattern opt_after(COLON, type)[annotation] ASSIGN expr
        { $$ = N3(LET, @$, $pattern, $annotation, $expr); }
    ;

/* ---- Types ---- */
type
    : type_path                                  { $$ = $1; }
    | type_path brackets1(type)                   { $$ = N2(TYPE_APP, @$, $1, $2); }
    | KW_FN args(type) ARROW type                 { $$ = N2(TYPE_FN, @$, $2, $4); }
    | args(type)                                 { $$ = N1(TYPE_TUPLE, @$, $1); }
    ;
type_path
    : UIDENT                        { $$ = N1(TYPE_NAME, @$, $1); }
    | LIDENT DOT UIDENT             { $$ = N2(TYPE_NAME, @$, $3, $1); }
    ;

/* ---- Blocks and statements ---- */
block : LBRACE seq0(term+, stmt) RBRACE   { $$ = RETAG($2, BLOCK); $$->loc = @$; } ;

stmt
    : let_decl
    | KW_VAR LIDENT opt_after(COLON, type)[annotation] ASSIGN expr
        { $$ = N3(VAR, @$, $LIDENT, $annotation, $expr); }
    | expr[target] assign_op expr[value]
        { $$ = ori_node_op(p, ORI_ASSIGN, $2, @$, 2, $target, $value); }
    | expr                                       { $$ = $1; }
    | KW_WHILE expr block                        { $$ = N2(WHILE, @$, $2, $3); }
    | KW_FOR pattern KW_IN expr block            { $$ = N3(FOR, @$, $2, $4, $5); }
    | KW_RETURN                                  { $$ = N1(RETURN, @$, NULL); }
    | KW_RETURN expr                             { $$ = N1(RETURN, @$, $2); }
    | KW_BREAK                                   { $$ = N0(BREAK, @$); }
    | KW_CONTINUE                                { $$ = N0(CONTINUE, @$); }
    | error                                      { $$ = N0(ERROR, @$); }
    ;

/* ---- Expressions ---- */
expr
    : expr[lhs] binop expr[rhs]   { $$ = ori_node_op(p, ORI_BINARY, $2, @$, 2, $lhs, $rhs); }
    | unary                           { $$ = $1; }
    | KW_FN args(param) FAT_ARROW expr { $$ = N3(LAMBDA, @$, $2, NULL, $4); }
    ;
unary
    : unop unary                    { $$ = ori_node_op(p, ORI_UNARY, $1, @$, 1, $2); }
    | postfix                       { $$ = $1; }
    ;
postfix
    : primary                                   { $$ = $1; }
    | postfix args(arg)                         { $$ = N2(CALL, @$, $1, $2); }
    | postfix LBRACKET expr RBRACKET                      { $$ = N2(INDEX, @$, $1, $3); }
    | postfix DOT name                          { $$ = N2(MEMBER, @$, $1, $3); }
    | postfix QUESTION                               { $$ = N1(TRY, @$, $1); }
    | postfix quote_lit                              { $$ = N2(QUOTE_RULE, @$, $1, $2); }
    ;
arg
    : expr                          { $$ = $1; }
    | LIDENT COLON expr               { $$ = N2(NAMED_ARG, @$, $1, $3); }
    ;
primary
    : INT | FLOAT | CHAR | string
    | KW_TRUE                       { $$ = N0(BOOL, @$); $$->ival = 1; }
    | KW_FALSE                      { $$ = N0(BOOL, @$); $$->ival = 0; }
    | LIDENT | UIDENT | AT_IDENT
    | LPAREN RPAREN                       { $$ = N0(UNIT, @$); }
    | LPAREN expr RPAREN                  { $$ = $2; }
    | LPAREN expr COMMA seq0(COMMA, expr) RPAREN
        { $$ = N1(TUPLE, @$, $2); for (int i = 0; i < $4->n; i++) ori_push(p, $$, $4->kids[i], @$); }
    | LBRACKET seq0(COMMA, expr) RBRACKET       { $$ = RETAG($2, LIST_LIT); $$->loc = @$; }
    | LBRACKET COLON RBRACKET                   { $$ = N0(MAP_LIT, @$); }
    | brackets1(map_entry)                      { $$ = RETAG($1, MAP_LIT); $$->loc = @$; }
    | block                         { $$ = $1; }
    | if_expr                       { $$ = $1; }
    | match_expr                    { $$ = $1; }
    | lambda                        { $$ = $1; }
    | quote_lit                     { $$ = $1; }
    ;
map_entry : expr COLON expr           { $$ = N2(MAP_ENTRY, @$, $1, $3); } ;
lambda
    : KW_FN args(param) opt_after(ARROW, type) block
        { $$ = N3(LAMBDA, @$, $2, $3, $4); }
    ;
string
    : STRING                        { $$ = $1; }
    | STR_HEAD interp_parts STR_TAIL
        { $$ = N1(INTERP, @$, $1); for (int i = 0; i < $2->n; i++) ori_push(p, $$, $2->kids[i], @$); ori_push(p, $$, $3, @$); }
    ;
interp_parts
    : expr                          { $$ = ori_list1(p, $1, @$); }
    | interp_parts STR_MID expr     { ori_push(p, $1, $2, @2); $$ = ori_push(p, $1, $3, @3); }
    ;
/* Quasi-quotes such as `${a} + 0` build or match trees in the target language's syntax. */
quote_lit
    : QUOTE                         { $$ = N1(QUOTE_LIT, @$, $1); }
    | QUOTE_HEAD quote_parts QUOTE_TAIL
        { $$ = N1(QUOTE_LIT, @$, $1); for (int i = 0; i < $2->n; i++) ori_push(p, $$, $2->kids[i], @$); ori_push(p, $$, $3, @$); }
    ;
quote_parts
    : expr                          { $$ = ori_list1(p, $1, @$); }
    | quote_parts QUOTE_MID expr    { ori_push(p, $1, $2, @2); $$ = ori_push(p, $1, $3, @3); }
    ;
quote_pat
    : QUOTE                         { $$ = N1(PAT_QUOTE, @$, $1); }
    | QUOTE_HEAD quote_pat_parts QUOTE_TAIL
        { $$ = N1(PAT_QUOTE, @$, $1); for (int i = 0; i < $2->n; i++) ori_push(p, $$, $2->kids[i], @$); ori_push(p, $$, $3, @$); }
    ;
quote_pat_parts
    : pattern                       { $$ = ori_list1(p, $1, @$); }
    | quote_pat_parts QUOTE_MID pattern { ori_push(p, $1, $2, @2); $$ = ori_push(p, $1, $3, @3); }
    ;
if_expr
    : KW_IF expr block                          { $$ = N3(IF, @$, $2, $3, NULL); }
    | KW_IF expr block KW_ELSE block            { $$ = N3(IF, @$, $2, $3, $5); }
    | KW_IF expr block KW_ELSE if_expr          { $$ = N3(IF, @$, $2, $3, $5); }
    ;
match_expr
    : KW_MATCH expr LBRACE seq0(item_sep, match_arm) RBRACE   { $$ = N2(MATCH, @$, $2, $4); }
    ;
match_arm
    : pattern FAT_ARROW expr                    { $$ = N3(ARM, @$, $1, NULL, $3); }
    | pattern KW_IF expr FAT_ARROW expr         { $$ = N3(ARM, @$, $1, $3, $5); }
    ;

/* ---- Patterns ---- */
pattern
    : pattern_alt                       { $$ = $1; }
    | pattern_alt KW_AS LIDENT          { $$ = N2(PAT_AS, @$, $1, $3); }
    ;
pattern_alt
    : pattern_primary                   { $$ = $1; }
    | pattern_alt BAR pattern_primary
        { $$ = ($1->kind == ORI_PAT_OR) ? ori_push(p, $1, $3, @3) : N2(PAT_OR, @$, $1, $3); }
    ;
pattern_primary
    : UNDERSCORE                        { $$ = N0(PAT_WILD, @$); }
    | LIDENT                            { $$ = N1(PAT_BIND, @$, $1); }
    | literal_pat                       { $$ = N1(PAT_LIT, @$, $1); }
    | CHAR DOTDOT CHAR                  { $$ = N2(PAT_RANGE, @$, $1, $3); }
    | ctor_path                         { $$ = N2(PAT_CTOR, @$, $1, NULL); }
    | ctor_path args(pattern_field)        { $$ = N2(PAT_CTOR, @$, $1, $2); }
    | LPAREN RPAREN                           { $$ = N0(PAT_TUPLE, @$); }
    | LPAREN pattern RPAREN                   { $$ = $2; }
    | LPAREN pattern COMMA seq0(COMMA, pattern) RPAREN
        { $$ = N1(PAT_TUPLE, @$, $2); for (int i = 0; i < $4->n; i++) ori_push(p, $$, $4->kids[i], @$); }
    | LBRACKET seq0(COMMA, list_pat_item) RBRACKET  { $$ = RETAG($2, PAT_LIST); $$->loc = @$; }
    | quote_pat                         { $$ = $1; }
    | LIDENT quote_pat                  { $$ = N2(QUOTE_RULE, @$, $1, $2); }
    | ctor_path DOT LIDENT quote_pat    { $$ = N2(QUOTE_RULE, @$, N2(MEMBER, @$, $1, $3), $4); }
    ;
literal_pat
    : INT | FLOAT | STRING
    | CHAR                              { $$ = $1; }
    | MINUS INT                           { $$ = $2; $$->negative = 1; $$->loc = @$; }
    | KW_TRUE                           { $$ = N0(BOOL, @$); $$->ival = 1; }
    | KW_FALSE                          { $$ = N0(BOOL, @$); $$->ival = 0; }
    ;
ctor_path
    : UIDENT                            { $$ = N1(CTOR_PATH, @$, $1); }
    | LIDENT DOT UIDENT                 { $$ = N2(CTOR_PATH, @$, $1, $3); }
    | ctor_path DOT UIDENT              { $$ = ori_push(p, $1, $3, @3); }
    ;
pattern_field
    : pattern                           { $$ = $1; }
    | LIDENT COLON pattern                { $$ = N2(PAT_FIELD, @$, $1, $3); }
    | DOTDOT                            { $$ = N1(PAT_REST, @$, NULL); }
    ;
list_pat_item
    : pattern                           { $$ = $1; }
    | DOTDOT                            { $$ = N1(PAT_REST, @$, NULL); }
    | DOTDOT LIDENT                     { $$ = N1(PAT_REST, @$, $2); }
    ;

/* ---- Grammar blocks ignore newlines because each item starts with a keyword. ---- */
grammar_decl
    : KW_GRAMMAR UIDENT LBRACE many(grammar_item) RBRACE   { $$ = N3(GRAMMAR_DECL, @$, $2, $4, NULL); }
    | KW_GRAMMAR UIDENT[name] KW_EXTENDS UIDENT[parent] LBRACE many(grammar_item)[items] RBRACE
        { $$ = N3(GRAMMAR_DECL, @$, $name, $items, $parent); }
    ;
grammar_item
    : rule_head ASSIGN peg_choice              { $$ = $1; ori_push(p, $$, $3, @3); }
    | KW_SKIP ASSIGN peg_choice                { $$ = N1(SKIP_DECL, @$, $3); }
    ;
rule_head
    : many(attribute)[attrs] pub_opt override_opt rule_kind LIDENT[id]
      opt(brackets1(LIDENT))[params] opt_after(COLON, type)[result]
        { @$.start = $attrs->n ? $attrs->kids[0]->loc.start : $pub_opt ? @pub_opt.start : $override_opt ? @override_opt.start : @4.start;
          if ($override_opt) ori_push(p, $attrs, $override_opt, @override_opt);
          $$ = ori_node_op(p, ORI_RULE_DECL, $4, @$, 5, $attrs, $pub_opt, $id, $params, $result); }
    ;
/* Store override as an @override attribute so rule nodes keep their shape. */
override_opt
    : %empty                            { $$ = NULL; }
    | KW_OVERRIDE                       { $$ = N2(ATTRIBUTE, @$, ori_leaf_str(p, ORI_MAGIC, @$, "override", 8), NULL); }
    ;
pub_opt
    : %empty                            { $$ = NULL; }
    | KW_PUB                            { $$ = N0(PUB, @$); }
    ;
attribute
    : AT_IDENT                                  { $$ = N2(ATTRIBUTE, @$, $1, NULL); }
    | AT_IDENT args(arg)                        { $$ = N2(ATTRIBUTE, @$, $1, $2); }
    ;

peg_choice
    : peg_alts                          { $$ = $1; }
    | BAR peg_alts                      { $$ = $2; $$->loc = @$; }
    ;
peg_alts
    : peg_alt                           { $$ = N1(PEG_CHOICE, @$, $1); }
    | peg_alts BAR peg_alt              { $$ = ori_push(p, $1, $3, @3); }
    ;
peg_alt
    : peg_seq                           { $$ = N2(PEG_ALT, @$, $1, NULL); }
    | peg_seq FAT_ARROW expr            { $$ = N2(PEG_ALT, @$, $1, $3); }
    | peg_seq HASH_LABEL                { $$ = N3(PEG_ALT, @$, $1, NULL, $2); }
    ;
peg_seq
    : peg_item                          { $$ = N1(PEG_SEQ, @$, $1); }
    | peg_seq peg_item                  { $$ = ori_push(p, $1, $2, @2); }
    ;
peg_item
    : peg_prefix                        { $$ = $1; }
    | peg_prefix KW_ELSE LIDENT args(expr)
        { $$ = N3(PEG_ELSE, @$, $1, $3, $4); }
    ;
peg_prefix
    : peg_labeled                       { $$ = $1; }
    | AMP peg_labeled                   { $$ = N1(PEG_AND, @$, $2); }
    | BANG peg_labeled                   { $$ = N1(PEG_NOT, @$, $2); }
    ;
peg_labeled
    : peg_postfix                       { $$ = $1; }
    | LIDENT COLON peg_postfix            { $$ = N2(PEG_LABEL, @$, $1, $3); }
    ;
peg_postfix
    : peg_primary                       { $$ = $1; }
    | peg_primary STAR                   { $$ = N1(PEG_STAR, @$, $1); }
    | peg_primary PLUS                   { $$ = N1(PEG_PLUS, @$, $1); }
    | peg_primary QUESTION                   { $$ = N1(PEG_OPT, @$, $1); }
    ;
peg_primary
    : STRING                            { $$ = N1(PEG_LIT, @$, $1); }
    | CHAR                              { $$ = N1(PEG_CHAR, @$, $1); }
    | CHAR DOTDOT CHAR                  { $$ = N2(PEG_RANGE, @$, $1, $3); }
    | REGEX                             { $$ = N1(PEG_REGEX, @$, $1); }
    | LIDENT                            { $$ = N2(PEG_REF, @$, $1, NULL); }
    | LIDENT brackets1(peg_choice)       { $$ = N2(PEG_REF, @$, $1, $2); }
    | delimited(LPAREN, peg_choice, RPAREN)<node>
    | LPAREN RPAREN                           { $$ = N0(PEG_EMPTY, @$); }
    | CARET                               { $$ = N0(PEG_CUT, @$); }
    | KW_PRECEDENCE peg_primary[atom] LBRACE seq0(term+, prec_level)[levels] RBRACE
        { $$ = N2(PEG_PREC, @$, $atom, $levels); }
    ;
/* One level per line, loosest first: left, right, nonassoc, prefix, or postfix */
prec_level
    : LIDENT seq1(COMMA, prec_op)       { $$ = N2(PREC_LEVEL, @$, $1, $2); }
    ;
prec_op
    : peg_primary FAT_ARROW expr        { $$ = N2(PREC_OP, @$, $1, $3); }
    ;

%%

void ori_yyerror(ORI_YYLTYPE *lloc, ori_parser *p, const char *msg) {
  ori_diag_add(p, *lloc, "E0100", "%s", msg);
}

int ori_parse_source(ori_parser *p) {
  return ori_yyparse(p);
}

/* Lexer tests use the token number to look up its display name, e.g. "identifier". */
const char *ori_token_name(int token) {
  return yysymbol_name(YYTRANSLATE(token));
}
