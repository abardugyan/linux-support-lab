#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
if ! command -v initdb >/dev/null; then
    export PATH="$(pg_config --bindir):$PATH"
fi
for tool in initdb pg_ctl psql pg_isready python3 curl; do
    command -v "$tool" >/dev/null || { echo "Missing: $tool"; exit 1; }
done
unset PGHOSTADDR PGSERVICE PGOPTIONS
export PGHOST=$(mktemp -d /tmp/queue-lab.XXXXXXXX)
export PGDATABASE=postgres PGUSER=$(id -un) PGPORT=55432 PGCONNECT_TIMEOUT=2
export LAB_PORT=${LAB_PORT:-18080}
base="http://127.0.0.1:$LAB_PORT"
cp api.py queue.sql "$PGHOST/"
cd "$PGHOST"
api_pid=""
stop_api() {
    if [[ -n "$api_pid" ]]; then
        kill "$api_pid" 2>/dev/null || true
        wait "$api_pid" || true
        api_pid=""
    fi
}
cleanup() {
    stop_api
    if [[ -f db/postmaster.pid ]]; then
        pg_ctl -D db -m fast -w stop >/dev/null || return 1
    fi
    if [[ "$PGHOST" == /tmp/queue-lab.???????? ]]; then
        rm -rf -- "$PGHOST"
    fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM
initdb -D db --auth-local=peer --auth-host=reject --locale=C -E UTF8 >/dev/null
echo "listen_addresses = ''" >> db/postgresql.conf
start_db() {
    pg_ctl -D db -o "-k $PGHOST -p $PGPORT" -l postgres.log -w start >/dev/null
}
start_api() {
    python3 api.py >>api.log 2>&1 &
    api_pid=$!
    for _ in {1..50}; do
        kill -0 "$api_pid" || { cat api.log; return 1; }
        if curl --noproxy '*' -fs "$base/live" >/dev/null; then
            return
        fi
        sleep 0.1
    done
    return 1
}
start_db
psql -Xq -v ON_ERROR_STOP=1 <<'SQL'
CREATE TABLE tickets(id integer PRIMARY KEY, priority text, status text);
INSERT INTO tickets VALUES (101,'P1','open'),(102,'P2','closed'),(103,'P3','open');
SQL
start_api
probe() {
    curl --noproxy '*' -s --max-time 5 -w ' HTTP %{http_code}' "$base/$1" || true
}
diagnose() {
    echo "live: $(probe live)"
    echo "ready: $(probe ready)"
    pg_isready || true
    stat -c '%A %a %n' queue.sql
    tail -n 2 api.log
}
check() {
    local actual
    actual=$(probe ready)
    echo "$1 | $actual"
    [[ "$actual" == "$2" ]] || return 1
}
healthy() {
    check "$1" '{"status": "ok"} HTTP 200'
    [[ "$(probe tickets)" == '{"open": 2} HTTP 200' ]]
}
exercise() {
    healthy baseline
    stop_api
    check api-down ' HTTP 000'
    start_api
    healthy api-restored
    pg_ctl -D db -m fast -w stop >/dev/null
    check db-down '{"error": "database_unavailable"} HTTP 503'
    start_db
    healthy db-restored
    chmod 000 queue.sql
    check access-denied '{"error": "query_permission_denied"} HTTP 503'
    chmod 600 queue.sql
    healthy permissions-restored
    echo 'PASS: 3 incidents, 3 recoveries'
}
case "${1:-demo}" in
    demo) exercise ;;
    shell)
        echo "$base | $PGHOST"
        echo 'status | api-down | api-up | db-down | db-up | deny | allow | sql | logs | quit'
        while read -rp 'lab> ' action; do
            case "$action" in
                status) diagnose ;;
                api-down) stop_api ;;
                api-up) [[ -n "$api_pid" ]] || start_api ;;
                db-down) [[ ! -f db/postmaster.pid ]] || pg_ctl -D db -m fast -w stop ;;
                db-up) [[ -f db/postmaster.pid ]] || start_db ;;
                deny) chmod 000 queue.sql ;;
                allow) chmod 600 queue.sql ;;
                sql) psql -X -c "SELECT priority, count(*) FROM tickets WHERE status='open' GROUP BY priority ORDER BY priority" || true ;;
                logs) tail -n 8 api.log postgres.log ;;
                quit) break ;;
                *) echo 'Unknown action' ;;
            esac
        done ;;
    *) echo 'Usage: bash lab.sh [demo|shell]'; exit 2 ;;
esac
