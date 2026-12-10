-- Monke Icon Maker: community gallery setup for Supabase.
-- Run this once in your Supabase project: Dashboard > SQL Editor > New query > paste all of this > Run.
-- It is safe to run again; it won't delete anything.

-- ───────────────────────── Profiles ─────────────────────────
-- One row per account. Usernames are unique (ignoring capital letters) and can't be changed.
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  username text not null check (username ~ '^[a-z0-9_]{3,20}$'),
  display_name text not null check (char_length(btrim(display_name)) between 1 and 30),
  avatar_url text,                       -- empty means the default grey monke
  is_admin boolean not null default false,
  banned boolean not null default false,
  created_at timestamptz not null default now()
);
create unique index if not exists profiles_username_key on public.profiles (lower(username));

-- Makes the profile when someone signs up, from the username and display name they typed.
-- If the username is already taken, the whole sign-up is cancelled.
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, username, display_name)
  values (new.id,
          lower(new.raw_user_meta_data->>'username'),
          btrim(coalesce(new.raw_user_meta_data->>'display_name', new.raw_user_meta_data->>'username')));
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- Lets the sign-up form say "that username is taken" before you submit.
create or replace function public.username_available(name text) returns boolean
language sql stable security definer set search_path = public as $$
  select not exists (select 1 from public.profiles where lower(username) = lower(name));
$$;

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select is_admin from public.profiles where id = auth.uid()), false);
$$;

create or replace function public.is_banned() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select banned from public.profiles where id = auth.uid()), false);
$$;

alter table public.profiles enable row level security;
grant select on public.profiles to anon, authenticated;
drop policy if exists "Profiles are public" on public.profiles;
create policy "Profiles are public" on public.profiles for select using (true);
drop policy if exists "Edit your own profile" on public.profiles;
create policy "Edit your own profile" on public.profiles for update
  using (id = auth.uid()) with check (id = auth.uid());
-- People may only change their display name (not their username, admin or banned flags).
revoke insert, update, delete on public.profiles from anon, authenticated;
grant update (display_name) on public.profiles to authenticated;

-- ───────────────────────── Posts ─────────────────────────
create table if not exists public.posts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  image_path text not null,              -- file in the "icons" storage bucket
  title text check (title is null or char_length(title) <= 40),
  report_count int not null default 0,
  hidden boolean not null default false, -- hidden automatically after 3 reports
  created_at timestamptz not null default now()
);
create index if not exists posts_created_idx on public.posts (created_at desc);

alter table public.posts enable row level security;
drop policy if exists "See visible posts" on public.posts;
create policy "See visible posts" on public.posts for select using (
  (not hidden and not exists (select 1 from public.profiles p where p.id = posts.user_id and p.banned))
  or user_id = auth.uid() or public.is_admin());
drop policy if exists "Share your own icons" on public.posts;
create policy "Share your own icons" on public.posts for insert to authenticated with check (
  user_id = auth.uid() and not public.is_banned()
  and image_path like auth.uid()::text || '/%');
drop policy if exists "Delete your own posts, or any as admin" on public.posts;
create policy "Delete your own posts, or any as admin" on public.posts for delete to authenticated
  using (user_id = auth.uid() or public.is_admin());
revoke insert, update, delete on public.posts from anon, authenticated;
grant select on public.posts to anon, authenticated;
grant insert (image_path, title) on public.posts to authenticated;
grant delete on public.posts to authenticated;

-- Spam guard: at most 20 shares per account per day.
create or replace function public.limit_posts() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if (select count(*) from public.posts where user_id = new.user_id and created_at > now() - interval '1 day') >= 20 then
    raise exception 'You can share up to 20 icons a day. Try again tomorrow.';
  end if;
  return new;
end $$;
drop trigger if exists posts_limit on public.posts;
create trigger posts_limit before insert on public.posts for each row execute function public.limit_posts();

-- ───────────────────────── Reports ─────────────────────────
-- One report per person per post. 3 reports hide the post until an admin looks at it.
create table if not exists public.reports (
  post_id uuid not null references public.posts(id) on delete cascade,
  reporter_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (post_id, reporter_id)
);
alter table public.reports enable row level security;
drop policy if exists "Report posts" on public.reports;
create policy "Report posts" on public.reports for insert to authenticated
  with check (reporter_id = auth.uid() and not public.is_banned());
drop policy if exists "See your own reports, or all as admin" on public.reports;
create policy "See your own reports, or all as admin" on public.reports for select to authenticated
  using (reporter_id = auth.uid() or public.is_admin());
revoke insert, update, delete on public.reports from anon, authenticated;
grant select, insert on public.reports to authenticated;

create or replace function public.count_report() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update public.posts
     set report_count = (select count(*) from public.reports where post_id = new.post_id),
         hidden = hidden or (select count(*) from public.reports where post_id = new.post_id) >= 3
   where id = new.post_id;
  return new;
end $$;
drop trigger if exists reports_count on public.reports;
create trigger reports_count after insert on public.reports for each row execute function public.count_report();

-- ───────────────────────── Admin tools ─────────────────────────
-- Put a reported post back (clears its reports).
create or replace function public.admin_restore_post(post uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  delete from public.reports where post_id = post;
  update public.posts set hidden = false, report_count = 0 where id = post;
end $$;

-- Ban or unban an account. Banned accounts can't share or report, and their posts are hidden.
create or replace function public.admin_set_banned(target uuid, ban boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  if target = auth.uid() then raise exception 'You can''t ban yourself'; end if;
  update public.profiles set banned = ban where id = target;
end $$;

revoke execute on function public.admin_restore_post(uuid) from public, anon;
revoke execute on function public.admin_set_banned(uuid, boolean) from public, anon;
grant execute on function public.admin_restore_post(uuid) to authenticated;
grant execute on function public.admin_set_banned(uuid, boolean) to authenticated;
grant execute on function public.username_available(text) to anon, authenticated;

-- ───────────────────────── Image storage ─────────────────────────
-- Public bucket for shared icons: PNG/WebP only, up to 1 MB each.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('icons', 'icons', true, 1048576, array['image/png', 'image/webp'])
on conflict (id) do update set public = true, file_size_limit = 1048576, allowed_mime_types = array['image/png', 'image/webp'];

drop policy if exists "Upload icons to your own folder" on storage.objects;
create policy "Upload icons to your own folder" on storage.objects for insert to authenticated
  with check (bucket_id = 'icons' and (storage.foldername(name))[1] = auth.uid()::text and not public.is_banned());
drop policy if exists "Delete your own icon files, or any as admin" on storage.objects;
create policy "Delete your own icon files, or any as admin" on storage.objects for delete to authenticated
  using (bucket_id = 'icons' and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()));

-- ───────────────────────── Profile pictures ─────────────────────────

-- Each account can point at one picture in its own folder of the "avatars" storage bucket.
alter table public.profiles add column if not exists avatar_path text;
alter table public.profiles drop constraint if exists profiles_avatar_path_check;
alter table public.profiles add constraint profiles_avatar_path_check
  check (avatar_path is null or avatar_path like id::text || '/%');
-- People may change their display name and picture, nothing else.
revoke update on public.profiles from anon, authenticated;
grant update (display_name, avatar_path) on public.profiles to authenticated;

-- Public bucket for profile pictures: PNG/WebP/JPEG only, up to 512 KB each.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('avatars', 'avatars', true, 524288, array['image/png', 'image/webp', 'image/jpeg'])
on conflict (id) do update set public = true, file_size_limit = 524288, allowed_mime_types = array['image/png', 'image/webp', 'image/jpeg'];

drop policy if exists "Upload a picture to your own folder" on storage.objects;
create policy "Upload a picture to your own folder" on storage.objects for insert to authenticated
  with check (bucket_id = 'avatars' and (storage.foldername(name))[1] = auth.uid()::text and not public.is_banned());
drop policy if exists "Delete your own pictures, or any as admin" on storage.objects;
create policy "Delete your own pictures, or any as admin" on storage.objects for delete to authenticated
  using (bucket_id = 'avatars' and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()));

-- Admins can put someone's picture back to the grey monke.
create or replace function public.admin_clear_avatar(target uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  update public.profiles set avatar_path = null where id = target;
end $$;
revoke execute on function public.admin_clear_avatar(uuid) from public, anon;
grant execute on function public.admin_clear_avatar(uuid) to authenticated;

-- ───────────────────────── Bad word filter ─────────────────────────
-- Icon titles, usernames and display names with a banned word or phrase are refused before they're saved.
-- It catches common tricks (sh1t, $hit, f u c k, fuuuck) without blocking innocent words that just
-- contain a bad one (class, Scunthorpe). Running this also deletes already-posted icons with a bad title.
--
-- To add a word later:     insert into public.banned_words (word) values ('newword') on conflict do nothing;
-- To remove one:           delete from public.banned_words where word = 'oldword';
-- To add a phrase:         insert into public.banned_phrases (phrase) values ('two words') on conflict do nothing;
-- (Words are lowercase letters only. "anywhere = true" also catches the word hidden inside other text,
--  so only use it for words that never appear inside innocent ones.)

create table if not exists public.banned_words (
  word text primary key check (word ~ '^[a-z]+$'),
  anywhere boolean not null default false
);
alter table public.banned_words enable row level security;   -- no policies: the list isn't readable from the site
revoke all on public.banned_words from anon, authenticated;

insert into public.banned_words (word, anywhere) values
 ('fuck', true), ('fvck', true), ('phuck', true), ('phuk', false), ('fck', false),
 ('biatch', false), ('btch', false), ('azz', false), ('fuk', false), ('fucking', true), ('motherfucker', true), ('wtf', false), ('stfu', false),
 ('shit', false), ('bullshit', false), ('shite', false),
 ('ass', false), ('arse', false), ('asshole', false), ('arsehole', false), ('jackass', false), ('dumbass', false),
 ('bitch', false), ('bastard', false), ('dick', false), ('cock', false), ('prick', false), ('pussy', false),
 ('cunt', false), ('twat', false), ('wank', false), ('wanker', false), ('bellend', false), ('bollocks', false),
 ('piss', false), ('slut', false), ('whore', false), ('slag', false), ('hoe', false),
 ('porn', false), ('porno', false), ('sex', false), ('sexy', false), ('nude', false), ('naked', false),
 ('boob', false), ('tits', false), ('titty', false), ('penis', false), ('vagina', false), ('dildo', false), ('cum', false),
 ('horny', false), ('rape', false), ('rapist', false), ('pedo', false), ('paedo', false),
 ('nazi', false), ('hitler', false), ('kys', false), ('killyourself', true),
 ('nigger', true), ('nigga', true), ('faggot', true), ('fag', false), ('retard', false), ('retarded', false),
 ('tranny', false), ('spic', false), ('chink', false), ('kike', false), ('wetback', false), ('coon', false), ('paki', false)
on conflict (word) do nothing;

create table if not exists public.banned_phrases (
  phrase text primary key check (phrase ~ '^[a-z]+( [a-z]+)+$')   -- lowercase words separated by single spaces
);
alter table public.banned_phrases enable row level security;   -- not readable from the site
revoke all on public.banned_phrases from anon, authenticated;

-- Phrases that are only bad together: "beach" is fine, "you beach" isn't.
insert into public.banned_phrases (phrase) values
 ('you beach'), ('u beach'), ('ur beach'), ('ya beach'), ('yo beach'),
 ('you a beach'), ('u a beach'), ('ur a beach'), ('your a beach'), ('youre a beach'), ('you re a beach'), ('u r a beach'),
 ('son of a beach'), ('sons of beaches'), ('beach please'), ('shut up beach'), ('shutup beach'),
 ('stupid beach'), ('dumb beach'), ('ugly beach'), ('fat beach'), ('lil beach'), ('little beach you')
on conflict (phrase) do nothing;

-- true if the text has a banned word or phrase. Used by the rules below, and by the site to warn before posting.
create or replace function public.has_bad_words(t text) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare
  n text;    -- lowercase, with look-alike symbols turned into letters
  sq text;   -- n with everything but letters removed and repeated letters squashed (catches "f u c k", "fuuuck")
  ws text;   -- the words of n, one space apart, with a space at each end (for phrases)
  wsq text;  -- ws with repeated letters squashed ("you beeeach")
  sfx constant text := '(s|es|ed|er|ers|ing|in|y|ty|head|heads|face|hole|holes)?$';
  pass int;
begin
  if t is null or btrim(t) = '' then return false; end if;
  -- Numbers and symbols can stand for more than one letter ("1" = i or l, "2" = s or z, "6" = g or b), so try two readings.
  for pass in 1..2 loop
    -- "!" and "|" only count as letters inside a word ("Sh!t"), not as punctuation at the end ("beach!").
    n := translate(regexp_replace(lower(t), '[!|]+(?![a-z0-9@$!|+(<€])', ' ', 'g'), '013457@$!|2689+(<€', case pass when 1 then 'oieastasiisgbgtcce' else 'oleastasllzbbgtcce' end);
    sq := regexp_replace(regexp_replace(n, '[^a-z]', '', 'g'), '(.)\1+', '\1', 'g');
    ws := ' ' || btrim(regexp_replace(n, '[^a-z]+', ' ', 'g')) || ' ';
    wsq := regexp_replace(ws, '(.)\1+', '\1', 'g');
    if exists (
        -- whole words (plus endings like -s, -ing, -head), also with repeated letters squashed for longer words
        select 1 from public.banned_words w, regexp_split_to_table(n, '[^a-z]+') tok
         where tok <> ''
           and (tok ~ ('^' || w.word || sfx)
                or (length(regexp_replace(w.word, '(.)\1+', '\1', 'g')) >= 4
                    and regexp_replace(tok, '(.)\1+', '\1', 'g') ~ ('^' || regexp_replace(w.word, '(.)\1+', '\1', 'g') || sfx))))
      or exists (
        -- the worst words, even when hidden inside other text or spaced out
        select 1 from public.banned_words w
         where w.anywhere and strpos(sq, regexp_replace(w.word, '(.)\1+', '\1', 'g')) > 0)
      or exists (
        -- phrases that are only bad together, like "you beach"
        select 1 from public.banned_phrases b
         where strpos(ws, ' ' || b.phrase || ' ') > 0
            or strpos(wsq, ' ' || regexp_replace(b.phrase, '(.)\1+', '\1', 'g') || ' ') > 0)
    then return true; end if;
  end loop;
  return false;
end $$;
revoke execute on function public.has_bad_words(text) from public;
grant execute on function public.has_bad_words(text) to anon, authenticated;

-- Refuse icon titles with bad words.
create or replace function public.check_post_words() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if public.has_bad_words(new.title) then
    raise exception 'That title has a word that isn''t allowed.' using errcode = 'check_violation';
  end if;
  return new;
end $$;
drop trigger if exists posts_bad_words on public.posts;
create trigger posts_bad_words before insert on public.posts for each row execute function public.check_post_words();

-- Refuse usernames and display names with bad words (this also stops sign-ups with them).
create or replace function public.check_profile_words() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if public.has_bad_words(new.username) or public.has_bad_words(new.display_name) then
    raise exception 'That name has a word that isn''t allowed.' using errcode = 'check_violation';
  end if;
  return new;
end $$;
drop trigger if exists profiles_bad_words on public.profiles;
create trigger profiles_bad_words before insert or update of username, display_name on public.profiles
  for each row execute function public.check_profile_words();

-- Clean up anything already posted with a bad title.
delete from public.posts where public.has_bad_words(title);

-- ───────────────────────── Emoji reactions ─────────────────────────
-- Each signed-in person can add each reaction once per icon, and take it back.
-- The reactions are: monke (the custom orange monke), heart, fire, laugh, wow, thumbs.

create table if not exists public.reactions (
  post_id uuid not null references public.posts(id) on delete cascade,
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  emoji text not null check (emoji in ('monke', 'heart', 'fire', 'laugh', 'wow', 'thumbs')),
  created_at timestamptz not null default now(),
  primary key (post_id, user_id, emoji)
);
create index if not exists reactions_post_idx on public.reactions (post_id);

alter table public.reactions enable row level security;
drop policy if exists "Reactions are public" on public.reactions;
create policy "Reactions are public" on public.reactions for select using (true);
drop policy if exists "React as yourself" on public.reactions;
create policy "React as yourself" on public.reactions for insert to authenticated
  with check (user_id = auth.uid() and not public.is_banned()
              and exists (select 1 from public.posts p where p.id = post_id and not p.hidden));
drop policy if exists "Take back your own reactions" on public.reactions;
create policy "Take back your own reactions" on public.reactions for delete to authenticated
  using (user_id = auth.uid());
revoke all on public.reactions from anon, authenticated;
grant select on public.reactions to anon, authenticated;
grant insert (post_id, emoji) on public.reactions to authenticated;
grant delete on public.reactions to authenticated;

-- Totals per icon, so the site doesn't have to download every single reaction.
create or replace view public.reaction_counts with (security_invoker = on) as
  select post_id, emoji, count(*)::int as n from public.reactions group by post_id, emoji;
grant select on public.reaction_counts to anon, authenticated;

-- ───────────────────────── Comments ─────────────────────────
-- Comments are up to 200 characters and go through the bad word filter. People can delete their own comments,
-- and the owner of an icon can delete comments on it. 3 reports hide a comment until an admin checks it.

create table if not exists public.comments (
  id uuid primary key default gen_random_uuid(),
  post_id uuid not null references public.posts(id) on delete cascade,
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  body text not null check (char_length(btrim(body)) between 1 and 200),
  report_count int not null default 0,
  hidden boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists comments_post_idx on public.comments (post_id, created_at);

alter table public.comments enable row level security;
drop policy if exists "See visible comments" on public.comments;
create policy "See visible comments" on public.comments for select using (
  (not hidden and not exists (select 1 from public.profiles p where p.id = comments.user_id and p.banned))
  or user_id = auth.uid() or public.is_admin());
drop policy if exists "Comment as yourself" on public.comments;
create policy "Comment as yourself" on public.comments for insert to authenticated
  with check (user_id = auth.uid() and not public.is_banned()
              and exists (select 1 from public.posts p where p.id = post_id and not p.hidden));
drop policy if exists "Delete your comments, comments on your icons, or any as admin" on public.comments;
create policy "Delete your comments, comments on your icons, or any as admin" on public.comments for delete to authenticated
  using (user_id = auth.uid() or public.is_admin()
         or exists (select 1 from public.posts p where p.id = post_id and p.user_id = auth.uid()));
revoke all on public.comments from anon, authenticated;
grant select on public.comments to anon, authenticated;
-- Replies: a comment can say which comment it answers. If that one is deleted, the reply stays.
alter table public.comments add column if not exists reply_to uuid references public.comments(id) on delete set null;
grant insert (post_id, body, reply_to) on public.comments to authenticated;
grant delete on public.comments to authenticated;

-- Bad words, length and spam checks. A reply must be to a comment on the same icon.
create or replace function public.check_comment() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.body := btrim(new.body);
  if public.has_bad_words(new.body) then
    raise exception 'That comment has a word that isn''t allowed.' using errcode = 'check_violation';
  end if;
  if (select count(*) from public.comments where user_id = new.user_id and created_at > now() - interval '1 hour') >= 30 then
    raise exception 'You can post up to 30 comments an hour. Try again later.';
  end if;
  if new.reply_to is not null and not exists (select 1 from public.comments where id = new.reply_to and post_id = new.post_id) then
    raise exception 'That comment isn''t there any more.';
  end if;
  return new;
end $$;
drop trigger if exists comments_check on public.comments;
create trigger comments_check before insert on public.comments for each row execute function public.check_comment();

-- Comment totals per icon (only counting comments the person looking can see).
create or replace view public.comment_counts with (security_invoker = on) as
  select post_id, count(*)::int as n from public.comments group by post_id;
grant select on public.comment_counts to anon, authenticated;

-- Reporting comments: one report per person per comment, 3 reports hide it.
create table if not exists public.comment_reports (
  comment_id uuid not null references public.comments(id) on delete cascade,
  reporter_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (comment_id, reporter_id)
);
alter table public.comment_reports enable row level security;
drop policy if exists "Report comments" on public.comment_reports;
create policy "Report comments" on public.comment_reports for insert to authenticated
  with check (reporter_id = auth.uid() and not public.is_banned());
drop policy if exists "See your own comment reports, or all as admin" on public.comment_reports;
create policy "See your own comment reports, or all as admin" on public.comment_reports for select to authenticated
  using (reporter_id = auth.uid() or public.is_admin());
revoke all on public.comment_reports from anon, authenticated;
grant select on public.comment_reports to authenticated;
grant insert (comment_id) on public.comment_reports to authenticated;

create or replace function public.count_comment_report() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update public.comments
     set report_count = (select count(*) from public.comment_reports where comment_id = new.comment_id),
         hidden = hidden or (select count(*) from public.comment_reports where comment_id = new.comment_id) >= 3
   where id = new.comment_id;
  return new;
end $$;
drop trigger if exists comment_reports_count on public.comment_reports;
create trigger comment_reports_count after insert on public.comment_reports for each row execute function public.count_comment_report();

-- Admins can put a reported comment back.
create or replace function public.admin_restore_comment(target uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  delete from public.comment_reports where comment_id = target;
  update public.comments set hidden = false, report_count = 0 where id = target;
end $$;
revoke execute on function public.admin_restore_comment(uuid) from public, anon;
grant execute on function public.admin_restore_comment(uuid) to authenticated;

-- ───────────────────────── Update notifications ─────────────────────────
-- Stores the devices that turned on notifications. Nobody can read this list from the site: devices can only add
-- or remove themselves, and only an admin (through the notify-update function) can get the list to send to.

create table if not exists public.push_subscriptions (
  endpoint text primary key,
  p256dh text not null,
  auth_secret text not null,
  user_id uuid references public.profiles(id) on delete set null,
  created_at timestamptz not null default now()
);
alter table public.push_subscriptions enable row level security;   -- no policies: no direct access from the site
revoke all on public.push_subscriptions from anon, authenticated;

-- Only real browser push services are accepted (Chrome/Android, Firefox, Safari/iPhone, Edge/Windows).
create or replace function public.is_push_endpoint(url text) returns boolean
language sql immutable as $$
  select url ~ '^https://(fcm\.googleapis\.com|updates\.push\.services\.mozilla\.com|push\.services\.mozilla\.com|web\.push\.apple\.com|[a-z0-9.-]+\.notify\.windows\.com)/'
     and char_length(url) <= 1000;
$$;

-- Called by the site when someone turns notifications on (or to refresh their device's details).
create or replace function public.subscribe_push(p_endpoint text, p_p256dh text, p_auth text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_push_endpoint(p_endpoint) then raise exception 'Not a browser push address'; end if;
  if p_p256dh !~ '^[A-Za-z0-9_-]{80,100}$' or p_auth !~ '^[A-Za-z0-9_-]{16,32}$' then raise exception 'Bad push keys'; end if;
  insert into public.push_subscriptions (endpoint, p256dh, auth_secret, user_id)
  values (p_endpoint, p_p256dh, p_auth, auth.uid())
  on conflict (endpoint) do update set p256dh = excluded.p256dh, auth_secret = excluded.auth_secret,
    user_id = coalesce(excluded.user_id, push_subscriptions.user_id);
end $$;

-- Called by the site when someone turns notifications off.
create or replace function public.unsubscribe_push(p_endpoint text) returns void
language sql security definer set search_path = public as $$
  delete from public.push_subscriptions where endpoint = p_endpoint;
$$;

-- For the notify-update function: the devices to send to (admins only).
create or replace function public.admin_push_targets() returns table (endpoint text, p256dh text, auth_secret text)
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  return query select s.endpoint, s.p256dh, s.auth_secret from public.push_subscriptions s;
end $$;

-- For the notify-update function: forget devices whose browser says they're gone (admins only).
create or replace function public.admin_remove_push(p_endpoints text[]) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  delete from public.push_subscriptions where endpoint = any(p_endpoints);
end $$;

revoke execute on function public.subscribe_push(text, text, text) from public;
revoke execute on function public.unsubscribe_push(text) from public;
revoke execute on function public.admin_push_targets() from public, anon;
revoke execute on function public.admin_remove_push(text[]) from public, anon;
grant execute on function public.subscribe_push(text, text, text) to anon, authenticated;
grant execute on function public.unsubscribe_push(text) to anon, authenticated;
grant execute on function public.admin_push_targets() to authenticated;
grant execute on function public.admin_remove_push(text[]) to authenticated;

-- ───────────────────────── Comment notifications ─────────────────────────
-- When someone comments on an icon, the icon's owner and everyone else who commented on it get a notification
-- (if they turned notifications on while signed in). Nobody is notified about their own comment.
-- A comment can only trigger its notifications once, right after it's posted, by the person who wrote it.
-- The list of devices to notify is only ever read by the sender function, never by the site.

alter table public.comments add column if not exists notified boolean not null default false;

-- Step 1 (as the commenter): "I just posted this comment, please notify people." Only works once, within 5 minutes.
create or replace function public.claim_comment_notification(p_comment uuid) returns boolean
language plpgsql security definer set search_path = public as $$
declare ok boolean;
begin
  update public.comments set notified = true
   where id = p_comment and user_id = auth.uid() and not notified and created_at > now() - interval '5 minutes'
     and not public.is_banned()
  returning true into ok;
  return coalesce(ok, false);
end $$;

-- Step 2 (sender function only): which devices to notify, and what to say. Each person gets one notification: "replied to
-- you" beats "comment on your icon", which beats "comment on an icon you commented on". Never about your own comment.
create or replace function public.comment_push_targets(p_comment uuid)
returns table (endpoint text, p256dh text, auth_secret text, kind text, author_name text, post_title text, body text, post_id uuid)
language sql stable security definer set search_path = public as $$
  with c as (select * from public.comments where id = p_comment),
       p as (select posts.* from public.posts join c on posts.id = c.post_id),
       who as (
         select distinct on (uid) uid, kind from (
           select r.user_id as uid, 'reply'::text as kind, 1 as rank from public.comments r, c where r.id = c.reply_to and r.user_id <> c.user_id
           union all
           select p.user_id, 'owner', 2 from p, c where p.user_id <> c.user_id
           union all
           select cm.user_id, 'thread', 3 from public.comments cm, c where cm.post_id = c.post_id and cm.id <> c.id and cm.user_id <> c.user_id
         ) x order by uid, rank
       )
  select s.endpoint, s.p256dh, s.auth_secret, who.kind,
         (select display_name from public.profiles where id = c.user_id), coalesce(p.title, ''), c.body, c.post_id
    from who join public.push_subscriptions s on s.user_id = who.uid, c, p;
$$;

-- Sender function only: forget devices whose browser says they're gone.
create or replace function public.service_remove_push(p_endpoints text[]) returns void
language sql security definer set search_path = public as $$
  delete from public.push_subscriptions where endpoint = any(p_endpoints);
$$;

revoke execute on function public.claim_comment_notification(uuid) from public, anon;
grant execute on function public.claim_comment_notification(uuid) to authenticated;
revoke execute on function public.comment_push_targets(uuid) from public, anon, authenticated;
revoke execute on function public.service_remove_push(text[]) from public, anon, authenticated;
grant execute on function public.comment_push_targets(uuid) to service_role;
grant execute on function public.service_remove_push(text[]) to service_role;

-- ───────────────────────── Remix ─────────────────────────
-- Icons shared to the gallery also save their design settings (colours, accessories, background and so on), so
-- other people can tap Remix to load that design into the editor. Name tags aren't saved. If an icon was made
-- by remixing another one, it remembers which, so the original creator gets the credit.

alter table public.posts add column if not exists design jsonb
  check (design is null or (jsonb_typeof(design) = 'object' and pg_column_size(design) < 4000));
alter table public.posts add column if not exists remix_of uuid references public.posts(id) on delete set null;
grant insert (image_path, title, design, remix_of) on public.posts to authenticated;

-- Off topic: icons that aren't Gorilla Tag monkes get their own section of the gallery.
alter table public.posts add column if not exists off_topic boolean not null default false;
create index if not exists posts_topic_created_idx on public.posts (off_topic, created_at desc);
grant insert (image_path, title, design, remix_of, off_topic) on public.posts to authenticated;

-- Move an icon between the main gallery and Off topic. Only the person who shared it, or an admin, can move it.
create or replace function public.set_post_topic(p_post uuid, p_off boolean) returns boolean
language plpgsql security definer set search_path = public as $$
declare ok boolean;
begin
  if auth.uid() is null or public.is_banned() then return false; end if;
  update public.posts set off_topic = coalesce(p_off, false)
   where id = p_post and (user_id = auth.uid() or public.is_admin())
  returning true into ok;
  return coalesce(ok, false);
end $$;
revoke execute on function public.set_post_topic(uuid, boolean) from public, anon;
grant execute on function public.set_post_topic(uuid, boolean) to authenticated;

-- ───────────────────────── Profiles: descriptions and followers ─────────────────────────
-- Everyone can write a short description (up to 160 characters, through the bad word filter) and follow other
-- accounts. Follower counts are public. People can only follow and unfollow as themselves.

-- Descriptions
alter table public.profiles add column if not exists bio text check (bio is null or char_length(bio) <= 160);
revoke update on public.profiles from anon, authenticated;
grant update (display_name, avatar_path, bio) on public.profiles to authenticated;

-- The bad word filter now checks descriptions too.
create or replace function public.check_profile_words() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if public.has_bad_words(new.username) or public.has_bad_words(new.display_name) or public.has_bad_words(new.bio) then
    raise exception 'That has a word that isn''t allowed.' using errcode = 'check_violation';
  end if;
  new.bio := nullif(btrim(new.bio), '');
  return new;
end $$;
drop trigger if exists profiles_bad_words on public.profiles;
create trigger profiles_bad_words before insert or update of username, display_name, bio on public.profiles
  for each row execute function public.check_profile_words();

-- Followers
create table if not exists public.follows (
  follower_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  followee_id uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (follower_id, followee_id),
  check (follower_id <> followee_id)
);
create index if not exists follows_followee_idx on public.follows (followee_id);
alter table public.follows enable row level security;
drop policy if exists "Follows are public" on public.follows;
create policy "Follows are public" on public.follows for select using (true);
drop policy if exists "Follow as yourself" on public.follows;
create policy "Follow as yourself" on public.follows for insert to authenticated
  with check (follower_id = auth.uid() and not public.is_banned());
drop policy if exists "Unfollow as yourself" on public.follows;
create policy "Unfollow as yourself" on public.follows for delete to authenticated using (follower_id = auth.uid());
revoke all on public.follows from anon, authenticated;
grant select on public.follows to anon, authenticated;
grant insert (followee_id) on public.follows to authenticated;
grant delete on public.follows to authenticated;

-- Followers / following / icons counts for a profile.
create or replace function public.profile_stats(p_user uuid)
returns table (followers int, following int, icons int)
language sql stable security definer set search_path = public as $$
  select (select count(*)::int from public.follows where followee_id = p_user),
         (select count(*)::int from public.follows where follower_id = p_user),
         (select count(*)::int from public.posts where user_id = p_user and not hidden);
$$;
grant execute on function public.profile_stats(uuid) to anon, authenticated;

-- ───────────────────────── Likes and follower notifications ─────────────────────────
-- Likes: each signed-in person can like each icon once. Every icon keeps a like count, so the gallery can show the
-- most liked icons first.
-- Follower notifications: when someone follows you, you get a notification (if you turned notifications on while
-- signed in). Following and unfollowing someone over and over only notifies them once a day.

-- ───────── Likes ─────────
alter table public.posts add column if not exists like_count int not null default 0;
create index if not exists posts_likes_idx on public.posts (like_count desc, created_at desc);

create table if not exists public.likes (
  post_id uuid not null references public.posts(id) on delete cascade,
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (post_id, user_id)
);
alter table public.likes enable row level security;
drop policy if exists "Likes are public" on public.likes;
create policy "Likes are public" on public.likes for select using (true);
drop policy if exists "Like as yourself" on public.likes;
create policy "Like as yourself" on public.likes for insert to authenticated
  with check (user_id = auth.uid() and not public.is_banned()
              and exists (select 1 from public.posts p where p.id = post_id and not p.hidden));
drop policy if exists "Unlike as yourself" on public.likes;
create policy "Unlike as yourself" on public.likes for delete to authenticated using (user_id = auth.uid());
revoke all on public.likes from anon, authenticated;
grant select on public.likes to anon, authenticated;
grant insert (post_id) on public.likes to authenticated;
grant delete on public.likes to authenticated;

-- Keep each icon's like count up to date.
create or replace function public.count_likes() returns trigger
language plpgsql security definer set search_path = public as $$
declare pid uuid := coalesce(new.post_id, old.post_id);
begin
  update public.posts set like_count = (select count(*) from public.likes where post_id = pid) where id = pid;
  return null;
end $$;
drop trigger if exists likes_count on public.likes;
create trigger likes_count after insert or delete on public.likes for each row execute function public.count_likes();
-- (in case any likes already exist)
update public.posts p set like_count = (select count(*) from public.likes l where l.post_id = p.id);

-- ───────── Follower notifications ─────────
create table if not exists public.follow_notices (
  follower_id uuid not null references public.profiles(id) on delete cascade,
  followee_id uuid not null references public.profiles(id) on delete cascade,
  sent_at timestamptz not null default now(),
  primary key (follower_id, followee_id)
);
alter table public.follow_notices enable row level security;   -- no policies: only used by the functions below
revoke all on public.follow_notices from anon, authenticated;

-- Step 1 (as the new follower): "I just followed this person, please tell them." Returns the follower's id,
-- or nothing if they don't really follow them, or were already announced in the last day.
create or replace function public.claim_follow_notification(p_followee uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null or public.is_banned() then return null; end if;
  if not exists (select 1 from public.follows where follower_id = me and followee_id = p_followee
                 and created_at > now() - interval '5 minutes') then return null; end if;
  if exists (select 1 from public.follow_notices where follower_id = me and followee_id = p_followee
             and sent_at > now() - interval '1 day') then return null; end if;
  insert into public.follow_notices (follower_id, followee_id) values (me, p_followee)
  on conflict (follower_id, followee_id) do update set sent_at = now();
  return me;
end $$;

-- Step 2 (sender function only): the new follower's name, and the devices of the person they followed.
create or replace function public.follow_push_targets(p_follower uuid, p_followee uuid)
returns table (endpoint text, p256dh text, auth_secret text, follower_name text, follower_username text)
language sql stable security definer set search_path = public as $$
  select s.endpoint, s.p256dh, s.auth_secret, f.display_name, f.username
    from public.push_subscriptions s, public.profiles f
   where s.user_id = p_followee and f.id = p_follower and p_follower <> p_followee;
$$;

revoke execute on function public.claim_follow_notification(uuid) from public, anon;
grant execute on function public.claim_follow_notification(uuid) to authenticated;
revoke execute on function public.follow_push_targets(uuid, uuid) from public, anon, authenticated;
grant execute on function public.follow_push_targets(uuid, uuid) to service_role;

-- ───────────────────────── Like notifications ─────────────────────────
-- When someone likes one of your icons, you get a notification (if you turned notifications on while signed in).
-- You're never notified about your own likes, and liking/unliking the same icon over and over only notifies once a day.

create table if not exists public.like_notices (
  liker_id uuid not null references public.profiles(id) on delete cascade,
  post_id uuid not null references public.posts(id) on delete cascade,
  sent_at timestamptz not null default now(),
  primary key (liker_id, post_id)
);
alter table public.like_notices enable row level security;   -- no policies: only used by the functions below
revoke all on public.like_notices from anon, authenticated;

-- Step 1 (as the person who liked): "I just liked this icon, please tell its owner." Returns the liker's id, or
-- nothing if they don't really like it, it's their own icon, or the owner was already told in the last day.
create or replace function public.claim_like_notification(p_post uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null or public.is_banned() then return null; end if;
  if not exists (select 1 from public.likes l join public.posts p on p.id = l.post_id
                  where l.post_id = p_post and l.user_id = me and p.user_id <> me
                    and l.created_at > now() - interval '5 minutes') then return null; end if;
  if exists (select 1 from public.like_notices where liker_id = me and post_id = p_post
             and sent_at > now() - interval '1 day') then return null; end if;
  insert into public.like_notices (liker_id, post_id) values (me, p_post)
  on conflict (liker_id, post_id) do update set sent_at = now();
  return me;
end $$;

-- Step 2 (sender function only): the liker's name, the icon's title, and the owner's devices.
create or replace function public.like_push_targets(p_liker uuid, p_post uuid)
returns table (endpoint text, p256dh text, auth_secret text, liker_name text, post_title text)
language sql stable security definer set search_path = public as $$
  select s.endpoint, s.p256dh, s.auth_secret, l.display_name, coalesce(p.title, '')
    from public.posts p
    join public.push_subscriptions s on s.user_id = p.user_id
    join public.profiles l on l.id = p_liker
   where p.id = p_post and p.user_id <> p_liker;
$$;

revoke execute on function public.claim_like_notification(uuid) from public, anon;
grant execute on function public.claim_like_notification(uuid) to authenticated;
revoke execute on function public.like_push_targets(uuid, uuid) from public, anon, authenticated;
grant execute on function public.like_push_targets(uuid, uuid) to service_role;

-- ───────────────────────── Live updates ─────────────────────────
-- Turns on Supabase Realtime for the gallery, so new icons, likes, reactions, comments and follows show up for
-- everyone straight away, without refreshing. Realtime follows the same rules as the rest of the site: people only
-- receive changes they're allowed to see. Private tables (like the notification devices) are not included.

do $$ begin
  if not exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    create publication supabase_realtime;
  end if;
end $$;

do $$ declare t text; begin
  foreach t in array array['posts', 'comments', 'reactions', 'follows'] loop
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;

-- ───────────────────────── Lock in (update-17) ─────────────────────────
-- Locks are private: only the icon's owner and admins can see them.

create table if not exists public.post_locks (
  post_id uuid primary key references public.posts(id) on delete cascade,
  by_admin boolean not null default false,   -- true when an admin locked someone else's icon
  locked_at timestamptz not null default now()
);
alter table public.post_locks enable row level security;
revoke all on public.post_locks from anon, authenticated;
grant select on public.post_locks to authenticated;
drop policy if exists "owner or admin can see locks" on public.post_locks;
create policy "owner or admin can see locks" on public.post_locks for select to authenticated
  using (public.is_admin() or exists (select 1 from public.posts p where p.id = post_id and p.user_id = auth.uid()));

-- Lock (p_lock = true): the owner or an admin. Unlock (p_lock = false): admins only.
create or replace function public.set_post_lock(p_post uuid, p_lock boolean) returns boolean
language plpgsql security definer set search_path = public as $$
declare owner uuid;
begin
  if auth.uid() is null or public.is_banned() then return false; end if;
  select user_id into owner from public.posts where id = p_post;
  if owner is null then return false; end if;
  if coalesce(p_lock, false) then
    if owner <> auth.uid() and not public.is_admin() then return false; end if;
    insert into public.post_locks (post_id, by_admin) values (p_post, owner <> auth.uid())
      on conflict (post_id) do update set by_admin = public.post_locks.by_admin or excluded.by_admin;
  else
    if not public.is_admin() then return false; end if;
    delete from public.post_locks where post_id = p_post;
  end if;
  return true;
end $$;
revoke execute on function public.set_post_lock(uuid, boolean) from public, anon;
grant execute on function public.set_post_lock(uuid, boolean) to authenticated;

-- Moving an icon: the owner (unless it's locked) or an admin.
-- When an admin moves someone else's icon, it's force locked there, so they can't move it back.
create or replace function public.set_post_topic(p_post uuid, p_off boolean) returns boolean
language plpgsql security definer set search_path = public as $$
declare owner uuid;
begin
  if auth.uid() is null or public.is_banned() then return false; end if;
  update public.posts set off_topic = coalesce(p_off, false)
   where id = p_post
     and (public.is_admin() or (user_id = auth.uid() and not exists (select 1 from public.post_locks l where l.post_id = p_post)))
  returning user_id into owner;
  if owner is null then return false; end if;
  if owner <> auth.uid() then
    insert into public.post_locks (post_id, by_admin) values (p_post, true)
      on conflict (post_id) do update set by_admin = true;
  end if;
  return true;
end $$;
revoke execute on function public.set_post_topic(uuid, boolean) from public, anon;
grant execute on function public.set_post_topic(uuid, boolean) to authenticated;

-- ───────────────────────── Talk to Orangemonke (update-18) ─────────────────────────
-- Up to 300 characters, through the bad word filter, one message per person per day (UK time).

create table if not exists public.fan_messages (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  body text not null check (char_length(btrim(body)) between 1 and 300),
  picked_on date,                -- the day it was shown to Orangemonke (null = still waiting)
  created_at timestamptz not null default now()
);
create index if not exists fan_messages_user_idx on public.fan_messages (user_id, created_at desc);
create index if not exists fan_messages_waiting_idx on public.fan_messages (user_id) where picked_on is null;
create unique index if not exists fan_messages_one_a_day on public.fan_messages (picked_on) where picked_on is not null;

alter table public.fan_messages enable row level security;
drop policy if exists "See your own messages, or all as admin" on public.fan_messages;
create policy "See your own messages, or all as admin" on public.fan_messages for select to authenticated
  using (user_id = auth.uid() or public.is_admin());
drop policy if exists "Send as yourself" on public.fan_messages;
create policy "Send as yourself" on public.fan_messages for insert to authenticated
  with check (user_id = auth.uid() and not public.is_banned());
drop policy if exists "Delete your own messages, or any as admin" on public.fan_messages;
create policy "Delete your own messages, or any as admin" on public.fan_messages for delete to authenticated
  using (user_id = auth.uid() or public.is_admin());
revoke all on public.fan_messages from anon, authenticated;
grant select, delete on public.fan_messages to authenticated;
grant insert (body) on public.fan_messages to authenticated;

create or replace function public.uk_today() returns date
language sql stable as $$ select (now() at time zone 'Europe/London')::date $$;

create or replace function public.check_fan_message() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.body := btrim(new.body);
  new.picked_on := null;
  if public.has_bad_words(new.body) then
    raise exception 'That message has a word that isn''t allowed.' using errcode = 'check_violation';
  end if;
  if exists (select 1 from public.fan_messages where user_id = new.user_id
             and (created_at at time zone 'Europe/London')::date = public.uk_today()) then
    raise exception 'You can send one message a day. Come back tomorrow!';
  end if;
  return new;
end $$;
drop trigger if exists fan_messages_check on public.fan_messages;
create trigger fan_messages_check before insert on public.fan_messages for each row execute function public.check_fan_message();

-- Today's message (admins only). The first time it's asked for each day, it picks a random person who has a
-- message waiting, then one of their waiting messages at random, so people who send lots don't win more often.
-- p_skip = true deletes today's message (e.g. if it's mean) and picks another.
create or replace function public.todays_fan_message(p_skip boolean default false)
returns table (id uuid, body text, created_at timestamptz, picked_on date, user_id uuid, username text, display_name text, avatar_path text, waiting int)
language plpgsql security definer set search_path = public as $$
declare d date := public.uk_today(); who uuid;
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  if p_skip then delete from public.fan_messages m where m.picked_on = d; end if;
  if not exists (select 1 from public.fan_messages m where m.picked_on = d) then
    select m.user_id into who from public.fan_messages m join public.profiles p on p.id = m.user_id
     where m.picked_on is null and not p.banned group by m.user_id order by random() limit 1;
    if who is not null then
      update public.fan_messages set picked_on = d
       where fan_messages.id = (select m.id from public.fan_messages m where m.user_id = who and m.picked_on is null order by random() limit 1);
    end if;
  end if;
  return query
    select m.id, m.body, m.created_at, m.picked_on, m.user_id, p.username, p.display_name, p.avatar_path,
           (select count(*)::int from public.fan_messages w join public.profiles wp on wp.id = w.user_id where w.picked_on is null and not wp.banned)
      from public.fan_messages m join public.profiles p on p.id = m.user_id where m.picked_on = d
    union all
    select null, null, null, null, null, null, null, null,
           (select count(*)::int from public.fan_messages w join public.profiles wp on wp.id = w.user_id where w.picked_on is null and not wp.banned)
     where not exists (select 1 from public.fan_messages m where m.picked_on = d);
end $$;
revoke execute on function public.todays_fan_message(boolean) from public, anon;
grant execute on function public.todays_fan_message(boolean) to authenticated;

-- ───────────────────────── Replies to messages (update-19) ─────────────────────────
alter table public.fan_messages add column if not exists reply text;
alter table public.fan_messages add column if not exists replied_at timestamptz;
alter table public.fan_messages drop constraint if exists fan_messages_reply_check;
alter table public.fan_messages add constraint fan_messages_reply_check check (reply is null or char_length(btrim(reply)) between 1 and 500);

-- Reply (or change your reply). An empty reply removes it.
create or replace function public.reply_fan_message(p_id uuid, p_reply text) returns boolean
language plpgsql security definer set search_path = public as $$
declare r text := nullif(btrim(coalesce(p_reply, '')), '');
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  if r is not null and public.has_bad_words(r) then
    raise exception 'That reply has a word that isn''t allowed.' using errcode = 'check_violation';
  end if;
  update public.fan_messages set reply = r, replied_at = case when r is null then null else now() end where id = p_id;
  return found;
end $$;
revoke execute on function public.reply_fan_message(uuid, text) from public, anon;
grant execute on function public.reply_fan_message(uuid, text) to authenticated;

-- ───────────────────────── Safety filter (update-20 to update-23) ─────────────────────────
create or replace function public.discord_re(part text) returns text
language sql immutable as $$
  select case part
    when 'got' then 'g[^a-z0-9]{0,3}[o0][^a-z0-9]{0,3}t'
    when 'mid' then '(?:[^a-z0-9]{0,3}(?:a|an|ur|your|u|ya|any))?[^a-z0-9]{0,3}'
    when 'disc' then 'd[^a-z0-9]{0,3}[i1!|l][^a-z0-9]{0,3}[s5$z][^a-z0-9]{0,3}[c(<k][^a-z0-9]{0,3}[o0](?:[^a-z0-9]{0,3}r[^a-z0-9]{0,3}d)?'
  end $$;

create or replace function public.censor_discord(t text, prev text default null) returns text
language plpgsql immutable as $$
declare g text := public.discord_re('got'); m text := public.discord_re('mid'); d text := public.discord_re('disc');
begin
  if t is null then return null; end if;
  t := regexp_replace(t, '(^|[^a-z0-9])' || g || m || d, '\1***', 'gi');
  if prev is not null and prev ~* (g || m || '[^a-z0-9]*$') then
    t := regexp_replace(t, '^([^a-z0-9]*)' || d, '\1***', 'i');
  end if;
  return t;
end $$;
grant execute on function public.censor_discord(text, text) to anon, authenticated;

create or replace function public.censor_discord_comment() returns trigger
language plpgsql security definer set search_path = public as $$
declare prev text;
begin
  select c.body into prev from public.comments c
   where c.user_id = new.user_id and c.created_at > now() - interval '15 minutes'
     and (tg_op = 'INSERT' or c.id <> new.id)
   order by c.created_at desc limit 1;
  new.body := public.censor_discord(new.body, prev);
  return new;
end $$;
drop trigger if exists aa_censor_discord on public.comments;
create trigger aa_censor_discord before insert or update of body on public.comments for each row execute function public.censor_discord_comment();

create or replace function public.censor_discord_fan() returns trigger
language plpgsql security definer set search_path = public as $$
begin new.body := public.censor_discord(new.body); return new; end $$;
drop trigger if exists aa_censor_discord on public.fan_messages;
create trigger aa_censor_discord before insert or update of body on public.fan_messages for each row execute function public.censor_discord_fan();

create or replace function public.censor_discord_post() returns trigger
language plpgsql security definer set search_path = public as $$
begin new.title := public.censor_discord(new.title); return new; end $$;
drop trigger if exists aa_censor_discord on public.posts;
create trigger aa_censor_discord before insert or update of title on public.posts for each row execute function public.censor_discord_post();

create or replace function public.censor_discord_profile() returns trigger
language plpgsql security definer set search_path = public as $$
begin new.display_name := public.censor_discord(new.display_name); new.bio := public.censor_discord(new.bio); return new; end $$;
drop trigger if exists aa_censor_discord on public.profiles;
create trigger aa_censor_discord before insert or update of display_name, bio on public.profiles for each row execute function public.censor_discord_profile();

update public.comments set body = public.censor_discord(body) where body is distinct from public.censor_discord(body);
update public.fan_messages set body = public.censor_discord(body) where body is distinct from public.censor_discord(body);
update public.posts set title = public.censor_discord(title) where title is distinct from public.censor_discord(title);
update public.profiles set display_name = public.censor_discord(display_name), bio = public.censor_discord(bio)
 where display_name is distinct from public.censor_discord(display_name) or bio is distinct from public.censor_discord(bio);

create or replace function public.discord_re(part text) returns text
language sql immutable as $$
  select case part
    when 'got' then '(?:g[^a-z0-9]{0,3}[o0][^a-z0-9]{0,3}t|have|hav|haf|has|use|using|add|on|ur|your|yur|whats|wats|what[^a-z0-9]{0,2}s|what[^a-z0-9]{1,3}is|send|join)'
    when 'mid' then '(?:[^a-z0-9]{0,3}(?:a|an|ur|your|u|ya|any|my|me|me[^a-z0-9]{1,3}on|on|the))?[^a-z0-9]{0,3}'
    when 'disc' then '(?:d[^a-z0-9]{0,3}[i1!|l][^a-z0-9]{0,3}[s5$z][^a-z0-9]{0,3}[c(<k][^a-z0-9]{0,3}[o0](?:[^a-z0-9]{0,3}r[^a-z0-9]{0,3}d)?|dc(?![a-z0-9]))'
    when 'ask' then '^[^a-z0-9]*(?:(?:do|does|d)[^a-z0-9]{1,3})?(?:(?:u|you|ya|yu|ye)[^a-z0-9]{1,3})?(?:have|hav|got|use|has)(?:[^a-z0-9]{1,3}(?:it|one|that|ir))?[^a-z0-9]*$'
  end $$;

create or replace function public.censor_discord(t text, prev text default null) returns text
language plpgsql immutable as $$
declare g text := public.discord_re('got'); m text := public.discord_re('mid'); d text := public.discord_re('disc');
begin
  if t is null then return null; end if;
  t := regexp_replace(t, '(^|[^a-z0-9])' || g || m || d, '\1***', 'gi');
  if prev is not null and prev ~* ('(^|[^a-z0-9])' || g || m || '[^a-z0-9]*$') then
    t := regexp_replace(t, '^([^a-z0-9]*)' || d, '\1***', 'i');
  end if;
  return t;
end $$;

create or replace function public.censor_discord_comment() returns trigger
language plpgsql security definer set search_path = public as $$
declare prev text; prev_id uuid; d text := public.discord_re('disc');
begin
  select c.body, c.id into prev, prev_id from public.comments c
   where c.user_id = new.user_id and c.created_at > now() - interval '15 minutes'
     and (tg_op = 'INSERT' or c.id <> new.id)
   order by c.created_at desc limit 1;
  new.body := public.censor_discord(new.body, prev);
  if tg_op = 'INSERT' and prev_id is not null and new.body ~* public.discord_re('ask') and prev ~* ('(^|[^a-z0-9])' || d) then
    update public.comments set body = regexp_replace(body, '(^|[^a-z0-9])' || d, '\1***', 'gi') where id = prev_id;
  end if;
  return new;
end $$;

update public.comments set body = public.censor_discord(body) where body is distinct from public.censor_discord(body);
update public.fan_messages set body = public.censor_discord(body) where body is distinct from public.censor_discord(body);
update public.posts set title = public.censor_discord(title) where title is distinct from public.censor_discord(title);
update public.profiles set display_name = public.censor_discord(display_name), bio = public.censor_discord(bio)
 where display_name is distinct from public.censor_discord(display_name) or bio is distinct from public.censor_discord(bio);

create or replace function public.hash_out(t text, pat text) returns text
language plpgsql immutable as $$
declare pos int; s text; n int := 0;
begin
  if t is null then return null; end if;
  loop
    n := n + 1; exit when n > 50;
    pos := regexp_instr(t, pat, 1, 1, 0, 'i'); exit when pos = 0;
    s := regexp_substr(t, pat, 1, 1, 'i'); exit when s is null or s = '';
    t := overlay(t placing repeat('#', length(s)) from pos for length(s));
  end loop;
  return t;
end $$;

create or replace function public.censor_discord(t text, prev text default null) returns text
language plpgsql immutable as $$
declare g text := public.discord_re('got'); m text := public.discord_re('mid'); d text := public.discord_re('disc');
begin
  if t is null then return null; end if;
  t := public.hash_out(t, '(?<![a-z0-9])' || g || m || d);
  if prev is not null and prev ~* ('(^|[^a-z0-9])' || g || m || '[^a-z0-9]*$') then
    t := public.hash_out(t, '(?<=^[^a-z0-9]{0,5})' || d);
  end if;
  return t;
end $$;

create or replace function public.censor_discord_comment() returns trigger
language plpgsql security definer set search_path = public as $$
declare prev text; prev_id uuid; d text := public.discord_re('disc');
begin
  select c.body, c.id into prev, prev_id from public.comments c
   where c.user_id = new.user_id and c.created_at > now() - interval '15 minutes'
     and (tg_op = 'INSERT' or c.id <> new.id)
   order by c.created_at desc limit 1;
  new.body := public.censor_discord(new.body, prev);
  if tg_op = 'INSERT' and prev_id is not null and new.body ~* public.discord_re('ask') and prev ~* ('(^|[^a-z0-9])' || d) then
    update public.comments set body = public.hash_out(body, '(?<![a-z0-9])' || d) where id = prev_id;
  end if;
  return new;
end $$;

update public.comments set body = replace(body, '***', '###') where body like '%***%';
update public.fan_messages set body = replace(body, '***', '###') where body like '%***%';
update public.posts set title = replace(title, '***', '###') where title like '%***%';
update public.profiles set display_name = replace(display_name, '***', '###'), bio = replace(bio, '***', '###')
 where display_name like '%***%' or bio like '%***%';

-- ───────────────────────── ✨ More cosmetics (update-24) ─────────────────────────
create table if not exists public.cosmetics (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(btrim(name)) between 1 and 40),
  slot text not null default 'head' check (slot in ('head', 'body', 'other')),
  image_path text not null check (char_length(image_path) < 200),
  x int not null, y int not null, w int not null check (w between 1 and 4096), h int not null check (h between 1 and 4096),
  created_by uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now()
);
alter table public.cosmetics enable row level security;
drop policy if exists "Everyone can see cosmetics" on public.cosmetics;
create policy "Everyone can see cosmetics" on public.cosmetics for select using (true);
drop policy if exists "Admins add cosmetics" on public.cosmetics;
create policy "Admins add cosmetics" on public.cosmetics for insert to authenticated
  with check (public.is_admin() and created_by = auth.uid() and image_path like (auth.uid()::text || '/cosmetics/%'));
drop policy if exists "Admins remove cosmetics" on public.cosmetics;
create policy "Admins remove cosmetics" on public.cosmetics for delete to authenticated using (public.is_admin());
revoke all on public.cosmetics from anon, authenticated;
grant select on public.cosmetics to anon, authenticated;
grant insert (name, slot, image_path, x, y, w, h) on public.cosmetics to authenticated;
grant delete on public.cosmetics to authenticated;
drop policy if exists "Admins edit cosmetics" on public.cosmetics;
create policy "Admins edit cosmetics" on public.cosmetics for update to authenticated
  using (public.is_admin())
  with check (public.is_admin() and image_path like (auth.uid()::text || '/cosmetics/%'));
grant update (name, slot, image_path, x, y, w, h) on public.cosmetics to authenticated;

-- ───────────────────────── 🎥 Making-of videos (update-26) ─────────────────────────
alter table public.posts add column if not exists video_path text;
alter table public.posts drop constraint if exists posts_video_path_check;
alter table public.posts add constraint posts_video_path_check check (
  video_path is null or video_path ~ ('^' || user_id::text || '/[a-z0-9]{1,20}\.(mp4|webm)$'));
grant insert (image_path, title, design, remix_of, off_topic, video_path) on public.posts to authenticated;

-- Public bucket for the videos: MP4/WebM only, up to 20 MB each.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('videos', 'videos', true, 20971520, array['video/mp4', 'video/webm'])
on conflict (id) do update set public = true, file_size_limit = 20971520, allowed_mime_types = array['video/mp4', 'video/webm'];

drop policy if exists "Upload videos to your own folder" on storage.objects;
create policy "Upload videos to your own folder" on storage.objects for insert to authenticated
  with check (bucket_id = 'videos' and (storage.foldername(name))[1] = auth.uid()::text and not public.is_banned());
drop policy if exists "Delete your own videos, or any as admin" on storage.objects;
create policy "Delete your own videos, or any as admin" on storage.objects for delete to authenticated
  using (bucket_id = 'videos' and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()));

-- ───────────────────────── 🟢 Last online, admins only (update-27) ─────────────────────────
create table if not exists public.last_seen (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  seen_at timestamptz not null default now()
);
alter table public.last_seen enable row level security;
drop policy if exists "Admins see when people were online" on public.last_seen;
create policy "Admins see when people were online" on public.last_seen for select to authenticated
  using (public.is_admin() or user_id = auth.uid());
revoke all on public.last_seen from anon, authenticated;
grant select on public.last_seen to authenticated;

-- "I'm here": only ever updates your own time, and only if the last one is more than 2 minutes old.
create or replace function public.touch_last_seen() returns void
language sql security definer set search_path = public as $$
  insert into public.last_seen (user_id, seen_at)
  select auth.uid(), now() where auth.uid() is not null and exists (select 1 from public.profiles where id = auth.uid())
  on conflict (user_id) do update set seen_at = excluded.seen_at
  where public.last_seen.seen_at < now() - interval '2 minutes';
$$;
revoke execute on function public.touch_last_seen() from public, anon;
grant execute on function public.touch_last_seen() to authenticated;

-- Start everyone off with the last time they signed in, so there's something to see straight away.
insert into public.last_seen (user_id, seen_at)
select u.id, u.last_sign_in_at from auth.users u join public.profiles p on p.id = u.id
where u.last_sign_in_at is not null
on conflict (user_id) do nothing;

-- ───────────────────────── 📸 Subscriber background by screenshot (update-28) ─────────────────────────
create table if not exists public.sub_requests (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  image_path text check (image_path is null or char_length(image_path) < 200),
  status text not null default 'pending' check (status in ('pending', 'approved', 'denied')),
  created_at timestamptz not null default now(),
  decided_at timestamptz
);
create unique index if not exists sub_requests_one_pending on public.sub_requests (user_id) where status = 'pending';
create index if not exists sub_requests_user_idx on public.sub_requests (user_id, created_at desc);
alter table public.sub_requests enable row level security;
drop policy if exists "See your own requests, or all as admin" on public.sub_requests;
create policy "See your own requests, or all as admin" on public.sub_requests for select to authenticated
  using (user_id = auth.uid() or public.is_admin());
drop policy if exists "Send a request with your own screenshot" on public.sub_requests;
create policy "Send a request with your own screenshot" on public.sub_requests for insert to authenticated
  with check (user_id = auth.uid() and status = 'pending' and not public.is_banned()
              and image_path like auth.uid()::text || '/%');
revoke all on public.sub_requests from anon, authenticated;
grant select on public.sub_requests to authenticated;
grant insert (image_path) on public.sub_requests to authenticated;

-- Admins approve or deny. Returns the screenshot's path so the site can delete the file.
create or replace function public.review_sub_request(p_id uuid, p_ok boolean) returns text
language plpgsql security definer set search_path = public as $$
declare path text;
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  select image_path into path from public.sub_requests where id = p_id and status = 'pending' for update;
  if not found then return null; end if;
  update public.sub_requests set status = case when p_ok then 'approved' else 'denied' end,
    decided_at = now(), image_path = null where id = p_id;
  return coalesce(path, '');
end $$;
revoke execute on function public.review_sub_request(uuid, boolean) from public, anon;
grant execute on function public.review_sub_request(uuid, boolean) to authenticated;

-- The private bucket for the screenshots: images only, up to 2 MB each.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('sub-proofs', 'sub-proofs', false, 2097152, array['image/png', 'image/jpeg', 'image/webp'])
on conflict (id) do update set public = false, file_size_limit = 2097152, allowed_mime_types = array['image/png', 'image/jpeg', 'image/webp'];
drop policy if exists "Send a subscriber screenshot to your own folder" on storage.objects;
create policy "Send a subscriber screenshot to your own folder" on storage.objects for insert to authenticated
  with check (bucket_id = 'sub-proofs' and (storage.foldername(name))[1] = auth.uid()::text and not public.is_banned());
drop policy if exists "Only you and admins can see subscriber screenshots" on storage.objects;
create policy "Only you and admins can see subscriber screenshots" on storage.objects for select to authenticated
  using (bucket_id = 'sub-proofs' and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()));
drop policy if exists "Delete your own subscriber screenshots, or any as admin" on storage.objects;
create policy "Delete your own subscriber screenshots, or any as admin" on storage.objects for delete to authenticated
  using (bucket_id = 'sub-proofs' and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()));

-- ───────────────────────── 👑 Owner, trusted admins and admin subscriber checks (update-29) ─────────────────────────
-- Change 'orangemonke' below to your own username if it's different.
alter table public.profiles add column if not exists is_owner boolean not null default false;
alter table public.profiles add column if not exists is_trusted boolean not null default false;
create unique index if not exists profiles_one_owner on public.profiles ((true)) where is_owner;

-- The owner: your own account's username. (Only set if there's no owner yet.)
update public.profiles set is_owner = true, is_admin = true
 where username = 'orangemonke' and not exists (select 1 from public.profiles where is_owner);

create or replace function public.is_owner() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select is_owner from public.profiles where id = auth.uid()), false);
$$;
create or replace function public.is_trusted() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select is_trusted and is_admin from public.profiles where id = auth.uid()), false);
$$;
-- Has this person proved they subscribed? (The owner always has.)
create or replace function public.is_verified_sub(u uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = u and is_owner)
      or exists (select 1 from public.sub_requests where user_id = u and status = 'approved');
$$;
revoke execute on function public.is_verified_sub(uuid) from public, anon, authenticated;

-- What the site needs to know about you.
create or replace function public.my_roles() returns table (is_owner boolean, is_trusted boolean, is_verified boolean)
language sql stable security definer set search_path = public as $$
  select coalesce(p.is_owner, false), coalesce(p.is_trusted and p.is_admin, false), public.is_verified_sub(auth.uid())
    from public.profiles p where p.id = auth.uid();
$$;
revoke execute on function public.my_roles() from public, anon;
grant execute on function public.my_roles() to authenticated;

-- Approve or deny a screenshot, with the rules above. Returns the screenshot's path so the site can delete the file.
create or replace function public.review_sub_request(p_id uuid, p_ok boolean) returns text
language plpgsql security definer set search_path = public as $$
declare req record; path text;
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  select * into req from public.sub_requests where id = p_id and status = 'pending' for update;
  if not found then return null; end if;
  if req.user_id = auth.uid() then raise exception 'You can''t check your own screenshot.'; end if;
  if exists (select 1 from public.profiles where id = req.user_id and is_admin) then
    if not (public.is_owner() or public.is_trusted()) then
      raise exception 'Only the owner or a trusted admin can check an admin''s screenshot.'; end if;
  elsif not (public.is_owner() or public.is_trusted() or public.is_verified_sub(auth.uid())) then
    raise exception 'Send your own subscriber screenshot first. Once it''s approved, you can check other people''s.';
  end if;
  path := req.image_path;
  update public.sub_requests set status = case when p_ok then 'approved' else 'denied' end,
    decided_at = now(), image_path = null where id = p_id;
  return coalesce(path, '');
end $$;
revoke execute on function public.review_sub_request(uuid, boolean) from public, anon;
grant execute on function public.review_sub_request(uuid, boolean) to authenticated;

-- 👑 The owner chooses who is a player, an admin or a trusted admin.
create or replace function public.set_role(p_username text, p_role text) returns text
language plpgsql security definer set search_path = public as $$
declare who record;
begin
  if not public.is_owner() then raise exception 'Only the owner can choose admins.'; end if;
  if p_role not in ('player', 'admin', 'trusted') then raise exception 'Unknown role'; end if;
  select id, display_name, is_owner into who from public.profiles where lower(username) = lower(btrim(p_username));
  if not found then raise exception 'There''s no account called @%.', btrim(p_username); end if;
  if who.is_owner then raise exception 'That''s you, the owner.'; end if;
  update public.profiles set is_admin = p_role <> 'player', is_trusted = p_role = 'trusted' where id = who.id;
  return who.display_name;
end $$;
revoke execute on function public.set_role(text, text) from public, anon;
grant execute on function public.set_role(text, text) to authenticated;

-- 👑 The owner's list of admins, with who has proved they subscribed.
create or replace function public.admin_team() returns table (id uuid, username text, display_name text, avatar_path text, is_owner boolean, is_trusted boolean, is_verified boolean)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'Only the owner can see this.'; end if;
  return query select p.id, p.username, p.display_name, p.avatar_path, p.is_owner, p.is_trusted, public.is_verified_sub(p.id)
    from public.profiles p where p.is_admin or p.is_owner order by p.is_owner desc, p.is_trusted desc, lower(p.username);
end $$;
revoke execute on function public.admin_team() from public, anon;
grant execute on function public.admin_team() to authenticated;

-- ───────────────────────── 🧩 Site blocks (update-30) ─────────────────────────
create table if not exists public.site_blocks (
  slot text primary key check (slot in ('draft', 'live')),
  data jsonb not null default '[]'::jsonb,
  updated_at timestamptz not null default now()
);
alter table public.site_blocks enable row level security;
drop policy if exists "Everyone can read the site blocks" on public.site_blocks;
create policy "Everyone can read the site blocks" on public.site_blocks for select using (true);
revoke all on public.site_blocks from anon, authenticated;
grant select on public.site_blocks to anon, authenticated;

create or replace function public.save_site_blocks(p_data jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'Only the owner can change the site blocks.'; end if;
  if jsonb_typeof(p_data) <> 'array' or pg_column_size(p_data) > 40000 then raise exception 'Those blocks are too big to save.'; end if;
  insert into public.site_blocks (slot, data, updated_at) values ('draft', p_data, now())
  on conflict (slot) do update set data = excluded.data, updated_at = now();
end $$;
revoke execute on function public.save_site_blocks(jsonb) from public, anon;
grant execute on function public.save_site_blocks(jsonb) to authenticated;

create or replace function public.publish_site_blocks() returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'Only the owner can publish the site blocks.'; end if;
  insert into public.site_blocks (slot, data, updated_at)
    select 'live', data, now() from public.site_blocks where slot = 'draft'
  on conflict (slot) do update set data = excluded.data, updated_at = now();
end $$;
revoke execute on function public.publish_site_blocks() from public, anon;
grant execute on function public.publish_site_blocks() to authenticated;

-- ───────────────────────── Make yourself admin ─────────────────────────
-- After you've created your own account on the site, run this line once (with your username):
--   update public.profiles set is_admin = true where username = 'your_username';
