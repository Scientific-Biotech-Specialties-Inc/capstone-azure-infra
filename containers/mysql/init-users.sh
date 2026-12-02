#!/bin/sh
set -eu

AUTH_PASS="${AUTH_DB_PASSWORD:-$MYSQL_ROOT_PASSWORD}"
AUTH_PASS_ESCAPED=$(printf '%s' "$AUTH_PASS" | sed "s/'/''/g")

mysql -u root -p"$MYSQL_ROOT_PASSWORD" <<-EOSQL
  CREATE USER IF NOT EXISTS 'auth_user'@'%' IDENTIFIED BY '${AUTH_PASS_ESCAPED}';
  GRANT ALL PRIVILEGES ON \`capstone_auth\`.* TO 'auth_user'@'%';
  FLUSH PRIVILEGES;
EOSQL
