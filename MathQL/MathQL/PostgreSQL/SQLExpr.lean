import MathQL.Operators

/-! PostgreSQL expressions. Values from a query are bound parameters, each cast to its SQL type
where it appears (`$1::bigint`); identifiers are double-quoted one by one. Lists and products
are `jsonb` arrays, built with `to_jsonb(ARRAY[…]::jsonb[])` (DESIGN TYPE-01, TYPE-02) and
projected per TYPE-03. -/

namespace MathQL.PostgreSQL.SQL

/-- The SQL type of a scalar MathQL value (TYPE-01), and the kind of a `jsonb` collection. -/
inductive Kind where
  | bigint
  | boolean
  | text
  | jsonb
deriving Repr, BEq, Inhabited

/-- PostgreSQL scalar and boolean expressions. -/
inductive Expr where
  | col       : (alias column : String) → Expr      -- alias."column"
  | ref       : String → Expr                       -- an output alias, bare in ORDER BY only
  | param     : Nat → Kind → Expr                   -- $n::kind, n counted from 1
  | call      : (schema function : String) → List Expr → Expr
  | unop      : UnaryOp → Expr → Expr
  | binop     : BinaryOp → Expr → Expr → Expr
  | compare   : ComparisonOp → Expr → Expr → Expr
  | isNull    : Expr → Expr
  | isNotNull : Expr → Expr
  | case      : (cond thn els : Expr) → Expr          -- CASE WHEN cond THEN thn ELSE els END
  | jsonArray : List Expr → Expr                    -- to_jsonb(ARRAY[to_jsonb(e), …]::jsonb[])
  | component : Expr → Nat → Kind → Expr            -- component i of a jsonb array, at a kind
  | bool      : Bool → Expr                         -- TRUE/FALSE, for generated conditions only
  | int       : Int → Expr                          -- n::bigint, in trusted constants only
  | text      : String → Expr                       -- 'quoted'::text, in trusted constants only
deriving Repr, Inhabited

mutual

/-- Does the expression take the same value in every row? -/
def Expr.isConstant : Expr → Bool
  | .param _ _ | .bool _ | .int _ | .text _ => true
  | .col _ _ | .ref _ | .call _ _ _ => false
  | .unop _ e | .isNull e | .isNotNull e | .component e _ _ => e.isConstant
  | .binop _ e₁ e₂ | .compare _ e₁ e₂ => e₁.isConstant && e₂.isConstant
  | .case c t e => c.isConstant && t.isConstant && e.isConstant
  | .jsonArray es => allConstant es

def allConstant : List Expr → Bool
  | [] => true
  | e :: es => e.isConstant && allConstant es

end

/-- The SQL name of a kind. -/
def Kind.render : Kind → String
  | .bigint => "bigint" | .boolean => "boolean" | .text => "text" | .jsonb => "jsonb"

/-- The SQL text of a binary operator. -/
def renderBinop : BinaryOp → String
  | .and => "AND" | .or => "OR"
  | .add => "+" | .sub => "-" | .mul => "*" | .div => "/"

/-- The SQL text of a comparison operator. -/
def renderCompareOp : ComparisonOp → String
  | .eq => "=" | .ne => "<>" | .lt => "<" | .le => "<=" | .gt => ">" | .ge => ">="

/-- The SQL text of a sort direction. -/
def renderDir : Direction → String
  | .asc => "ASC" | .desc => "DESC"

/-- The SQL text of a unary operator. -/
def renderUnop : UnaryOp → String
  | .not => "NOT" | .neg => "-"

/-- An identifier, double-quoted, an embedded quote doubled. -/
def renderIdent (s : String) : String := "\"" ++ s.replace "\"" "\"\"" ++ "\""

/-- A schema-qualified name, each part quoted separately (RUN-03). -/
def renderQualified (schema name : String) : String := renderIdent schema ++ "." ++ renderIdent name

mutual

/-- Render an expression to PostgreSQL text. No value is spelled out: literals are
parameters. -/
def renderExpr : Expr → String
  | .col alias column => s!"{alias}.{renderIdent column}"
  | .ref name         => name
  | .param n k        => s!"${n}::{k.render}"
  | .call s f es      => s!"{renderQualified s f}({renderArgs es})"
  | .unop op e        => s!"({renderUnop op} {renderExpr e})"
  | .binop op e₁ e₂   => s!"({renderExpr e₁} {renderBinop op} {renderExpr e₂})"
  | .compare op e₁ e₂ => s!"({renderExpr e₁} {renderCompareOp op} {renderExpr e₂})"
  | .isNull e         => s!"({renderExpr e} IS NULL)"
  | .isNotNull e      => s!"({renderExpr e} IS NOT NULL)"
  | .case c t e       => s!"(CASE WHEN {renderExpr c} THEN {renderExpr t} ELSE {renderExpr e} END)"
  | .jsonArray es     => s!"to_jsonb(ARRAY[{renderElems es}]::jsonb[])"
  | .component e i k  =>
    match k with
    | .bigint  => s!"(({renderExpr e} ->> {i})::bigint)"
    | .boolean => s!"(({renderExpr e} ->> {i})::boolean)"
    | .text    => s!"({renderExpr e} ->> {i})"
    | .jsonb   => s!"NULLIF({renderExpr e} -> {i}, 'null'::jsonb)"
  | .bool b           => if b then "TRUE" else "FALSE"
  | .int n            => s!"({n})::bigint"
  | .text s           => "'" ++ s.replace "'" "''" ++ "'::text"

/-- Render a comma-separated argument list. -/
def renderArgs : List Expr → String
  | [] => ""
  | [e] => renderExpr e
  | e :: es => renderExpr e ++ ", " ++ renderArgs es

/-- Render array elements, each converted with `to_jsonb`. -/
def renderElems : List Expr → String
  | [] => ""
  | [e] => s!"to_jsonb({renderExpr e})"
  | e :: es => s!"to_jsonb({renderExpr e}), " ++ renderElems es

end

instance : ToString Expr := ⟨renderExpr⟩

end MathQL.PostgreSQL.SQL
