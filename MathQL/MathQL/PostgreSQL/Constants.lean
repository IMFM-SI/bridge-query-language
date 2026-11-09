import MathQL.Name
import MathQL.Ty
import MathQL.PostgreSQL.SQLExpr

/-! The constants PostgreSQL provides, per dataset: each MathQL name with its type and the
PostgreSQL expression it compiles to. Independent of SQLite's (CONST-01): a name may exist on
one backend only, or with a different type or value. -/

namespace MathQL.PostgreSQL.Constants

/-- The constants of `graphs-small` on PostgreSQL. -/
def graphsSmall : List (Ident × Ty × SQL.Expr) := []

/-- The constants of `sym-ob-small` on PostgreSQL. -/
def symObSmall : List (Ident × Ty × SQL.Expr) := []

end MathQL.PostgreSQL.Constants
