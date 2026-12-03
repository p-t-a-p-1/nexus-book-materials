#!/bin/sh
set -eu
for name in legacy catalog inventory orders saga; do
  psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname postgres <<SQL
CREATE ROLE $name LOGIN PASSWORD '$name';
CREATE DATABASE $name OWNER $name;
SQL
done
