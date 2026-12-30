#!/usr/bin/env bash
# Stand up the self-hosted system of record this recipe is driven against: Odoo 18.0
# Community with the OCA manufacture addons (quality control on stock moves and
# manufacturing orders). Safe to re-run: an initialised database is left alone, a database
# this script was creating when it was interrupted is dropped and created again (Odoo
# cannot resume a module load part-way), a database that only lacks modules gets them, and
# the admin password is set only while it is still the one Odoo installs with.
# Odoo 18.0 rather than 19.0 because on the 19.0 OCA branch only quality_control_oca
# exists; the stock and MRP quality modules this recipe reads are 18.0.
# Port 18069 on 127.0.0.1 only. Login admin / gxp-admin, database gxp.
set -euo pipefail
HERE="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"; cd "$HERE"
OCA_COMMIT="957fbe8246f3440aaa04328e4fd2619cc92bf34f"
if [ ! -d oca-manufacture/.git ]; then
  git clone --depth 1 -b 18.0 https://github.com/OCA/manufacture.git oca-manufacture
fi
# pin to the commit the recipe was tested on (a shallow clone fetches it if needed)
if ! ( cd oca-manufacture && { git cat-file -e "$OCA_COMMIT^{commit}" 2>/dev/null || git fetch -q --depth 1 origin "$OCA_COMMIT"; } && git checkout -q "$OCA_COMMIT" ); then
  echo "could not check out the pinned OCA commit $OCA_COMMIT: oca-manufacture is at $(git -C oca-manufacture rev-parse --short HEAD), not the commit this recipe was tested on" >&2
  exit 1
fi
MODULES="mrp,stock,quality_control_oca,quality_control_stock_oca,quality_control_mrp_oca"
sql(){ # database query -> rows; non-zero when the query cannot be answered
  docker compose exec -T db psql -h 127.0.0.1 -U odoo -d "$1" -v ON_ERROR_STOP=1 -tAc "$2"
}

docker compose up -d db
# Over TCP: while the postgres image prepares a new volume it answers on its socket alone.
for _ in $(seq 1 60); do
  sql postgres 'select 1' >/dev/null 2>&1 && break
  sleep 2
done

# What database gxp holds: absent, empty, no-base, partial or initialised. A query that
# fails stops the script: a database that cannot be read is not one to initialise or drop.
unreadable(){ echo "could not read the state of database gxp: stopping without initialising or dropping it" >&2; exit 1; }
read_state(){
  local exists table modules name
  STATE=absent
  exists="$(sql postgres "select count(*) from pg_database where datname='gxp'")" || unreadable
  [ "$exists" != 0 ] || return 0
  STATE=empty
  table="$(sql gxp "select count(*) from pg_class where oid = to_regclass('public.ir_module_module')")" || unreadable
  [ "$table" != 0 ] || return 0
  modules="$(sql gxp "select name, state from ir_module_module")" || unreadable
  # Odoo marks a module installed once it has loaded all of it. base is the first, so until
  # it is marked the database holds nothing but a partial init.
  case "$(sed -n 's/^base|//p' <<<"$modules")" in
    installed|'to upgrade'|'to remove') ;;
    uninstalled|'to install') STATE=no-base; return 0;;
    *) unreadable;;
  esac
  STATE=initialised
  if grep -q '|to install$' <<<"$modules"; then STATE=partial; fi
  for name in ${MODULES//,/ }; do
    grep -qE "^$name\|(installed|to upgrade|to remove)\$" <<<"$modules" || STATE=partial
  done
}
read_state

# Present from the moment this script starts creating database gxp until every module is
# in: a database found part-made beside it holds nothing but that unfinished creation.
CREATING="$HERE/.gxp-init-unfinished"
# A run that lost its terminal can leave the file beside an init that went on to finish.
# Left there, it would mark that database as droppable the day a module is uninstalled.
if [ "$STATE" = initialised ]; then rm -f "$CREATING"; fi

if [ "$STATE" != initialised ]; then
  docker compose stop odoo
  BUSY="$(sql postgres "select count(*) from pg_stat_activity where datname='gxp'")" || unreadable
  if [ "$BUSY" != 0 ]; then
    echo "database gxp is not initialised and something is connected to it, likely an init an earlier run left going." >&2
    echo "Wait for it to finish, or stop its container (docker ps --filter name=odoo-run), then run this again." >&2
    exit 1
  fi
  case "$STATE" in
    no-base) echo "database gxp holds an init that never finished its base module: dropping it and starting again"
             docker compose exec -T db dropdb -h 127.0.0.1 -U odoo gxp;;
    partial) if [ -e "$CREATING" ]; then
               echo "database gxp holds an init of this script's that was interrupted part-way through a module, which Odoo cannot resume: dropping it and starting again"
               docker compose exec -T db dropdb -h 127.0.0.1 -U odoo gxp
             else
               echo "database gxp has modules still to install: finishing them, keeping what it holds"
             fi;;
  esac
  FINISHING="$STATE"
  [ "$STATE" = partial ] && [ ! -e "$CREATING" ] || : > "$CREATING"
  INIT=0
  docker compose run --rm odoo odoo -d gxp -i "$MODULES" --stop-after-init --without-demo=all || INIT=$?
  if [ "$INIT" != 0 ]; then
    if [ "$FINISHING" = partial ] && [ ! -e "$CREATING" ]; then
      echo "Odoo could not finish installing the modules into database gxp as it stands (its error is above)." >&2
      echo "This script did not create that database, so it is kept. If it holds nothing you need, drop it and run this again:" >&2
      echo "  docker compose exec -T db dropdb -h 127.0.0.1 -U odoo gxp" >&2
    fi
    exit "$INIT"
  fi
  read_state
  if [ "$STATE" != initialised ]; then
    echo "the init ended before every module was installed: run this again to finish it" >&2
    exit 1
  fi
  rm -f "$CREATING"
fi

# Every run, so an init whose password step never ran gets it. A password other than the
# one Odoo installs with is the recipe's or one the operator chose, and is kept.
docker compose run --rm -T odoo odoo shell -d gxp --no-http <<'PY'
user = env.ref('base.user_admin')
env.cr.execute('SELECT password FROM res_users WHERE id = %s', [user.id])
stored = env.cr.fetchone()[0]
if stored and user._crypt_context().verify('admin', stored):
    user.password = 'gxp-admin'
    env.cr.commit()
    print('admin password set')
else:
    print('admin password already set, kept as it is')
PY
docker compose up -d odoo
for _ in $(seq 1 60); do
  curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:18069/web/login | grep -q 200 && { echo "odoo up on http://127.0.0.1:18069 (db gxp)"; exit 0; }
  sleep 2
done
echo "odoo did not come up"; exit 1
