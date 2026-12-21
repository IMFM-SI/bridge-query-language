import MathQL.Name
import MathQL.Expr
import MathQL.Result
import MathQL.Database
import MathQL.Query
import MathQL.PostgreSQL.SQL

/-! Compilation of a type-checked query to PostgreSQL. It reads the same checked `Query` as the
SQLite compiler and needs no annotations on it: where SQL needs a type that the syntax does not
carry, such as the extraction for a tuple component, `tyOf` recovers it from the checked
query's types, the dataset metadata, the registrations and the operator rules (API-02).

Values are bound parameters, each cast to its type where it appears, so literal arithmetic is
`bigint` arithmetic and no parameter is ambiguous; columns are used as they are (TYPE-04,
SQL-03). Domain expressions hoist to shared `LEFT JOIN`s as on SQLite (SQL-01). -/

namespace MathQL.PostgreSQL

/-- The constants and SQL functions selected for one dataset on PostgreSQL: one registration
set, from which both the checker's signatures and the compiler's SQL come (CONST-01, FUNC-01).
A function is named by its name in the dataset's schema. -/
structure Registrations where
  /-- Each constant with its type and PostgreSQL expression -/
  const : List (Ident × Ty × SQL.Expr) := []
  /-- Each SQL function with its signature and its name in the dataset's schema -/
  function : List (Ident × (List Ty × Ty) × String) := []

/-- The signatures the checker needs, derived from the registrations. -/
def Registrations.signatures (R : Registrations) : Signatures where
  const := R.const.map fun (x, t, _) => (x, t)
  function := R.function.map fun (f, t, _) => (f, t)

/-- What an identifier stands for during compilation. -/
inductive ContextEntry where
  /-- A domain variable -/
  | domain : DomainName → ContextEntry
  /-- A value of a known type: a registered constant -/
  | value : Ty → SQL.Expr → ContextEntry
  /-- An output column, inside the ordering: its type, alias, and compiled expression -/
  | output : Ty → String → SQL.Expr → ContextEntry

/-- The resolution context of a compilation. -/
structure SqlCtx where
  /-- The entry of each identifier; earlier entries shadow later ones. -/
  ident : List (Ident × ContextEntry)
  /-- The logical schema of each domain -/
  schema : List (DomainName × Schema)
  /-- The PostgreSQL schema holding the dataset's tables and functions -/
  dbSchema : String
  /-- Each SQL function with its signature and name in `dbSchema` -/
  function : List (Ident × (List Ty × Ty) × String)
  /-- Is a name free of the dataset's column names, and so usable as an alias? -/
  isSafeAlias : String → Bool

/-- The state of a compilation: the next alias to try, the alias of each domain variable, the
hoisted joins, the hoisted domain expressions with their alias and domain, and the parameter
values so far. -/
structure CompileState where
  nextAlias : Nat
  varAlias : List (Ident × String)
  joins : List ((String × String) × String × List (String × SQL.Expr))
  hoisted : List (Domain × (String × DomainName))
  params : Array String

abbrev CompileM := StateT CompileState Result

def SqlCtx.getSchema (Γ : SqlCtx) (dn : DomainName) : Result Schema :=
  match Γ.schema.lookup dn with
  | none => throw s!"unknown domain name {dn}"
  | some sch => return sch

def SqlCtx.getColumn (Γ : SqlCtx) (dn : DomainName) (l : Label) : Result Column := do
  let sch ← Γ.getSchema dn
  match sch.column.lookup l with
  | some c => return c
  | none => throw s!"unknown column {l} in schema {dn}"

/-- The columns of the primary key of a domain, in key order. -/
def SqlCtx.primaryKey (Γ : SqlCtx) (dn : DomainName) : Result (List Column) := do
  let sch ← Γ.getSchema dn
  return (sch.column.map Prod.snd).filter (·.isPrimary)

/-- The SQL kind that stores a value of type `t` (TYPE-01). -/
def kindOfTy : Ty → SQL.Kind
  | .int => .bigint
  | .bool => .boolean
  | .string => .text
  | .list _ | .prod _ => .jsonb

/-! ### Types of compiled expressions -/

/-- The domain a domain expression denotes. -/
def domainOf (Γ : SqlCtx) : Domain → Result DomainName
  | .ident x =>
    match Γ.ident.lookup x with
    | some (.domain d) => return d
    | _ => throw s!"{x} is not a domain variable"
  | .obj dn _ => return dn
  | .field d l => do
    let sch ← Γ.getSchema (← domainOf Γ d)
    return (← sch.getForeignKey l).domain

mutual

/-- The type of a checked expression, from the types the checked query carries, the metadata,
the registrations and the operator rules. It is the type the checker gave the expression,
except that the element type of an empty list, which SQL never needs, is reported as `int`. -/
def tyOf (Γ : SqlCtx) (e : Expr) : Result Ty := do
  match e with
  | .int _ => return .int
  | .bool _ => return .bool
  | .str _ => return .string
  | .ident x =>
    match Γ.ident.lookup x with
    | some (.value t _) | some (.output t _ _) => return t
    | some (.domain _) => throw s!"{x} is a domain variable, not a value"
    | none => throw s!"unknown identifier {x}"
  | .id d => do
    let ks ← Γ.primaryKey (← domainOf Γ d)
    return Ty.prod' (ks.map (·.ty))
  | .field d l => return (← Γ.getColumn (← domainOf Γ d) l).ty
  | .call f _ =>
    match Γ.function.lookup f with
    | some ((_, t), _) => return t
    | none => throw s!"unknown function {f.name}"
  | .unop op _ => return (unaryTy op).2
  | .binop op _ _ => return (binaryTy op).2.2
  | .compare _ _ _ _ | .defined _ | .undefined _ => return .bool
  | .list [] => return .list .int
  | .list (e :: _) => return .list (← tyOf Γ e)
  | .tuple es => return .prod (← tyOfList Γ es)
  | .proj e i =>
    match ← tyOf Γ e with
    | .prod ts =>
      match ts[i]? with
      | some t => return t
      | none => throw s!"projection index {i} out of range"
    | _ => throw "projection of a non-product"
  | .ite _ a _ => tyOf Γ a
termination_by sizeOf e

def tyOfList (Γ : SqlCtx) : List Expr → Result (List Ty)
  | [] => return []
  | e :: es => return (← tyOf Γ e) :: (← tyOfList Γ es)
termination_by es => sizeOf es

end

/-! ### Compilation -/

/-- Bind a value as the next parameter, cast to `k` where it is used. -/
def addParam (v : String) (k : SQL.Kind) : CompileM SQL.Expr := do
  let st ← get
  set { st with params := st.params.push v }
  return .param (st.params.size + 1) k

/-- How many candidates `firstSafe` tries before it gives up. -/
private def aliasFuel : Nat := 1000

/-- The first of `cₙ`, `cₙ₊₁`, … that `isSafeAlias` accepts, with its index. -/
private def firstSafe (isSafeAlias : String → Bool) (n : Nat) : Nat → Option (String × Nat)
  | 0 => none
  | fuel + 1 =>
    let cand := s!"c{n}"
    if isSafeAlias cand then some (cand, n) else firstSafe isSafeAlias (n + 1) fuel

/-- A fresh alias that `Γ.isSafeAlias` accepts. -/
def freshSafeAlias (Γ : SqlCtx) : CompileM String := do
  let st ← get
  match firstSafe Γ.isSafeAlias st.nextAlias aliasFuel with
  | some (name, n) =>
    modify fun st => { st with nextAlias := n + 1 }
    return name
  | none => throw "internal error: no safe alias available"

def mkJoin (Γ : SqlCtx) (table : String) (eqs : List (String × SQL.Expr)) : CompileM String := do
  let alias ← freshSafeAlias Γ
  modify fun st => { st with joins := ((Γ.dbSchema, table), alias, eqs) :: st.joins }
  return alias

def liftR {α : Type} (r : Result α) : CompileM α := StateT.lift r

mutual

/-- The alias of the row a domain expression denotes, and its domain. An equal expression is
compiled once and its join reused. -/
def compileDomain (Γ : SqlCtx) (d : Domain) : CompileM (String × DomainName) := do
  match d with
  | .ident x =>
    match Γ.ident.lookup x with
    | some (.domain dn) =>
      match (← get).varAlias.lookup x with
      | some a => return (a, dn)
      | none => throw s!"unbound domain variable {x}"
    | _ => throw s!"{x} is not a domain variable"

  | .obj dn es =>
    match (← get).hoisted.lookup d with
    | some r => return r
    | none =>
      let sch ← liftR (Γ.getSchema dn)
      let ks ← compileExprList Γ es
      let a ← mkJoin Γ sch.table (List.zip sch.primaryColumns ks)
      modify fun st => { st with hoisted := (d, (a, dn)) :: st.hoisted }
      return (a, dn)

  | .field d' l =>
    match (← get).hoisted.lookup d with
    | some r => return r
    | none =>
      let (a', dn) ← compileDomain Γ d'
      let sch ← liftR (Γ.getSchema dn)
      let f ← liftR (sch.getForeignKey l)
      let fsch ← liftR (Γ.getSchema f.domain)
      let eqs := f.column.map fun (c, c') => (c', SQL.Expr.col a' c)
      let a ← mkJoin Γ fsch.table eqs
      modify fun st => { st with hoisted := (d, (a, f.domain)) :: st.hoisted }
      return (a, f.domain)
termination_by sizeOf d

/-- Compile a scalar expression. -/
def compileExpr (Γ : SqlCtx) (e : Expr) : CompileM SQL.Expr := do
  match e with
  | .int n => addParam (toString n) .bigint
  | .bool b => addParam (if b then "true" else "false") .boolean
  | .str s => addParam s .text

  | .ident x =>
    match Γ.ident.lookup x with
    | some (.value _ s) => return s
    -- An output inside a larger sort expression: its expression again. Every function this
    -- compiler emits gives the same value each time, so this is the value the row output.
    | some (.output _ _ s) => return s
    | some (.domain _) => throw s!"{x} is a domain variable, not a value"
    | none => throw s!"unknown constant {x}"

  | .id d =>
    let (alias, dn) ← compileDomain Γ d
    let ks ← liftR (Γ.primaryKey dn)
    match ks with
    | [k] => return .col alias k.column
    | ks => return .jsonArray (ks.map fun k => .col alias k.column)

  | .field d l =>
    let (alias, dn) ← compileDomain Γ d
    let c ← liftR (Γ.getColumn dn l)
    return .col alias c.column

  | .call f es =>
    let ss ← compileExprList Γ es
    match Γ.function.lookup f with
    | some (_, name) => return .call Γ.dbSchema name ss
    | none => throw s!"unknown function {f.name}"

  | .unop op e => return .unop op (← compileExpr Γ e)

  | .binop op e₁ e₂ => return .binop op (← compileExpr Γ e₁) (← compileExpr Γ e₂)

  -- Native comparison at every type: bigint, boolean and text as such, lists and products as
  -- jsonb (CORE-03).
  | .compare op _ e₁ e₂ => return .compare op (← compileExpr Γ e₁) (← compileExpr Γ e₂)

  | .ite c a b => return .case (← compileExpr Γ c) (← compileExpr Γ a) (← compileExpr Γ b)

  | .defined (.id d) =>
    let (alias, dn) ← compileDomain Γ d
    match ← liftR (Γ.primaryKey dn) with
    | [] => return .bool true
    | k :: _ => return .isNotNull (.col alias k.column)

  | .defined e => return .isNotNull (← compileExpr Γ e)

  | .undefined (.id d) =>
    let (alias, dn) ← compileDomain Γ d
    match ← liftR (Γ.primaryKey dn) with
    | [] => return .bool false
    | k :: _ => return .isNull (.col alias k.column)

  | .undefined e => return .isNull (← compileExpr Γ e)

  | .tuple es => return .jsonArray (← compileExprList Γ es)

  | .list es => return .jsonArray (← compileExprList Γ es)

  | .proj e' i =>
    let s ← compileExpr Γ e'
    let t ← liftR (tyOf Γ (.proj e' i))
    return .component s i (kindOfTy t)
termination_by sizeOf e

def compileExprList (Γ : SqlCtx) : List Expr → CompileM (List SQL.Expr)
  | [] => return []
  | e :: es => return (← compileExpr Γ e) :: (← compileExprList Γ es)
termination_by es => sizeOf es

end

/-- Compile a type-checked query against the dataset `D`, stored in the PostgreSQL schema
`dbSchema`, with the registrations `R`; `isSafeAlias` decides which names may serve as
aliases. -/
def compileQuery (D : Database) (dbSchema : String) (R : Registrations)
    (isSafeAlias : String → Bool) (q : Query) : Result SQL.Query := do
  let Γ : SqlCtx :=
    { ident := (q.vars.map fun (x, n) => (x, .domain n)) ++
               (R.const.map fun (x, t, s) => (x, .value t s))
      schema := D.domain
      dbSchema
      function := R.function
      isSafeAlias }
  let act : CompileM _ := do
    let froms ← q.vars.mapM fun (x, n) => do
      let sch ← liftR (Γ.getSchema n)
      let a ← freshSafeAlias Γ
      modify fun st => { st with varAlias := (x, a) :: st.varAlias }
      return ((dbSchema, sch.table), a)
    let columns ← q.output.mapM fun (x, t, e) => do
      let a ← freshSafeAlias Γ
      let s ← compileExpr Γ e
      return (x, t, a, s)
    let cond ← compileExpr Γ q.condition
    -- Outputs shadow other identifiers in the ordering, as in checking. A bare output name
    -- sorts by the alias; inside an expression the output's expression stands in (SQL-02).
    let Δ : SqlCtx :=
      { Γ with ident := (columns.map fun (x, t, a, s) => (x, .output t a s)) ++ Γ.ident }
    let order ← q.order.filterMapM fun ((e, dir) : Expr × Direction) => do
      -- A key that turns out constant is dropped together with what compiling it added, so
      -- that no parameter is bound which the SQL does not use.
      let before ← get
      let s ← match e with
        | .ident x =>
          match Δ.ident.lookup x with
          | some (.output _ a _) => pure (SQL.Expr.ref a)
          | _ => compileExpr Δ e
        | _ => compileExpr Δ e
      if s.isConstant then
        set before
        return none
      return some (s, dir)
    let limit ← q.limit.mapM fun n => addParam (toString n) .bigint
    let unitAlias ← if froms.isEmpty && !(← get).joins.isEmpty then freshSafeAlias Γ else pure ""
    return (froms, columns.map (fun (_, _, a, s) => (s, a)), cond, order, limit, unitAlias)
  match act.run { nextAlias := 1, varAlias := [], joins := [], hoisted := [], params := #[] } with
  | .error e => throw e
  | .ok ((froms, output, cond, order, limit, unitAlias), st) =>
    return { froms, joins := st.joins.reverse, unitAlias, output, cond, order, limit,
             params := st.params }

end MathQL.PostgreSQL
