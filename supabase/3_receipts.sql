-- Panda: чек открывает PRO сразу, учитель проверяет его потом и может отменить.
alter table public.payments add column receipt text, add column receipt_tag text, add column prev_until timestamptz;
alter table public.payments drop constraint payments_status_check;
alter table public.payments add constraint payments_status_check check (status in ('pending', 'active', 'approved', 'rejected'));
drop index public.payments_one_pending;
create unique index payments_one_open on public.payments (user_id) where status in ('pending', 'active');
create index payments_tag on public.payments (receipt_tag) where receipt_tag is not null;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('receipts', 'receipts', false, 5242880, array['image/jpeg', 'image/png', 'image/webp', 'application/pdf']);

-- загрузить можно только к своей открытой заявке: <ученик>/<заявка>/<файл>
create function private.can_attach(path text) returns boolean language sql stable security definer set search_path = '' as
$$ select exists (select 1 from public.payments p where p.user_id = (select auth.uid()) and p.status = 'pending' and p.receipt is null
   and split_part(path, '/', 1) = p.user_id::text and split_part(path, '/', 2) = p.id::text and split_part(path, '/', 3) ~ '^[A-Za-z0-9._-]{1,60}$' and split_part(path, '/', 4) = '') $$;
create policy "receipts add" on storage.objects for insert to authenticated with check (bucket_id = 'receipts' and (select private.can_attach(name)));
create policy "receipts read" on storage.objects for select to authenticated using (bucket_id = 'receipts' and (split_part(name, '/', 1) = (select auth.uid())::text or (select private.is_admin())));
create policy "receipts delete" on storage.objects for delete to authenticated using (bucket_id = 'receipts' and (select private.is_admin()));

create or replace function private.payment_new() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  new.user_id := auth.uid(); new.student := private.who(); new.status := 'pending'; new.claimed := false; new.decided_at := null; new.created_at := now();
  new.receipt := null; new.receipt_tag := null; new.prev_until := null;
  select case new.months when 1 then price_1 else price_3 end into new.amount from public.settings where id = 1;
  if new.amount is null or (select kaspi_phone from public.settings where id = 1) = '' then raise exception 'payments_not_ready'; end if;
  new.code := 'PANDA-' || upper(substr(md5(gen_random_uuid()::text), 1, 5));
  return new;
end $$;
create or replace function private.payment_change() returns trigger language plpgsql security definer set search_path = '' as $$
declare want text := new.status; file text := new.receipt; tag text; till timestamptz;
begin
  if old.status not in ('pending', 'active') then raise exception 'already_decided'; end if;
  new.status := old.status; new.receipt := old.receipt; new.receipt_tag := old.receipt_tag; new.prev_until := old.prev_until;
  -- ученик прикрепил чек
  if old.user_id = auth.uid() and old.status = 'pending' and old.receipt is null and file is not null then
    select o.metadata ->> 'eTag' into tag from storage.objects o where o.bucket_id = 'receipts' and o.name = file and split_part(file, '/', 1) = old.user_id::text and split_part(file, '/', 2) = old.id::text;
    if tag is null then raise exception 'receipt_missing'; end if;
    perform pg_advisory_xact_lock(hashtext(tag));
    if exists (select 1 from public.payments p where p.receipt_tag = tag and p.id <> old.id) then raise exception 'receipt_used'; end if;
    new.receipt := file; new.receipt_tag := tag; new.claimed := true;
    -- кому уже отказывали, тем PRO включает учитель
    if not exists (select 1 from public.payments p where p.user_id = old.user_id and p.status = 'rejected') then new.status := 'active'; end if;
  elsif private.is_admin() and want in ('approved', 'rejected') then new.status := want; new.decided_at := now();
  end if;
  if old.status = 'pending' and new.status in ('active', 'approved') then
    select pro_until into till from public.memberships where user_id = old.user_id;
    new.prev_until := coalesce(till, now());
    insert into public.memberships as m (user_id, pro_until) values (old.user_id, now() + make_interval(months => old.months))
    on conflict (user_id) do update set pro_until = greatest(m.pro_until, now()) + make_interval(months => old.months);
  elsif old.status = 'active' and new.status = 'rejected' then
    update public.memberships set pro_until = coalesce(old.prev_until, now()) where user_id = old.user_id;
  end if;
  return new;
end $$;
revoke all on all functions in schema private from public, anon;
grant execute on function private.can_attach(text) to authenticated;
grant update (receipt) on public.payments to authenticated;
drop policy "change" on public.payments;
create policy "change" on public.payments for update to authenticated using (status in ('pending', 'active') and (user_id = (select auth.uid()) or (select private.is_admin()))) with check (user_id = (select auth.uid()) or (select private.is_admin()));
