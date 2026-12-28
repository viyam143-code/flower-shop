-- Flower shop: database setup. Paste all of this into Supabase > SQL Editor and press Run.
-- Safe to run again: it keeps your data.

create schema if not exists private;
revoke all on schema private from public;

-- Tables ---------------------------------------------------------------
create table if not exists public.staff (
  id uuid primary key references auth.users(id) on delete cascade,
  name text not null check (char_length(name) between 1 and 40),
  role text not null default 'pending' check (role in ('pending','sales','manager')),
  created timestamptz not null default now()
);
create table if not exists public.docs (
  c text not null check (c in ('products','sales','expenses','closings','shop','members','tasks','orders')),
  id text not null check (char_length(id) between 1 and 80),
  data jsonb not null check (jsonb_typeof(data) = 'object' and pg_column_size(data) < 200000),
  ts double precision generated always as (case when jsonb_typeof(data->'ts') = 'number' then (data->>'ts')::double precision end) stored,
  created timestamptz not null default now(),
  primary key (c, id)
);
create index if not exists docs_recent on public.docs (c, ts desc nulls last);
create index if not exists docs_day on public.docs (c, (data->>'day'));
create table if not exists private.setup (code text not null);
create table if not exists private.hits (kind text not null, who text not null, at timestamptz not null default now());
create index if not exists hits_idx on private.hits (kind, who, at);

alter table public.staff enable row level security;
alter table public.docs enable row level security;
revoke all on public.staff, public.docs from anon, authenticated;
revoke all on all tables in schema private from public, anon, authenticated;
grant select, insert, update, delete on public.docs to authenticated;
grant select, update, delete on public.staff to authenticated;

-- Helpers --------------------------------------------------------------
create or replace function private.my_role() returns text language sql stable security definer set search_path = '' as
$$ select role from public.staff where id = auth.uid() $$;

create or replace function private.deep(a jsonb, b jsonb) returns jsonb language plpgsql immutable set search_path = '' as $$
declare k text; v jsonb; o jsonb := case when jsonb_typeof(a) = 'object' then a else '{}'::jsonb end;
begin
  for k, v in select * from jsonb_each(b) loop
    o := o || jsonb_build_object(k, case when jsonb_typeof(v) = 'object' then private.deep(o->k, v) else v end);
  end loop;
  return o;
end $$;

create or replace function private.conf() returns jsonb language sql stable security definer set search_path = '' as $$
  select '{"name":"Flower","cur":"MVR","gstMode":"incl","gstRate":8,"extras":[],"pts":10,"goal":100,"free":2,"scope":"one","bank":"","counter":true,"open":true,"tagline":"Fresh juice. Good day.","cover":"","addr":"","tax":"","cc":"960"}'::jsonb
    || coalesce((select data from public.docs where c = 'shop' and id = 'settings'), '{}'::jsonb) $$;

create or replace function private.today() returns text language sql stable set search_path = '' as
$$ select to_char(now() at time zone 'Indian/Maldives', 'YYYY-MM-DD') $$;

create or replace function private.tel(t text) returns text language plpgsql stable security definer set search_path = '' as $$
declare d text := regexp_replace(regexp_replace(coalesce(t,''), '\D', '', 'g'), '^00', ''); cc text := private.conf()->>'cc';
begin
  if cc <> '' and char_length(d) > char_length(cc) + 5 and left(d, char_length(cc)) = cc then return substr(d, char_length(cc) + 1); end if;
  return d;
end $$;

-- Slows down anyone hammering the public functions.
create or replace function private.limit_hits(k text, per_hour int) returns void language plpgsql security definer set search_path = '' as $$
declare h json := nullif(current_setting('request.headers', true), '')::json;
  ip text := coalesce(h->>'cf-connecting-ip', split_part(h->>'x-forwarded-for', ',', 1), '?');
begin
  delete from private.hits where at < now() - interval '1 hour';
  if (select count(*) from private.hits where kind = k and who = ip) >= per_hour
     or (select count(*) from private.hits where kind = k) >= per_hour * 10 then raise exception 'busy'; end if;
  insert into private.hits(kind, who) values (k, ip);
end $$;

-- What staff may change ------------------------------------------------
create or replace function private.guard_docs() returns trigger language plpgsql security definer set search_path = '' as $$
declare r text := private.my_role(); changed text[];
begin
  if new.c = 'sales' and (tg_op = 'INSERT' or new.data->>'inv' is distinct from old.data->>'inv') and new.data ? 'inv' then
    -- Two tills can pick the same invoice number at once; the later one gets the next number.
    perform pg_advisory_xact_lock(hashtext('flower-inv'));
    if exists (select 1 from public.docs where c = 'sales' and id <> new.id and data->>'inv' = new.data->>'inv') then
      new.data := new.data || jsonb_build_object('inv', split_part(new.data->>'inv', '-', 1) || '-' || lpad((
        select max(split_part(data->>'inv', '-', 2)::int) + 1 from public.docs
        where c = 'sales' and data->>'inv' ~ ('^' || split_part(new.data->>'inv', '-', 1) || '-\d{1,6}$'))::text, 3, '0'));
    end if;
  end if;
  if tg_op = 'UPDATE' then
    if new.c <> old.c or new.id <> old.id then raise exception 'not allowed'; end if;
    if r = 'sales' then
      select coalesce(array_agg(k), '{}') into changed from (
        select jsonb_object_keys(old.data || new.data) k) x where (old.data->k) is distinct from (new.data->k);
      if new.c = 'products' and not changed <@ array['out'] then raise exception 'not allowed'; end if;
      if new.c = 'sales' and (not changed <@ array['void','cust','custTin','custAddr','member','pts']
         or ('void' = any(changed) and old.created < now() - interval '1 hour')) then raise exception 'not allowed'; end if;
      if new.c = 'orders' and (not changed <@ array['status','pay','okAt','okBy','member']
         or ('pay' = any(changed) and (old.data->>'status' <> 'waiting' or new.data->>'status' <> 'preparing'))
         or ('status' = any(changed) and (new.data->>'status' not in ('preparing','ready','collected')
             or (old.data->>'status' = 'waiting' and old.data->>'pay' <> 'Counter')
             or old.data->>'status' in ('draft','rejected')))) then raise exception 'not allowed'; end if;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists guard_docs on public.docs;
create trigger guard_docs before insert or update on public.docs for each row execute function private.guard_docs();

create or replace function private.guard_staff() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if old.role = 'manager' and (tg_op = 'DELETE' or new.role <> 'manager') then
    perform pg_advisory_xact_lock(hashtext('flower-staff'));
    if not exists (select 1 from public.staff where role = 'manager' and id <> old.id) then raise exception 'last manager'; end if;
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end $$;
drop trigger if exists guard_staff on public.staff;
create trigger guard_staff before update or delete on public.staff for each row execute function private.guard_staff();

drop policy if exists staff_read on public.staff;
create policy staff_read on public.staff for select to authenticated using (id = auth.uid() or (select private.my_role()) in ('sales','manager'));
drop policy if exists staff_edit on public.staff;
create policy staff_edit on public.staff for update to authenticated using ((select private.my_role()) = 'manager') with check ((select private.my_role()) = 'manager');
drop policy if exists staff_remove on public.staff;
create policy staff_remove on public.staff for delete to authenticated using ((select private.my_role()) = 'manager');

drop policy if exists docs_read on public.docs;
create policy docs_read on public.docs for select to authenticated using (
  (select private.my_role()) = 'manager' or ((select private.my_role()) = 'sales' and (c <> 'expenses' or (data->>'pay' = 'Cash' and data->>'day' = private.today()))));
drop policy if exists docs_add on public.docs;
create policy docs_add on public.docs for insert to authenticated with check (
  (select private.my_role()) = 'manager' or ((select private.my_role()) = 'sales' and c in ('sales','members','tasks','closings')));
drop policy if exists docs_edit on public.docs;
create policy docs_edit on public.docs for update to authenticated using (
  (select private.my_role()) = 'manager' or ((select private.my_role()) = 'sales' and c in ('sales','members','tasks','closings','orders','products')));
drop policy if exists docs_remove on public.docs;
create policy docs_remove on public.docs for delete to authenticated using ((select private.my_role()) = 'manager');

-- Staff functions (they follow the rules above) --------------------------
create or replace function public.doc_set(p_c text, p_id text, p_data jsonb) returns jsonb language plpgsql security invoker set search_path = '' as $$
declare r jsonb;
begin
  update public.docs set data = p_data where c = p_c and id = p_id returning data into r;
  if not found then insert into public.docs(c, id, data) values (p_c, p_id, p_data) returning data into r; end if;
  return r;
end $$;
create or replace function public.doc_merge(p_c text, p_id text, p_patch jsonb) returns jsonb language plpgsql security invoker set search_path = '' as $$
declare r jsonb;
begin
  update public.docs set data = private.deep(data, p_patch) where c = p_c and id = p_id returning data into r;
  if not found then raise exception 'not found'; end if;
  return r;
end $$;

-- A new login starts as "pending". Only the one-time setup code makes a manager.
create or replace function public.staff_join(p_name text, p_code text default '') returns text language plpgsql security definer set search_path = '' as $$
declare u uuid := auth.uid(); r text; n text := left(trim(coalesce(p_name,'')), 40);
begin
  if u is null then raise exception 'not signed in'; end if;
  perform private.limit_hits('staff', 30);
  if n = '' then n := 'New person'; end if;
  insert into public.staff(id, name) values (u, n) on conflict (id) do nothing;
  if coalesce(trim(p_code),'') <> '' then
    delete from private.setup where code = lower(trim(p_code));
    if found then update public.staff set role = 'manager' where id = u; else return 'bad_code'; end if;
  end if;
  select role into r from public.staff where id = u;
  return r;
end $$;

-- Customer functions: the only things someone without a login can do -------
create or replace function private.member_public(p_id text) returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('id', id,
    'pts', coalesce((select sum((value #>> '{}')::numeric) from jsonb_each(coalesce(data->'earned','{}'))), 0)
         - coalesce((select sum((value->>'cost')::numeric) from jsonb_each(coalesce(data->'spins','{}'))), 0),
    'prizes', coalesce((select jsonb_agg(jsonb_build_object('prize', value->>'prize', 'scope', value->>'scope'))
         from jsonb_each(coalesce(data->'spins','{}')) where coalesce(value->>'used','') = ''), '[]'::jsonb))
  from public.docs where c = 'members' and id = p_id $$;

create or replace function private.order_public(p_id text) returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('id', o.id, 'ts', o.data->'ts', 'day', o.data->>'day', 'no', o.data->'no', 'name', o.data->>'name',
    'items', (select jsonb_agg(i - 'cost' - 'pid') from jsonb_array_elements(o.data->'items') i),
    'total', o.data->'total', 'gst', o.data->'gst', 'gstRate', o.data->'gstRate', 'pay', o.data->>'pay', 'status', o.data->>'status',
    'why', o.data->>'why', 'okAt', o.data->'okAt', 'slip', coalesce(o.data->>'slip','') <> '', 'member', private.member_public(o.data->>'member'),
    'credited', exists (select 1 from public.docs s where s.c = 'sales' and s.id = 'order-' || o.id and s.data->>'member' = o.data->>'member'))
  from public.docs o where o.c = 'orders' and o.id = p_id $$;

create or replace function public.kiosk_state(p_orders text[] default '{}') returns jsonb language sql stable security definer set search_path = '' as $$
  with s as (select private.conf() v)
  select jsonb_build_object('today', private.today(),
    'shop', (select (select jsonb_object_agg(key, value) from jsonb_each(v) where key in
        ('name','cur','gstMode','gstRate','pts','goal','free','scope','bank','counter','open','tagline','cover','addr','cc'))
      || jsonb_build_object('extras', (select coalesce(jsonb_agg(x - 'c' order by n), '[]'::jsonb) from jsonb_array_elements(v->'extras') with ordinality e(x, n))) from s),
    'products', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', data->'name', 'ing', data->'ing', 'cat', data->'cat', 'color', data->'color',
        'photo', data->'photo', 'out', data->'out', 'sizes', (select jsonb_agg(z - 'cost' order by n) from jsonb_array_elements(data->'sizes') with ordinality e(z, n)))), '[]'::jsonb)
      from public.docs where c = 'products'),
    'board', (select coalesce(jsonb_agg(jsonb_build_object('no', data->'no', 'status', data->'status')), '[]'::jsonb) from public.docs
      where c = 'orders' and data->>'day' = private.today() and data->>'status' in ('waiting','preparing','ready')),
    'orders', (select coalesce(jsonb_agg(private.order_public(i)), '[]'::jsonb) from (select distinct i from unnest(p_orders[1:20]) i) q
      where exists (select 1 from public.docs where c = 'orders' and id = q.i))) $$;

create or replace function public.kiosk_order(p jsonb) returns jsonb language plpgsql security definer set search_path = '' as $$
declare cf jsonb := private.conf(); oid text := p->>'id'; nm text := left(trim(coalesce(p->>'name','')), 30); py text := p->>'pay';
  it jsonb; pr jsonb; sz jsonb; ex jsonb; en text; items jsonb := '[]'; price numeric; cost numeric; q int; amount numeric := 0;
  rate numeric; gst numeric := 0; total numeric; no int; mb text; d text := private.today();
begin
  if oid is null or oid !~ '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' then raise exception 'bad_request'; end if;
  if exists (select 1 from public.docs where c = 'orders' and id = oid) then return private.order_public(oid); end if;
  perform private.limit_hits('order', 120);
  if not (cf->>'open')::boolean then raise exception 'closed'; end if;
  if nm = '' then raise exception 'bad_request'; end if;
  if not ((py = 'Counter' and (cf->>'counter')::boolean) or (py = 'Transfer' and trim(cf->>'bank') <> '')) then raise exception 'pay_off'; end if;
  if jsonb_typeof(p->'items') is distinct from 'array' or jsonb_array_length(p->'items') not between 1 and 30 then raise exception 'bad_request'; end if;
  for it in select * from jsonb_array_elements(p->'items') loop
    select data into pr from public.docs where c = 'products' and id = it->>'pid';
    if pr is null or coalesce((pr->>'out')::boolean, false) then raise exception 'sold_out'; end if;
    select z into sz from jsonb_array_elements(pr->'sizes') z where z->>'n' = it->>'size' limit 1;
    if sz is null then raise exception 'price_changed'; end if;
    if coalesce(it->>'qty','') !~ '^\d{1,2}$' or (it->>'qty')::int < 1 then raise exception 'bad_request'; end if;
    q := (it->>'qty')::int; price := (sz->>'price')::numeric; cost := coalesce((sz->>'cost')::numeric, 0);
    if jsonb_typeof(coalesce(it->'extras','[]')) <> 'array' or jsonb_array_length(coalesce(it->'extras','[]')) > 20 then raise exception 'bad_request'; end if;
    for en in select distinct * from jsonb_array_elements_text(coalesce(it->'extras','[]')) loop
      select x into ex from jsonb_array_elements(cf->'extras') x where x->>'n' = en limit 1;
      if ex is null then raise exception 'price_changed'; end if;
      price := price + (ex->>'p')::numeric; cost := cost + coalesce((ex->>'c')::numeric, 0);
    end loop;
    items := items || jsonb_build_object('pid', it->>'pid', 'name', pr->>'name', 'size', sz->>'n',
      'extras', (select coalesce(jsonb_agg(distinct e), '[]'::jsonb) from jsonb_array_elements(coalesce(it->'extras','[]')) e),
      'price', round(price, 2), 'cost', round(cost, 2), 'qty', q);
    amount := amount + round(price, 2) * q;
  end loop;
  rate := case when cf->>'gstMode' = 'off' then 0 else coalesce((cf->>'gstRate')::numeric, 0) end;
  if rate > 0 and cf->>'gstMode' = 'excl' then gst := round(amount * rate / 100, 2); total := amount + gst;
  else total := amount; if rate > 0 then gst := round(amount * rate / (100 + rate), 2); end if; end if;
  if abs(total - coalesce((p->>'total')::numeric, -1)) > 0.05 then raise exception 'price_changed'; end if;
  select id into mb from public.docs where c = 'members' and id = p->>'member';
  delete from public.docs where c = 'orders' and data->>'status' = 'draft' and created < now() - interval '1 day';
  perform pg_advisory_xact_lock(hashtext('flower-order'));
  select coalesce(max((data->>'no')::int), 0) + 1 into no from public.docs where c = 'orders' and data->>'day' = d;
  insert into public.docs(c, id, data) values ('orders', oid, jsonb_build_object('ts', floor(extract(epoch from clock_timestamp()) * 1000), 'day', d, 'no', no, 'name', nm,
    'items', items, 'total', total, 'gst', gst, 'gstRate', rate, 'pay', py, 'slip', '', 'slipHash', '', 'why', '',
    'status', case when py = 'Transfer' then 'draft' else 'waiting' end) || case when mb is null then '{}'::jsonb else jsonb_build_object('member', mb) end);
  return private.order_public(oid);
end $$;

create or replace function private.can_upload(p_name text) returns boolean language sql stable security definer set search_path = '' as $$
  select p_name ~ '^[0-9a-f-]{36}/[0-9a-f-]{36}$'
    and exists (select 1 from public.docs where c = 'orders' and id = split_part(p_name, '/', 1) and data->>'pay' = 'Transfer'
      and data->>'status' in ('draft','rejected') and created > now() - interval '2 days')
    and (select count(*) from storage.objects where bucket_id = 'slips' and name like split_part(p_name, '/', 1) || '/%') < 6 $$;

create or replace function public.kiosk_slip(p_id text, p_slip text) returns jsonb language plpgsql security definer set search_path = '' as $$
declare h text;
begin
  if split_part(p_slip, '/', 1) <> p_id then raise exception 'bad_request'; end if;
  select coalesce(metadata->>'eTag', '') into h from storage.objects where bucket_id = 'slips' and name = p_slip;
  if not found then raise exception 'no_slip'; end if;
  update public.docs set data = data || jsonb_build_object('slip', p_slip, 'slipHash', h, 'status', 'waiting', 'why', '')
    where c = 'orders' and id = p_id and data->>'pay' = 'Transfer' and data->>'status' in ('draft','rejected');
  return private.order_public(p_id);
end $$;

create or replace function public.club_find(p_tel text) returns jsonb language plpgsql security definer set search_path = '' as $$
declare k text := private.tel(p_tel); m text;
begin
  perform private.limit_hits('find', 60);
  if char_length(k) < 6 then return null; end if;
  select id into m from public.docs where c = 'members' and data->>'tel' <> '' and private.tel(data->>'tel') = k limit 1;
  return private.member_public(m);
end $$;

create or replace function public.club_join(p_name text, p_tel text) returns jsonb language plpgsql security definer set search_path = '' as $$
declare k text := private.tel(p_tel); nm text := left(trim(coalesce(p_name,'')), 40); i text := gen_random_uuid()::text;
begin
  perform private.limit_hits('join', 40);
  if nm = '' or char_length(k) not between 6 and 15 then raise exception 'bad_request'; end if;
  perform pg_advisory_xact_lock(hashtext('flower-join'));
  if exists (select 1 from public.docs where c = 'members' and private.tel(data->>'tel') = k) then raise exception 'exists'; end if;
  insert into public.docs(c, id, data) values ('members', i, jsonb_build_object('name', nm, 'tel', left(regexp_replace(p_tel, '[^\d+]', '', 'g'), 20),
    'joined', floor(extract(epoch from now()) * 1000), 'earned', '{}'::jsonb, 'spins', '{}'::jsonb));
  return private.member_public(i);
end $$;

create or replace function public.kiosk_member(p_id text, p_member text) returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  update public.docs set data = data || jsonb_build_object('member', p_member) where c = 'orders' and id = p_id and not data ? 'member'
    and data->>'status' <> 'rejected' and data->>'day' = private.today()
    and exists (select 1 from public.docs m where m.c = 'members' and m.id = p_member);
  if not found then raise exception 'not_added'; end if;
  return private.order_public(p_id);
end $$;

-- Who may call what ------------------------------------------------------
revoke execute on all functions in schema private from public, anon, authenticated;
revoke execute on function public.doc_set(text,text,jsonb), public.doc_merge(text,text,jsonb), public.staff_join(text,text),
  public.kiosk_state(text[]), public.kiosk_order(jsonb), public.kiosk_slip(text,text), public.club_find(text),
  public.club_join(text,text), public.kiosk_member(text,text) from public, anon, authenticated;
grant usage on schema private to anon, authenticated;
grant execute on function private.my_role(), private.deep(jsonb,jsonb), private.today() to authenticated;
grant execute on function private.can_upload(text) to anon, authenticated;
grant execute on function public.doc_set(text,text,jsonb), public.doc_merge(text,text,jsonb), public.staff_join(text,text) to authenticated;
grant execute on function public.kiosk_state(text[]), public.kiosk_order(jsonb), public.kiosk_slip(text,text), public.club_find(text),
  public.club_join(text,text), public.kiosk_member(text,text) to anon, authenticated;

-- Photos (public) and transfer slips (staff only) --------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values
  ('photos', 'photos', true, 5242880, array['image/jpeg']), ('slips', 'slips', false, 5242880, array['image/jpeg'])
on conflict (id) do update set public = excluded.public, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;
drop policy if exists flower_photo_add on storage.objects;
create policy flower_photo_add on storage.objects for insert to authenticated with check (bucket_id = 'photos' and (select private.my_role()) = 'manager');
drop policy if exists flower_slip_add on storage.objects;
create policy flower_slip_add on storage.objects for insert to anon, authenticated with check (bucket_id = 'slips' and private.can_upload(name));
drop policy if exists flower_slip_read on storage.objects;
create policy flower_slip_read on storage.objects for select to authenticated using (bucket_id = 'slips' and (select private.my_role()) in ('sales','manager'));

-- Live updates on staff screens
do $$ begin
  begin alter publication supabase_realtime add table public.docs; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.staff; exception when duplicate_object then null; end;
end $$;

-- One-time code for the first manager
insert into private.setup(code) select left(replace(gen_random_uuid()::text, '-', ''), 12)
  where not exists (select 1 from private.setup) and not exists (select 1 from public.staff where role = 'manager');
notify pgrst, 'reload schema';
select coalesce((select code from private.setup limit 1), 'Already set up') as "Your manager setup code";
