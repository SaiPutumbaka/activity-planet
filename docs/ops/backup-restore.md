# Backup and restore (launch audit C2)

Production (`gtesfiqxqontescqpllo`) is on the Supabase Free plan: no daily backups and no point-in-time restore. `.github/workflows/backup.yml` makes our own. It is free: GitHub Actions minutes on a public repository, `age` for encryption, and storage that already exists (a private bucket on the staging project), optionally plus a private GitHub repository.

**Until the variable `BACKUP_AGE_RECIPIENT` is set (the one-time setup below), the nightly run does nothing and production has no backup at all.**

## What it does

Every day at 03:41 UTC, from `main` only, under the `production` GitHub Environment:

1. Checks the settings and the `age` public key (it encrypts a test string with it before anything is dumped), and that the staging bucket answers.
2. Refreshes the row every dump carries (`private.restore_extras`, migration 87: what a dump of this database does not hold, see "What the files hold" below), then runs `supabase db dump` three times: roles (`--role-only`), schema (`--keep-comments`; without it the CLI deletes every line that starts with two dashes, also inside a function or a stored text) and data (`--data-only --use-copy`). Two things are then taken out of the files, because a restore runs as the project's own role and would stop at them: the platform's parameter grants in `roles.sql` (commented out), and the `COPY` blocks of platform tables that role may not write in `data.sql` (on Dec 24, 2026: `storage.buckets_vectors` and `storage.vector_indexes`, both empty). The run names what it left out and warns when such a table had rows.
3. Copies the Storage buckets `avatars`, `chat-images`, `chat-evidence` and `legal-hold` (database dumps never include files), and fails when the number of files does not match the number of objects the database lists.
4. On the 1st of each month, and whenever the box "Also restore the dump into a throwaway local database on the runner" (`verify_restore`) is ticked on a manual run, does the restore of this guide on the runner and proves the copy (the restore check, below). A failed check ends the run red, but only after the upload.
5. Packs everything and encrypts it with `age` to the public key in `vars.BACKUP_AGE_RECIPIENT` (`tar` writes straight into `age`, so no unencrypted archive is ever written; the plaintext folder is deleted before any upload, and the output is checked to start with the `age` header).
6. Uploads only the encrypted file to each target that is set up:
   - **Staging bucket (default):** the private bucket `prod-backups` on the staging project (`gzrscndzzggxmcwnvvcq`), created by migration 80 on staging only, with no policies (only the service role reaches it). The file is split into parts of at most 45 MB (the Free plan's per-file limit is 50 MB) and stored as `prod-backups/<stamp>/part-000`, `part-001`, ... with `<stamp>/SHA256SUMS` (the checksum of each part and of the whole file). The newest **14** stamps are kept (fewer when 14 copies of the current size would pass 800 MB of staging's 1 GB Storage; the run then prints a warning that names the number). Each run first removes stamps that never finished (no `SHA256SUMS`) and the oldest beyond that number, so a full bucket frees itself, and a failed upload removes its own partial stamp. It needs no new token: the step reads the staging service key at run time through the Management API with the staging access token the other workflows already use (`SUPABASE_STAGING_ACCESS_TOKEN`, or `SUPABASE_ACCESS_TOKEN` until the split), and the key is masked in the log. Set the variable `BACKUP_STAGING` to `false` to turn this target off.
   - **Private repository (recommended, not required):** a release asset of the private repository `vars.BACKUP_REPO`, with `secrets.BACKUP_REPO_TOKEN`. The newest 30 releases are kept.
7. Fails the run if any target that was set up did not get the backup (GitHub then emails the repository owner).

Nothing readable reaches this public repository: every command that could print data writes to `/dev/null`, logs show sizes, counts, HTTP codes and names of schema objects only, there are no workflow artifacts, and the plaintext is deleted from the runner before the job ends. The staging project only ever holds the encrypted parts; without the private key they cannot be read, so staging's wider access (test accounts, branch workflows) does not widen access to production data.

It does widen who can **delete** the backups. Every branch workflow can use the repository-level staging token, which can read staging's service key or run SQL on staging, so a mistaken or hostile branch run (a `storage_selftest`, or a `staging_only` migrate SQL file that touches `storage.objects`) could delete or overwrite the `prod-backups` objects. Production is on the Free plan, so these may be the only backups there are. That is the main reason to set up the private repository target below as well: its token sits in the `production` environment (main only), so no branch can reach it. Until then, review any branch change that touches Storage on staging with this in mind, and check the backup job's object count after such a run.

Storage budget: the staging project's Free plan has 1 GB of Storage in all. 14 copies must fit next to staging's own files, so while a compressed, encrypted backup is under about 50 MB this is fine. If it grows past that, lower `BACKUP_KEEP_STAGING` in the workflow or add the private repository target (a release asset may be up to 2 GB).

## The restore check, and a rehearsal from any branch

The check does what the Restore section below tells a person to do, on the runner, against a throwaway, empty local Supabase stack (started in an empty directory, like a new project: Supabase's own `auth`, `storage` and `realtime` schemas and none of ours). That step holds no credential of any project. It prints these lines, and `RESTORE CHECK: ALL PASS` at the end only when every one holds:

| Line                                                                                                            | What it proves                                                                                                                                                                                                                                                                                                                        |
| --------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `RESTORE PASS`                                                                                                  | The three files load in one transaction that ends with `private.restore_repair()` and `public.set_project_url()`. Otherwise `RESTORE FAIL at <file>:<line>` with the error text; for `data.sql` it names the table being loaded, and gives the text only when it holds nothing but a table or column name (a row could be in it).     |
| `as restored, before the repair`, `the repair`, `after the repair`                                              | How open the copy was before the repair, what the repair made, and how open it is after. `REPAIR FAIL` when something could not be made.                                                                                                                                                                                              |
| `RESTORE CHECK PASS`                                                                                            | `private.restore_check()` on the copy finds nothing wrong. The notes it lists are what a person gives again.                                                                                                                                                                                                                          |
| `SCHEMA SAME (N lines)`                                                                                         | The copy's schema, dumped again the same way, equals the source's line for line: every table, column, default, constraint, index, function, policy, trigger, comment and privilege of our schemas. Passed over: blank lines, comment lines, and the brackets PostgreSQL itself drops from an AND inside an AND (counted in the line). |
| `FUNCTION BODIES SAME (N)`                                                                                      | Every function body of `public` and `private` is the same, byte for byte.                                                                                                                                                                                                                                                             |
| `TRIGGERS AND POLICIES IN auth, storage, realtime SAME (N)`                                                     | What the migrations put into the platform's schemas is back.                                                                                                                                                                                                                                                                          |
| `ADDRESS CHANGE PASS`                                                                                           | Stored image links moved to the copy's own address, and none is left under the old one in the guarded columns.                                                                                                                                                                                                                        |
| `FILES <bucket>: N placed on the N objects of the copy; ...`, `FILES: a moved profile photo link serves the...` | The upload command of this guide fills exactly the objects the data file lists and leaves each one's recorded type, size and uploader as they were, and a photo read back through a moved link is the file that was backed up.                                                                                                        |

The local stack's Auth and Storage are the ones of the CLI release, and can be older than the hosted platform. Where the hosted project has a platform table or column the local stack lacks, the check leaves it out of its own copy of the data file and names it in a notice. The backup itself is not changed by that.

**Rehearse it from any branch:** Run workflow with `restore_drill` ticked. It does all of the above with **staging** as the source: it dumps staging and copies its buckets onto the runner, restores, repairs and compares. Nothing is encrypted or uploaded, production is never read, and the runner's copy is deleted at the end. It takes about five minutes. Run it after any change to the dump, to the repair (`supabase/migrations/20270120000100_restore_support.sql`), to `.github/scripts/restore-check.sh` or to the commands of this guide, before a real restore depends on it.

**What has never been rehearsed:** everything after the files, that is "Make the new project production" below. The Free plan has room for two projects, production and staging, so there is no third project to try it on. The database functions of that part are tested on staging (`supabase/tests/restore_support.sql`); the settings in Supabase, GitHub and Vercel are a list to follow.

**Check the staging target from any branch:** Run workflow with `storage_selftest` ticked. It uploads 1 KB of random bytes (no data) to `prod-backups/selftest/`, lists it, deletes it and prints `SELFTEST PASS` or `SELFTEST FAIL`. It never reads production.

## One-time setup (Sai)

The only required step:

1. Install `age` on your own computer (`brew install age`, or the release from github.com/FiloSottile/age) and run `age-keygen -o activity-planet-backup.key`. The file holds the **private key** (`AGE-SECRET-KEY-...`): keep it offline (a password manager attachment and a USB stick); never put it in GitHub, Supabase, chat or this repository. It prints the **public key** (`age1...`).
2. In this repository, Settings, Secrets and variables, Actions, Variables: `BACKUP_AGE_RECIPIENT` = the `age1...` public key. (A value that does not start with `age1` fails the run before anything is dumped, so a pasted private key is refused.)
3. Prove it once: tell Claude the variable is set (Claude starts the run and reports back), or run the workflow by hand from `main` with the box "Also restore the dump into a throwaway local database on the runner" ticked. It must print `RESTORE CHECK: ALL PASS` and `Uploaded N parts as <stamp>`. After that it runs by itself every night, and proves a restore on the 1st of each month.

Recommended second copy off Supabase (branches cannot delete it, see above): create a **private** GitHub repository (for example `SaiPutumbaka/activity-planet-backups`), a fine-grained personal access token with access to that one repository only (Contents: Read and write, one-year expiry), then set the variable `BACKUP_REPO` = `owner/name` and the secret `BACKUP_REPO_TOKEN` (in the `production` environment).

Worth doing the same day: put the VAPID key pair (web push) into your password manager if you still have it. Supabase never shows an Edge Function secret again, every other key can be issued again by its provider, and with a new VAPID pair every member has to turn notifications on again.

## Restore

Restore into a **new** project, never over production while it still serves users. On your own computer you need `age`, the Supabase CLI (`supabase login` done), `psql` (the PostgreSQL 16 or 17 client), Python 3 and a checkout of this repository.

**The old production project has to be paused before the new one is made** (step 3), for two reasons. The Free plan allows two active projects, and production and staging are the two; a paused one does not count. And the old project must never run next to its copy: it would go on sending its own emails and starting the same jobs. From the pause until the new project serves, the app is down for everyone, so finish steps 1 and 2 first. A paused project can be resumed for a year (Supabase's rule in December 2026; the dashboard shows the date).

To read a backup or copy back a few rows, no new project is needed and production is not paused: see "Read a backup on your own computer" below.

### What the files hold, and what they do not

`roles.sql`, `schema.sql` and `data.sql` hold the tables, functions, policies and rows of our own schemas (`public`, `private`) and the rows of the platform's `auth` and `storage` tables (accounts, bucket and object records). They do **not** hold, and a plain restore therefore loses:

- **The privileges.** A dump writes grants and revokes relative to PostgreSQL's built-in defaults; a new Supabase project has wider defaults in `public`, and every restored object is created under them. Measured in the rehearsal of Dec 24, 2026: all 463 functions in `public` open to anonymous callers (413 of them run with their owner's rights) and all 112 tables writable at table level by anonymous and signed-in callers. The source has 25 such functions and no such table.
- What the migrations put into the platform's schemas: the sign-up triggers on `auth.users` and the policies on `storage.objects` and `realtime.messages`.
- The scheduled jobs (pg_cron; 39 on staging that day).
- The vault. The CLI leaves the whole schema out, and a new project could not read it anyway: each project has its own root key. That key is not fetched or copied, on purpose: a backup that held it, or the secrets in the clear, would hold credentials that act, not only data.
- The migration history, without which the next push would apply every migration again.

`private.restore_extras` is one row inside `data.sql` that holds all of that as text: the privileges of every table, column, sequence, function and schema of `public` and `private`, the triggers and policies, the jobs and the history. It is rewritten every night at 03:33 UTC and again by the backup run itself. `private.restore_repair()` reads it and puts everything back, and makes the nine database-generated secrets anew. `private.restore_check()` says whether the database has it all.

### The steps

1. Download the newest backup:
   - from the staging bucket: in the staging dashboard, Storage, `prod-backups`, open the newest `<stamp>` folder and download every `part-*` and `SHA256SUMS`; or `supabase --experimental storage cp -r ss:///prod-backups/<stamp> . --project-ref gzrscndzzggxmcwnvvcq`, which writes a folder named `<stamp>` (go into it). Join the parts: `cat part-* > activity-planet-prod-<stamp>.tar.gz.age`, then check with `sha256sum -c SHA256SUMS` (on a Mac `shasum -a 256 -c SHA256SUMS`; every line must say OK);
   - or the newest release asset from the private repository, when that target is set up.
   - **Then check where the file came from, before you decrypt it.** Run `sha256sum activity-planet-prod-<stamp>.tar.gz.age` and compare the result with the line `Encrypted archive sha256: ... (<stamp>)` in the log (or the Summary page) of the "Back up production" run from `main` that made this backup (GitHub, Actions, "Back up production", the run of that date). They must match exactly. `SHA256SUMS` in the bucket only proves the download is complete: any branch workflow can write to the staging bucket, and anyone can encrypt a file to your public key, so a swapped backup would pass `sha256sum -c` and still decrypt. If the two values differ, do not restore from that copy; use an older stamp whose value matches, or the private-repository copy. GitHub keeps run logs for 90 days, longer than the 14 backups kept here.
2. Decrypt and unpack on your own computer: `age -d -i activity-planet-backup.key activity-planet-prod-<stamp>.tar.gz.age | tar -xzf -`. You get `ap-backup/roles.sql`, `schema.sql`, `data.sql` and `storage/<bucket>/...`.
3. Pause the old production project, then create the new one.
   - While the old project still answers: start one more "Back up production" run from `main`, so its present state is kept too (write down which stamp is the last good one), and save the names of its Edge Function secrets: `supabase secrets list --project-ref gtesfiqxqontescqpllo` (it prints names and digests, never a value).
   - Pause it: Dashboard, Project settings, General, Pause project.
   - Create the new project in the Supabase dashboard: same region, PostgreSQL 17, and nothing else done in it. Copy its database connection string (Connect, Session pooler) with the database password in it: `export TARGET_DB_URL='postgresql://postgres.<new ref>:<password>@<pooler host>:5432/postgres'`.
4. Restore, repair and give the copy its own address, in one transaction, from the folder that holds `ap-backup`:

   ```sh
   psql "$TARGET_DB_URL" --no-psqlrc --single-transaction --variable ON_ERROR_STOP=1 \
     --file ap-backup/roles.sql --file ap-backup/schema.sql \
     --command 'SET session_replication_role = replica' --file ap-backup/data.sql \
     --command 'select private.restore_repair()' \
     --command "select public.set_project_url('https://<new ref>.supabase.co')"
   ```

   It does all of it or nothing: after any error the new project is as empty as before, and the command can be run again once the cause is fixed ("If the restore stops" below). Its last two answers are the repair's report and the address change. In the report `not_made` and `secrets_failed` must be empty and `history_error` must be null.

5. Ask the copy whether it is whole: `psql "$TARGET_DB_URL" --no-psqlrc -At -c 'select jsonb_pretty(private.restore_check())'`. **`ok` must be `true` before anything else is done with this project.** While it is not, `problems` names what is missing; `select private.restore_repair();` can be run again (it only adds what is missing), then ask again. The `notes` are not faults. They list what a person gives again:
   - `this database calls itself https://<new ref>.supabase.co`: it must be the new project's address.
   - `this database is not production (production is the project ...)`: expected until "Make the new project production".
   - `import_feed_url is not set`: the first push writes it.
   - `no github_actions_token`: saved again at the end (`docs/ops/runbooks.md` section 10).
   - `N connected Eventbrite sources have no token here`: their organizers connect again.
   - Any other note states a difference that is not a fault, for example a count that is higher here than in the saved row.
6. Put the files back, bucket by bucket. The buckets and their settings came with the data file, and so did the record of every object; the upload fills them:

   ```sh
   for b in avatars chat-images chat-evidence legal-hold; do
     [ -z "$(ls -A "ap-backup/storage/$b" 2>/dev/null)" ] && continue
     case "$b" in avatars) cc=max-age=31536000 ;; chat-evidence) cc=no-cache ;; *) cc=max-age=3600 ;; esac
     supabase --experimental storage cp -r "ap-backup/storage/$b" ss:/// \
       --cache-control "$cc" --project-ref <new ref>
   done
   ```

   Then compare, for each bucket, `find ap-backup/storage/<bucket> -type f | wc -l` with `select bucket_id, count(*) from storage.objects group by 1;` in the new project's SQL editor.

### If the restore stops

Nothing was changed (step 4 is one transaction). The message says where: `psql:ap-backup/<file>:<line>: ERROR: ...`.

- In `data.sql`, at an `auth` or `storage` table, with `relation ... does not exist`, `column ... of relation ... does not exist` or `permission denied for table ...`: the platform changed one of its own tables between the backup and today. Fit the file to the new project, then run step 4 with `ap-backup/data.fit.sql` in place of `ap-backup/data.sql`:

  ```sh
  psql "$TARGET_DB_URL" --no-psqlrc -At -c "$(python3 .github/scripts/data-file-fit.py sql)" > target.tsv
  python3 .github/scripts/data-file-fit.py have ap-backup/data.sql ap-backup/data.fit.sql target.tsv
  ```

  It touches `COPY` blocks of `auth` and `storage` only and prints what it left out (table and column names and row counts, never a value). A column or an empty table left out costs nothing. A table left out with rows is data the platform no longer takes in that form: tell Claude its name before going on.

- Anywhere else: do not edit the files by hand and do not drop the single transaction. Give Claude the line (it holds no row unless it is from `data.sql`; from `data.sql` give only the file and line number).

### Make the new project production

The copy does not act as production yet, on purpose. The database knows production by the project named in `meta.production_ref`, and the copy still names the old one, so it starts no jobs and does not watch the site. In this order:

1. **Supabase, the new project.**
   - Edge Function secrets: every secret the old project had, with the same values (your password manager, or a new key from the provider's dashboard). The names the functions read on Dec 24, 2026: `RESEND_API_KEY`, `VAPID_PUBLIC_KEY`, `VAPID_PRIVATE_KEY`, `VAPID_SUBJECT`, `GEOAPIFY_SERVER_KEY`, `TICKETMASTER_API_KEY`, `SEATGEEK_CLIENT_ID`, `SIGHTENGINE_API_USER`, `SIGHTENGINE_API_SECRET`, `APP_URL`, `SITE_URL`, `NOTIFY_EMAIL_FROM`, `MAILING_ADDRESS`, `SCORECARD_TO`, and only where the old project had them `POSTHOG_URL`, `PLACES_BASE_URL`, `EVENTBRITE_CLIENT_ID`, `EVENTBRITE_CLIENT_SECRET`, `EVENTBRITE_REDIRECT_URI`, `STRIPE_SECRET_KEY`, `STRIPE_WEBHOOK_SECRET`, `STRIPE_CONNECT_WEBHOOK_SECRET`.
   - Auth settings by `docs/ops/supabase-auth.md` (Site URL, redirect URLs, email templates, SMTP).
   - Every outside service that calls the project by its address gets the new one. Today that is each sign-in provider's callback, `https://<new ref>.supabase.co/auth/v1/callback`.
2. **GitHub.** In the `production` environment the secrets `SUPABASE_PROD_DB_PASSWORD` (the new project's database password) and `SUPABASE_PROD_ACCESS_TOKEN` (a token that reaches the new project); the repository variables `SUPABASE_PROD_URL` and `SUPABASE_PROD_PUBLISHABLE_KEY`.
3. **Vercel.** In the app project `VITE_SUPABASE_URL` and `VITE_SUPABASE_PUBLISHABLE_KEY` (and `VITE_VAPID_PUBLIC_KEY` when the VAPID pair is new); in the site project `NEXT_PUBLIC_SUPABASE_URL`, `NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY` and `SUPABASE_SERVICE_ROLE_KEY`.
4. **The repository.** One commit that replaces the old project's name in the workflows and the documents, and nowhere else (the migrations are history, and the tests read the name from the database):

   ```sh
   grep -rl gtesfiqxqontescqpllo .github docs | xargs perl -pi -e 's/gtesfiqxqontescqpllo/<new ref>/g'
   ```

   Push it to `main`. That push starts "Migrate" (it applies any newer migration, writes `import_feed_url`, deploys the Edge Functions to the new project and starts both Vercel deployments) and "Supabase Auth settings" (the three fields it manages). Both must end green.

5. **The database.** In the new project's SQL editor: `select private.become_production('<new ref>');`. It takes only this project's own name, and refuses a database without a hosted address or one that `private.restore_check()` does not pass. It answers `{"production": "<new ref>", "was": "gtesfiqxqontescqpllo", "changed": true}`. From then on this database starts the jobs and watches the site. Then save the GitHub token again (`docs/ops/runbooks.md` section 10): the vault did not come over.
6. Run the release B smoke test (`docs/ops/release-b-test-plan.md`). Every member has to sign in again: accounts and passwords came over, sessions belong to the old project.
7. Delete the decrypted files from your computer. The old project stays paused, or is deleted once the new one has served for a while.

To undo step 5 on a database that should not be production after all: `update public.meta set value = '<the production project's ref>' where key = 'production_ref';`.

### Read a backup on your own computer

For a look inside a backup, or to copy back a few damaged rows, restore it into a local Supabase stack (needs Docker). This is what the restore check does on the runner. From an empty folder next to `ap-backup`:

```sh
mkdir ap-local && cd ap-local && supabase init && supabase start
psql postgresql://postgres:postgres@127.0.0.1:54322/postgres --no-psqlrc --single-transaction --variable ON_ERROR_STOP=1 \
  --file ../ap-backup/roles.sql --file ../ap-backup/schema.sql \
  --command 'SET session_replication_role = replica' --file ../ap-backup/data.sql \
  --command 'select private.restore_repair()'
```

The local stack is usually older than the hosted platform, so expect the stop described under "If the restore stops" and use the fitted file (with the local address in place of `$TARGET_DB_URL`). When done: `supabase stop --no-backup`, and delete `ap-local` and the decrypted files.

## What a backup cannot bring back

- Anything written after the last dump (up to 24 hours).
- **Account deletions asked for after the dump.** Those accounts are in the copy as they were. If the old database can still be read, list them there before you pause it (`select user_id, requested_at from public.account_deletions where requested_at > '<time of the dump>';`) and have each closed again in the copy before it serves users. There is no ready procedure for that (a deletion runs as the member), so give Claude the list. If the old database cannot be read, nothing says who they were.
- The vault: the GitHub token and each organizer's Eventbrite connection are given again; the database's own secrets are made anew, so unsubscribe links in emails sent before the restore stop working.
- Sessions: every member signs in again.
- Supabase Auth settings, Edge Function secrets, and the GitHub and Vercel settings ("Make the new project production" lists them).
