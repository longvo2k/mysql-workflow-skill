#!/usr/bin/env bash
# MySQL / MariaDB helper for the mysql-workflow skill.
# Connections come from environment variables, usually the project's .envrc loaded by direnv.
# Everything runs in a read-only session (enforced by the server) unless the command is "write".
set -euo pipefail

# Shells that don't run the direnv hook (scripts, agents, CI) still get the project's .envrc:
# re-run this script once through "direnv exec" when the current folder has an allowed .envrc.
if [[ -z "${WORKFLOW_DIRENV_LOADED:-}" ]] && command -v direnv >/dev/null 2>&1 \
  && [[ "$(direnv status 2>/dev/null)" == *$'\nFound RC allowed 0'* ]]; then
  export WORKFLOW_DIRENV_LOADED=1
  exec direnv exec "$PWD" bash "$0" "$@"
fi

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
die() { echo "error: $*" >&2; exit 1; }

# ---------- connection settings ----------
# Connection "default" reads MYSQL_HOST, MYSQL_PORT, ...; connection "staging" reads MYSQL_STAGING_HOST, ...
conn_prefix() {
  if [[ "$1" == default ]]; then echo "MYSQL_"; else echo "MYSQL_$(tr 'a-z-' 'A-Z_' <<<"$1")_"; fi
}
cv() { local v="$PREFIX$1"; printf '%s' "${!v:-}"; }

urldecode() { local s="${1//+/ }"; printf '%b' "${s//%/\\x}"; }

# scheme://user:pass@host:port/db?k=v  ->  U W H P D Q   (percent-encode special characters in the password)
parse_url() {
  local u="${1#*://}" auth="" hp
  Q=""; if [[ "$u" == *\?* ]]; then Q="${u#*\?}"; u="${u%%\?*}"; fi
  if [[ "$u" == *@* ]]; then auth="${u%@*}"; u="${u##*@}"; fi
  hp="${u%%/*}"; D=""; [[ "$u" == */* ]] && D="$(urldecode "${u#*/}")"
  H="${hp%%:*}"; P=""; [[ "$hp" == *:* ]] && P="${hp#*:}"
  U=""; W=""
  if [[ -n "$auth" ]]; then
    U="$(urldecode "${auth%%:*}")"
    [[ "$auth" == *:* ]] && W="$(urldecode "${auth#*:}")"
  fi
  return 0
}
url_param() { tr '&' '\n' <<<"$Q" | sed -n "s/^$1=//p" | head -1; }

# Connection names that have settings in the environment.
list_conns() {
  env | sed -n -E 's/^MYSQL_(([A-Z0-9_]+)_)?(HOST|URL|DOCKER)=.*/\2/p' | sort -u | while read -r n; do
    if [[ -z "$n" ]]; then echo default; else tr 'A-Z_' 'a-z-' <<<"$n"; fi
  done
}

# ---------- SSH tunnel (MYSQL_SSH=user@bastion) ----------
TUN_SOCK=""; TUN_TARGET=""
close_tunnel() {
  if [[ -n "$TUN_SOCK" ]]; then ssh -S "$TUN_SOCK" -O exit "$TUN_TARGET" >/dev/null 2>&1 || true; rm -f "$TUN_SOCK"; fi
}
# open_tunnel user@bastion remote_host remote_port  -> H=127.0.0.1 P=<local port>
open_tunnel() {
  TUN_TARGET="$1"
  TUN_SOCK="$(mktemp -u "${TMPDIR:-/tmp}/dbwf-ssh.XXXXXX")"
  local lport=$(( 20000 + RANDOM % 30000 ))
  trap close_tunnel EXIT
  ssh -f -N -M -S "$TUN_SOCK" -o ExitOnForwardFailure=yes -o BatchMode=yes -o ConnectTimeout=15 \
    -L "127.0.0.1:$lport:$2:$3" "$TUN_TARGET" </dev/null \
    || die "could not open an SSH tunnel through $TUN_TARGET. Check ${PREFIX}SSH, and that this works: ssh $TUN_TARGET true"
  H=127.0.0.1; P="$lport"
}

# ---------- .envrc hygiene ----------
envrc_check() {
  local dir="$PWD" f=""
  while :; do
    if [[ -f "$dir/.envrc" ]]; then f="$dir/.envrc"; break; fi
    [[ "$dir" == / ]] && break
    dir="$(dirname "$dir")"
  done
  if [[ -z "$f" ]]; then echo ".envrc: none in $PWD or a parent folder"; return 0; fi
  echo ".envrc: $f"
  if git -C "$(dirname "$f")" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    if git -C "$(dirname "$f")" check-ignore -q "$f"; then echo "  ignored by git: yes"
    else echo "  WARNING: $f is in a git repo and NOT ignored. Add .envrc to .gitignore."; fi
  fi
}

# ---------- arguments ----------
CONN="${MYSQL_CONNECTION:-default}"
FMT=""; SQLFILE=""; ARGS=()
while (($#)); do
  case "$1" in
    -c|--conn) CONN="${2:?-c needs a connection name}"; shift 2 ;;
    --conn=*) CONN="${1#*=}"; shift ;;
    -f|--file) SQLFILE="${2:?-f needs a file}"; shift 2 ;;
    --csv|--tsv|--json) FMT="${1#--}"; shift ;;
    --) shift; ARGS+=("$@"); break ;;
    *) ARGS+=("$1"); shift ;;
  esac
done
set -- "${ARGS[@]+"${ARGS[@]}"}"
CMD="${1:-help}"; (($#)) && shift
PREFIX="$(conn_prefix "$CONN")"

# SQL from the arguments, -f FILE, or stdin.
read_sql() {
  if [[ -n "$SQLFILE" ]]; then [[ -f "$SQLFILE" ]] || die "no such file: $SQLFILE"; cat "$SQLFILE"
  elif (($#)); then printf '%s\n' "$*"
  elif [[ ! -t 0 ]]; then cat
  else die "give the SQL as an argument, with -f FILE, or on stdin"; fi
}

# The connection fields: H P U W D, plus SSH_T DOCKER RO.
resolve_common() {
  local url; url="$(cv URL)"
  H=""; P=""; U=""; W=""; D=""; Q=""
  [[ -n "$url" ]] && parse_url "$url"
  local k v
  for k in HOST:H PORT:P USER:U PASSWORD:W DATABASE:D; do
    v="$(cv "${k%%:*}")"; [[ -n "$v" ]] && printf -v "${k#*:}" '%s' "$v"
  done
  SSH_T="$(cv SSH)"; DOCKER="$(cv DOCKER)"; RO="$(cv READONLY)"
  if [[ -z "$H$url$DOCKER" && "$CONN" != default && "$CMD" != setup ]]; then
    die "connection '$CONN' is not configured: set ${PREFIX}HOST, ${PREFIX}URL or ${PREFIX}DOCKER in .envrc, then run: direnv allow"
  fi
  return 0
}

docker_check() {
  command -v docker >/dev/null || die "docker is not installed"
  docker inspect -f '{{.State.Running}}' "$DOCKER" 2>/dev/null | grep -q true || die "container $DOCKER is not running"
}

resolve() {
  resolve_common
  SSL_MODE="$(cv SSL_MODE)"
  return 0
}

WRITE=0
# The password travels as MYSQL_PWD in the environment, never on the command line, so it doesn't show in ps.
setup_env() {
  unset MYSQL_PWD MYSQL_HOST MYSQL_TCP_PORT
  if [[ -n "$SSH_T" && -z "$DOCKER" ]]; then open_tunnel "$SSH_T" "${H:-127.0.0.1}" "${P:-3306}"; fi
  [[ -n "$W" ]] && export MYSQL_PWD="$W"
  return 0
}

# Find the client: mysql, else mariadb; on this machine or inside the container.
find_client() {
  local want="$1" alt="$2" c
  if [[ -n "$DOCKER" ]]; then
    c="$(docker exec "$DOCKER" sh -c "command -v $want || command -v $alt" 2>/dev/null | head -1)"
    [[ -n "$c" ]] || die "no $want client inside container $DOCKER"
    echo "$c"; return 0
  fi
  for c in "$want" "$alt" "/opt/homebrew/opt/mysql-client/bin/$want" "/usr/local/opt/mysql-client/bin/$want"; do
    command -v "$c" >/dev/null 2>&1 && { echo "$c"; return 0; }
  done
  die "$want is not installed. Install it with: brew install mysql-client (or set ${PREFIX}DOCKER to use the client in a container)"
}

conn_args() {
  CA=()
  [[ -n "$H" ]] && CA+=(--host="$H")
  [[ -n "$P" ]] && CA+=(--port="$P")
  [[ -n "$H" && -z "$DOCKER" ]] && CA+=(--protocol=TCP)
  [[ -n "$U" ]] && CA+=(--user="$U")
  [[ -n "$SSL_MODE" ]] && CA+=(--ssl-mode="$SSL_MODE")
  [[ "${1:-}" == mysql ]] && CA+=(--connect-timeout=10)
  return 0
}

# run mysql|mysqldump args...
run() {
  local alt=mariadb; [[ "$1" == mysqldump ]] && alt=mariadb-dump
  local tool="$1" prog; prog="$(find_client "$1" "$alt")"; shift
  conn_args "$tool"
  if [[ -n "$DOCKER" ]]; then
    docker_check
    local e=(); [[ -n "${MYSQL_PWD:-}" ]] && e=(-e MYSQL_PWD)
    docker exec -i "${e[@]+"${e[@]}"}" "$DOCKER" "$prog" "${CA[@]}" "$@"
  else
    "$prog" "${CA[@]}" "$@"
  fi
}

# mysql_run [extra args] < SQL   Read-only session unless WRITE=1.
mysql_run() {
  local o=(--batch --show-warnings)
  case "$FMT" in
    tsv|json) o+=(--raw) ;;
    *) o+=(--table) ;;
  esac
  [[ "$FMT" == json ]] && o+=(--skip-column-names)
  if ((WRITE)); then o+=(--safe-updates)
  else o+=("--init-command=SET SESSION TRANSACTION READ ONLY"); fi
  run mysql "${o[@]}" "$@" ${D:+"$D"}
}

# ---------- setup: ask for each field, then save the connection to ./.envrc ----------
TOOL=mysql-workflow
SETUP_FIELDS=("HOST|Host (when using SSH: the DB host as the bastion sees it)"
  "PORT|Port (empty = 3306)"
  "USER|User"
  "PASSWORD|Password"
  "DATABASE|Database"
  "SSL_MODE|SSL mode (DISABLED, REQUIRED, VERIFY_IDENTITY; empty = default)"
  "SSH|SSH bastion, user@host (empty = no tunnel)"
  "DOCKER|Docker container to run the client in (empty = none)"
  "READONLY|Read-only: refuse the write command")
shq() { local s="${1//\'/\'\\\'\'}"; printf "'%s'" "$s"; }

setup_conn() {
  [[ -t 0 ]] || die "setup asks questions, so run it in a terminal (in Claude Code, type: ! $0 setup)"
  local f="$PWD/.envrc" name="$CONN" input spec key label cur old hint d
  read -rp "Connection name (default = used when no -c is given) [$name]: " input
  name="${input:-$name}"
  [[ "$name" =~ ^[A-Za-z0-9_-]+$ ]] || die "use only letters, digits, - and _ in the name"
  CONN="$name"; PREFIX="$(conn_prefix "$name")"; resolve
  echo "Saving to $f as ${PREFIX}* variables."
  echo "Press Enter to keep what's already in this .envrc, type - to remove a value."
  local out=()
  for spec in "${SETUP_FIELDS[@]}"; do
    key="${spec%%|*}"; label="${spec#*|}"
    old=""; [[ -f "$f" ]] && old="$(grep -E "^export ${PREFIX}$key=" "$f" | tail -1 || true)"
    cur="$(cv "$key")"
    case "$key" in
      PASSWORD)
        hint="not set"; [[ -n "$old" ]] && hint="set, Enter keeps it"
        read -rsp "$label ($hint; hidden; or op://vault/item/field to read it from 1Password): " input; echo >&2 ;;
      READONLY)
        d=n; [[ "$cur" == 1 ]] && d=y
        read -rp "$label y/n [$d]: " input; input="${input:-$d}"
        case "$input" in
          y|Y|yes) out+=("export ${PREFIX}READONLY=1") ;;
          n|N|no) ;;
          *) die "answer y or n" ;;
        esac
        continue ;;
      *) read -rp "$label [$cur]: " input ;;
    esac
    if [[ -z "$input" ]]; then
      [[ -n "$old" ]] && out+=("$old")
    elif [[ "$input" == - ]]; then
      :
    elif [[ "$key" == PASSWORD && "$input" == op://* ]]; then
      out+=("export ${PREFIX}$key=\"\$(op read $(shq "$input"))\"")
    else
      out+=("export ${PREFIX}$key=$(shq "$input")")
    fi
  done
  ((${#out[@]})) || die "nothing entered, nothing saved"

  echo; echo "Lines to save (password hidden):"
  printf '  %s\n' "${out[@]}" | sed -E "s/^(  export ${PREFIX}PASSWORD=)'.*'$/\1'********'/"
  read -rp "Save them to $f? [Y/n] " input
  if [[ "$input" =~ ^[nN] ]]; then echo "Not saved."; return 0; fi

  local tmp; tmp="$(mktemp)"
  if [[ -f "$f" ]]; then
    grep -vE "^export ${PREFIX}(HOST|PORT|USER|PASSWORD|DATABASE|SSLMODE|SSL_MODE|SSH|DOCKER|READONLY)=|^# $TOOL: connection \"$name\"$" "$f" > "$tmp" || true
  else
    printf '# direnv: loaded when you cd into this folder. Never commit this file.\nsource_up_if_exists\n' > "$tmp"
  fi
  { printf '\n# %s: connection "%s"\n' "$TOOL" "$name"; printf '%s\n' "${out[@]}"; } >> "$tmp"
  cat -s "$tmp" > "$f"; rm -f "$tmp"; chmod 600 "$f"
  echo "Saved."

  if git -C "$PWD" rev-parse --is-inside-work-tree >/dev/null 2>&1 && ! git -C "$PWD" check-ignore -q "$f"; then
    read -rp ".envrc is NOT ignored by git. Add it to .gitignore? [Y/n] " input
    if [[ ! "$input" =~ ^[nN] ]]; then
      echo ".envrc" >> "$(git -C "$PWD" rev-parse --show-toplevel)/.gitignore"; echo "Added .envrc to .gitignore."
    fi
  fi
  if command -v direnv >/dev/null 2>&1; then
    direnv allow "$f"
    echo; echo "Testing the connection..."
    env -u WORKFLOW_DIRENV_LOADED direnv exec "$PWD" bash "$0" -c "$name" doctor || echo "The test failed: run setup again to change a value."
  else
    echo "direnv is not installed (brew install direnv), so the values won't load automatically."
  fi
}

usage() {
  cat <<'EOF'
Usage: mysql.sh [-c NAME] [--tsv|--json] <command> [args]

  setup                    ask for each field of a connection and save it to ./.envrc
  conns                    list configured connections (no secrets shown)
  doctor                   check the client, the settings, .envrc and the connection
  databases                list databases with sizes
  tables [PATTERN]         tables and views with sizes and row estimates (PATTERN: users, ord*)
  describe TABLE           columns, indexes and CREATE TABLE (db.table works)
  query SQL | -f FILE      run SQL in a read-only session; the server rejects writes
  explain SQL              EXPLAIN a query
  write SQL | -f FILE      change data (refused when the connection is READONLY=1; uses --safe-updates)
  schema-dump [TABLE...]   mysqldump --no-data
  mysql -- ARGS...         raw mysql client on this connection, read-only session

-c NAME picks a connection (default: $MYSQL_CONNECTION, else "default").
Settings: MYSQL_HOST MYSQL_PORT MYSQL_USER MYSQL_PASSWORD MYSQL_DATABASE MYSQL_SSL_MODE, or MYSQL_URL;
optional MYSQL_SSH (user@bastion), MYSQL_DOCKER (container), MYSQL_READONLY=1.
Named connections use MYSQL_<NAME>_HOST etc. See templates/envrc.example.
EOF
}

sq() { local s="${1//\\/\\\\}"; printf "'%s'" "${s//\'/\'\'}"; }   # quote as an SQL string literal

case "$CMD" in
  help|-h|--help) usage; exit 0 ;;
  setup) setup_conn; exit 0 ;;
  conns)
    names="$(list_conns)"
    [[ -n "$names" ]] || { echo "No MySQL connections configured. Add MYSQL_* variables to .envrc (see $SKILL_DIR/templates/envrc.example)."; exit 0; }
    for n in $names; do
      CONN="$n"; PREFIX="$(conn_prefix "$n")"; resolve
      via=""; [[ -n "$SSH_T" ]] && via=" via ssh $SSH_T"; [[ -n "$DOCKER" ]] && via=" in docker:$DOCKER"
      flags=""; [[ -n "$W" ]] && flags+=" [password set]"; [[ "$RO" == 1 ]] && flags+=" [read-only]"
      printf '%-12s %s@%s:%s/%s%s%s\n' "$n" "${U:-?}" "${H:-local}" "${P:-3306}" "${D:-?}" "$via" "$flags"
    done
    exit 0 ;;
esac

resolve

case "$CMD" in
  doctor)
    envrc_check
    echo "connection: $CONN (variables ${PREFIX}*)"
    if [[ -n "$DOCKER" ]]; then docker_check; echo "  runs inside container: $DOCKER"; fi
    echo "  client: $(find_client mysql mariadb)"
    echo "  host=${H:-local socket} port=${P:-3306} user=${U:-$USER} database=${D:-(none)} ssl-mode=${SSL_MODE:-default} password=$([[ -n "$W" ]] && echo set || echo 'not set')"
    [[ -n "$SSH_T" ]] && echo "  ssh tunnel through: $SSH_T"
    [[ "$RO" == 1 ]] && echo "  writes: blocked (${PREFIX}READONLY=1)"
    setup_env
    FMT="" mysql_run <<'SQL'
SELECT DATABASE() AS `database`, CURRENT_USER() AS `user`, VERSION() AS version, @@session.transaction_read_only AS read_only_session;
SQL
    echo "OK: connected" ;;
  databases)
    setup_env
    mysql_run <<'SQL'
SELECT s.schema_name AS `database`, ROUND(SUM(t.data_length + t.index_length) / 1048576, 1) AS size_mb
FROM information_schema.schemata s LEFT JOIN information_schema.tables t ON t.table_schema = s.schema_name
WHERE s.schema_name NOT IN ('mysql','information_schema','performance_schema','sys')
GROUP BY s.schema_name ORDER BY 1;
SQL
    ;;
  tables)
    pat="${1:-*}"; pat="${pat//\*/%}"
    [[ -n "$D" ]] || die "no database selected: set ${PREFIX}DATABASE"
    setup_env
    mysql_run <<SQL
SELECT table_name AS name, LOWER(REPLACE(table_type, 'BASE ', '')) AS type, engine,
       table_rows AS est_rows, ROUND((data_length + index_length) / 1048576, 1) AS size_mb
FROM information_schema.tables
WHERE table_schema = DATABASE() AND table_name LIKE $(sq "$pat")
ORDER BY table_name;
SQL
    ;;
  describe)
    t="${1:?describe needs a table name}"
    [[ "$t" =~ ^[A-Za-z0-9_$]+(\.[A-Za-z0-9_$]+)?$ ]] || die "unexpected characters in table name: $t"
    qt="$(sed -E 's/([^.]+)/`\1`/g' <<<"$t")"
    setup_env
    FMT="" mysql_run <<SQL
SHOW FULL COLUMNS FROM $qt;
SHOW INDEX FROM $qt;
SQL
    FMT=tsv mysql_run --skip-column-names <<<"SHOW CREATE TABLE $qt;" | cut -f2 | sed 's/\\n/\n/g' ;;
  query|explain|write)
    sql="$(read_sql "$@")"
    [[ -n "${sql//[[:space:]]/}" ]] || die "empty SQL"
    if [[ "$CMD" == write ]]; then
      [[ "$RO" == 1 ]] && die "connection '$CONN' is read-only (${PREFIX}READONLY=1). Writes are blocked."
      WRITE=1
      sql="$(sed -E 's/[[:space:]]+$//' <<<"$sql")"; [[ "$sql" == *\; ]] || sql+=";"
      sql="$sql
SELECT ROW_COUNT() AS rows_affected_by_last_statement;"
    fi
    [[ "$CMD" == explain ]] && sql="EXPLAIN $sql"
    setup_env
    if [[ "$FMT" == json && "$CMD" == query ]]; then
      # Needs MySQL 5.7.22+ or MariaDB 10.5+. Wraps a single SELECT so the rows come back as one JSON array.
      inner="$(sed -e 's/;[[:space:]]*$//' <<<"$sql")"
      # Batch mode prints no header for an empty result, so ask for one row to learn the column names.
      cols="$(FMT=tsv mysql_run <<<"SELECT * FROM ($inner) t LIMIT 1;" | head -1)"
      [[ -n "$cols" ]] || { echo "[]"; exit 0; }
      pairs=""; IFS=$'\t' read -r -a cs <<<"$cols"
      for c in "${cs[@]}"; do pairs+="${pairs:+, }$(sq "$c"), t.\`${c//\`/\`\`}\`"; done
      sql="SELECT COALESCE(JSON_ARRAYAGG(JSON_OBJECT($pairs)), JSON_ARRAY()) FROM ($inner) t;"
    fi
    printf '%s\n' "$sql" | mysql_run
    ;;
  schema-dump)
    [[ -n "$D" ]] || die "schema-dump needs a database: set ${PREFIX}DATABASE"
    setup_env
    run mysqldump --no-data --skip-comments --single-transaction --routines --triggers --skip-lock-tables "$D" "$@" \
      || die "mysqldump failed. A MySQL 8 mysqldump against a MariaDB server can fail; set ${PREFIX}DOCKER to use the server's own client" ;;
  mysql)
    setup_env
    run mysql "--init-command=SET SESSION TRANSACTION READ ONLY" "$@" ${D:+"$D"} ;;
  *) usage >&2; die "unknown command: $CMD" ;;
esac
