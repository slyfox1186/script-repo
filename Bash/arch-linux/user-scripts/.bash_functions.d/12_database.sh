#!/usr/bin/env bash
# 12_database.sh
# Queries recent memory messages from PostgreSQL.

# POSTGRES DB
# Set SQL_MEM_USER before calling sql_mem to connect as a role other than $USER.
SQL_MEM_DB="phi4nix"

sql_mem() {
    local NUM
    if [[ -z "$1" ]]; then
        read -rp "How many memories do you want to list (default 5): " NUM
    else
        NUM="$1"
    fi
    NUM="${NUM:-5}"

    if [[ ! "$NUM" =~ ^[0-9]+$ ]]; then
        echo "Error: argument must be a positive integer (got: $NUM)" >&2
        return 1
    fi

    psql -U "${SQL_MEM_USER:-$USER}" -d "$SQL_MEM_DB" -c "SELECT * FROM messages ORDER BY created_at DESC LIMIT $NUM;"
}
