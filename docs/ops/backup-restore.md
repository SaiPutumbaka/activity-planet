# Backup and restore (launch audit C2)

Production (`gtesfiqxqontescqpllo`) is on the Supabase Free plan: no daily backups and no point-in-time restore. `.github/workflows/backup.yml` makes our own. It is free: GitHub Actions minutes on a public repository, `age` for encryption, and storage that already exists (a private bucket on the staging project), optionally plus a private GitHub repository.

**Until the variable `BACKUP_AGE_RECIPIENT` is set (the one-time setup below), the nightly run does nothing and production has no backup at all.**

## What it does

Once a day, from `main` only, under the `production` GitHub Environment. The schedule says 03:41 UTC, but GitHub starts a scheduled run when it has room: hours late is normal, and a night can be skipped with no failed run and no email (`docs/ops/runbooks.md` section 10). The date of the newest green "Back up production" run says how old the newest backup is. Each run:

1. Checks the settings and the `age` public key (it encrypts a test string with it before anything is dumped), and that the staging bucket answers.
2. Refreshes the row every dump carries (`private.restore_extras`, migration 87: what a dump of this database does not hold, see "What the files hold" below), then runs `supabase db dump` three times: roles (`--role-only`), schema (`--keep-comments`; without it the CLI deletes every line that starts with two dashes, also inside a function or a stored text) and data (`--data-only --use-copy`). Two things are then taken out of the files, because a restore runs as the project's own role and would stop at them: the platform's parameter grants in `roles.sql` (commented out), and the `COPY` blocks of platform tables that role may not write in `data.sql` (on Dec 24, 2026: `storage.buckets_vectors` and `storage.vector_indexes`, both empty). The run names what it left out and warns when such a table had rows.
3. Copies the Storage buckets `avatars`, `chat-images`, `chat-evidence` and `legal-hold` (database dumps never include files), and fails when the number of files does not match the number of objects the database lists. It writes the numbers into the backup (`storage/file-counts.txt`: for each bucket how many files it copied, and how many of them are not named like the litter a computer leaves in a folder it shows, `.DS_Store` and its kind). The file step of a restore checks its folder against both.
4. On the 1st and the 2nd of each month (a run that GitHub starts late on the 1st lands on the 2nd), and whenever the box "Also restore the dump into a throwaway local database on the runner" (`verify_restore`) is ticked on a manual run, does the restore of this guide on the runner and proves the copy (the restore check, below). A failed check ends the run red, but only after the upload.
5. Packs everything and encrypts it with `age` to the public key in `vars.BACKUP_AGE_RECIPIENT` (`tar` writes straight into `age`, so no unencrypted archive is ever written; the plaintext folder is deleted before any upload, and the output is checked to start with the `age` header).
6. Uploads only the encrypted file to each target that is set up:
   - **Staging bucket (default):** the private bucket `prod-backups` on the staging project (`gzrscndzzggxmcwnvvcq`), created by migration 80 on staging only, with no policies (only the service role reaches it). The file is split into parts of at most 45 MB (the Free plan's per-file limit is 50 MB) and stored as `prod-backups/<stamp>/part-000`, `part-001`, ... with `<stamp>/SHA256SUMS` (the checksum of each part and of the whole file). The newest **14** stamps are kept (fewer when 14 copies of the current size would pass 800 MB of staging's 1 GB Storage; the run then prints a warning that names the number). Each run first removes stamps that never finished (no `SHA256SUMS`) and the oldest beyond that number, so a full bucket frees itself, and a failed upload removes its own partial stamp. It needs no new token: the step reads the staging service key at run time through the Management API with the staging access token the other workflows already use (`SUPABASE_STAGING_ACCESS_TOKEN`, or `SUPABASE_ACCESS_TOKEN` until the split), and the key is masked in the log. Set the variable `BACKUP_STAGING` to `false` to turn this target off.
   - **Private repository (recommended, not required):** a release asset of the private repository `vars.BACKUP_REPO`, with `secrets.BACKUP_REPO_TOKEN`. The newest 30 releases are kept.
7. Fails the run if any target that was set up did not get the backup (GitHub then emails the repository owner). It also ends red, after the upload, when the backup is there but a restore of it would not be whole. The error lines then start `the backup was uploaded, but ...`, and there are three such cases: the restore check of item 4 failed; the project is a restored copy that was never made production, or one whose repair has work left, so the backup carries the restore notes of the backup it was restored from and not this night's; or a bucket was set to keep older versions of its objects, of which the backup holds the current one only.

Nothing readable reaches this public repository: every command that could print data writes to `/dev/null`, logs show sizes, counts, HTTP codes and names of schema objects only, there are no workflow artifacts, and the plaintext is deleted from the runner before the job ends. The staging project only ever holds the encrypted parts; without the private key they cannot be read, so staging's wider access (test accounts, branch workflows) does not widen access to production data.

It does widen who can **delete** the backups. Every branch workflow can use the repository-level staging token, which can read staging's service key or run SQL on staging, so a mistaken or hostile branch run (a `storage_selftest`, or a `staging_only` migrate SQL file that touches `storage.objects`) could delete or overwrite the `prod-backups` objects. Production is on the Free plan, so these may be the only backups there are. That is the main reason to set up the private repository target below as well: its token sits in the `production` environment (main only), so no branch can reach it. Until then, review any branch change that touches Storage on staging with this in mind, and check the backup job's object count after such a run.

Storage budget: the staging project's Free plan has 1 GB of Storage in all. 14 copies must fit next to staging's own files, so while a compressed, encrypted backup is under about 50 MB this is fine. If it grows past that, lower `BACKUP_KEEP_STAGING` in the workflow or add the private repository target (a release asset may be up to 2 GB).

## The restore check, and a rehearsal from any branch

The check does what the Restore section below tells a person to do, on the runner, against a throwaway, empty local Supabase stack (started in an empty directory, like a new project: Supabase's own `auth`, `storage` and `realtime` schemas and none of ours). That step holds no credential of any project. It prints these lines, and `RESTORE CHECK: ALL PASS` at the end only when every one holds:

| Line                                                                                                                                                                                                                                                                                                                                                                                         | What it proves                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `RESTORE PASS`                                                                                                                                                                                                                                                                                                                                                                               | The three files load in one transaction that ends with `private.restore_repair()` and `public.set_project_url()`. Otherwise `RESTORE FAIL at <file>:<line>` with the error text; for `data.sql` it names the table being loaded, and gives the text only when it holds nothing but a table or column name (a row could be in it).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| `as restored, before the repair`, `the repair`, `after the repair`                                                                                                                                                                                                                                                                                                                           | How open the copy was before the repair, what the repair made, and how open it is after. `REPAIR FAIL` when something could not be made.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      |
| `RESTORE CHECK PASS`                                                                                                                                                                                                                                                                                                                                                                         | `private.restore_check()` on the copy finds nothing wrong. The notes it lists are what a person gives again.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| `RECORD KEPT PASS`                                                                                                                                                                                                                                                                                                                                                                           | The statement the copy's own nightly job runs changes nothing on it: the saved row stays as the backup made it, so `private.restore_check()` goes on comparing the copy with the database the backup came from.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| `SCHEMA SAME (N lines)`                                                                                                                                                                                                                                                                                                                                                                      | The copy's schema, dumped again the same way, equals the source's line for line: every table, column, default, constraint, index, function, policy, trigger, comment and privilege of our schemas. Passed over: blank lines, comment lines, and the brackets PostgreSQL itself drops from an AND inside an AND (counted in the line).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| `FUNCTION BODIES SAME (N)`                                                                                                                                                                                                                                                                                                                                                                   | Every function body of `public` and `private` is the same, byte for byte.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| `TRIGGERS AND POLICIES IN auth, storage, realtime SAME (N)`                                                                                                                                                                                                                                                                                                                                  | What the migrations put into the platform's schemas is back.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| `ADDRESS CHANGE PASS`                                                                                                                                                                                                                                                                                                                                                                        | Stored image links moved to the copy's own address, and none is left under the old one in the guarded columns.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| `FILES <bucket>: N of N placed`, `FILES: ALL PLACED`, `FILES: a second run says the same, ...`, `FILES: the N objects written are the ones the data file lists; ...`, `FILES: a file stored as a type its bytes are not ...`, `FILES: a file whose record is deleted just before its upload is stored again, and the script says so, ...`, `FILES: a moved profile photo link serves the...` | The upload command of this guide (`restore-files.py`) fills exactly the objects the data file lists and leaves each one's recorded type, size, uploader and cache setting as they were (the script compares them with the rows of the backup's data file, and the check with the copy's rows as they were before the upload); a second run, made after one of the copy's records was changed, says the same and puts that record back, so it reads the backup and not what the first run wrote; a file whose bytes are not the type it was stored as goes back as recorded, where the CLI alone is refused for its type; a file whose record is deleted in the moment before its upload is stored again by that upload, and the script says so, lists the file, knows it on the next run by its record alone (the list is deleted first) and does not send it, and ends with `ALL PLACED` only once the file is out of the bucket; and a photo read back through a moved link is the file that was backed up. |
| `READ-ONLY COPY PASS`                                                                                                                                                                                                                                                                                                                                                                        | The two statements that make a copy on one's own computer inert ("Read a backup on your own computer"): no scheduled job is left, and with an address of its own the copy does not call itself production.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    |

Where the source has no file at all (production on Dec 24, 2026), the FILES lines read otherwise and prove less: each bucket's line is `FILES <bucket>: none to place`, the second-run line ends `with nothing to change in between: no file was placed`, and the last one is `FILES: no profile photo link to read back`. The two cases the check makes for itself, the wrong type and the deleted record, run all the same.

The local stack's Auth and Storage are the ones of the CLI release, and can be older than the hosted platform. Where the hosted project has a platform table or column the local stack lacks, the check leaves it out of its own copy of the data file and names it in a notice. The backup itself is not changed by that.

**Rehearse it from any branch:** Run workflow with `restore_drill` ticked. It does all of the above with **staging** as the source: it dumps staging and copies its buckets onto the runner, restores, repairs and compares. Nothing is encrypted or uploaded, production is never read, and the runner's copy is deleted at the end. It takes about five minutes. Run it after any change to the dump, to the repair (`supabase/migrations/20270120000100_restore_support.sql`), to `.github/scripts/restore-check.sh`, `.github/scripts/restore-files.py` or `.github/scripts/data-file-fit.py`, or to the commands of this guide, before a real restore depends on it.

**What has never been rehearsed:**

- The restore into a hosted project. The check restores into a local stack: the Free plan has room for two projects, production and staging, so there is no third one to restore into. Two things differ for a hosted project. The address in step 4 is the session pooler, which every database step of CI goes through daily, though never for a whole restore. And the files go to a project named with `--linked --project-ref` where the check uses `--local`; in that form the commands and the script of step 6 are run against staging by `storage_selftest`, below, on two small files.
- Everything after the files, that is "Make the new project production" below. The database functions of that part are tested on staging (`supabase/tests/restore_support.sql`, `supabase/tests/restore_close_accounts.sql`); the settings in Supabase, GitHub and Vercel are a list to follow.
- The commands as typed on a Mac. Every run is on Linux. Where the two are known to differ, the guide says so (`shasum` for `sha256sum`), and the script of step 6 asks the disk itself whether it keeps `A.jpg` and `a.jpg` as one file, as a Mac's own disk does. No run exercises that question.

**Check the staging target and the hosted file commands from any branch:** Run workflow with `storage_selftest` ticked. It uploads 1 KB of random bytes (no data) to `prod-backups/selftest/`, lists it, deletes it and prints `SELFTEST PASS` or `SELFTEST FAIL`. Then it runs the two file commands of a restore in the form a hosted project needs (`supabase storage cp -r ... --linked --project-ref`), from an empty folder as on a person's computer: two small files of random bytes go up under `selftest/` with a type and a cache setting, are read back, downloaded and removed, and it prints `SELFTEST CLI PASS` or `SELFTEST CLI FAIL`. Last it runs step 6 of a restore as a whole against staging: `restore-files.py` with staging's database address and ref, on two files and a data file that holds their two rows, puts them back in two groups, must find each as its row says, and must refuse the same call with another ref twice over: by the address, whose user name holds staging's ref, and, with that user name given apart from the address, by what the database calls itself. It also shows, on the hosted project, the two things the script's account of an upload rests on: an upload over a record keeps the record's id and writes a new version into it, and an upload after the record was deleted makes a record of its own, without an uploader. A third run of the script, with no list of an earlier one, must then know that record by its id, leave it as it is, list it and end `NOT DONE`. It prints `SELFTEST SCRIPT PASS` or `SELFTEST SCRIPT FAIL`. A green run that prints neither did not run that part: without the secret `SUPABASE_STAGING_DB_PASSWORD` it only warns `SELFTEST SCRIPT not run`. It never reads production.

## One-time setup (Sai)

The only required step:

1. Install `age` on your own computer (`brew install age`, or the release from github.com/FiloSottile/age) and run `age-keygen -o activity-planet-backup.key`. The file holds the **private key** (`AGE-SECRET-KEY-...`): keep it offline (a password manager attachment and a USB stick); never put it in GitHub, Supabase, chat or this repository. It prints the **public key** (`age1...`).
2. In this repository, Settings, Secrets and variables, Actions, Variables: `BACKUP_AGE_RECIPIENT` = the `age1...` public key. (A value that does not start with `age1` fails the run before anything is dumped, so a pasted private key is refused.)
3. Prove it once: tell Claude the variable is set (Claude starts the run and reports back), or run the workflow by hand from `main` with the box "Also restore the dump into a throwaway local database on the runner" ticked. It must print `RESTORE CHECK: ALL PASS` and `Uploaded N parts as <stamp>`. After that it runs by itself once a day, and proves a restore at the start of each month.
4. Prove that your key file opens a backup: once now, and again whenever the key file or the variable changes. No run can do this for you, because the private key never leaves you, and a backup the key does not open is no backup.
   - `age-keygen -y /path/to/activity-planet-backup.key` prints the public key of that file. It must be exactly the value of `BACKUP_AGE_RECIPIENT`.
   - Then open the first backup. It needs `age`, the key file and the Supabase CLI signed in (`supabase login`; "On your own computer you need" below says which version). Run the block of names at the top of "The steps" below with that run's stamp, then do steps 1 and 2, but end step 2 with `| tar -tzf - | wc -l` in place of `| tar -xzf - -C "$STAMP"`. It must print a number (how many files and folders the backup holds) and no error; it reads the whole backup with your key and writes nothing readable to disk. Delete the downloaded folder afterwards.

Recommended second copy off Supabase (branches cannot delete it, see above): create a **private** GitHub repository (for example `SaiPutumbaka/activity-planet-backups`), a fine-grained personal access token with access to that one repository only (Contents: Read and write, one-year expiry), then set the variable `BACKUP_REPO` = `owner/name` and the secret `BACKUP_REPO_TOKEN` (in the `production` environment).

Worth doing the same day: put the VAPID key pair (web push) into your password manager if you still have it. Supabase never shows an Edge Function secret again, every other key can be issued again by its provider, and with a new VAPID pair every member has to turn notifications on again.

## Restore

Restore into a **new** project, never over production while it still serves users. To read a backup or copy back a few rows, no new project is needed and production is not paused: see "Read a backup on your own computer" below.

On your own computer you need:

- `age` and the private key file;
- the Supabase CLI, **2.122.0 or newer** (`supabase --version`; it is the version CI pins, and older ones do not know `--project-ref` on `storage cp`), with `supabase login` done;
- `psql` (the PostgreSQL 16 or 17 client) and Python 3;
- a checkout of this repository at the newest `main`.

**Work in a folder outside the checkout.** The decrypted backup holds every member's data, this repository is public, and "Make the new project production" ends with a commit pushed from the checkout. `.gitignore` names the backup's files, but that is the second lock, not the first.

```sh
REPO=/path/to/activity-planet
mkdir -p ~/ap-restore && cd ~/ap-restore
```

`REPO` is the checkout, with its real path in place of the example. Every command below runs from `~/ap-restore` unless it says otherwise. The commands are written to be pasted as they are: none has a remark after it on its line, because the shell of a Mac's Terminal would read the remark as part of the command.

**The old production project has to be paused, or gone, before the new one is made**, for two reasons. The Free plan allows two active projects, and production and staging are the two; a paused one does not count. And the old project must never run next to its copy: it would go on sending its own emails and starting the same jobs. From the pause until the new project serves, the app is down for everyone. A paused project can be resumed for a year (Supabase's rule in December 2026; the dashboard shows the date).

### What the files hold, and what they do not

`roles.sql`, `schema.sql` and `data.sql` hold the tables, functions, policies and rows of our own schemas (`public`, `private`) and the rows of the platform's `auth` and `storage` tables (accounts, bucket and object records). They do **not** hold, and a plain restore therefore loses:

- **The privileges.** A dump writes grants and revokes relative to PostgreSQL's built-in defaults; a new Supabase project has wider defaults in `public`, and every restored object is created under them. Measured in the rehearsal of Dec 24, 2026: all 463 functions in `public` open to anonymous callers (413 of them run with their owner's rights) and all 112 tables writable at table level by anonymous and signed-in callers. The source has 25 such functions and no such table.
- What the migrations put into the platform's schemas: the sign-up triggers on `auth.users` and the policies on `storage.objects` and `realtime.messages`.
- The scheduled jobs (pg_cron; 39 on staging that day).
- The vault. The CLI leaves the whole schema out, and a new project could not read it anyway: each project has its own root key. That key is not fetched or copied, on purpose: a backup that held it, or the secrets in the clear, would hold credentials that act, not only data.
- The migration history, without which the next push would apply every migration again.

`private.restore_extras` is one row inside `data.sql` that holds all of that as text: the privileges of every table, column, sequence, function and schema of `public` and `private`, the triggers and policies, the jobs and the history. It is rewritten every night at 03:33 UTC and again by the backup run itself. `private.restore_repair()` reads it and puts everything back, and makes the nine database-generated secrets anew. `private.restore_check()` says whether the database has it all. On a restored copy the row is not rewritten: it stays as the backup made it until the copy is made production, so the check goes on comparing the copy with the database the backup came from, and not with the copy itself.

### Before the pause, while the old project still answers

Skip this when the old project is lost, and restore the newest backup there is.

1. **Only when the data itself is damaged** (rows are wrong or gone, and a backup from before still has them): the backup to restore is an old one, and every backup run deletes the oldest stamp to make room, the nightly run too. So before anything else, download the last stamp from before the damage and the one before it (step 1 of "The steps", once for each): on your computer they are safe whatever the bucket drops next. Then go on.
2. Save the names of the old project's Edge Function secrets: `supabase secrets list --project-ref gtesfiqxqontescqpllo` (it prints names and digests, never a value).
3. Start one more "Back up production" run from `main` (GitHub, Actions, "Back up production", Run workflow) and wait until it ends green. Its line `Uploaded N parts as <stamp>` names the backup that holds the present state. That is the one to restore, unless the data is damaged: then restore the stamp from item 1 (what was written since is lost) and keep the new one to read rows from.
4. As the last thing before the pause, list the accounts that were closed since the backup you are going to restore, in the old project's SQL editor: `select user_id from public.account_deletions where requested_at > '<stamp>'::timestamptz - interval '1 hour';` with the stamp as it is, for example `20261224T0341Z`. A stamp is written at the end of its run, so the hour makes sure none is missed; an account that is closed in the backup already is passed over later. The copy will hold those accounts as they were, and step 7 closes them again. The list holds ids only; keep it out of chats and tickets all the same.
5. Pause the old project right after: Dashboard, Project settings, General, Pause project. What members write between that backup and the pause is lost, so do not wait.

### The steps

Every backup gets a folder of its own, named by its stamp, so two backups never mix. Set these names for the backup you are working with, with its stamp in place of the example:

```sh
mkdir -p ~/ap-restore && cd ~/ap-restore
STAMP=20261224T0341Z
B="$HOME/ap-restore/$STAMP/ap-backup"
mkdir -p "$STAMP"
```

`B` is where step 2 unpacks the backup. A new terminal window knows none of these names: run this block again there, the `REPO=` line from above and, from step 3 on, the two `export` lines of step 3. `echo "$STAMP" "$B" "$REPO"` shows what is set. `REPO` is needed wherever a command names a script of the checkout: in step 6, in "If the restore stops" and in "Read a backup on your own computer".

1. Download the backup into `~/ap-restore/$STAMP`:
   - from the staging bucket: `supabase --experimental storage cp -r "ss:///prod-backups/$STAMP" . --linked --project-ref gzrscndzzggxmcwnvvcq` writes that folder; or, in the staging dashboard, Storage, `prod-backups`, open the stamp's folder and download every `part-*` and `SHA256SUMS` into a folder of that name. Join the parts and check them: `(cd "$STAMP" && cat part-* > "activity-planet-prod-$STAMP.tar.gz.age" && sha256sum -c SHA256SUMS)`; on a Mac, which has no `sha256sum`: `(cd "$STAMP" && cat part-* > "activity-planet-prod-$STAMP.tar.gz.age" && shasum -a 256 -c SHA256SUMS)`. Every line must say OK;
   - or the release asset of that stamp from the private repository, when that target is set up (save it into that folder).
   - **Then check where the file came from, before you decrypt it.** Run `sha256sum "$STAMP/activity-planet-prod-$STAMP.tar.gz.age"` (on a Mac `shasum -a 256 "$STAMP/activity-planet-prod-$STAMP.tar.gz.age"`) and compare the result with the line `Encrypted archive sha256: ... (<stamp>)` in the log (or the Summary page) of the "Back up production" run from `main` that made this backup (GitHub, Actions, "Back up production", the run of that date). They must match exactly. `SHA256SUMS` in the bucket only proves the download is complete: any branch workflow can write to the staging bucket, and anyone can encrypt a file to your public key, so a swapped backup would pass `sha256sum -c` and still decrypt. If the two values differ, do not restore from that copy; use an older stamp whose value matches, or the private-repository copy. GitHub keeps run logs for 90 days, longer than the 14 backups kept here.
2. Decrypt and unpack into the stamp's folder: `age -d -i /path/to/activity-planet-backup.key "$STAMP/activity-planet-prod-$STAMP.tar.gz.age" | tar -xzf - -C "$STAMP"`. You get `$B/roles.sql`, `schema.sql`, `data.sql` and `storage/<bucket>/...`. If the key does not open the file, stop here: a project that is only paused can be resumed, and nothing is lost.
3. Create the new project; the old one is paused or gone by now. In the Supabase dashboard: same region, PostgreSQL 17, and nothing else done in it. Let the dashboard make the database password: one of letters and digits only needs no special writing inside an address. Then set two names for the project, with your values in place of the examples: its ref (the 20 letters and digits in its address, `https://<new ref>.supabase.co`), and its database connection string as the dashboard shows it (Connect, Session pooler) with the database password in place of `[YOUR-PASSWORD]`:

   ```sh
   export TARGET_REF=your-new-project-ref
   export TARGET_DB_URL='postgresql://postgres.your-new-project-ref:the-database-password@aws-0-us-east-1.pooler.supabase.com:5432/postgres'
   ```

   The two must name the same project. `TARGET_REF` decides which address step 4 gives the copy and which project step 6 sends the files to; with the ref of another project (staging's, copied from a command above) the copy would take that project's address. This line says whether the two agree. It must answer `same project`, in this and in every later terminal window, before any command below that uses them:

   ```sh
   case "$TARGET_DB_URL" in *"//postgres.$TARGET_REF:"* | *"@db.$TARGET_REF.supabase.co"*) echo "same project: $TARGET_REF" ;; *) echo "STOP: TARGET_REF is not the project of TARGET_DB_URL" ;; esac
   ```

4. Restore, repair and give the copy its own address, in one transaction:

   ```sh
   psql "$TARGET_DB_URL" --no-psqlrc --single-transaction --variable ON_ERROR_STOP=1 \
     --file "$B/roles.sql" --file "$B/schema.sql" \
     --command 'SET session_replication_role = replica' --file "$B/data.sql" \
     --command 'select private.restore_repair()' \
     --command "select public.set_project_url('https://$TARGET_REF.supabase.co')"
   ```

   It does all of it or nothing: after any error the new project is as empty as before, and the command can be run again once the cause is fixed ("If the restore stops" below). Its last two answers are the repair's report and the address change. In the report `restored_copy` must be `true`, `secrets_failed` empty and `history_error` null; `not_made` is looked at in the next step. If one of the three reads otherwise, stop and give Claude the report (it holds counts and names of objects, never a row or a secret). An error `invalid_project_url` means `TARGET_REF` is not set in this window or still holds the example (step 3).

5. Ask the copy whether it is whole: `psql "$TARGET_DB_URL" --no-psqlrc -At -c 'select jsonb_pretty(private.restore_check())'`. **`ok` must be `true` before anything else is done with this project.** While it is not, `problems` names what is missing.
   - A problem that starts `no table ... here` (the report's `not_made` lists the same thing as `...: no table`): the platform had not made one of its own tables yet when step 4 ran; a new project makes some a little after it starts. Wait a minute, run the repair again (the command under this list) and ask again.
   - For any other problem the repair can be run again as well: it puts back what is missing or differs from the backup's record and leaves the rest alone. Then ask again. If the same problem stays, stop and give Claude the `problems` text (it names objects, never rows).
   - The answer does not get better by waiting. The record it compares with is the backup's and is kept as it is until "Make the new project production", so a problem named today is named tomorrow.
   - Do **not** run `private.restore_extras_refresh(true)` here. It writes the record anew from the copy as it is, and the check would then pass whatever the copy lacks. Its one use is step 5 of "Make the new project production".

   The repair again, as a whole command (it prints its report):

   ```sh
   psql "$TARGET_DB_URL" --no-psqlrc -At -c 'select jsonb_pretty(private.restore_repair())'
   ```

   Run again like this, it reports `"restored_copy": false`. That is right: only the run of step 4 marks the copy, and the mark stays (the check's `"held": true` shows it). What counts in this report is that `not_made` is empty.

   The `notes` are not faults. They list what a person gives again:
   - `this database calls itself https://<new ref>.supabase.co`: it must be the new project's address.
   - `this database is not production (production is the project ...)`: expected until "Make the new project production".
   - `this is a restored copy: the saved row stays as its backup made it until private.become_production`: expected until then as well.
   - `import_feed_url is not set`: the first push writes it.
   - `no github_actions_token`: saved again at the end (`docs/ops/runbooks.md` section 10).
   - `N connected Eventbrite sources have no token here`: their organizers connect again.
   - Any other note states a difference that is not a fault, for example a count that is higher here than in the saved row.

6. Put the files back. The buckets, their settings and the record of every file came with the data file; the upload fills them, each file with the type and the cache setting its row in `data.sql` holds:

   ```sh
   python3 "$REPO/.github/scripts/restore-files.py" "$B" "$TARGET_DB_URL" --linked --project-ref "$TARGET_REF"
   ```

   It prints one line a bucket and must end with **`FILES: ALL PLACED`**. Before it uploads anything it makes sure of five things: that the address, where it names a hosted project itself (the pooler's user name `postgres.<ref>`, or the host `db.<ref>.supabase.co`), names the one the ref names, that the database at that address calls itself that project (so the files cannot go to another project), that the folder holds as many files as the backup wrote, that no bucket keeps older versions of its objects, and that the CLI is signed in. What the backup says about each file it reads from `$B/data.sql`, anew on every run. It sends the files whose record the copy's database still has, and looks at those records again before each group it sends. Then it asks that database which of the records hold a new version, written since the run began, and compares each with the data file's row: a file that did not arrive shows, and so does one that arrived with another type or size. It can be run again at any time, also once the project is live: a file whose record was deleted in the copy since (an account closed in step 7, a photo a member removed) is not sent again.
   - `FILES: the database address names the project ..., and the files would go to the project ...`: `TARGET_REF` and `TARGET_DB_URL` are not the same project's. Nothing was uploaded. Set both again as in step 3, and make sure of the answer `same project` there.
   - `FILES: NOT DONE: N files did not arrive`: run the same command again (an upload replaces what is there).
   - `FILES: NOT DONE: N files were refused by the project`: the bucket's line says why (a type or a size its bucket does not take). Running again does not change that, and every other file is placed. Such a file was stored under rules its bucket has tightened since: give Claude the lines.
   - `FILES: NOT DONE: N files are in their bucket although their record was deleted in the copy ...`: a record was deleted in the moment between the script's look at it and that file's upload, and the upload stored the file again, under a new record. Before the project is live nothing deletes records, so stop and tell Claude if it shows then. Once it is live it is a photo a member removed or an account that was closed in that moment, and the file must go again. The script lists each such file in `$B/stored-again.txt` (bucket, name and the new record's id). Remove each one in the new project's dashboard (Storage, the bucket, the file), then run the same command again. It sends no file over such a record, says `NOT DONE` for as long as one of them is still in its bucket (`N that were stored again before this run are still in the bucket`), and deletes the list when none is. It knows them by their records (another id than the backup's data file has for that name, and no uploader), so a run that was stopped or a lost list changes nothing. A file that you put back by hand in the dashboard since the restore looks the same and is named too: leave that one where it is, although the script goes on saying `NOT DONE`. The list names members' files: leave it in `$B`, where it goes with `~/ap-restore` at the end.
   - `FILES: NOTHING PLACED: the storage folder is not as the backup wrote it`, with the bucket and the two numbers: step 2 did not finish, two backups were unpacked into one folder, or a file was put into the folder or taken out of it since. Delete `$STAMP/ap-backup`, do step 2 again, then this step.
   - `FILES: NOTHING PLACED: a bucket keeps older versions of its objects, or deletions as records: ...`: a bucket was set to keep versions. None is today, and the backup run says so the night one is. The backup holds one file a name, and neither it nor this script puts versions back: stop and give Claude the line.
   - `FILES: NOTHING PLACED: N file names of the backup differ from another only in capital letters ...`: this computer's disk keeps `A.jpg` and `a.jpg` as one file (a Mac's own disk does), so step 2 could not unpack both. The app makes no such names; a member did, through the API. Do step 2 and this step on a disk that keeps them apart; on Linux that is any disk. On a Mac: Disk Utility, File, New Image, Blank Image, with the format "APFS (Case-sensitive)" and a size above the backup's. Open the image (it appears as `/Volumes/<its name>`), run step 2 with `-C "/Volumes/<its name>"` in place of `-C "$STAMP"`, set `B="/Volumes/<its name>/ap-backup"` and run this step again. Delete the image file with `~/ap-restore` at the end: it holds a decrypted backup.
   - `N records have no file in the backup` and `N files have no record` come from uploads and deletions made while the backup ran, and are not faults of the restore.
   - `the type of N is the one the CLI gives their names (their recorded type holds text/plain)` is not a fault either. The CLI does not send the type `text/plain` as given: it sends the type that goes with the ending of the file's name, and the script says how many files that was. No bucket of the app takes that type today.
   - `N records are no longer in the copy` and `N records of the copy are not in the backup's data file`: right after step 4 neither may appear. If one does, `$B` is not the backup that step 4 restored: check `STAMP`. Later on they count what was deleted and what was uploaded in the copy since the restore. A file that somebody deleted and uploaded again under its old name counts in both: its record is a new one with an uploader, it is theirs, and the script sends nothing over it.
   - `N other objects were written meanwhile`, with the ending `N objects were written that this run did not send`: something else stored files while the script ran. Before the project is live that should be nothing, so stop and tell Claude. Once it is live they are members' uploads, and each bucket's `N of N placed` still says that every file of the backup went in.
   - Any other ending: stop and give Claude the lines. They hold counts and bucket names only.

7. Close again the accounts of the list from "Before the pause", if it has any. In the new project's SQL editor, with the ids in place of the two examples:

   ```sql
   do $$
   declare
     v_id uuid;
   begin
     for v_id in select p.id from public.profiles p
                  where p.id = any (array['<user id>', '<user id>']::uuid[]) and p.status <> 'deleted' loop
       perform set_config('request.jwt.claims', json_build_object('sub', v_id, 'role', 'authenticated')::text, true);
       perform public.request_account_deletion('closed again after a restore');
     end loop;
   end $$;
   ```

   It does for each account what the member's own request did: the profile is closed at once, and the job finishes the rest once the functions are deployed (`docs/ops/runbooks.md` section 5). It passes over an id that has no account in the copy (made after the backup) and one that is closed already, and can be run again. `supabase/tests/restore_close_accounts.sql` runs this block on staging. Check with `select count(*) from public.profiles where status = 'deleted' and id = any (array['<user id>', '<user id>']::uuid[]);`.

### If the restore stops

Nothing was changed (step 4 is one transaction). The message says where: `psql:<folder>/ap-backup/<file>:<line>: ERROR: ...`.

- In `data.sql`, at an `auth` or `storage` table, with `relation ... does not exist`, `column ... of relation ... does not exist` or `permission denied for table ...`: the platform changed one of its own tables between the backup and today. Fit the file to the new project, then run step 4 with `"$B/data.fit.sql"` in place of `"$B/data.sql"`:

  ```sh
  psql "$TARGET_DB_URL" --no-psqlrc -At -c "$(python3 "$REPO/.github/scripts/data-file-fit.py" sql)" > "$B/target.tsv"
  python3 "$REPO/.github/scripts/data-file-fit.py" have "$B/data.sql" "$B/data.fit.sql" "$B/target.tsv"
  ```

  It touches `COPY` blocks of `auth` and `storage` only and prints what it left out (table and column names and row counts, never a value). A column or an empty table left out costs nothing. A table left out with rows is data the platform no longer takes in that form: tell Claude its name before going on.

- Anywhere else: do not edit the files by hand and do not drop the single transaction. Give Claude the line (it holds no row unless it is from `data.sql`; from `data.sql` give only the file and line number).

### Make the new project production

The copy does not act as production yet, on purpose. The database knows production by the project named in `meta.production_ref`, and the copy still names the old one, so it does not start the GitHub jobs and does not watch the site. Its own scheduled jobs do run, from the moment of the restore, as they must: they call the copy's own Edge Functions, which answer once step 4 below has deployed them. That is one reason the old project is paused first.

**Do steps 4 and 5 in one sitting.** From the commit of step 4 on, the nightly backup dumps the new project. Until step 5 that project is a restored copy whose saved record is still the old backup's, so a backup of that night carries the old record too, and a restore of it would leave open whatever a newer migration added. The backup run says so and ends red after its upload (`the backup was uploaded, but this project is a restored copy that was never made production ...`); the next night's run, after step 5, is whole again.

In this order:

1. **Supabase, the new project.**
   - Edge Function secrets: every secret the old project had, with the same values (your password manager, or a new key from the provider's dashboard). The names the functions read on Dec 24, 2026: `RESEND_API_KEY`, `VAPID_PUBLIC_KEY`, `VAPID_PRIVATE_KEY`, `VAPID_SUBJECT`, `GEOAPIFY_SERVER_KEY`, `TICKETMASTER_API_KEY`, `SEATGEEK_CLIENT_ID`, `SIGHTENGINE_API_USER`, `SIGHTENGINE_API_SECRET`, `APP_URL`, `SITE_URL`, `NOTIFY_EMAIL_FROM`, `MAILING_ADDRESS`, `SCORECARD_TO`, and only where the old project had them `POSTHOG_URL`, `PLACES_BASE_URL`, `EVENTBRITE_CLIENT_ID`, `EVENTBRITE_CLIENT_SECRET`, `EVENTBRITE_REDIRECT_URI`, `STRIPE_SECRET_KEY`, `STRIPE_WEBHOOK_SECRET`, `STRIPE_CONNECT_WEBHOOK_SECRET`.
   - Auth settings by `docs/ops/supabase-auth.md`: Site URL, redirect URLs, email templates, SMTP, and each sign-in provider with its client ID and secret.
   - Every outside service that calls the project by its address gets the new one. Today that is each sign-in provider's callback, `https://<new ref>.supabase.co/auth/v1/callback`. Once payments are on in production, also the Stripe webhook endpoints (`.../functions/v1/stripe-webhook` and its Connect twin), each with a new signing secret to save as an Edge Function secret.
2. **GitHub.** In the `production` environment the secrets `SUPABASE_PROD_DB_PASSWORD` (the new project's database password) and `SUPABASE_PROD_ACCESS_TOKEN` (a token that reaches the new project); the repository variables `SUPABASE_PROD_URL` and `SUPABASE_PROD_PUBLISHABLE_KEY`. A token with scopes needs, on the new project, the ones the header of `.github/workflows/migrate.yml` lists (Project Settings Read, API Keys Read, API Key Secrets Read, Connection Pooling Read, Database Read-write, Edge Functions Read-write) and Auth Read-write for the Auth settings run below.
3. **Vercel.** In the app project `VITE_SUPABASE_URL` and `VITE_SUPABASE_PUBLISHABLE_KEY` (and `VITE_VAPID_PUBLIC_KEY` when the VAPID pair is new); in the site project `NEXT_PUBLIC_SUPABASE_URL`, `NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY` and `SUPABASE_SERVICE_ROLE_KEY`.
4. **The repository.** One commit that replaces the old project's name in the workflows and the documents, and nowhere else (the migrations are history, and the tests read the name from the database). From the checkout, which must be clean and at the newest `main`:

   ```sh
   cd "$REPO" && git checkout main && git pull
   git status --short
   ```

   The second command must print nothing. Then, in a window where the check line of step 3 of the restore answers `same project` with the new project's ref (without a ref of the right form the first line below changes nothing):

   ```sh
   printf '%s' "$TARGET_REF" | grep -Eqx '[a-z0-9]{20}' && grep -rl gtesfiqxqontescqpllo .github docs | xargs perl -pi -e "s/gtesfiqxqontescqpllo/$TARGET_REF/g"
   git add .github docs
   git status --short
   ```

   Now it must list files under `.github` and `docs` only, and at least one. Then:

   ```sh
   git commit -m "Production is the project $TARGET_REF" && git push origin main
   cd ~/ap-restore
   ```

   That push starts "Migrate" (it applies any newer migration, writes `import_feed_url`, deploys the Edge Functions to the new project and starts both Vercel deployments) and "Supabase Auth settings" (the three fields it manages). "Migrate" must end green. "Supabase Auth settings" must end green **and** print `all three hold: true`: a green run with the warning `the token lacks Auth Read-write; nothing changed` did nothing. Give the token that scope and run the workflow by hand from `main`.

5. **The database.** In the new project's SQL editor: `select private.become_production('<new ref>');`. It takes only this project's own name, and refuses a database without a hosted address or one that `private.restore_check()` does not pass. It answers `{"production": "<new ref>", "was": "<the old project>", "changed": true}`. From then on this database starts the jobs and watches the site, and its saved record is rewritten every night again. Then save the GitHub token again (`docs/ops/runbooks.md` section 10): the vault did not come over.
   - If it refuses with `private.restore_check() is not ok here: N problems ...` although step 5 of the restore passed: the error counts the problems and holds only the beginning of the list. Read all of it first, with `select jsonb_pretty(private.restore_check());` in the SQL editor (it is the command of step 5 of the restore). When the push applied a migration newer than the backup (the "Migrate" run lists what it applied) and **every** problem is something that migration changed, the database no longer matches the record the backup carried: run `select private.restore_extras_refresh(true);` (it must answer `"kept": false`; the `true` says that you take the database as it is now, and the record is written anew from it) and try again. When no migration was applied, or one of the problems is not explained by it, stop and give Claude the text: after that statement nothing would notice the fault any more. Without the `true` the statement changes nothing on a restored copy and answers `"kept": true, "why": "restored_copy"`.
   - A problem `privileges differ from the saved ones on N objects (...)` names five of them at most. This statement names them all, one a line (the first letter is the kind: `f` a function, `r` a table or view, `c` a column (its table, then its name), `S` a sequence, `n` a schema, `d` what new objects get by default; a `d` line reads `d <schema> <letter>`, with the schema left out when it holds for every schema, and the letter says which new objects: `r` tables, `S` sequences, `f` functions, `T` types):

     ```sql
     select concat_ws(' ', a ->> 'k', a ->> 'o', a ->> 'c') as differs
       from private.restore_extras e, jsonb_array_elements(e.acls) a
      where e.id = 1
        and private.restore_acl_now(a ->> 'k', a ->> 'o', a ->> 'c') <> a -> 'a'
      order by 1;
     ```

   - Do **not** run `private.restore_repair()` after that push: it would set privileges back to the backup's and undo part of the newer migration.
6. Run the release B smoke test (`docs/ops/release-b-test-plan.md`). Every member has to sign in again: accounts and passwords came over, sessions belong to the old project.
7. Delete `~/ap-restore` (the decrypted backups) and the copy of the private key on this computer. The old project stays paused, or is deleted once the new one has served for a while.

To undo step 5 on a database that should not be production after all: `update public.meta set value = '<the production project's ref>' where key = 'production_ref';`. That stops the GitHub job starts and the watch on the site, nothing else: the copy's own scheduled jobs and its Edge Functions go on. A copy that must not act is paused or deleted, never left running next to production.

### Read a backup on your own computer

For a look inside a backup, or to copy back a few damaged rows, restore it into a local Supabase stack (needs Docker). It is what the restore check does on the runner, with two statements more that make the copy inert.

**Where you do this matters.** A local stack answers every device on the same network, and its keys and its database password are the same on every computer and public; the CLI says so each time it starts ("All services bind to 0.0.0.0", "API keys and JWT secrets are shared defaults"). With a backup in it, anyone on that network can read every member's data. So do this on a network only you use, never a café, campus or office one, or disconnect the computer once `supabase start` has finished and until `supabase stop` (the restore itself needs no network). Never leave the stack running.

Steps 1 and 2 of "The steps" give you the unpacked backup in `$B`. Then:

```sh
mkdir ~/ap-restore/ap-local && cd ~/ap-restore/ap-local && supabase init && supabase start
psql postgresql://postgres:postgres@127.0.0.1:54322/postgres --no-psqlrc --single-transaction --variable ON_ERROR_STOP=1 \
  --file "$B/roles.sql" --file "$B/schema.sql" \
  --command 'SET session_replication_role = replica' --file "$B/data.sql" \
  --command 'select private.restore_repair()' \
  --command "update public.meta set value = 'http://127.0.0.1:54321' where key = 'project_url'" \
  --command 'select count(cron.unschedule(jobid)) from cron.job'
```

The last two statements matter. Without them the copy calls itself production (it carries production's address) and every scheduled job of production runs on your computer against the real project's functions. With them it has no job and an address of its own. Its stored image links still point at production, so a row copied back is the row as it was; do not use `public.set_project_url()` here, which would rewrite those links.

The local stack is usually older than the hosted platform, so expect the stop described under "If the restore stops": run the two fit commands with `postgresql://postgres:postgres@127.0.0.1:54322/postgres` in place of `$TARGET_DB_URL`, and use `"$B/data.fit.sql"` in the command above.

Read with `psql` at that address, or in the local Studio (`http://127.0.0.1:54323`). To copy rows back, tell Claude which table and which rows: Claude writes the statements and you run them.

When done, stop the stack **from its own folder** and check that nothing of it is left. Run from any other folder, `supabase stop` finds no project, stops nothing and still reports success, and the copy would go on answering on every network the computer joins:

```sh
cd ~/ap-restore/ap-local && supabase stop --no-backup
docker ps -a --filter label=com.supabase.cli.project=ap-local
docker volume ls --filter label=com.supabase.cli.project=ap-local
```

Each of the two `docker` commands must print its line of column titles and nothing under it: no container, no volume.

Then delete `ap-local`, and with the last use of the backup `~/ap-restore` and the copy of the private key on this computer.

## What a backup cannot bring back

- Anything written after the backup that is restored. That is usually up to a day, and more when GitHub started a run late or skipped one. "Before the pause" shrinks it to minutes when the old project still answers.
- **Account deletions asked for after that backup.** Those accounts are in the copy as they were. When the old database can still be read, "Before the pause" lists them and step 7 closes them again. When it cannot, nothing says who they were.
- Every other removal made after that backup, the same way: a ban, a takedown, a block, an unsubscribe. They are rows like any other and come back as they were. The notices of reports and takedowns of those days are in your email: go through them again.
- The record that a notice went out, when it went out after that backup: an email or push that was still waiting in the backup can go out a second time from the copy.
- The vault: the GitHub token and each organizer's Eventbrite connection are given again; the database's own secrets are made anew, so unsubscribe links in emails sent before the restore stop working.
- Sessions: every member signs in again.
- Older versions of a file, should a bucket ever be set to keep them: the backup holds the current file of each name. No bucket keeps versions today; the backup run looks every night and ends red the night one does, and the file step of a restore refuses such a backup.
- Supabase Auth settings, Edge Function secrets, and the GitHub and Vercel settings ("Make the new project production" lists them).
