import MathQL.Name
import MathQL.Ty

/-! The SQL functions PostgreSQL provides, per dataset: each MathQL name with its argument and
result types and the name of an existing function in the dataset's schema, which the compiler
qualifies with that schema (FUNC-01, RUN-03). Installing the functions belongs to setup. -/

namespace MathQL.PostgreSQL.Functions

/-- The SQL functions of `graphs-small` on PostgreSQL. -/
def graphsSmall : List (Ident × (List Ty × Ty) × String) := []

/-- The SQL functions of `sym-ob-small` on PostgreSQL. -/
def symObSmall : List (Ident × (List Ty × Ty) × String) := []

end MathQL.PostgreSQL.Functions
