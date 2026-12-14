# Tracey’s Leaving Card

An interactive digital **A4 portrait** leaving card. Colleagues add handwritten-style notes or voice messages. Pages turn like a book. **Submitted messages are stored in a shared Supabase project** so every device sees the same card.

Built with plain **HTML, CSS and vanilla JavaScript**. No build step.

Do **not** invite contributors until you have completed the dashboard steps below and passed the two-device test.

## Access model

This card has **no contributor logins**. The browser uses the public anon/publishable key.

| Action | Who |
| --- | --- |
| Read all messages | Anyone with the website, through the `card_messages` view (private audio paths are hidden) |
| Add a written or voice message | Anyone with the website |
| Change someone else’s message | Nobody via the website |
| Delete one message | Organiser, after **Admin** sign-in, and only if that account is listed in `public.card_admins` |
| Play a public voice message | Anyone with the website, via a short-lived signed URL |
| Play a private voice message | Someone with that note’s 4-digit PIN, or the master passcode (at least 10 characters). Admin can play it without the PIN |
| Wipe the whole card | **Not available on the website.** Use the Supabase dashboard |
| Export an offline archive | Shown only when you open the site on `localhost` on your computer |

A private Storage bucket plus signed URLs is **not** the same as authenticating visitors. An unlisted Netlify address is **not** access control. Anyone who has the website can read messages and request playback URLs.

**Admin** in the footer opens an email/password sign-in. That uses Supabase Authentication, not a password hardcoded in the website. Create the user in **Authentication → Users**, then add that account to `public.card_admins` (step 6 below). After sign-in, a delete control appears on each note. Visitors who are not signed in never see those controls.

**Being signed in is not enough to be Admin.** The public key is in the website, so anyone could create a Supabase account if sign-ups are switched on. The database only gives Admin rights to accounts listed in `public.card_admins`, and you should also switch sign-ups off (step 5 below). A signed-in account that is not on the list is signed straight out again and treated as a visitor.

**Export** stays on `localhost` only. That is a convenience so colleagues do not see it. It is **not** a password and **not** backend authentication.

Never put the **service_role** key, other secret keys, or the database password in any frontend file or GitHub.

## Where to put the project URL and anon key

There is **no build step**. Netlify environment variables are **not** injected into this JavaScript.

1. Open [js/supabase-config.js](js/supabase-config.js).
2. In the Supabase dashboard go to **Project Settings → API**.
3. Paste **Project URL** into `url`.
4. Paste **anon public** (publishable) into `anonKey`.
5. Deploy or refresh the site.

Leave the placeholders (`YOUR-PROJECT`, `YOUR-PUBLISHABLE-ANON-KEY`) and the app will refuse to save or load shared messages. It will not fall back to browser storage.

## What you must still do in the Supabase dashboard

1. Open your Supabase project.
2. **SQL Editor** → New query.
3. Run the SQL:
   - **New project:** run all of [supabase/setup.sql](supabase/setup.sql). It already includes the private voice notes and the security hardening.
   - **Card already live:** deploy the updated website files **first**, then run [supabase/security-hardening.sql](supabase/security-hardening.sql). The older website reads each message back after saving it, which the hardened database no longer allows, so it would show an error even though the message was saved. If you have not run [supabase/private-voice.sql](supabase/private-voice.sql) before, run that first, then the hardening file.
   - **Always run `security-hardening.sql` last.** If you ever re-run `private-voice.sql` on its own, run the hardening file again afterwards.

   All of these are safe to re-run. They do not delete messages or voice files. If `public.messages` already exists with dashboard names (`audio_key`, `contributor_name`, and so on), `setup.sql` renames those columns to the names the app uses.
4. **Authentication → Users → Add user** with the organiser email and password. Use that pair in the footer **Admin** control. The GitHub login that opens this dashboard is not the Admin password.
5. **Authentication → Sign In / Providers:** switch **Allow new users to sign up** off, and keep **Allow anonymous sign-ins** off. Then check **Authentication → Users** and delete any account you do not recognise.
6. Make your account the Admin. In the SQL Editor, run (with your email):

   ```sql
   insert into public.card_admins (user_id)
   select id from auth.users where email = 'YOUR-ADMIN-EMAIL'
   on conflict (user_id) do nothing;
   ```

7. Optional master passcode, so Tracey can open every private note with one passphrase. It must be **at least 10 characters**; a shorter one is ignored. Do not commit it.

   ```sql
   insert into public.card_secrets (id, master_pin_hash)
   values (1, crypt('REPLACE_WITH_YOUR_PASSPHRASE', gen_salt('bf', 8)))
   on conflict (id) do update set master_pin_hash = excluded.master_pin_hash;
   ```

8. Confirm **Storage → Buckets** shows `voice-messages` as **private**, 5 MB limit. Admin delete removes the object from this bucket, then the `public.messages` row. Private recordings are stored under `private/` with their own random file name and stay unplayable until the PIN check.
9. Confirm **Table Editor → messages** shows `audio_path` (not `audio_key`) plus `type`, `name`, `text`, `font`, `duration`, `mime_type`, and `is_private`.
10. Redeploy on Netlify (`main`, empty base, empty build, publish `.`) or refresh a local server.

### Limits the database enforces

- Wrong PINs: 5 tries per note, and 30 across the whole card, in any 15 minutes.
- An unlocked private note can be fetched for 30 seconds.
- New messages: 40 in any 10 minutes, 1,000 in total. Uploads: 40 in any 10 minutes, 1,000 files in total. Raise these in `security-hardening.sql` if you need more.
- Every new message must match the expected format, even if some older rows do not. If an older row does not match, the SQL Editor shows a notice; the card still works.
- Private notes recorded before the hardening keep their old file names, which match the message id. They are still protected by the PIN check.

**Enabling RLS without the policies in `setup.sql` would hide every row from the API.**

### If a voice upload is not saved as a message

The website cannot delete Storage objects. If a recording uploads and the database row is not created:

1. Open **Table Editor → messages** and note the `audio_path` values that exist.
2. Open **Storage → voice-messages**.
3. Delete only files whose names do **not** appear as an `audio_path`.

Do not delete a file that is referenced by a submitted message.

## Two-device acceptance test

Do this before inviting colleagues:

1. Submit a written message from your computer.
2. Open the same website on your phone and confirm that message appears.
3. Record a voice message on one device (name → Record → Stop → Play → Add to card) and play it on the other.
4. Refresh both devices and confirm both submissions remain.

If a save fails, the site must show an error and must **not** say the message was added.

## Using the live card

- **Page 1** is the cover. Use **Turn the page to leave your message →**.
- **Page 2** is the only place to add a written or voice message. Editors open as dialogs so they do not stretch the A4 page.
- Further pages show submitted notes. Voice **playback** stays on those notes.
- In the voice dialog, **Make this message private (for Tracey only)** asks for a 4-digit PIN. The card then shows a lock. The PIN, or the master passcode, opens it. Admin mode plays and deletes that note without the PIN.
- The final page is always last.
- Each page is A4 portrait (210 × 297 proportions). On a wide desktop, two portrait pages may sit side by side. On a phone, one portrait page is shown.
- **Export archive** (localhost only): downloads a ZIP. Unzip and open `index.html` from disk — no internet and no local server. Messages are embedded in `js/archive-data.js`. The archive CTA reads **Open your card →**. A private recording is included only after you sign in as Admin. Otherwise the ZIP keeps the lock and omits that audio file.

## Netlify

| Field | Value |
| --- | --- |
| Branch | `main` |
| Base directory | empty |
| Build command | empty |
| Publish directory | `.` |

## Local preview and archive export

```powershell
python -m http.server 8080
```

Open http://localhost:8080. Shared messages still require a configured Supabase project. The Admin / Export control appears only on localhost.

## Project structure

```
index.html
css/styles.css
js/supabase-config.js     ← paste Project URL + anon key here
js/storage.js             ← Supabase (or offline archive); no browser fallback
js/archive.js             ← ZIP export
js/app.js
js/book.js
js/layout.js
js/fonts.js
js/messages-library.js
js/lame.min.js            ← MP3 encoder for voice recordings (lamejs)
supabase/setup.sql                    ← full setup for a new project
supabase/security-hardening.sql       ← run last on a live card
supabase/private-voice.sql            ← private PIN-locked voice notes
supabase/align-existing-messages.sql  ← renames old dashboard columns only
supabase/migrate-remove-unsafe-rpcs.sql ← removes old public wipe functions
assets/bouquet.svg        ← original watercolour-style botanical SVG
assets/tracey.jpg         ← cover photo
Video/Parrot-AI-20261019-Tracey.mp4 ← Page 2 parody video
test/                     ← run with: node test/storage-archive.test.js and node test/page-size.test.js
docs/original-spec.md     ← first Cursor prompt, kept for reference (out of date)
docs/reference/           ← design reference images, not used by the site
```

## Completed in code vs still yours

**Done in this repository**

- Every page is A4 portrait (210÷297). Desktop may show two portrait pages; phones show one.
- Cover wording, Page 2 contribution only, revised final message, new floral SVG.
- Website reset and public wipe/orphan-delete RPCs removed.
- Shared Supabase storage preserved (Postgres + private voice bucket). No localStorage fallback.
- Offline ZIP export updated; no Supabase scripts or config file in the archive.
- Admin / Export is shown only on localhost.
- Admin rights limited to accounts in `public.card_admins`; other signed-in accounts are treated as visitors.
- Visitors read the card through `card_messages` and can no longer read `public.messages` or private audio paths directly.
- Private recordings use random file names; unlock window cut to 30 seconds; card-wide PIN limit; master passcode must be 10+ characters.
- Rate limits and caps on new messages and uploads; upload file names are checked.
- Supabase library pinned to an exact version with an integrity check.

**You still need to do**

- On the live card, run `supabase/security-hardening.sql`, add your account to `public.card_admins`, and switch off **Allow new users to sign up**.
- Keep your Project URL and anon key in `js/supabase-config.js` (do not replace real values with placeholders).
- Deploy the updated files.
- Pass the two-device test.
- Open the site on localhost to export an archive, then open that ZIP from disk.

The SQL in this update was run and checked against a local PostgreSQL copy that imitates Supabase's roles. It has **not** been run against your live Supabase project. Do not share the card for collecting messages until the two-device test passes.

