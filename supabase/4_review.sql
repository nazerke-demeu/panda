-- Panda: чек только прикрепляется, PRO включает учитель после проверки.
create or replace function private.payment_change() returns trigger language plpgsql security definer set search_path = '' as $$
declare want text := new.status; file text := new.receipt; tag text; till timestamptz;
begin
  if old.status not in ('pending', 'active') then raise exception 'already_decided'; end if;
  new.status := old.status; new.receipt := old.receipt; new.receipt_tag := old.receipt_tag; new.prev_until := old.prev_until;
  if old.user_id = auth.uid() and old.status = 'pending' and old.receipt is null and file is not null then
    select o.metadata ->> 'eTag' into tag from storage.objects o where o.bucket_id = 'receipts' and o.name = file and split_part(file, '/', 1) = old.user_id::text and split_part(file, '/', 2) = old.id::text;
    if tag is null then raise exception 'receipt_missing'; end if;
    perform pg_advisory_xact_lock(hashtext(tag));
    if exists (select 1 from public.payments p where p.receipt_tag = tag and p.id <> old.id) then raise exception 'receipt_used'; end if;
    new.receipt := file; new.receipt_tag := tag; new.claimed := true;
  elsif private.is_admin() and want in ('approved', 'rejected') then new.status := want; new.decided_at := now();
  end if;
  if old.status = 'pending' and new.status = 'approved' then
    select pro_until into till from public.memberships where user_id = old.user_id;
    new.prev_until := coalesce(till, now());
    insert into public.memberships as m (user_id, pro_until) values (old.user_id, now() + make_interval(months => old.months))
    on conflict (user_id) do update set pro_until = greatest(m.pro_until, now()) + make_interval(months => old.months);
  elsif old.status = 'active' and new.status = 'rejected' then
    update public.memberships set pro_until = coalesce(old.prev_until, now()) where user_id = old.user_id;
  end if;
  return new;
end $$;
