-- =============================================================================
-- Tracey’s Leaving Card — security hardening
-- =============================================================================
-- Run this in the Supabase SQL Editor AFTER setup.sql or private-voice.sql.
-- A fresh run of setup.sql already ends with these statements.
-- Safe to re-run. It does not delete messages or voice files.
--
-- What it changes
--   1. Admin is no longer "any signed-in user". Only accounts listed in
--      public.card_admins can delete notes or play private notes without a PIN.
--      (Turn off "Allow new users to sign up" in the dashboard as well.)
--   2. Anonymous visitors can no longer read public.messages directly. The card
--      reads the card_messages view, which hides private audio paths.
--   3. New private recordings use a random file name that is not the message id,
--      and an unlocked note is readable for 30 seconds instead of 90.
--   4. The master passcode must be at least 10 characters, and wrong PINs are
--      also limited across the whole card, not only per note.
--   5. New messages and uploads are rate limited and capped.
--   6. The message-format rule applies to every new row, even if older rows
--      do not match it yet.
--
-- After running it, add yourself as Admin (replace the email):
--
--   insert into public.card_admins (user_id)
--   select id from auth.users where email = 'YOUR-ADMIN-EMAIL'
--   on conflict (user_id) do nothing;
--
-- Check it worked:
--
--   select u.email from public.card_admins a join auth.users u on u.id = a.user_id;
-- =============================================================================

create extension if not exists pgcrypto;

-- -----------------------------------------------------------------------------
-- 1. Admin allowlist
-- -----------------------------------------------------------------------------
create table if not exists public.card_admins (
  user_id uuid primary key references auth.users(id) on delete cascade,
  added_at timestamptz not null default now()
);

alter table public.card_admins enable row level security;
revoke all on public.card_admins from public, anon, authenticated;

create or replace function public.is_card_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.card_admins a where a.user_id = auth.uid()
  );
$$;

revoke all on function public.is_card_admin() from public;
grant execute on function public.is_card_admin() to anon, authenticated;

-- Delete: Admin only. Remove every older delete policy first, because some
-- earlier scripts allowed any signed-in user.
do $$
declare
  r record;
begin
  for r in
    select policyname from pg_policies
    where schemaname = 'public' and tablename = 'messages' and cmd = 'DELETE'
  loop
    execute format('drop policy if exists %I on public.messages', r.policyname);
  end loop;
end $$;

create policy "card admin can delete messages"
  on public.messages
  for delete
  to authenticated
  using (public.is_card_admin());

grant delete on table public.messages to authenticated;
revoke delete on table public.messages from anon;
revoke update on table public.messages from anon, authenticated;

-- -----------------------------------------------------------------------------
-- 2. Reads go through the card_messages view
-- -----------------------------------------------------------------------------
-- The view runs with its owner's rights (security_invoker = false) so that
-- anonymous visitors do not need SELECT on public.messages. It returns every
-- note, but hides the audio path of private notes unless you are Admin.
-- Supabase's linter flags security-definer views; here that is intentional.
drop policy if exists "anyone can read messages" on public.messages;
drop policy if exists "card admin can read messages" on public.messages;

create policy "card admin can read messages"
  on public.messages
  for select
  to authenticated
  using (public.is_card_admin());

revoke select on table public.messages from anon;
grant select on table public.messages to authenticated;
grant insert on table public.messages to anon, authenticated;

create or replace view public.card_messages
with (security_invoker = false) as
select
  m.id,
  m.type,
  m.name,
  m.text,
  m.font,
  m.duration,
  m.mime_type,
  m.created_at,
  m.is_private,
  case
    when m.is_private and not public.is_card_admin() then null
    else m.audio_path
  end as audio_path
from public.messages m;

alter view public.card_messages set (security_invoker = false);
grant select on public.card_messages to anon, authenticated;
revoke insert, update, delete on public.card_messages from public, anon, authenticated;

-- -----------------------------------------------------------------------------
-- 3. Private recordings: random file names and a 30-second unlock window
-- -----------------------------------------------------------------------------
create or replace function public.create_private_voice_message(
  message_id uuid,
  sender_name text,
  duration_seconds integer,
  mime_type text,
  audio_path text,
  pin text
) returns uuid
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_name text := btrim(coalesce(sender_name, ''));
  v_pin text := btrim(coalesce(pin, ''));
  v_mime text := lower(btrim(coalesce(mime_type, '')));
begin
  if message_id is null then
    raise exception 'That recording could not be saved.';
  end if;
  if char_length(v_name) < 1 or char_length(v_name) > 40 then
    raise exception 'Please enter your name.';
  end if;
  if duration_seconds is null or duration_seconds < 1 or duration_seconds > 180 then
    raise exception 'Voice messages must be between 1 second and 3 minutes.';
  end if;
  if v_pin !~ '^[0-9]{4}$' then
    raise exception 'Enter a 4-digit PIN.';
  end if;
  -- The file name is its own random id, so it cannot be worked out from the
  -- message id that every visitor can see.
  if audio_path is null
     or audio_path !~ '^private/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.(webm|m4a|ogg|mp3|wav)$'
     or split_part(audio_path, '/', 2) like message_id::text || '.%'
  then
    raise exception 'Private recordings must use a private path.';
  end if;
  if v_mime !~ '^(audio/webm|audio/mp4|audio/ogg|audio/mpeg|audio/wav|audio/x-wav)($|;)' then
    raise exception 'That recording format is not supported.';
  end if;

  insert into public.messages (
    id, type, name, text, font, duration, mime_type, audio_path, is_private
  ) values (
    message_id, 'voice', v_name, null, null, duration_seconds, v_mime, audio_path, true
  );

  insert into public.message_pins (message_id, pin_hash)
  values (message_id, crypt(v_pin, gen_salt('bf', 8)));

  return message_id;
end;
$$;

revoke all on function public.create_private_voice_message(uuid, text, integer, text, text, text) from public;
grant execute on function public.create_private_voice_message(uuid, text, integer, text, text, text) to anon, authenticated;

-- -----------------------------------------------------------------------------
-- 4. PIN checks: card-wide limit and a long master passcode
-- -----------------------------------------------------------------------------
create or replace function public.unlock_voice_message(message_id uuid, provided_pin text)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_path text;
  v_hash text;
  v_master text;
  v_ok boolean := false;
  v_recent integer;
  v_recent_all integer;
  v_pin text := btrim(coalesce(provided_pin, ''));
begin
  if message_id is null or char_length(v_pin) < 4 or char_length(v_pin) > 64 then
    return jsonb_build_object('ok', false, 'error', 'Incorrect PIN');
  end if;

  -- One check at a time, so parallel guesses cannot slip past the limits.
  perform pg_advisory_xact_lock(hashtext('leaving-card-pin-check'));

  select m.audio_path, p.pin_hash
    into v_path, v_hash
  from public.messages m
  left join public.message_pins p on p.message_id = m.id
  where m.id = unlock_voice_message.message_id
    and m.is_private
    and m.type = 'voice';

  if not found then
    return jsonb_build_object('ok', false, 'error', 'Incorrect PIN');
  end if;

  delete from public.pin_attempts where attempted_at < now() - interval '1 day';

  select count(*) into v_recent
  from public.pin_attempts a
  where a.message_id = unlock_voice_message.message_id
    and a.attempted_at > now() - interval '15 minutes';

  select count(*) into v_recent_all
  from public.pin_attempts a
  where a.attempted_at > now() - interval '15 minutes';

  if v_recent >= 5 or v_recent_all >= 30 then
    return jsonb_build_object('ok', false, 'error', 'Too many attempts. Wait a few minutes and try again.');
  end if;

  if v_hash is not null and v_hash = crypt(v_pin, v_hash) then
    v_ok := true;
  elsif char_length(v_pin) >= 10 then
    -- The master passcode only counts when it is at least 10 characters,
    -- so it can never be a short number that is easy to guess.
    select s.master_pin_hash into v_master from public.card_secrets s where s.id = 1;
    if v_master is not null and v_master = crypt(v_pin, v_master) then
      v_ok := true;
    end if;
  end if;

  if not v_ok or v_path is null or v_path not like 'private/%' then
    insert into public.pin_attempts (message_id) values (unlock_voice_message.message_id);
    return jsonb_build_object('ok', false, 'error', 'Incorrect PIN');
  end if;

  delete from public.pin_attempts a where a.message_id = unlock_voice_message.message_id;
  delete from public.voice_playback_grants where expires_at < now();
  insert into public.voice_playback_grants (object_name, expires_at)
  values (v_path, now() + interval '30 seconds')
  on conflict (object_name) do update set expires_at = excluded.expires_at;

  return jsonb_build_object('ok', true, 'audio_path', v_path);
end;
$$;

revoke all on function public.unlock_voice_message(uuid, text) from public;
grant execute on function public.unlock_voice_message(uuid, text) to anon, authenticated;

-- -----------------------------------------------------------------------------
-- 5. Rate limits and caps
-- -----------------------------------------------------------------------------
-- Messages: at most 40 new notes in any 10 minutes, and 1,000 in total.
-- The server also sets created_at so it cannot be back-dated.
create or replace function public.limit_new_messages()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_recent integer;
  v_total integer;
begin
  perform pg_advisory_xact_lock(hashtext('leaving-card-new-message'));
  select count(*) into v_recent from public.messages where created_at > now() - interval '10 minutes';
  if v_recent >= 40 then
    raise exception 'The card is very busy right now. Please try again in a few minutes.';
  end if;
  select count(*) into v_total from public.messages;
  if v_total >= 1000 then
    raise exception 'The card is full. Please contact the organiser.';
  end if;
  new.created_at := now();
  return new;
end;
$$;

revoke all on function public.limit_new_messages() from public, anon, authenticated;

drop trigger if exists messages_limit_new on public.messages;
create trigger messages_limit_new
  before insert on public.messages
  for each row execute function public.limit_new_messages();

-- Uploads: only well-formed file names, at most 40 uploads in any 10 minutes,
-- and 1,000 files in total.
create or replace function public.voice_upload_allowed()
returns boolean
language sql
stable
security definer
set search_path = public, storage
as $$
  select
    (select count(*) from storage.objects o
      where o.bucket_id = 'voice-messages'
        and o.created_at > now() - interval '10 minutes') < 40
    and
    (select count(*) from storage.objects o
      where o.bucket_id = 'voice-messages') < 1000;
$$;

revoke all on function public.voice_upload_allowed() from public;
grant execute on function public.voice_upload_allowed() to anon, authenticated;

drop policy if exists "anon can upload voice messages" on storage.objects;
create policy "anon can upload voice messages"
  on storage.objects
  for insert
  to anon, authenticated
  with check (
    bucket_id = 'voice-messages'
    and name ~ '^(private/)?[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.(webm|m4a|ogg|mp3|wav)$'
    and public.voice_upload_allowed()
  );

drop policy if exists "anon can read voice messages" on storage.objects;
drop policy if exists "read voice messages" on storage.objects;
create policy "read voice messages"
  on storage.objects
  for select
  to anon, authenticated
  using (
    bucket_id = 'voice-messages'
    and (
      name not like 'private/%'
      or public.is_card_admin()
      or public.voice_grant_active(name)
    )
  );

drop policy if exists "anon can delete voice messages" on storage.objects;
drop policy if exists "anon can update voice messages" on storage.objects;
drop policy if exists "authenticated can delete voice messages" on storage.objects;
drop policy if exists "card admin can delete voice messages" on storage.objects;
create policy "card admin can delete voice messages"
  on storage.objects
  for delete
  to authenticated
  using (bucket_id = 'voice-messages' and public.is_card_admin());

-- -----------------------------------------------------------------------------
-- 6. Message-format rule for every new row
-- -----------------------------------------------------------------------------
-- NOT VALID means new rows must match even if some older rows do not. If all
-- older rows already match, the rule is validated for them too.
do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'messages_text_shape' and conrelid = 'public.messages'::regclass
  ) then
    alter table public.messages
      add constraint messages_text_shape check (
        (type = 'text' and text is not null and char_length(trim(text)) between 1 and 400
          and font in ('caveat', 'dancing', 'greatvibes', 'patrick', 'indie', 'homemade')
          and duration is null and mime_type is null and audio_path is null)
        or
        (type = 'voice' and text is null and font is null
          and duration is not null and duration between 1 and 180
          and audio_path is not null and char_length(audio_path) > 0)
      ) not valid;
  end if;
  begin
    alter table public.messages validate constraint messages_text_shape;
  exception when check_violation then
    raise notice 'messages_text_shape applies to new rows. Some older rows do not match it yet.';
  end;
end $$;
