# Appendix A — Collected grammar

This appendix collects every grammar production of the language into a single
listing for at-a-glance reference. The productions are reproduced verbatim from
their defining chapters, which govern on any discrepancy (§A.5).

The grammar is defined in two chapters:

- the **lexical grammar** — [§3](01-lexical.md): the token set (§3.5–§3.8) and
  literal productions (§3.9), plus the indentation algorithm (§3.4) that
  produces the `INDENT`/`DEDENT`/`NEWLINE` layout tokens;
- the **phrase grammar** — [§4](02-grammar.md): declarations (§4.1), types
  (§4.2), statements (§4.3), and expressions (§4.4), with the precedence table
  (§4.5), reproduced in [Appendix C](appendix-c-precedence.md).

## A.1 Notation and terminals

Productions use the W3C-style EBNF of [§2](00-conventions.md); `X?` is optional,
`X*` zero-or-more, `X+` one-or-more, `( … )` groups, `|` alternates, and a
double-quoted string is a literal token. Grammar terminals are the token kinds of
[§3.5](01-lexical.md#35-tokens): the name/literal tokens `IDENT`, `INT`, `FLOAT`,
`STR`, `CHAR`, the layout tokens `NEWLINE`, `INDENT`, `DEDENT`, `EOF`, and the
reserved words ([§3.6](01-lexical.md#36-keywords), listed in
[Appendix B](appendix-b-keywords.md)). Some words the grammar uses as literal
terminals — `channel`, `bounded`, `vector`, `packed`, `align`, `inline`, `cold`, `unroll`, `None`, `Some`, `Ok`, `Err`, and the builtin names
— are **contextual identifiers** ([§3.7](01-lexical.md#37-contextual-identifiers)),
not reserved: they are keywords only in the positions shown here.

<!-- BEGIN GENERATED: scripts/gen_grammar.sh — do not edit by hand; run `make spec-check` -->
### A.2 Lexical grammar (§3)

Terminals produced by the lexer and consumed by the phrase grammar are
`IDENT`, `INT`, `FLOAT`, `STR`, `CHAR` (§3.5), and the layout tokens
`NEWLINE`, `INDENT`, `DEDENT`, `EOF` (§3.4). The spellings below define the
literal terminals; `INT` is spelled by `IntLit`, `FLOAT` by `FloatLit`,
`CHAR` by `CharLit`, `STR` by `StrLit`.

```ebnf
Comment ::= "#" (any byte except newline)*
IntLit    ::= DecimalLit | HexLit | BinLit
DecimalLit ::= [0-9]+
HexLit    ::= "0" ("x" | "X") HexDigit+
BinLit    ::= "0" ("b" | "B") BinDigit+
HexDigit  ::= [0-9a-fA-F]
BinDigit  ::= [01]
FloatLit ::= [0-9]+ "." [0-9]+ Exp?
           | [0-9]+ Exp
           | "." [0-9]+ Exp?          /* leading-dot form, position-restricted */
Exp      ::= ("e" | "E") ("+" | "-")? [0-9]+
CharLit ::= "'" ( CharEscape | (any byte except "'", "\", newline) ) "'"
CharEscape ::= "\" ( "n" | "t" | "r" | "0" | "\" | "'" ) | "\x" HexDigit HexDigit
HexDigit ::= "0".."9" | "a".."f" | "A".."F"
StrLit ::= StrPiece StrPiece*
StrPiece ::= QuotedPiece | RawPiece
QuotedPiece ::= '"' StrElem* '"'
StrElem ::= StrEscape | (any byte except '"', "\", newline, and raw control bytes below 0x20 other than tab)
StrEscape ::= "\" ( "n" | "t" | "r" | "\" | '"' | "u{" HexDigit HexDigit? HexDigit? HexDigit? HexDigit? HexDigit? "}" )
RawPiece ::= "`" RawElem* "`"
RawElem ::= (any byte except "`" and raw control bytes below 0x20 other than tab and newline)
```

### A.3 Phrase grammar (§4)

```ebnf
Program   ::= TopDecl*
TopDecl   ::= PackageDecl | ImportDecl | ExternFn | ConstDecl
            | Subscript | DeriveDecl | Struct | Enum | Handle | TypeDecl | Fn
PackageDecl ::= "package" IDENT NEWLINE
ImportDecl  ::= "import" IDENT? STR NEWLINE
ConstDecl   ::= "const" IDENT "=" ConstExpr NEWLINE
Fn         ::= FnAttr* "fn" IDENT "(" ParamList? ")" ( "->" Type )? WhereClause? ":" NEWLINE Block
FnAttr     ::= "inline" "(" ( "always" | "never" ) ")" | "cold" | "comptime" | "requires" "(" Expr ")"
             | "overflow" "(" "wrap" ")"
             | "budget" "(" BudgetOpt ( "," BudgetOpt )* ")"
BudgetOpt  ::= ( "max_steps" | "max_heap_allocs" | "max_buffer_copies" ) "=" INT
ParamList  ::= Param ( "," Param )*
Param      ::= IDENT ":" ( "inout" | "sink" )? "..."? Type
WhereClause ::= "where" Constraint ( "," Constraint )*
Constraint  ::= Predicate "(" IDENT ")"
              | IDENT ":" Type ( "|" Type )*
Predicate   ::= "numeric" | "comparable" | "has_str" | "hashable" | "defaultable"
DeriveDecl ::= "derive" "(" IDENT ")" ( Struct | Enum )
Struct     ::= ( "packed" | "align" "(" INT ")" )? "struct" IDENT TypeParams? ":" NEWLINE INDENT FieldDecl+ DEDENT
FieldDecl  ::= IDENT ":" Type ( "=" Expr )? NEWLINE        /* a default: a closed value, §5.3.4 */
Enum       ::= "enum" IDENT TypeParams? ":" NEWLINE INDENT VariantDecl+ DEDENT
VariantDecl::= IDENT ( "(" Type ( "," Type )* ")" )? NEWLINE
Handle     ::= "handle" IDENT ":" NEWLINE INDENT "free" ":" IDENT NEWLINE DEDENT
TypeDecl   ::= "type" IDENT "=" Type NEWLINE
TypeParams ::= "(" "$" IDENT ( "," "$" IDENT )* ")"
ExternFn   ::= "extern" STR? "fn" IDENT "(" ExternParamList? ")" ( "->" Type )? NEWLINE
Subscript  ::= "subscript" IDENT "(" ParamList? ")" "->" "inout" Type ":" NEWLINE
               INDENT "yield" "&" Place NEWLINE DEDENT
Type      ::= "$" IDENT                                        /* type parameter */
            | "soa" "[" Type "]"                               /* struct-of-arrays */
            | "bounded" "[" ( INT | IDENT ) "]" Type            /* bounded[N]T / bounded[C]T, C an int const */
            | "vector" "[" ( INT | IDENT | "$" IDENT ) "]" Type  /* vector[N]T, N a power of two 2..64; $N in a generic parameter */
            | "fn" "(" ( Type ( "," Type )* )? ")" ( "->" Type )?
            | "(" Type ( "," Type )+ ")"                       /* tuple, 2..8 elements */
            | "[" ArrayOrMap
            | "Option" "(" Type ")"
            | "Result" "(" ( Type | "void" ) "," Type ")"   /* void: ok payload only */
            | "Channel" "(" Type ")"
            | QualName TypeArgs?                               /* struct/enum/newtype/handle */
            | PrimType
ArrayOrMap::= "$" IDENT "]" Type                              /* [$N]T  size-parameter array */
            | INT "]" Type                                     /* [N]T   fixed-size array */
            | IDENT "]" Type                                   /* [C]T   fixed size named by an int const */
            | Type "]"                                         /* [T]    dynamic array */
            | Type ":" Type "]"                                /* [K:V]  map */
TypeArgs  ::= "(" Type ( "," Type )* ")"
QualName  ::= IDENT ( "." IDENT )?                            /* Name or pkg.Name */
PrimType  ::= "int" | "float" | "bool" | "string" | "ptr" | "bytes"
            | "u8" | "u16" | "u32" | "u64" | "i8" | "i16" | "i32" | "i64" | "f32"
Block ::= INDENT Stmt+ DEDENT
Stmt  ::= ConstStmt | DeleteStmt | Return | Break | Continue | PassStmt
        | Select | Match | If | ParallelFor | ForStmt
        | MultiDecl | MultiAssign | SimulAssign
        | Decl | TypedDecl | Assign | PlaceAssign | CompoundAssign
        | ExprStmt
ConstStmt      ::= "const" IDENT "=" ConstExpr NEWLINE
DeleteStmt     ::= "delete" Postfix NEWLINE            /* Postfix MUST be an index m[k] */
Return         ::= "return" ( Expr ( "," Expr )* )? NEWLINE
                 | "return" ValueCtrl
Break          ::= "break" NEWLINE
Continue       ::= "continue" NEWLINE
PassStmt       ::= "pass" NEWLINE                       /* the no-op; contextual, see App. B */
Decl           ::= IDENT ":=" ( Expr | ValueCtrl ) NEWLINE
TypedDecl      ::= IDENT ":" Type "=" ( Expr | ValueCtrl ) NEWLINE
Assign         ::= IDENT "=" ( Expr | ValueCtrl ) NEWLINE
MultiDecl      ::= IDENT ( "," IDENT )+ ":=" Expr NEWLINE
MultiAssign    ::= IDENT ( "," IDENT )+ "=" Expr NEWLINE
SimulAssign    ::= "(" Place ( "," Place )+ ")" "=" Expr NEWLINE
PlaceAssign    ::= Place "=" ( Expr | ValueCtrl ) NEWLINE
CompoundAssign ::= Place CompoundOp "=" Expr NEWLINE
CompoundOp     ::= "+" | "-" | "*" | "/" | "%" | "&" | "|" | "^" | "<<" | ">>"
ExprStmt       ::= ( Call | Call "or_return" | Call OrElse ) NEWLINE   /* or_return/or_else form: ok payload must be void */
If          ::= "if" Expr ":" NEWLINE Block
                ( "elif" Expr ":" NEWLINE Block )*
                ( "else" ":" NEWLINE Block )?
Match       ::= "match" Expr ":" NEWLINE INDENT MatchArm+ DEDENT
MatchArm    ::= Pattern ":" NEWLINE Block
Pattern     ::= VariantName ( "(" IDENT ( "," IDENT )* ")" )?   /* variant, with 0..8 bindings */
              | VariantName "(" SubPattern ")"               /* Ok/Err/Some: one nested level */
              | ScalarPattern                                /* int/char/bool subject */
              | "_"                                          /* wildcard */
VariantName ::= IDENT | IDENT "." IDENT                       /* Variant or pkg.Variant */
SubPattern  ::= VariantName ( "(" IDENT ( "," IDENT )* ")" )?
ScalarPattern ::= ScalarElem ( ".." ScalarElem )? ( "|" ScalarElem ( ".." ScalarElem )? )*
ScalarElem  ::= "-"? ( INT | CHAR | TRUE | FALSE ) | IDENT    /* IDENT: an int constant */
ForStmt     ::= LoopAttr? For
LoopAttr    ::= "unroll" "(" ( INT | "never" ) ")"
For         ::= "for" ForInit ";" Expr ";" ForPost ":" NEWLINE Block  /* three-clause; all three REQUIRED */
              | "for" IDENT "in" Expr "..<" Expr ":" NEWLINE Block    /* counting: for i := a; i < b; i += 1 */
              | "for" IDENT "in" Expr ":" NEWLINE Block               /* foreach */
              | "for" Expr ":" NEWLINE Block                          /* condition */
              | "for" ":" NEWLINE Block                               /* infinite */
ForInit     ::= Decl | TypedDecl | Assign | CompoundAssign  /* the ';' supplies the clause's NEWLINE */
ForPost     ::= Assign | CompoundAssign                     /* the ':' supplies it; target MUST be a variable */
ParallelFor ::= "parallel" Width? "for" IDENT "in" "0" "..<" Expr ":" NEWLINE Block  /* counting; the `0` is a literal */
              | "parallel" Width? "for" IDENT "in" IDENT ":" NEWLINE Block           /* foreach; the source MUST be a name */
Width       ::= "(" Expr ")"                                  /* fan-out width, 1..64; omitted = ncpu() */
Select      ::= "select" ":" NEWLINE INDENT SelectArm+ DEDENT
SelectArm   ::= "recv" "(" Expr "," IDENT ")" ":" NEWLINE Block
              | "default" ":" NEWLINE Block
              | "closed" ":" NEWLINE Block
ValueCtrl   ::= If | Match              /* value form: block branches ending in a value expression, tail position */
Expr      ::= OrExpr
OrExpr    ::= AndExpr ( "or" AndExpr )*
AndExpr   ::= NotExpr ( "and" NotExpr )*
NotExpr   ::= "not" NotExpr | CmpExpr
CmpExpr   ::= IsExpr ( ( "==" | "!=" | "<" | ">" | "<=" | ">=" | "in" ) IsExpr )*
IsExpr    ::= AddExpr ( "is" VariantName )?             /* variant test; does NOT chain */
AddExpr   ::= MulExpr ( ( "+" | "-" | "|" | "^" ) MulExpr )*
MulExpr   ::= UnaryExpr ( ( "*" | "/" | "%" | "<<" | ">>" | "&" ) UnaryExpr )*
UnaryExpr ::= ( "-" | "&" | "~" ) UnaryExpr | Postfix
Postfix   ::= Primary PostfixOp* ( "or_return" | OrElse )? "..."?
OrElse    ::= "or_else" IDENT ":" Expr                  /* IDENT or `_`; returns Expr on failure (§14.6.1) */
PostfixOp ::= "[" Expr "]"                              /* index */
            | "[" Expr? ":" Expr? "]"                   /* slice (either bound optional) */
            | "." IDENT                                 /* field access */
            | "." INT                                   /* tuple index */
            | "." "(" Component ( "," Component )* ")"  /* swizzle, 2-8 components (§17.5) */
            | "." IDENT CallTypeArgs? "(" ArgList? ")"  /* qualified pkg call (on a bare identifier) */
            | "." IDENT CallTypeArgs                    /* ... with no value arguments */
            | "(" ArgList? ")"                          /* call */
ArgList   ::= Expr ( "," Expr )*
Component ::= IDENT | INT                               /* a struct field, or a lane of an array / bounded / vector */
Place ::= IDENT ( "[" Expr "]" | "." IDENT | "." INT | "(" ArgList? ")" )*
Primary ::= INT | FLOAT | STR | CHAR
          | "true" | "false" | "null"
          | "(" Expr ")"                                /* grouping */
          | "(" Expr ( "," Expr )+ ")"                  /* tuple literal, 2..8 */
          | ArrayOrMapLit                               /* [ ... ] forms (§16, §18) */
          | "soa" "[" "]" Type                          /* empty soa literal */
          | "channel" "(" Type "," Expr ")"             /* only as a declaration RHS */
          | "spawn" Call                                /* spawn a direct call */
          | Lambda
          | "None" | "Some" "(" Expr ")" | "Ok" "(" Expr? ")" | "Err" "(" Expr ")"
          | IDENT CallTypeArgs ( "(" ArgList? ")" )?    /* explicit type args */
          | IDENT "(" ArgList? ")"                      /* named call */
          | IDENT                                       /* variable, or nullary enum variant */
CallTypeArgs ::= "$" "(" Type ( "," Type )* ")"  /* at least one; `f$()` is an error */
Lambda  ::= "fn" "(" LambdaParams? ")" ( "->" Type )? ":" Expr
LambdaParams ::= IDENT ( ":" Type )? ( "," IDENT ( ":" Type )? )*
```
<!-- END GENERATED -->

**Note — `RawPiece`.** No escape is interpreted inside a raw piece; that rule,
which the EBNF cannot express, is in [§3.9.4](01-lexical.md#394-string-literals).


## A.4 Non-terminals defined in prose elsewhere

Four names appearing on the right-hand sides above are defined by prose in their
feature chapters rather than by a `::=` production, and so are not repeated in the
listing:

- **`Call`** — a `Postfix` (§4.4) whose outermost operator is a call `( … )`;
  used by `ExprStmt` and after `spawn` ([§4.4](02-grammar.md#44-expressions)).
- **`ConstExpr`** — an expression that folds to a single literal at compile time
  (integer arithmetic, bitwise, unary, and backward references to earlier
  top-level consts), defined in
  [§4.1](02-grammar.md#41-program-and-top-level-declarations) and
  [§12](08-declarations.md).
- **`ArrayOrMapLit`** — the `[ … ]` array, map, and `soa` literal forms, defined
  with their element/key typing rules in [§16](12-aggregates.md) (arrays) and
  [§18](12-aggregates.md#18-maps-and-subscripts) (maps).
- **`ExternParamList`** — the parameter list of an `extern fn`, defined with the
  FFI-permitted parameter types in [§24](14-ffi.md).

## A.5 The identical-to-source invariant

Everything between the `BEGIN GENERATED` / `END GENERATED` markers is produced by
`scripts/gen_grammar.sh`, which extracts every fenced block containing a `::=`
production from [§3](01-lexical.md) and [§4](02-grammar.md) verbatim, in source
order. `make spec-check` re-runs it and fails on any drift.
