/*
 * parser.y -- Ori grammar for Lrama 0.8.0
 *   cd ext/ori && lrama -W -e --header=parser.h -o parser.c parser.y
 */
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

%code requires {
#include "ast.h"
#define YYLTYPE ori_loc
#define YYLTYPE_IS_DECLARED 1
/* Avoid name collisions with yacc parsers in other extensions. */
#define yyparse ori_yyparse
#define yylex   ori_yylex
#define yyerror ori_yyerror
#define yydebug ori_yydebug
#define yynerrs ori_yynerrs
}

%code provides {
int  yylex(YYSTYPE *lval, YYLTYPE *lloc, ori_parser *p);
void yyerror(YYLTYPE *lloc, ori_parser *p, const char *msg);
}

%locations
%lex-param   {ori_parser *p}
%parse-param {ori_parser *p}
%expect 0

%union {
  ori_node *node;
  int op;
}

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
/* The lexer stores each operator's token number in op. */
%token <op> PLUS "+" MINUS "-" STAR "*" SLASH "/" PERCENT "%" LT "<" GT ">" BANG "!"
%token <op> EQ "==" NE "!=" LE "<=" GE ">=" ANDAND "&&" OROR "||" PIPEGT "|>"
%token <op> DOTDOT ".." DOTDOTEQ "..=" PLUSEQ "+=" MINUSEQ "-="
%token ARROW "->" FAT_ARROW "=>" UNDERSCORE "_"
/* Name punctuation tokens because %error-token does not accept character literals. */
%token LPAREN "(" RPAREN ")" LBRACKET "[" RBRACKET "]" LBRACE "{" RBRACE "}"
%token COMMA "," COLON ":" SEMI ";" DOT "." ASSIGN "=" QUESTION "?" BAR "|" AMP "&" CARET "^"

%type <node> program top_item decl
%type <node> import_decl module_path import_sel import_name import_as fn_decl fn_name type_params param ret_type
%type <node> struct_decl field_decl enum_decl variant variant_field type_decl test_decl let_decl
%type <node> type type_path type_annot
%type <node> block stmt expr unary postfix primary arg string interp_parts lambda
%type <node> if_expr match_expr match_arm map_entry
%type <node> pattern pattern_alt pattern_primary literal_pat ctor_path pattern_field list_pat_item
%type <node> grammar_decl grammar_item attribute rule_head rule_params rule_type pub_opt
%type <node> peg_choice peg_alts peg_alt peg_seq peg_item peg_prefix peg_labeled peg_postfix peg_primary
%type <op> rule_kind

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

/* Inline binary operators so each expanded rule inherits the operator token's precedence. */
%rule %inline binop
    : PLUS | MINUS | STAR | SLASH | PERCENT | EQ | NE | LT | LE | GT | GE
    | ANDAND | OROR | PIPEGT | DOTDOT | DOTDOTEQ
    ;

%%

program
    : seq0(terms, top_item)        { p->root = RETAG($1, PROGRAM); $$ = p->root; }
    ;

terms : term | terms term ;
term  : NL | SEMI ;

/* Newlines or commas separate entries in structs, enums, and match expressions. */
item_sep : COMMA | NL ;

top_item
    : decl                          { $$ = $1; }
    | KW_PUB decl                   { $$ = N1(PUB, @$, $2); }
    | error                         { $$ = N0(ERROR, @$); }
    ;

decl
    : import_decl | fn_decl | struct_decl | enum_decl | type_decl
    | let_decl | grammar_decl | test_decl
    ;

/* ---- import ---- */
import_decl
    : KW_IMPORT module_path opt(import_sel) opt(import_as)
        { $$ = N3(IMPORT, @$, $2, $3, $4); }
    ;
module_path
    : LIDENT                        { $$ = N1(MODULE_PATH, @$, $1); }
    | module_path SLASH LIDENT        { $$ = ori_push(p, $1, $3, @3); }
    ;
import_sel  : DOT LBRACE seq0(item_sep, import_name) RBRACE   { $$ = $3; } ;
import_name : LIDENT | UIDENT ;
import_as   : KW_AS LIDENT                { $$ = $2; } ;

/* ---- Functions and methods ---- */
fn_decl
    : KW_FN fn_name opt(type_params) LPAREN seq0(COMMA, param) RPAREN opt(ret_type) block
        { $$ = N5(FN_DECL, @$, $2, $3, $5, $7, $8); }
    ;
fn_name
    : LIDENT                        { $$ = $1; }
    | UIDENT DOT LIDENT             { $$ = N2(METHOD_NAME, @$, $1, $3); }
    ;
type_params : LBRACKET seq1(COMMA, UIDENT) COMMA? RBRACKET   { $$ = $2; } ;
param
    : LIDENT                        { $$ = N2(PARAM, @$, $1, NULL); }
    | LIDENT COLON type               { $$ = N2(PARAM, @$, $1, $3); }
    ;
ret_type : ARROW type               { $$ = $2; } ;

/* ---- Type definitions ---- */
struct_decl
    : KW_STRUCT UIDENT opt(type_params) LBRACE seq0(item_sep, field_decl) RBRACE
        { $$ = N3(STRUCT_DECL, @$, $2, $3, $5); }
    ;
field_decl : LIDENT COLON type        { $$ = N2(FIELD_DECL, @$, $1, $3); } ;

enum_decl
    : KW_ENUM UIDENT opt(type_params) LBRACE seq0(item_sep, variant) RBRACE
        { $$ = N3(ENUM_DECL, @$, $2, $3, $5); }
    ;
variant
    : UIDENT                                  { $$ = N2(VARIANT, @$, $1, NULL); }
    | UIDENT LPAREN seq0(COMMA, variant_field) RPAREN { $$ = N2(VARIANT, @$, $1, $3); }
    ;
variant_field
    : type                          { $$ = N2(VARIANT_FIELD, @$, NULL, $1); }
    | LIDENT COLON type               { $$ = N2(VARIANT_FIELD, @$, $1, $3); }
    ;
type_decl
    : KW_TYPE UIDENT opt(type_params) ASSIGN type   { $$ = N3(TYPE_DECL, @$, $2, $3, $5); }
    ;
test_decl : KW_TEST STRING block    { $$ = N2(TEST_DECL, @$, $2, $3); } ;
let_decl
    : KW_LET pattern opt(type_annot) ASSIGN expr    { $$ = N3(LET, @$, $2, $3, $5); }
    ;

/* ---- Types ---- */
type
    : type_path                                  { $$ = $1; }
    | type_path LBRACKET seq1(COMMA, type) COMMA? RBRACKET          { $$ = N2(TYPE_APP, @$, $1, $3); }
    | KW_FN LPAREN seq0(COMMA, type) RPAREN ARROW type   { $$ = N2(TYPE_FN, @$, $3, $6); }
    | LPAREN seq0(COMMA, type) RPAREN                    { $$ = N1(TYPE_TUPLE, @$, $2); }
    ;
type_path
    : UIDENT                        { $$ = N1(TYPE_NAME, @$, $1); }
    | LIDENT DOT UIDENT             { $$ = N2(TYPE_NAME, @$, $3, $1); }
    ;
type_annot : COLON type               { $$ = $2; } ;

/* ---- Blocks and statements ---- */
block : LBRACE seq0(terms, stmt) RBRACE   { $$ = RETAG($2, BLOCK); $$->loc = @$; } ;

stmt
    : KW_LET pattern opt(type_annot) ASSIGN expr    { $$ = N3(LET, @$, $2, $3, $5); }
    | KW_VAR LIDENT opt(type_annot) ASSIGN expr     { $$ = N3(VAR, @$, $2, $3, $5); }
    | expr[target] ASSIGN expr[value]               { $$ = ori_node_op(p, ORI_ASSIGN, ASSIGN, @$, 2, $target, $value); }
    | expr PLUSEQ expr                           { $$ = ori_node_op(p, ORI_ASSIGN, $2, @$, 2, $1, $3); }
    | expr MINUSEQ expr                          { $$ = ori_node_op(p, ORI_ASSIGN, $2, @$, 2, $1, $3); }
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
    | KW_FN LPAREN seq0(COMMA, param) RPAREN FAT_ARROW expr
                                      { $$ = N3(LAMBDA, @$, $3, NULL, $6); }
    ;
unary
    : MINUS unary                     { $$ = ori_node_op(p, ORI_UNARY, $1, @$, 1, $2); }
    | BANG unary                     { $$ = ori_node_op(p, ORI_UNARY, $1, @$, 1, $2); }
    | postfix                       { $$ = $1; }
    ;
postfix
    : primary                                   { $$ = $1; }
    | postfix LPAREN seq0(COMMA, arg) RPAREN            { $$ = N2(CALL, @$, $1, $3); }
    | postfix LBRACKET expr RBRACKET                      { $$ = N2(INDEX, @$, $1, $3); }
    | postfix DOT LIDENT                        { $$ = N2(MEMBER, @$, $1, $3); }
    | postfix DOT UIDENT                        { $$ = N2(MEMBER, @$, $1, $3); }
    | postfix QUESTION                               { $$ = N1(TRY, @$, $1); }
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
    | LBRACKET seq1(COMMA, map_entry) COMMA? RBRACKET  { $$ = RETAG($2, MAP_LIT); $$->loc = @$; }
    | block                         { $$ = $1; }
    | if_expr                       { $$ = $1; }
    | match_expr                    { $$ = $1; }
    | lambda                        { $$ = $1; }
    ;
map_entry : expr COLON expr           { $$ = N2(MAP_ENTRY, @$, $1, $3); } ;
lambda
    : KW_FN LPAREN seq0(COMMA, param) RPAREN opt(ret_type) block
        { $$ = N3(LAMBDA, @$, $3, $5, $6); }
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
    | ctor_path LPAREN seq0(COMMA, pattern_field) RPAREN   { $$ = N2(PAT_CTOR, @$, $1, $3); }
    | LPAREN RPAREN                           { $$ = N0(PAT_TUPLE, @$); }
    | LPAREN pattern RPAREN                   { $$ = $2; }
    | LPAREN pattern COMMA seq0(COMMA, pattern) RPAREN
        { $$ = N1(PAT_TUPLE, @$, $2); for (int i = 0; i < $4->n; i++) ori_push(p, $$, $4->kids[i], @$); }
    | LBRACKET seq0(COMMA, list_pat_item) RBRACKET  { $$ = RETAG($2, PAT_LIST); $$->loc = @$; }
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
    : KW_GRAMMAR UIDENT LBRACE many(grammar_item) RBRACE   { $$ = N2(GRAMMAR_DECL, @$, $2, $4); }
    ;
grammar_item
    : rule_head ASSIGN peg_choice              { $$ = $1; ori_push(p, $$, $3, @3); }
    | KW_SKIP ASSIGN peg_choice                { $$ = N1(SKIP_DECL, @$, $3); }
    ;
rule_head
    : many(attribute) pub_opt rule_kind LIDENT opt(rule_params) opt(rule_type)
        { @$.start = $1->n ? $1->kids[0]->loc.start : $2 ? @2.start : @3.start;
          $$ = ori_node_op(p, ORI_RULE_DECL, $3, @$, 5, $1, $2, $4, $5, $6); }
    ;
pub_opt
    : %empty                            { $$ = NULL; }
    | KW_PUB                            { $$ = N0(PUB, @$); }
    ;
rule_kind
    : KW_RULE                           { $$ = KW_RULE; }
    | KW_TOKEN                          { $$ = KW_TOKEN; }
    ;
attribute
    : AT_IDENT                                  { $$ = N2(ATTRIBUTE, @$, $1, NULL); }
    | AT_IDENT LPAREN seq0(COMMA, expr) RPAREN          { $$ = N2(ATTRIBUTE, @$, $1, $3); }
    ;
rule_params : LBRACKET seq1(COMMA, LIDENT) COMMA? RBRACKET         { $$ = $2; } ;
rule_type   : COLON type                          { $$ = $2; } ;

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
    ;
peg_seq
    : peg_item                          { $$ = N1(PEG_SEQ, @$, $1); }
    | peg_seq peg_item                  { $$ = ori_push(p, $1, $2, @2); }
    ;
peg_item
    : peg_prefix                        { $$ = $1; }
    | peg_prefix KW_ELSE LIDENT LPAREN seq0(COMMA, expr) RPAREN
        { $$ = N3(PEG_ELSE, @$, $1, $3, $5); }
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
    | LIDENT LBRACKET seq1(COMMA, peg_choice) COMMA? RBRACKET   { $$ = N2(PEG_REF, @$, $1, $3); }
    | LPAREN peg_choice RPAREN                { $$ = $2; }
    | LPAREN RPAREN                           { $$ = N0(PEG_EMPTY, @$); }
    | CARET                               { $$ = N0(PEG_CUT, @$); }
    ;

%%

void yyerror(YYLTYPE *lloc, ori_parser *p, const char *msg) {
  ori_diag_add(p, *lloc, "E0100", "%s", msg);
}

int ori_parse(ori_parser *p) {
  return yyparse(p);
}

/* Lexer tests use the token number to look up its display name, e.g. "identifier". */
const char *ori_token_name(int token) {
  return yysymbol_name(YYTRANSLATE(token));
}
