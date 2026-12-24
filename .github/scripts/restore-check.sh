# Helpers for backup.yml: the dump, the bucket copy and the restore check, shared by the nightly
# backup of production and the restore drill on staging. Sourced by a step that has run
# `supabase link` in the checkout and has SUPABASE_ACCESS_TOKEN and SUPABASE_DB_PASSWORD of that
# project. Every function returns 0 or 1 and prints counts, pass or fail, and names of schema
# objects (tables, policies, functions: all of them are in this public repository). Never a row,
# an address of a file, or a secret: output that could hold one goes to a private file or nowhere.

AP_BUCKETS="avatars chat-images chat-evidence legal-hold"

# The cache setting the files of a bucket were stored with: one year for the public profile and
# coach photos (apps/app/src/lib/avatar.ts), none for the evidence copies the image guard writes
# (supabase/functions/image-guard sends no Cache-Control), the platform's hour for the rest. The
# upload command of the restore guide repeats these three values (docs/ops/backup-restore.md,
# step 6); the check uploads with them and says when a file was stored with another one.
ap_cache_control() {
  case "$1" in
    avatars) echo "max-age=31536000" ;;
    chat-evidence) echo "no-cache" ;;
    *) echo "max-age=3600" ;;
  esac
}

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
  kept=$(ap_q "select 'APQ:' || coalesce(private.restore_extras_refresh() ->> 'kept', 'none') as v") || kept=failed
  case "$kept" in
    false) echo "restore notes rewritten (private.restore_extras)" ;;
    true) echo "::warning::The restore notes were not rewritten: private.restore_repair() has work left on this project (select private.restore_check()). The backup carries the notes it had." ;;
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
# restore guide's upload command expects it. An empty bucket is not an error.
ap_copy_buckets() {
  local dir="$1" b before after got first lo hi
  mkdir -p "$dir"
  for b in $AP_BUCKETS; do
    before=$(ap_q "select 'APQ:' || count(*) as v from storage.objects where bucket_id = '$b' and exists (select 1 from storage.buckets where id = '$b')") || before=
    [ -n "$before" ] || { echo "::error::could not count the objects of bucket $b"; return 1; }
    mkdir -p "$dir/$b"
    if [ "$before" = 0 ]; then echo "bucket $b: empty"; continue; fi
    first=$(ap_q "select 'APQ:' || encode(convert_to(min(name), 'utf8'), 'hex') as v from storage.objects where bucket_id = '$b'") || first=
    # The destination is the parent, which exists: the CLI then writes <dir>/<bucket>/<object name>.
    supabase --experimental storage cp -r "ss:///$b" "$dir" --linked > /dev/null 2>&1 \
      || { echo "::error::could not copy bucket $b"; return 1; }
    after=$(ap_q "select 'APQ:' || count(*) as v from storage.objects where bucket_id = '$b'") || after=$before
    got=$(find "$dir/$b" -type f | wc -l)
    lo=$(( before < after ? before : after )); hi=$(( before > after ? before : after ))
    if [ "$got" -lt "$lo" ] || [ "$got" -gt "$hi" ]; then
      echo "::error::bucket $b: $got files copied, the database lists $before (then $after) objects"; return 1
    fi
    if [ -n "$first" ] && [ ! -f "$dir/$b/$(_ap_unhex "$first")" ]; then
      # Still there after the copy? Then the files are not laid out as <bucket>/<object name>.
      if [ "$(ap_q "select 'APQ:' || count(*) as v from storage.objects where bucket_id = '$b' and encode(convert_to(name, 'utf8'), 'hex') = '$first'")" = 1 ]; then
        echo "::error::bucket $b was copied in another layout than <bucket>/<object name>"; return 1
      fi
    fi
    echo "bucket $b: $got files"
  done
}

# One value from the local copy.
_ap_local() { psql "$AP_LOCAL_URL" --no-psqlrc -At -c "$1" 2> /dev/null; }

# ap_restore_check <backup dir> <internal schema dump of the source>: restores the dump into an
# empty local Supabase stack (like a new project: the platform's own auth, storage and realtime
# schemas, none of ours) with the command of docs/ops/backup-restore.md, the repair and the new
# address inside the same transaction, then proves the copy: private.restore_check(), the schema
# of the copy dumped again and compared line by line with the source's, the triggers and policies
# in the platform's schemas, the image links, and the files uploaded with the guide's command and
# read back.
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
    || echo "::warning::the local stack has no realtime.messages: its policy is not part of this check"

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

  # 5. The files, with the guide's upload command. The copy's storage.objects rows came with the
  #    data; the upload must fill exactly those (no new object names) and leave what each row
  #    says about its file as the source had it (the type it is served as, its size, and who
  #    uploaded it; the upload writes the row again). A file read back through the public
  #    address must be the file that was backed up.
  for _ in $(seq 1 30); do
    [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:54321/storage/v1/status || true)" = 200 ] && break
    sleep 2
  done
  _ap_local "create table private.ap_objects_before as select o.bucket_id, o.name, to_jsonb(o) ->> 'owner' as owner, to_jsonb(o) ->> 'owner_id' as owner_id, o.metadata ->> 'mimetype' as type, o.metadata ->> 'size' as size, o.metadata ->> 'cacheControl' as cache from storage.objects o" > /dev/null \
    || fail "FILES: the copy's object records could not be noted before the upload"
  for b in $AP_BUCKETS; do
    files=$(find "$dir/storage/$b" -type f 2> /dev/null | wc -l)
    rows=$(_ap_local "select count(*) from storage.objects where bucket_id = '$b'")
    if [ "$files" = 0 ]; then echo "FILES $b: none to place ($rows objects in the copy)"; continue; fi
    t0=$(_ap_local "select now()")
    if ! supabase --experimental storage cp -r "$dir/storage/$b" ss:/// --cache-control "$(ap_cache_control "$b")" --local > /dev/null 2>&1; then
      fail "FILES $b: the upload failed"; continue
    fi
    rows2=$(_ap_local "select count(*) from storage.objects where bucket_id = '$b'")
    fresh=$(_ap_local "select count(*) from storage.objects where bucket_id = '$b' and updated_at >= '$t0'")
    # Of the objects the upload wrote: how many it found in the data file's records, and on how
    # many of those the type, the size, the uploader or the cache setting now reads differently.
    same=$(_ap_local "select count(*) || ' ' || count(*) filter (where b.type is distinct from o.metadata ->> 'mimetype') || ' ' || count(*) filter (where b.size is distinct from o.metadata ->> 'size') || ' ' || count(*) filter (where b.owner is distinct from to_jsonb(o) ->> 'owner' or b.owner_id is distinct from to_jsonb(o) ->> 'owner_id') || ' ' || count(*) filter (where b.cache is distinct from o.metadata ->> 'cacheControl') from private.ap_objects_before b join storage.objects o on o.bucket_id = b.bucket_id and o.name = b.name where b.bucket_id = '$b' and o.updated_at >= '$t0'" || true)
    read -r known d_type d_size d_owner d_cache <<< "${same:-? ? ? ? ?}"
    if [ "$rows2" = "$rows" ] && [ "$fresh" = "$files" ] && [ "$known" = "$files" ] && [ "$d_type" = 0 ] && [ "$d_size" = 0 ] && [ "$d_owner" = 0 ]; then
      echo "FILES $b: $files placed on the $rows objects of the copy; type, size and uploader of each as recorded"
      [ "$d_cache" = 0 ] || echo "::warning::FILES $b: $d_cache files were stored with another cache setting than the upload gives ($(ap_cache_control "$b")); they are served with the upload's (ap_cache_control in restore-check.sh, and step 6 of the restore guide)."
    else
      fail "FILES $b: $files files, $fresh objects written ($known of them in the data file's records), $rows objects before and $rows2 after; the upload changed the type of $d_type, the size of $d_size, the uploader of $d_owner, the cache setting of $d_cache"
    fi
  done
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

  supabase stop --no-backup > /dev/null 2>&1 || true
  rm -rf "$work"
  [ "$ok" = 1 ] && echo "RESTORE CHECK: ALL PASS"
  [ "$ok" = 1 ]
)
