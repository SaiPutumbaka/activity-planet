# Helpers for backup.yml: the dump, the bucket copy and the restore check, shared by the nightly
# backup of production and the restore drill on staging. Sourced by a step that has run
# `supabase link` in the checkout and has SUPABASE_ACCESS_TOKEN and SUPABASE_DB_PASSWORD of that
# project. Every function returns 0 or 1 and prints counts, pass or fail, and names of schema
# objects (tables, policies, functions: all of them are in this public repository). Never a row,
# an address of a file, or a secret: output that could hold one goes to a private file or nowhere.

AP_BUCKETS="avatars chat-images chat-evidence legal-hold"

# What the dump or the bucket copy found that a restore of this very backup would stumble on, a
# line each. The nightly run uploads the backup all the same (a backup with a flaw is better than
# none) and then ends red with these lines, so that the flaw is not found on the day of a restore.
AP_AFTER="${RUNNER_TEMP:-/tmp}/ap-after-upload.txt"

# ap_q <sql that returns one text value starting with APQ:>: prints what follows the marker, from
# the linked project.
ap_q() {
  local out
  out=$(supabase db query --linked "$1" 2> /dev/null) || return 1
  printf '%s' "$out" | grep -o 'APQ:[A-Za-z0-9_=,:.-]*' | head -1 | cut -d: -f2-
}

# Text from its hex form (object names travel as hex, so no name ever meets a shell or a log).
_ap_unhex() { python3 -c 'import binascii, sys; sys.stdout.write(binascii.unhexlify(sys.argv[1]).decode("utf-8"))' "$1"; }

# ap_dump <dir>: roles.sql, schema.sql and data.sql of the linked project. First the row every
# dump carries (private.restore_extras, migration 87) is rewritten from the catalogs, so the
# backup knows the policies, triggers and privileges of this very night.
ap_dump() {
  local dir="$1" kept f n ro left
  : > "$AP_AFTER"
  kept=$(ap_q "select 'APQ:' || coalesce(r ->> 'kept', 'none') || ':' || coalesce(r ->> 'why', '') as v from (select private.restore_extras_refresh() as r) x") || kept=failed
  # A row that is kept is a row of another day: what a migration added since is not in it, and a
  # restore of this backup would bring those objects back open to everyone while its check, which
  # counts against the same old row, says ok. Only a project that was restored and not finished
  # keeps its row, so the run says so twice: here, and in red after the upload.
  case "$kept" in
    false:*) echo "restore notes rewritten (private.restore_extras)" ;;
    true:restored_copy)
      echo "::warning::The restore notes were not rewritten: this project is a restored copy that is not production yet (docs/ops/backup-restore.md, \"Make the new project production\"). The backup carries the notes of the backup it was restored from."
      echo "this project is a restored copy that was never made production, so the backup carries the restore notes of the backup it was restored from: a restore of it would leave open what a migration added since. Finish \"Make the new project production\" in docs/ops/backup-restore.md." >> "$AP_AFTER" ;;
    true:*)
      echo "::warning::The restore notes were not rewritten: private.restore_repair() has work left on this project (select private.restore_check()). The backup carries the notes it had."
      echo "private.restore_repair() has work left on this project (select private.restore_check()), so the backup carries the restore notes it had, not this night's: a restore of it would leave open what a migration added since." >> "$AP_AFTER" ;;
    *) echo "::warning::The restore notes could not be rewritten (private.restore_extras_refresh, migration 87); the backup carries the notes of the last nightly run." ;;
  esac
  supabase db dump --linked --role-only -f "$dir/roles.sql" > /dev/null 2>&1 || { echo "::error::the roles dump failed"; return 1; }
  # With its comment lines: without the switch the CLI deletes every line that starts with "--",
  # and a line inside a function body or a text can start so. (None does today; a backup must
  # not depend on that.) pg_dump's headers and the platform's statements the CLI comments out
  # stay in the file as comments.
  supabase db dump --linked --keep-comments -f "$dir/schema.sql" > /dev/null 2>&1 || { echo "::error::the schema dump failed"; return 1; }
  supabase db dump --linked --data-only --use-copy -f "$dir/data.sql" > /dev/null 2>&1 || { echo "::error::the data dump failed"; return 1; }
  for f in roles schema data; do
    test -s "$dir/$f.sql" || { echo "::error::$f dump is empty"; return 1; }
  done
  # The roles file also holds the platform's own "GRANT SET ON PARAMETER ..." lines, given by the
  # platform's superuser to its own roles. No project's postgres role may repeat them, so the
  # restore stopped at the first one (seen on Dec 23, 2026, in the first rehearsal). They are
  # left out: a new project has them, and none is this repository's.
  n=$(grep -cE '^(GRANT|REVOKE) .* ON PARAMETER ' "$dir/roles.sql" || true)
  sed -i -E 's/^(GRANT|REVOKE) .* ON PARAMETER /-- &/' "$dir/roles.sql"
  # The data file also holds a COPY for platform tables this project's own role may read and
  # not write. A restore runs as that role, and such a COPY stops it even with no rows (seen on
  # Dec 24, 2026, in the third rehearsal: storage.buckets_vectors and storage.vector_indexes,
  # both empty). A new project gives its role the same rights, so what this project's postgres
  # role (the one a restore runs as) may not write is left out of the file; rows lost that way
  # are counted, and warned about.
  ro=$(ap_q "select 'APQ:' || coalesce(string_agg(n.nspname || '.' || c.relname, ',' order by n.nspname, c.relname), '-') as v from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname in ('auth', 'storage') and case when c.relkind in ('r', 'p') then not has_table_privilege('postgres', c.oid, 'insert') else false end") || ro=
  [ -n "$ro" ] || { echo "::error::could not list the platform tables this project's role may not write"; return 1; }
  left=none
  if [ "$ro" != - ]; then
    if ! { left=$(python3 .github/scripts/data-file-fit.py drop "$dir/data.sql" "$dir/data.sql.fit" "$ro" 2>&1) && mv "$dir/data.sql.fit" "$dir/data.sql"; }; then
      echo "::error::could not take the unwritable platform tables out of data.sql: $(printf '%s' "$left" | tail -1 | cut -c1-200)"; return 1
    fi
    if printf '%s' "$left" | grep -qE '\(table, [1-9]'; then
      echo "::warning::data.sql: rows of platform tables that no project role may write are not in the backup: $left"
    fi
  fi
  # What a restore depends on: without this row in the data the repair has nothing to work from.
  grep -q '^COPY "private"."restore_extras" ' "$dir/data.sql" \
    || { echo "::error::data.sql does not hold private.restore_extras (migration 87)"; return 1; }
  # Which schemas' rows the data file holds (names and numbers of tables only).
  echo "Dumps written: $(du -sh "$dir" | cut -f1); roles.sql: $n platform parameter grants left out; data.sql: left out as not writable by a project role: $left; it holds rows of $(grep -o '^COPY "[a-z_0-9]*"' "$dir/data.sql" | sort | uniq -c | awk '{printf "%s%s %s tables", sep, $3, $1; sep = ", "}' | tr -d '"')"
}

# The bodies of this repository's functions as one value, "<how many>:<hash>": each function's
# schema, name, number of arguments and body, hashed, then the hashes in their own order hashed
# again (so the value does not depend on a database's sorting rules). <prefix> is put first.
_ap_bodies_sql() {
  printf '%s' "select '$1' || count(*) || ':' || coalesce(md5(string_agg(x.h, '' order by x.h collate \"C\")), '-') as v from (select md5(n.nspname || '.' || p.proname || '/' || p.pronargs || chr(10) || p.prosrc) as h from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname in ('public', 'private') and not exists (select 1 from pg_depend d where d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')) x"
}

# ap_dump_internal <file>: the schema of auth, storage and realtime as the linked project has it.
# Not part of the backup (the platform owns those schemas); the restore check reads from it the
# triggers and policies this repository put there, to compare them with the repaired copy. Its
# last line is a comment with the count and hash of the function bodies of the source.
ap_dump_internal() {
  local marks
  supabase db dump --linked --schema auth,storage,realtime -f "$1" > /dev/null 2>&1 && test -s "$1" \
    || { echo "::error::the dump of the auth, storage and realtime schemas failed"; return 1; }
  marks=$(ap_q "$(_ap_bodies_sql APQ:)") || marks=
  if [ -n "$marks" ]; then printf '%s\n' "-- APMARK:functions:$marks" >> "$1"; fi
}

# ap_copy_buckets <dir>: every bucket's files as <dir>/<bucket>/<object name>. Storage files are
# not in a database dump. The number of files must be the number of objects the database lists
# (counted before and after, since people keep uploading), and one known object must be where the
# restore guide's upload command expects it. An empty bucket is not an error. <dir>/file-counts.txt
# lists how many files each bucket has here, and how many of them are not named like the litter a
# computer leaves in a folder it shows (the names restore-files.py calls LITTER): the script
# refuses a folder that holds another number of either (a backup that was not unpacked completely,
# or two unpacked into one folder), and the second number is the one a litter file cannot fake.
# The counts go by bytes, one a file, so that a name with a line break in it is one file.
ap_copy_buckets() {
  local dir="$1" b before after got neat first lo hi versions these cur
  mkdir -p "$dir"
  : > "$dir/file-counts.txt"
  # A bucket that keeps older versions of its objects has more than one file a name. The copy
  # below brings the current one only, and restore-files.py refuses a backup whose records show
  # versions. No bucket of this app keeps any; one that is switched to it is said here. The
  # counts below are of current objects (no older version, no deletion kept as a record), so
  # that such a bucket's current files are still backed up and the run ends red after its upload.
  cur="to_jsonb(o) ->> 'archived_at' is null and coalesce(to_jsonb(o) ->> 'is_delete_marker', 'false') <> 'true'"
  # shellcheck disable=SC2086 # one word a bucket
  these=$(printf "'%s', " $AP_BUCKETS)
  versions=$(ap_q "select 'APQ:' || coalesce(string_agg(b.id, ',' order by b.id), '-') as v from storage.buckets b where b.id in (${these%, }) and coalesce(to_jsonb(b) ->> 'versioning_status', 'DISABLED') <> 'DISABLED'") || versions=
  [ -n "$versions" ] || echo "::warning::could not ask whether a bucket keeps older versions of its objects"
  if [ -n "$versions" ] && [ "$versions" != - ]; then
    echo "::warning::These buckets keep older versions of their objects: $versions. The backup holds the current file of each name only."
    echo "these buckets keep older versions of their objects: $versions. The backup holds the current file of each name only, and the restore guide's file step refuses a backup whose records show versions (docs/ops/backup-restore.md, \"What a backup cannot bring back\")." >> "$AP_AFTER"
  fi
  for b in $AP_BUCKETS; do
    before=$(ap_q "select 'APQ:' || count(*) as v from storage.objects o where o.bucket_id = '$b' and $cur and exists (select 1 from storage.buckets where id = '$b')") || before=
    [ -n "$before" ] || { echo "::error::could not count the objects of bucket $b"; return 1; }
    mkdir -p "$dir/$b"
    if [ "$before" = 0 ]; then printf '%s\t0\t0\n' "$b" >> "$dir/file-counts.txt"; echo "bucket $b: empty"; continue; fi
    first=$(ap_q "select 'APQ:' || encode(convert_to(min(o.name), 'utf8'), 'hex') as v from storage.objects o where o.bucket_id = '$b' and $cur") || first=
    # The destination is the parent, which exists: the CLI then writes <dir>/<bucket>/<object name>.
    supabase --experimental storage cp -r "ss:///$b" "$dir" --linked > /dev/null 2>&1 \
      || { echo "::error::could not copy bucket $b"; return 1; }
    after=$(ap_q "select 'APQ:' || count(*) as v from storage.objects o where o.bucket_id = '$b' and $cur") || after=$before
    got=$(find "$dir/$b" -type f -printf x | wc -c | tr -d ' ')
    neat=$(find "$dir/$b" -type f ! -name .DS_Store ! -name Thumbs.db ! -name desktop.ini ! -name '._*' -printf x | wc -c | tr -d ' ')
    lo=$(( before < after ? before : after )); hi=$(( before > after ? before : after ))
    if [ "$got" -lt "$lo" ] || [ "$got" -gt "$hi" ]; then
      echo "::error::bucket $b: $got files copied, the database lists $before (then $after) objects"; return 1
    fi
    if [ -n "$first" ] && [ ! -f "$dir/$b/$(_ap_unhex "$first")" ]; then
      # Still there after the copy? Then the files are not laid out as <bucket>/<object name>.
      if [ "$(ap_q "select 'APQ:' || count(*) as v from storage.objects o where o.bucket_id = '$b' and $cur and encode(convert_to(o.name, 'utf8'), 'hex') = '$first'")" = 1 ]; then
        echo "::error::bucket $b was copied in another layout than <bucket>/<object name>"; return 1
      fi
    fi
    printf '%s\t%s\t%s\n' "$b" "$got" "$neat" >> "$dir/file-counts.txt"
    echo "bucket $b: $got files"
  done
}

# One value from the local copy.
_ap_local() { psql "$AP_LOCAL_URL" --no-psqlrc -At -c "$1" 2> /dev/null; }

# ap_restore_check <backup dir> <internal schema dump of the source>: restores the dump into an
# empty local Supabase stack (like a new project: the platform's own auth, storage and realtime
# schemas, none of ours) with the command of docs/ops/backup-restore.md, the repair and the new
# address inside the same transaction, then proves the copy: private.restore_check(), that the
# nightly job's statement leaves the copy's saved row as the backup made it, the schema
# of the copy dumped again and compared line by line with the source's, the triggers and policies
# in the platform's schemas, the image links, the files uploaded with the guide's command and
# read back, and the statements that make a copy read-only.
ap_restore_check() (
  dir="$1"; internal="$2"; ok=1
  repo="$PWD"
  work="$RUNNER_TEMP/ap-restore"; out="$RUNNER_TEMP/ap-restore.out"; log="$RUNNER_TEMP/ap-restore.log"
  AP_LOCAL_URL="postgresql://postgres:postgres@127.0.0.1:54322/postgres"
  fail() { echo "::error::$1"; ok=0; }
  major=$(grep -m1 -E '^major_version *= *[0-9]+' "$repo/supabase/config.toml" | grep -o '[0-9]*' || true)
  rm -rf "$work"; mkdir -p "$work"; cd "$work" || exit 1
  supabase init > /dev/null 2>&1 || { echo "::error::RESTORE FAIL (supabase init)"; exit 1; }
  [ -z "$major" ] || sed -i -E "s/^major_version *=.*/major_version = $major/" supabase/config.toml
  # Postgres, Auth, Storage, Realtime (it makes realtime.messages) and the gateway (the upload).
  supabase start -x imgproxy,mailpit,postgrest,postgres-meta,studio,edge-runtime,logflare,vector,supavisor --ignore-health-check > /dev/null 2>&1 \
    || { echo "::error::RESTORE FAIL (the empty local stack did not start)"; supabase stop --no-backup > /dev/null 2>&1; exit 1; }
  # Auth, Storage and Realtime make their own tables a little after they start; a new project
  # has them from the start. The data file fills them, so the restore waits until both services
  # answer (their tables are made before that) and Realtime's table is there.
  ready() { [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:54321/$1" || true)" = 200 ]; }
  for _ in $(seq 1 90); do
    if ready auth/v1/health && ready storage/v1/status \
       && [ "$(_ap_local "select to_regclass('auth.users') is not null and to_regclass('storage.objects') is not null and to_regclass('realtime.messages') is not null")" = t ]; then
      break
    fi
    sleep 2
  done
  ready auth/v1/health || echo "::warning::the local Auth service does not answer"
  ready storage/v1/status || echo "::warning::the local Storage service does not answer"
  [ "$(_ap_local "select to_regclass('realtime.messages') is not null")" = t ] \
    || echo "::warning::the local stack has no realtime.messages: the repair cannot make its policy, and the lines below will say so"

  # The hosted platform can be ahead of this CLI's local images: its auth and storage schemas
  # then have a table or a column the local ones lack, and the data file's COPY of it would stop
  # the restore. Those tables are the platform's; a new project is never older than the one a
  # backup came from. So for this check only, the platform's tables in the data file are fitted
  # to what the local stack has and its role may write (data-file-fit.py), and what was left
  # out is named.
  _ap_local "$(python3 "$repo/.github/scripts/data-file-fit.py" sql)" > "$work/local.tsv"
  if skew=$(python3 "$repo/.github/scripts/data-file-fit.py" have "$dir/data.sql" "$work/data.sql" "$work/local.tsv" 2>&1); then
    [ "$skew" = none ] || echo "::notice::The local stack is older than the project (or its role may write less). Left out of this check, in the platform's own schemas: $skew"
  else
    echo "::error::RESTORE FAIL (the data file could not be fitted to the local stack: $(printf '%s' "$skew" | tail -1 | cut -c1-200))"
    supabase stop --no-backup > /dev/null 2>&1
    exit 1
  fi

  # The restore, as the guide runs it: one transaction that ends with the repair and the copy's
  # own address (here the local stack's, so that a moved link can be fetched below).
  if psql "$AP_LOCAL_URL" --no-psqlrc --single-transaction --variable ON_ERROR_STOP=1 --quiet -At \
       --variable ap_url=http://127.0.0.1:54321 \
       --file "$dir/roles.sql" --file "$dir/schema.sql" \
       --command 'SET session_replication_role = replica' --file "$work/data.sql" \
       --file "$repo/.github/scripts/restore-proof.sql" > "$out" 2> "$log"; then
    echo "RESTORE PASS"
  else
    # The file, the line and the text all come from one line, the first ERROR or FATAL, so a
    # NOTICE from an earlier file can never label a data.sql error as schema.sql (whose text is
    # printed). For data.sql the text is hidden, because it can hold a row: only the position
    # and the table whose rows were being loaded are printed, and the text itself when it is
    # one of the few that name nothing but a table or a column.
    errline=$(grep -m1 -E '^psql:[^:]*/(roles|schema|data|restore-proof)\.sql:[0-9]+: (ERROR|FATAL):' "$log" || true)
    where=$(printf '%s' "$errline" | grep -o '\(roles\|schema\|data\|restore-proof\)\.sql:[0-9]*' | head -1 || true)
    msg=$(printf '%s' "$errline" | sed 's/^.*\(ERROR\|FATAL\): *//' | cut -c1-200)
    case "$where" in
      roles.sql:*|schema.sql:*|restore-proof.sql:*) ;;
      data.sql:*)
        tbl=$(head -n "${where#data.sql:}" "$work/data.sql" | grep -a -o '^COPY "[^"]*"\."[^"]*"' | tail -1 | tr -d '"' | cut -d' ' -f2 || true)
        printf '%s' "$msg" | grep -qE '^(relation "[A-Za-z0-9_.]+" does not exist|column "[A-Za-z0-9_]+" of relation "[A-Za-z0-9_]+" does not exist|permission denied for (table|sequence|schema) [A-Za-z0-9_]+)$' \
          || msg="(error text hidden: it can contain row data)"
        msg="while loading ${tbl:-the first table}: $msg" ;;
      *) msg="(error text hidden: it can contain row data)" ;;
    esac
    echo "::error::RESTORE FAIL at ${where:-unknown}: $msg"
    rm -f "$out" "$log"; supabase stop --no-backup > /dev/null 2>&1
    exit 1
  fi
  line() { grep -m1 "^APQ:$1:" "$out" | cut -d: -f3-; }
  before=$(line before); repair=$(line repair); after=$(line after)
  links_old=$(line links_old); moved=$(line moved); links_left=$(line links_left); links_new=$(line links_new)
  rm -f "$out" "$log"
  echo "as restored, before the repair: $(printf '%s' "$before" | jq -r '"\(.anon_functions) of \(.functions) functions in public open to anonymous callers (\(.anon_definer) run with their owner'"'"'s rights), \(.user_functions) to signed-in users; \(.anon_write) of \(.tables) tables writable by anonymous callers at table level, \(.user_write) by signed-in users; the check names \(.problems) problems"')"
  echo "the repair: $(printf '%s' "$repair" | jq -c '.')"
  echo "after the repair: $(printf '%s' "$after" | jq -r '"\(.anon_functions) of \(.functions) functions open to anonymous callers (\(.anon_definer) with their owner'"'"'s rights), \(.user_functions) to signed-in users; \(.anon_write) tables writable by anonymous callers at table level, \(.user_write) by signed-in users"')"
  [ "$(printf '%s' "$repair" | jq -r '(.not_made | length) + (.secrets_failed | length) + (if .history_error == null then 0 else 1 end)')" = 0 ] \
    || fail "REPAIR FAIL: something could not be made (see the line above)"

  # 1. The copy's own account of itself.
  check=$(_ap_local "select private.restore_check()")
  if [ "$(printf '%s' "$check" | jq -r '.ok')" = true ]; then
    echo "RESTORE CHECK PASS; left for a person: $(printf '%s' "$check" | jq -c '.notes')"
  else
    fail "RESTORE CHECK FAIL: $(printf '%s' "$check" | jq -c '.problems' | cut -c1-1500)"
  fi
  # The copy keeps the row its backup made. The statement its own nightly job runs must change
  # nothing here: a row rewritten from the copy would make the check above compare the copy with
  # itself, and what a restore lost and no repair makes would be forgotten within a day.
  made=$(_ap_local "select made_at from private.restore_extras where id = 1" || true)
  held=$(_ap_local "select concat_ws(':', r ->> 'kept', r ->> 'why') from (select private.restore_extras_refresh() as r) x" || true)
  if [ "$held" = "true:restored_copy" ] && [ -n "$made" ] \
     && [ "$(_ap_local "select made_at from private.restore_extras where id = 1" || true)" = "$made" ]; then
    echo "RECORD KEPT PASS: the nightly job's statement leaves the copy's saved row as the backup made it"
  else
    fail "RECORD KEPT FAIL: on the copy the nightly job's statement answered ${held:-nothing}"
  fi

  # 2. The schema of the copy, dumped the same way, against the source's: every table, column,
  #    default, constraint, index, function, policy, trigger, comment and privilege of our own
  #    schemas, line for line in any order (schema-same.py says what it passes over: blank and
  #    comment lines, and the brackets PostgreSQL itself drops from an AND inside an AND).
  if supabase db dump --local --keep-comments -f "$work/schema-copy.sql" > /dev/null 2>&1 && test -s "$work/schema-copy.sql"; then
    if d=$(python3 "$repo/.github/scripts/schema-same.py" "$dir/schema.sql" "$work/schema-copy.sql" 2>&1); then
      printf '%s\n' "$d" | cut -c1-1500
    else
      fail "$(printf '%s\n' "$d" | head -1 | cut -c1-300)"
      printf '%s\n' "$d" | tail -n +2 | head -24 | cut -c1-1500
    fi
  else
    fail "SCHEMA not compared: the copy could not be dumped"
  fi
  #    And the bodies of the functions, byte for byte: the lines above cannot tell a comment
  #    line or a blank line inside a body from one outside.
  mark=$(grep -m1 '^-- APMARK:functions:' "$internal" 2> /dev/null | cut -d: -f3- || true)
  have=$(_ap_local "$(_ap_bodies_sql '')" || true)
  if [ -z "$mark" ]; then
    fail "FUNCTION BODIES not compared: the source's were not counted"
  elif [ "$mark" = "$have" ]; then
    echo "FUNCTION BODIES SAME (${mark%%:*})"
  else
    fail "FUNCTION BODIES DIFFERENT: ${mark%%:*} functions in the source, ${have%%:*} in the copy, or a body that reads differently"
  fi

  # 3. What this repository put into the platform's schemas: its triggers there and the policies.
  ours() { grep -E '^CREATE (OR REPLACE )?(POLICY ".*|TRIGGER ".* EXECUTE FUNCTION "(public|private)"\.)' "$1" | LC_ALL=C sort || true; }
  if [ ! -s "$internal" ]; then
    fail "TRIGGERS AND POLICIES not compared: the source's platform schemas were not dumped"
  elif supabase db dump --local --schema auth,storage,realtime -f "$work/internal-copy.sql" > /dev/null 2>&1 && test -s "$work/internal-copy.sql"; then
    d=$(diff <(ours "$internal") <(ours "$work/internal-copy.sql") | grep -E '^[<>]' || true)
    n=$(ours "$internal" | grep -c . || true)
    if [ -z "$d" ] && [ "$n" -gt 0 ]; then
      echo "TRIGGERS AND POLICIES IN auth, storage, realtime SAME ($n)"
    else
      fail "TRIGGERS AND POLICIES IN auth, storage, realtime DIFFERENT ($n in the source; < the source, > the copy)"
      printf '%s\n' "$d" | head -20 | cut -c1-220
    fi
  else
    fail "TRIGGERS AND POLICIES not compared: the copy's platform schemas could not be dumped"
  fi

  # 4. The copy's own address, given inside the restore's transaction: stored image links moved
  #    with it and none is left behind. (Links in the three columns the database guards must all
  #    move or be cleared; a hub, chapter or coach photo link stays only when its image was
  #    refused. The covers of events and series take https links only, so under the local
  #    stack's http address they are cleared and counted, not moved; the SQL test moves them.)
  was=$(printf '%s' "$links_old" | jq -r '.guarded + .others' 2> /dev/null || true)
  left=$(printf '%s' "$links_left" | jq -r '.guarded' 2> /dev/null || true)
  kept=$(printf '%s' "$links_left" | jq -r '.others' 2> /dev/null || true)
  now=$(printf '%s' "$links_new" | jq -r '.guarded + .others' 2> /dev/null || true)
  if [ -n "$now" ] && [ "$left" = 0 ] && [ "$(printf '%s' "$moved" | jq -r '.moved' 2> /dev/null || true)" = "$now" ] \
     && [ "$(_ap_local "select public.project_url()")" = "http://127.0.0.1:54321" ]; then
    echo "ADDRESS CHANGE PASS: $was links under the old address, $now moved, $kept kept (refused images), cleared $(printf '%s' "$moved" | jq -c 'del(.moved)')"
  else
    fail "ADDRESS CHANGE FAIL: ${was:-?} links before, ${left:-?} left in guarded columns, ${now:-?} under the new address, result $(printf '%s' "$moved" | cut -c1-200)"
  fi

  # 5. The files, with the guide's command (restore-files.py: every file goes up with the type
  #    and the cache setting its row in the backup's data file holds). The copy's
  #    storage.objects rows came with the data; the upload must fill exactly those and leave
  #    what each row says about its file as the source had it (type, size, cache setting, and
  #    who uploaded it; the upload writes the row again). A file read back through the public
  #    address must be the file that was backed up.
  for _ in $(seq 1 30); do
    [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:54321/storage/v1/status || true)" = 200 ] && break
    sleep 2
  done
  _ap_local "create table private.ap_objects_before as select o.bucket_id, o.name, to_jsonb(o) ->> 'owner' as owner, to_jsonb(o) ->> 'owner_id' as owner_id, o.metadata ->> 'mimetype' as type, o.metadata ->> 'size' as size, o.metadata ->> 'cacheControl' as cache from storage.objects o" > /dev/null \
    || fail "FILES: the copy's object records could not be noted before the upload"
  t0=$(_ap_local "select now()")
  # Its links go to a folder of the check's own: $dir is what a backup run encrypts next.
  mkdir -p "$work/files" "$work/odd-files"
  if placed=$(python3 "$repo/.github/scripts/restore-files.py" --buckets "${AP_BUCKETS// /,}" --work "$work/files" "$dir" "$AP_LOCAL_URL" --local 2> /dev/null); then
    printf '%s\n' "$placed"
    # A file uploaded or removed while the backup was being made shows here; the same counts on
    # every run would mean the names of files and records do not meet.
    case "$placed" in
      *"have no file"* | *"have no record"*) echo "::warning::FILES: the backup's files and the data file's records are not the same set (the FILES lines)" ;;
    esac
    # The copy got its rows from this very data file a moment ago: each row of the one is a row
    # of the other.
    case "$placed" in
      *"no longer in the copy"* | *"not in the backup's data file"*) fail "FILES: the copy's object records are not the ones of the backup's data file (the FILES lines)" ;;
    esac
    # A second run is what the guide asks for after an upload that stopped. By then the copy's
    # rows are the ones the first upload wrote, and no witness of what the backup said: here one
    # of them is given another cache setting first. The second run must read the backup's data
    # file again, put that file back as recorded (the comparison below sees it) and say the
    # same; a script that went by the copy's rows would send the file as a group of its own.
    between="with nothing to change in between: no file was placed"
    if [ "$(_ap_local "select count(*) from storage.objects where updated_at >= '$t0'" || true)" != 0 ]; then
      between="after a record of the copy was changed in between"
      [ "$(_ap_local "update storage.objects set metadata = jsonb_set(metadata, '{cacheControl}', to_jsonb('max-age=1'::text)) where id = (select o.id from storage.objects o where o.updated_at >= '$t0' order by o.bucket_id, o.name limit 1) returning 1" | head -1 || true)" = 1 ] \
        || fail "FILES: a record of the copy could not be changed before the second run"
    fi
    again=$(python3 "$repo/.github/scripts/restore-files.py" --buckets "${AP_BUCKETS// /,}" --work "$work/files" "$dir" "$AP_LOCAL_URL" --local 2> /dev/null) || true
    if [ "$again" = "$placed" ]; then
      echo "FILES: a second run says the same, $between"
    else
      printf '%s\n' "$again" | cut -c1-300
      fail "FILES: a second run does not say what the first did (the lines above)"
    fi
  else
    printf '%s\n' "$placed" | cut -c1-300
    fail "FILES: not every file was placed (the lines above)"
  fi
  # Of the objects the upload wrote: how many the data file had a record of, and on how many of
  # those the type, the size, the uploader or the cache setting now reads differently.
  same=$(_ap_local "select count(*) || ' ' || count(*) filter (where b.type is distinct from o.metadata ->> 'mimetype') || ' ' || count(*) filter (where b.size is distinct from o.metadata ->> 'size') || ' ' || count(*) filter (where b.owner is distinct from to_jsonb(o) ->> 'owner' or b.owner_id is distinct from to_jsonb(o) ->> 'owner_id') || ' ' || count(*) filter (where b.cache is distinct from o.metadata ->> 'cacheControl') || ' ' || (select count(*) from storage.objects n where n.updated_at >= '$t0') from private.ap_objects_before b join storage.objects o on o.bucket_id = b.bucket_id and o.name = b.name where o.updated_at >= '$t0'" || true)
  read -r known d_type d_size d_owner d_cache wrote <<< "${same:-? ? ? ? ? ?}"
  if [ "$known" = "$wrote" ] && [ "$d_type" = 0 ] && [ "$d_size" = 0 ] && [ "$d_owner" = 0 ] && [ "$d_cache" = 0 ]; then
    echo "FILES: the $known objects written are the ones the data file lists; type, size, uploader and cache setting of each as recorded"
  else
    fail "FILES: $wrote objects written, $known of them in the data file's records; the upload changed the type of $d_type, the size of $d_size, the uploader of $d_owner, the cache setting of $d_cache"
  fi
  # A file whose bytes are not what its record says (a signed-in member can store one through
  # the API): it goes back under its recorded type, where the CLI alone, which sends the type it
  # reads from the bytes, is refused by a bucket that takes JPEG only and stops there.
  odd="$work/odd/storage/chat-images/ap-restore-check"; mkdir -p "$odd"
  printf '\x89PNG\r\n\x1a\n%s' "not what its record says" > "$odd/odd.jpg"
  size=$(wc -c < "$odd/odd.jpg" | tr -d ' ')
  # Its row goes into the copy and, from there, into a data file of this case's own, in the form
  # a dump has it: "a backup" of one file.
  if _ap_local "insert into storage.objects (bucket_id, name, metadata) values ('chat-images', 'ap-restore-check/odd.jpg', jsonb_build_object('mimetype', 'image/jpeg', 'size', $size, 'cacheControl', 'no-cache'))" > /dev/null \
     && row=$(_ap_local "\\copy (select o.bucket_id, o.name, to_jsonb(o) ->> 'owner_id', o.metadata from storage.objects o where o.bucket_id = 'chat-images' and o.name = 'ap-restore-check/odd.jpg') to stdout") \
     && [ -n "$row" ] && printf 'COPY "storage"."objects" ("bucket_id", "name", "owner_id", "metadata") FROM stdin;\n%s\n\\.\n' "$row" > "$work/odd/data.sql"; then
    # The control: the CLI alone must be refused, and for the type. Its words name this test file
    # only and are not shown.
    alone=accepted
    said=$(supabase --experimental storage cp "$odd/odd.jpg" ss:///chat-images/ap-restore-check/alone.jpg --local 2>&1) || {
      case "$said" in *[Mm]ime* | *"not supported"*) alone=refused ;; *) alone="failed another way" ;; esac
    }
    t1=$(_ap_local "select clock_timestamp()")
    python3 "$repo/.github/scripts/restore-files.py" --buckets chat-images --work "$work/odd-files" "$work/odd" "$AP_LOCAL_URL" --local > /dev/null 2>&1 || true
    got=$(_ap_local "select concat_ws(' ', metadata ->> 'mimetype', metadata ->> 'cacheControl', metadata ->> 'size', (updated_at >= '$t1')::text) from storage.objects where bucket_id = 'chat-images' and name = 'ap-restore-check/odd.jpg'" || true)
    if [ "$got" != "image/jpeg no-cache $size true" ]; then
      fail "FILES: a file stored as a type its bytes are not did not go back as recorded (the CLI alone: $alone)"
    elif [ "$alone" = accepted ]; then
      fail "FILES: the copy's bucket took a file of a type it does not allow: the bucket's allowed types did not come back"
    else
      echo "FILES: a file stored as a type its bytes are not goes back as recorded (the CLI alone: $alone)"
      [ "$alone" = refused ] || echo "::warning::FILES: the CLI alone was not refused for the file's type but failed another way, so that half of the case proves nothing this time"
    fi
  else
    echo "::warning::FILES: the case of a file stored as a type its bytes are not could not be set up in the local stack; not tested"
  fi
  # A record that is deleted in the copy in the moment before its file goes up (a member removes
  # a photo while the files are being placed). An upload cannot be told to write only where a
  # record is, so that file is stored again. The script must see it by the record itself (another
  # id, made since the run began, no uploader), say so, list it, send no such file on a second
  # run, and be done once the file is out of the bucket again. The second run gets no list: a run
  # that was stopped leaves none, and the record's id, which is not the one the data file has,
  # must be enough. "A backup" of two files of this case's own; the delete comes from a stand-in
  # in front of the CLI, which then runs the real one.
  cas="$work/again"; mkdir -p "$cas/storage/chat-images/ap-restore-check" "$work/again-files" "$work/wrap"
  printf '\xff\xd8\xff\xe0%s' "a file whose record goes" > "$cas/storage/chat-images/ap-restore-check/again.jpg"
  printf '\xff\xd8\xff\xe0%s' "a file whose record stays" > "$cas/storage/chat-images/ap-restore-check/stays.jpg"
  size_a=$(wc -c < "$cas/storage/chat-images/ap-restore-check/again.jpg" | tr -d ' '); size_s=$(wc -c < "$cas/storage/chat-images/ap-restore-check/stays.jpg" | tr -d ' ')
  cat > "$work/wrap/supabase" << 'WRAP'
#!/usr/bin/env bash
# For one run of restore-files.py: before the upload of a folder that holds again.jpg, that file's
# record is deleted (the platform guards the table against a plain delete: the setting lifts it).
if [ "${3:-}" = cp ] && [ -f "${5:-}/ap-restore-check/again.jpg" ]; then
  psql "$AP_LOCAL_URL" --no-psqlrc -q -c "begin; set local storage.allow_delete_query = 'true'; delete from storage.objects where bucket_id = 'chat-images' and name = 'ap-restore-check/again.jpg'; commit" > /dev/null 2>&1 || true
fi
exec "$AP_REAL_CLI" "$@"
WRAP
  chmod +x "$work/wrap/supabase"
  about_again() { _ap_local "select concat_ws(' ', o.id, o.updated_at, (to_jsonb(o) ->> 'owner_id' is null and to_jsonb(o) ->> 'owner' is null)::int) from storage.objects o where o.bucket_id = 'chat-images' and o.name = 'ap-restore-check/again.jpg'" || true; }
  again_run() { python3 "$repo/.github/scripts/restore-files.py" --buckets chat-images --work "$work/again-files" "$cas" "$AP_LOCAL_URL" --local 2> /dev/null; }
  if _ap_local "insert into storage.objects (bucket_id, name, metadata) values ('chat-images', 'ap-restore-check/again.jpg', jsonb_build_object('mimetype', 'image/jpeg', 'size', $size_a, 'cacheControl', 'no-cache')), ('chat-images', 'ap-restore-check/stays.jpg', jsonb_build_object('mimetype', 'image/jpeg', 'size', $size_s, 'cacheControl', 'no-cache'))" > /dev/null \
     && rows=$(_ap_local "\\copy (select o.id, o.bucket_id, o.name, to_jsonb(o) ->> 'owner_id', o.metadata from storage.objects o where o.bucket_id = 'chat-images' and o.name in ('ap-restore-check/again.jpg', 'ap-restore-check/stays.jpg') order by o.name) to stdout") \
     && [ "$(printf '%s\n' "$rows" | grep -c . || true)" = 2 ] && printf 'COPY "storage"."objects" ("id", "bucket_id", "name", "owner_id", "metadata") FROM stdin;\n%s\n\\.\n' "$rows" > "$cas/data.sql"; then
    was=$(about_again); real=$(command -v supabase)
    first=$(AP_LOCAL_URL="$AP_LOCAL_URL" AP_REAL_CLI="$real" PATH="$work/wrap:$PATH" again_run) && first_code=0 || first_code=$?
    now=$(about_again); listed=$(cut -f1,2 "$work/again-files/stored-again.txt" 2> /dev/null | tr '\t' ' ' || true); listed_id=$(cut -f3 "$work/again-files/stored-again.txt" 2> /dev/null || true)
    rm -f "$work/again-files/stored-again.txt"
    second=$(again_run) && second_code=0 || second_code=$?
    still=$(about_again); relisted_id=$(cut -f3 "$work/again-files/stored-again.txt" 2> /dev/null || true)
    _ap_local "begin; set local storage.allow_delete_query = 'true'; delete from storage.objects where bucket_id = 'chat-images' and name = 'ap-restore-check/again.jpg'; commit" > /dev/null || true
    third=$(again_run) && third_code=0 || third_code=$?
    said=ok
    case "$first" in *"1 of 1 placed; 1 were stored again although their record was deleted in the copy while this ran"*"FILES: NOT DONE: 1 files are in their bucket although their record was deleted"*) ;; *) said="the first run did not say it" ;; esac
    [ "$first_code" = 1 ] || said="the first run ended with $first_code"
    [ -n "$was" ] && [ -n "$now" ] && [ "${was%% *}" != "${now%% *}" ] && [ "${now##* }" = 1 ] || said="the upload did not make a record of its own, without an uploader"
    [ "$listed" = "chat-images ap-restore-check/again.jpg" ] && [ "$listed_id" = "${now%% *}" ] || said="the file is not listed with its record"
    case "$second" in *"1 that were stored again before this run are still in the bucket"*"FILES: NOT DONE: 1 files are in their bucket"*) ;; *) said="a second run did not say it again" ;; esac
    [ "$second_code" = 1 ] && [ "$still" = "$now" ] || said="a second run sent the file again, or ended with $second_code"
    [ -n "$relisted_id" ] && [ "$relisted_id" = "${now%% *}" ] || said="a second run without the first one's list did not list the file again"
    case "$third" in *"FILES: ALL PLACED (1 files in 1 groups"*"1 records are no longer in the copy"*) ;; *) said="with the file out of the bucket the run was not done" ;; esac
    [ "$third_code" = 0 ] && [ ! -e "$work/again-files/stored-again.txt" ] || said="with the file out of the bucket the run ended with $third_code, or the list stayed"
    if [ "$said" = ok ]; then
      echo "FILES: a file whose record is deleted just before its upload is stored again, and the script says so, lists it, knows it on a second run by its record alone and leaves it, and is done once it is out of the bucket"
    else
      fail "FILES: the case of a record deleted just before its file's upload: $said"
    fi
  else
    echo "::warning::FILES: the case of a record deleted just before its file's upload could not be set up in the local stack; not tested"
  fi
  pre="http://127.0.0.1:54321/storage/v1/object/public/avatars/"
  one=$(_ap_local "select encode(convert_to(o.name, 'utf8'), 'hex') from public.profiles p join storage.objects o on o.bucket_id = 'avatars' and '$pre' || o.name = p.avatar_url order by 1 limit 1")
  if [ -n "$one" ]; then
    name=$(_ap_unhex "$one")
    if [ -f "$dir/storage/avatars/$name" ] \
       && curl -sf --max-time 30 -o "$work/one" "$pre$name" 2> /dev/null \
       && cmp -s "$work/one" "$dir/storage/avatars/$name"; then
      echo "FILES: a moved profile photo link serves the backed-up file"
    else
      fail "FILES: a moved profile photo link does not serve the backed-up file"
    fi
  else
    echo "FILES: no profile photo link to read back"
  fi

  # 6. A copy that is only read (the guide's "Read a backup on your own computer"): the two last
  #    statements of its command leave the copy with no job and an address of its own, so that a
  #    backup of production on somebody's computer is nobody's production and calls nothing.
  #    Here the jobs go first and the copy is then given production's address, as such a backup
  #    has it, to see the statement take it away.
  jobs=$(_ap_local "select count(*) from cron.job" || true)
  _ap_local "select count(cron.unschedule(jobid)) from cron.job" > /dev/null || true
  left=$(_ap_local "select count(*) from cron.job" || true)
  _ap_local "update public.meta set value = 'https://' || (select value from public.meta where key = 'production_ref') || '.supabase.co' where key = 'project_url'" > /dev/null || true
  was=$(_ap_local "select private.is_production()" || true)
  _ap_local "update public.meta set value = 'http://127.0.0.1:54321' where key = 'project_url'" > /dev/null || true
  now=$(_ap_local "select private.is_production()" || true)
  if [ "${jobs:-0}" -gt 0 ] && [ "$left" = 0 ] && [ "$was" = t ] && [ "$now" = f ]; then
    echo "READ-ONLY COPY PASS: its $jobs jobs are unscheduled, and with an address of its own it is not production"
  else
    fail "READ-ONLY COPY FAIL: ${jobs:-?} jobs before and ${left:-?} after; production with production's address: ${was:-?}, with its own: ${now:-?}"
  fi

  supabase stop --no-backup > /dev/null 2>&1 || true
  rm -rf "$work"
  [ "$ok" = 1 ] && echo "RESTORE CHECK: ALL PASS"
  [ "$ok" = 1 ]
)
