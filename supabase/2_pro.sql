-- Panda PRO: оплата переводом на Kaspi, видеоуроки, домашние задания.
-- PRO включается только когда учитель (admin) подтверждает перевод.
create schema if not exists private;
revoke all on schema private from public, anon;
grant usage on schema private to authenticated;

create table public.admins (user_id uuid primary key references auth.users (id) on delete cascade);
create table public.memberships (user_id uuid primary key references auth.users (id) on delete cascade, pro_until timestamptz not null);
create table public.settings (
  id int primary key default 1 check (id = 1),
  kaspi_phone text not null default '' check (length(kaspi_phone) <= 30),
  kaspi_name text not null default '' check (length(kaspi_name) <= 60),
  price_1 int check (price_1 between 1 and 1000000),
  price_3 int check (price_3 between 1 and 1000000)
);
insert into public.settings (id) values (1);
create table public.payments (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users (id) on delete cascade,
  student text not null default '',
  months int not null check (months in (1, 3)),
  amount int not null default 0,
  code text not null default '',
  payer text not null check (length(payer) between 2 and 60),
  claimed boolean not null default false,
  status text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
  created_at timestamptz not null default now(),
  decided_at timestamptz
);
create unique index payments_one_pending on public.payments (user_id) where status = 'pending';
create index payments_user on public.payments (user_id);
create table public.videos (
  id uuid primary key default gen_random_uuid(),
  lesson int not null check (lesson between 1 and 99),
  title text not null check (length(title) between 2 and 120),
  url text not null check (url ~ '^https://[^\s"<>]+$' and length(url) <= 300),
  created_at timestamptz not null default now()
);
create table public.tasks (
  id uuid primary key default gen_random_uuid(),
  lesson int not null check (lesson between 1 and 99),
  title text not null check (length(title) between 2 and 120),
  body text not null check (length(body) between 5 and 2000),
  created_at timestamptz not null default now()
);
create table public.submissions (
  id uuid primary key default gen_random_uuid(),
  task_id uuid not null references public.tasks (id) on delete cascade,
  user_id uuid not null default auth.uid() references auth.users (id) on delete cascade,
  student text not null default '',
  answer text not null check (length(answer) between 1 and 4000),
  status text not null default 'sent' check (status in ('sent', 'checked')),
  grade int check (grade between 0 and 100),
  feedback text not null default '' check (length(feedback) <= 2000),
  updated_at timestamptz not null default now(),
  unique (task_id, user_id)
);
create index submissions_user on public.submissions (user_id);

create function private.is_admin() returns boolean language sql stable security definer set search_path = '' as
$$ select exists (select 1 from public.admins where user_id = (select auth.uid())) $$;
create function private.is_pro() returns boolean language sql stable security definer set search_path = '' as
$$ select private.is_admin() or exists (select 1 from public.memberships where user_id = (select auth.uid()) and pro_until > now()) $$;
create function private.who() returns text language sql stable set search_path = '' as
$$ select left(coalesce(auth.jwt() -> 'user_metadata' ->> 'name', ''), 40) || ' · ' || coalesce(auth.jwt() ->> 'email', '') $$;

-- сумму, код и статус ставит сервер, а не браузер ученика
create function private.payment_new() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  new.user_id := auth.uid(); new.student := private.who(); new.status := 'pending'; new.claimed := false; new.decided_at := null; new.created_at := now();
  select case new.months when 1 then price_1 else price_3 end into new.amount from public.settings where id = 1;
  if new.amount is null or (select kaspi_phone from public.settings where id = 1) = '' then raise exception 'payments_not_ready'; end if;
  new.code := 'PANDA-' || upper(substr(md5(gen_random_uuid()::text), 1, 5));
  return new;
end $$;
create function private.payment_change() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if old.status <> 'pending' then raise exception 'already_decided'; end if;
  if private.is_admin() then
    if new.status = 'approved' then
      insert into public.memberships as m (user_id, pro_until) values (old.user_id, now() + make_interval(months => old.months))
      on conflict (user_id) do update set pro_until = greatest(m.pro_until, now()) + make_interval(months => old.months);
    end if;
    if new.status <> 'pending' then new.decided_at := now(); end if;
  else new.status := old.status; end if;
  return new;
end $$;
create function private.submission_guard() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'INSERT' then
    new.user_id := auth.uid(); new.student := private.who(); new.status := 'sent'; new.grade := null; new.feedback := '';
  elsif private.is_admin() and old.user_id <> auth.uid() then
    new.answer := old.answer; new.status := 'checked';
  else
    new.status := 'sent'; new.grade := null; new.feedback := '';
  end if;
  new.updated_at := now();
  return new;
end $$;
create trigger payment_new before insert on public.payments for each row execute function private.payment_new();
create trigger payment_change before update on public.payments for each row execute function private.payment_change();
create trigger submission_guard before insert or update on public.submissions for each row execute function private.submission_guard();
revoke all on all functions in schema private from public, anon;
grant execute on function private.is_admin(), private.is_pro(), private.who() to authenticated;

alter table public.admins enable row level security;
alter table public.memberships enable row level security;
alter table public.settings enable row level security;
alter table public.payments enable row level security;
alter table public.videos enable row level security;
alter table public.tasks enable row level security;
alter table public.submissions enable row level security;
revoke all on public.admins, public.memberships, public.settings, public.payments, public.videos, public.tasks, public.submissions from anon, authenticated;
grant select on public.settings to anon, authenticated;
grant update (kaspi_phone, kaspi_name, price_1, price_3) on public.settings to authenticated;
grant select on public.admins, public.memberships, public.payments to authenticated;
grant insert (months, payer) on public.payments to authenticated;
grant update (claimed, status) on public.payments to authenticated;
grant delete on public.payments to authenticated;
grant select, delete on public.videos, public.tasks to authenticated;
grant insert (lesson, title, url) on public.videos to authenticated;
grant insert (lesson, title, body) on public.tasks to authenticated;
grant select on public.submissions to authenticated;
grant insert (task_id, answer) on public.submissions to authenticated;
grant update (answer, grade, feedback) on public.submissions to authenticated;

create policy "own" on public.admins for select to authenticated using (user_id = (select auth.uid()));
create policy "own" on public.memberships for select to authenticated using (user_id = (select auth.uid()));
create policy "read" on public.settings for select to anon, authenticated using (true);
create policy "admin" on public.settings for update to authenticated using ((select private.is_admin())) with check ((select private.is_admin()));
create policy "read" on public.payments for select to authenticated using (user_id = (select auth.uid()) or (select private.is_admin()));
create policy "ask" on public.payments for insert to authenticated with check (user_id = (select auth.uid()));
create policy "change" on public.payments for update to authenticated using (status = 'pending' and (user_id = (select auth.uid()) or (select private.is_admin()))) with check (user_id = (select auth.uid()) or (select private.is_admin()));
create policy "cancel" on public.payments for delete to authenticated using (user_id = (select auth.uid()) and status = 'pending');
create policy "pro" on public.videos for select to authenticated using ((select private.is_pro()));
create policy "add" on public.videos for insert to authenticated with check ((select private.is_admin()));
create policy "del" on public.videos for delete to authenticated using ((select private.is_admin()));
create policy "pro" on public.tasks for select to authenticated using ((select private.is_pro()));
create policy "add" on public.tasks for insert to authenticated with check ((select private.is_admin()));
create policy "del" on public.tasks for delete to authenticated using ((select private.is_admin()));
create policy "read" on public.submissions for select to authenticated using (user_id = (select auth.uid()) or (select private.is_admin()));
create policy "send" on public.submissions for insert to authenticated with check (user_id = (select auth.uid()) and (select private.is_pro()));
create policy "change" on public.submissions for update to authenticated using ((user_id = (select auth.uid()) and (select private.is_pro())) or (select private.is_admin())) with check ((user_id = (select auth.uid()) and (select private.is_pro())) or (select private.is_admin()));

insert into public.tasks (lesson, title, body) values
(1, 'Мұғаліммен кездесу', 'Таңертең мұғаліміңді кездестірдің. Қытайша 3 сөйлем жаз: амандас, рақмет айт және қоштас.'),
(2, 'Өзім туралы', 'Өзің туралы қытайша жаз: сен студентсің және қазақстандықсың. Соңында «Сенің атың кім?» деп сұра.'),
(3, 'Сандарды жаз', 'Мына сандарды иероглифпен жаз: 7, 12, 18, 35, 50, 99.'),
(4, 'Менің отбасым', 'Отбасың туралы 4 сөйлем жаз. 我有… үлгісін қолдан. Бір сөйлемің 吗 бар сұрақ болсын.'),
(5, 'Не ішемін, не жеймін', 'Не ішіп, не жейтініңді 4 сөйлеммен жаз (喝, 吃). Досыңа екі сұрақ қой.'),
(6, 'Кафедегі диалог', 'Кафедегі диалог құрастыр: амандас, ыстық шай мен торт сұра, рақмет айт. Кемінде 5 сөйлем.');
