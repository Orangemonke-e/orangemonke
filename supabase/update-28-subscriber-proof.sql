-- Monke Icon Maker: get the subscriber background by sending a screenshot that an admin checks
-- (🖼️ Backgrounds → 🔒 Get the subscriber background, and ⚙️ Settings → 🛡️ Admin → 📸 Subscriber requests).
-- Run once in Supabase: SQL Editor > new blank snippet > paste all of this > Run. Safe to run again.
--
-- Screenshots go in a PRIVATE bucket: only the person who sent one and admins can open it, and the site deletes it
-- as soon as it's approved or denied. An approved request is what marks someone as a subscriber.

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
