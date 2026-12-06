-- Monke Icon Maker: the owner, trusted admins, and subscriber checks for admins.
-- Run once in Supabase: SQL Editor > new blank snippet > paste all of this > Run. Safe to run again.
-- (Needs update-28 (subscriber screenshots) first. New projects: setup.sql has it all.)
--
--  • The owner (the account named below) gets the subscriber background automatically and is the only one who can
--    choose admins and trusted admins (⚙️ Settings → 🛡️ Admin → 👑 Manage admins).
--  • Admins send a subscriber screenshot like everyone else. Only the owner or a trusted admin can check it.
--  • Admins can check players' screenshots only once their own has been approved. Nobody can check their own.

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
