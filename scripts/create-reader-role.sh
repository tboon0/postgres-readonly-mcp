#!/usr/bin/env bash
# Create or reset a least-privileged, read-only PostgreSQL login for postgres-readonly-mcp.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: create-reader-role.sh [options] --password-file FILE CONNECTION READER_ROLE

Creates a login role that can only SELECT. The script generates a random password,
hashes it on this machine (SCRAM-SHA-256, like psql's \password), and sends only the
hash to the server. The password goes to FILE (mode 600). Nothing secret is printed.

CONNECTION   key=value libpq connection string or service=NAME for an admin role,
             without a password. Give the admin password with PGPASSWORD, ~/.pgpass,
             or a service file.
READER_ROLE  name of the role to create.

Options:
  --password-file FILE   new file for the generated password (required; must not exist)
  --schema NAME          schema to grant SELECT on; repeat for more (default: public)
  --future-tables        also grant SELECT on tables that --owner creates later
  --owner ROLE           owner for --future-tables (default: the admin role)
  --statement-timeout T  statement_timeout for the reader (default: 10s)
  --reset                if READER_ROLE exists, set a new password and reapply grants
  -h, --help             show this help

Example:
  PGPASSWORD=... scripts/create-reader-role.sh --password-file ~/.postgres-readonly/app.pw \
    'host=127.0.0.1 port=15432 dbname=app user=app_admin' app_reader

Requires psql 15+ and Node.js. Run it yourself, not through the MCP server.
PUBLIC privileges, executable functions, and other owners' default privileges
still apply: audit them separately (README, "Security boundaries").
EOF
}

die() { printf '%s\n' "$*" >&2; exit 1; }

schemas=() future=off owner='' timeout=10s reset=off pwfile=''
while (($#)); do
  case $1 in
    -h|--help) usage; exit 0 ;;
    --password-file) pwfile=${2:?--password-file needs a value}; shift 2 ;;
    --schema) schemas+=("${2:?--schema needs a value}"); shift 2 ;;
    --future-tables) future=on; shift ;;
    --owner) owner=${2:?--owner needs a value}; shift 2 ;;
    --statement-timeout) timeout=${2:?--statement-timeout needs a value}; shift 2 ;;
    --reset) reset=on; shift ;;
    --) shift; break ;;
    -*) usage >&2; exit 2 ;;
    *) break ;;
  esac
done
(($# == 2)) && [[ -n $1 && -n $2 && -n $pwfile ]] || { usage >&2; exit 2; }
conn=$1 reader=$2
((${#schemas[@]})) || schemas=(public)
[[ $conn != postgres://* && $conn != postgresql://* ]] || die "Use a key=value connection string, not a URI."
[[ ! -e $pwfile ]] || die "$pwfile already exists; choose a new file."

psql=${PSQL:-}
if [[ -z $psql ]]; then
  psql=$(command -v psql || true)
  [[ -n $psql || ! -x /opt/homebrew/opt/libpq/bin/psql ]] || psql=/opt/homebrew/opt/libpq/bin/psql
fi
[[ -n $psql ]] || die "psql not found. Install PostgreSQL client tools or set PSQL."
major=$("$psql" --version | sed -E 's/[^0-9]*([0-9]+).*/\1/')
((major >= 15)) || die "psql 15+ is required (found $major)."
command -v node >/dev/null || die "Node.js is required."

admin() { "$psql" -X -q -At --dbname="$conn" --set=ON_ERROR_STOP=1 --set=reader="$reader" "$@"; }

exists=$(admin <<<"SELECT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'reader');")
[[ $exists == f || $reset == on ]] || die "Role $reader already exists. Use --reset to give it a new password and reapply grants."
[[ $exists == t ]] && alter=on || alter=off

# 32 random bytes as base64url: 43 characters, 256 bits.
READER_PW=$(node -e 'process.stdout.write(require("crypto").randomBytes(32).toString("base64url"))')
export READER_PW
READER_VERIFIER=$(node -e '
const c = require("crypto"), it = 4096, salt = c.randomBytes(16);
const salted = c.pbkdf2Sync(process.env.READER_PW, salt, it, 32, "sha256");
const hmac = (k, m) => c.createHmac("sha256", k).update(m).digest();
const stored = c.createHash("sha256").update(hmac(salted, "Client Key")).digest();
const b = (x) => x.toString("base64");
process.stdout.write(`SCRAM-SHA-256$${it}:${b(salt)}$${b(stored)}:${b(hmac(salted, "Server Key"))}`);
')
READER_SCHEMAS=$(node -e 'process.stdout.write(JSON.stringify(process.argv.slice(1)))' "${schemas[@]}")
export READER_VERIFIER READER_SCHEMAS

(umask 077; set -o noclobber; printf '%s\n' "$READER_PW" > "$pwfile")

if ! admin --set=alter="$alter" --set=future="$future" --set=owner="$owner" --set=timeout="$timeout" <<'SQL'
\getenv verifier READER_VERIFIER
\getenv schemas READER_SCHEMAS
SELECT current_database() AS database,
       COALESCE(NULLIF(:'owner', ''), current_user) AS owner \gset
BEGIN;
\if :alter
ALTER ROLE :"reader" LOGIN PASSWORD :'verifier'
  NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS;
\else
CREATE ROLE :"reader" LOGIN PASSWORD :'verifier'
  NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS;
\endif
GRANT CONNECT ON DATABASE :"database" TO :"reader";
SELECT format('GRANT USAGE ON SCHEMA %I TO %I', s, :'reader'),
       format('GRANT SELECT ON ALL TABLES IN SCHEMA %I TO %I', s, :'reader')
  FROM json_array_elements_text(:'schemas'::json) AS s \gexec
\if :future
SELECT format('ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA %I GRANT SELECT ON TABLES TO %I',
              :'owner', s, :'reader')
  FROM json_array_elements_text(:'schemas'::json) AS s \gexec
\endif
ALTER ROLE :"reader" SET default_transaction_read_only = on;
ALTER ROLE :"reader" SET statement_timeout = :'timeout';
COMMIT;
SQL
then
  rm -f "$pwfile"
  die "No changes made."
fi

# Log in as the reader (a later user= overrides the admin's) to prove it works.
check=$(PGPASSWORD=$READER_PW "$psql" -X -At --dbname="$conn user=$reader" \
  -c 'SHOW default_transaction_read_only' 2>/dev/null || true)
[[ $check == on ]] || die "Role $reader is set up, but its login check failed. Password kept in $pwfile."

printf 'Role %s is ready and read-only. Password written to %s.\n' "$reader" "$pwfile"
