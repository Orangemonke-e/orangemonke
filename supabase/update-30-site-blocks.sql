-- Monke Icon Maker: 🧩 Site blocks (⚙️ Settings → 🛡️ Admin → 🧩 Site blocks). The owner snaps simple blocks together
-- ("WHEN it's 25 December → DO turn on snow") to control announcements, events, effects and what new visitors see.
-- Run once in Supabase: SQL Editor > new blank snippet > paste all of this > Run. Safe to run again. Needs update-29 first.
--
-- There are two copies: the "draft" (only runs on the early access page, for trying out) and "live" (runs for everyone).
-- Everyone can read them; only the owner can save or publish.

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
