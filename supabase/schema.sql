-- Meem orders: database schema (applied as migrations meem_orders_schema + order_entry_search_path)

create table public.profiles (
  id uuid primary key references auth.users on delete cascade,
  role text not null check (role in ('owner','worker','page')),
  name text not null,
  username text not null unique,
  phone text,
  page_name text,
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table public.products (
  id bigint generated always as identity primary key,
  name text not null,
  page_price numeric not null default 0 check (page_price >= 0),
  shop_price numeric check (shop_price >= 0),
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table public.settings (key text primary key, value text);
insert into public.settings(key, value) values ('delivery_fee', '5000');

create table public.settlements (
  id bigint generated always as identity primary key,
  page_id uuid not null references public.profiles(id),
  amount numeric not null,
  orders_count int not null default 0,
  note text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now()
);

create table public.orders (
  id bigint generated always as identity primary key,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid(),
  source text not null default 'shop' check (source in ('shop','page')),
  page_id uuid references public.profiles(id),
  customer_name text not null,
  customer_phone text,
  governorate text,
  address text,
  deliver_to text not null default 'customer' check (deliver_to in ('customer','page','pickup')),
  product_id bigint references public.products(id),
  item text not null,
  qty int not null default 1 check (qty > 0),
  material text, color text, size text, print_text text, notes text,
  design_paths text[] not null default '{}',
  due_date date,
  status text not null default 'new' check (status in ('new','design','production','ready','shipping','delivered','cancelled','returned')),
  status_at timestamptz not null default now(),
  worker_id uuid references public.profiles(id),
  meem_price numeric not null default 0,
  sale_price numeric not null default 0,
  delivery_fee numeric not null default 0,
  deposit numeric not null default 0,
  waseet_no text,
  settlement_id bigint references public.settlements(id)
);
create index orders_status_idx on public.orders(status);
create index orders_page_idx on public.orders(page_id);
create index orders_worker_idx on public.orders(worker_id);
create index orders_due_idx on public.orders(due_date);
create index orders_product_idx on public.orders(product_id);
create index orders_settlement_idx on public.orders(settlement_id);
create index orders_created_by_idx on public.orders(created_by);
create index settlements_page_idx on public.settlements(page_id);

create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as $$
  select role from public.profiles where id = auth.uid() and active
$$;

create or replace function public.has_owner() returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from public.profiles where role = 'owner')
$$;

-- what one order adds to (or takes from) its page owner's balance
create or replace function public.order_entry(o public.orders) returns numeric
language sql immutable set search_path = public as $$
  select case
    when o.source <> 'page' then 0
    when o.status = 'delivered' then o.sale_price - o.meem_price - o.delivery_fee
    when o.status = 'returned' then -(o.meem_price + o.delivery_fee)
    else 0 end
$$;

-- guards what each role may write
create or replace function public.orders_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare r text; fee numeric; pp numeric;
begin
  if current_setting('meem.sys', true) = 'on' then
    if tg_op = 'UPDATE' and new.status is distinct from old.status then new.status_at := now(); end if;
    return new;
  end if;
  r := public.my_role();
  if r is null then raise exception 'غير مسموح'; end if;
  select coalesce(value::numeric, 0) into fee from public.settings where key = 'delivery_fee';
  if tg_op = 'INSERT' then
    new.created_by := auth.uid(); new.created_at := now(); new.status_at := now(); new.settlement_id := null;
    if r = 'page' then
      new.source := 'page'; new.page_id := auth.uid(); new.status := 'new'; new.worker_id := null;
      new.deposit := 0; new.waseet_no := null;
      select page_price into pp from public.products where id = new.product_id and active;
      if pp is null then raise exception 'اختر منتجاً من القائمة'; end if;
      new.meem_price := pp * new.qty;
      new.delivery_fee := case when new.deliver_to = 'pickup' then 0 else coalesce(fee, 0) end;
    elsif r = 'owner' then
      if new.source = 'page' and new.page_id is null then raise exception 'اختر صاحب الصفحة'; end if;
      if new.source = 'shop' then new.page_id := null; end if;
    else
      raise exception 'غير مسموح';
    end if;
    return new;
  end if;
  if new.status is distinct from old.status then new.status_at := now(); end if;
  new.created_by := old.created_by; new.created_at := old.created_at; new.settlement_id := old.settlement_id;
  if r = 'owner' then
    if old.settlement_id is not null then
      new.source := old.source; new.page_id := old.page_id; new.status := old.status;
      new.meem_price := old.meem_price; new.sale_price := old.sale_price; new.delivery_fee := old.delivery_fee;
      new.status_at := old.status_at;
    end if;
    if new.source = 'page' and new.page_id is null then raise exception 'اختر صاحب الصفحة'; end if;
    if new.source = 'shop' then new.page_id := null; end if;
    return new;
  elsif r = 'page' then
    if old.page_id is distinct from auth.uid() then raise exception 'غير مسموح'; end if;
    if old.status <> 'new' then raise exception 'لا يمكن تعديل الطلب بعد بدء العمل عليه'; end if;
    if new.status not in ('new','cancelled') then raise exception 'غير مسموح'; end if;
    new.source := old.source; new.page_id := old.page_id; new.worker_id := old.worker_id;
    new.deposit := old.deposit; new.waseet_no := old.waseet_no;
    if new.product_id is distinct from old.product_id or new.qty <> old.qty then
      select page_price into pp from public.products where id = new.product_id and active;
      if pp is null then raise exception 'اختر منتجاً من القائمة'; end if;
      new.meem_price := pp * new.qty;
    else
      new.meem_price := old.meem_price;
    end if;
    new.delivery_fee := case when new.deliver_to = 'pickup' then 0
                             when old.deliver_to = 'pickup' then coalesce(fee, 0)
                             else old.delivery_fee end;
    return new;
  end if;
  raise exception 'غير مسموح';
end $$;

create trigger orders_guard before insert or update on public.orders
for each row execute function public.orders_guard();

-- worker view of their orders, without any prices
create or replace function public.worker_orders()
returns table (
  id bigint, created_at timestamptz, source text, page_name text,
  customer_name text, customer_phone text, governorate text, address text, deliver_to text,
  item text, qty int, material text, color text, size text, print_text text, notes text,
  design_paths text[], due_date date, status text, status_at timestamptz, waseet_no text
)
language sql stable security definer set search_path = public as $$
  select o.id, o.created_at, o.source, p.page_name,
         o.customer_name, o.customer_phone, o.governorate, o.address, o.deliver_to,
         o.item, o.qty, o.material, o.color, o.size, o.print_text, o.notes,
         o.design_paths, o.due_date, o.status, o.status_at, o.waseet_no
  from public.orders o
  left join public.profiles p on p.id = o.page_id
  where public.my_role() = 'worker' and o.worker_id = auth.uid()
    and o.status not in ('delivered','cancelled','returned')
  order by o.due_date nulls last, o.id
$$;

create or replace function public.set_status(p_id bigint, p_status text, p_waseet text default null)
returns void language plpgsql security definer set search_path = public as $$
declare r text := public.my_role();
begin
  if r = 'owner' then
    null;
  elsif r = 'worker' then
    if p_status not in ('design','production','ready','shipping') then raise exception 'هذه الحالة للمالك فقط'; end if;
    if not exists (select 1 from public.orders where id = p_id and worker_id = auth.uid()
                   and status not in ('delivered','cancelled','returned')) then
      raise exception 'الطلب ليس مسنداً إليك';
    end if;
  else
    raise exception 'غير مسموح';
  end if;
  perform set_config('meem.sys', 'on', true);
  update public.orders set status = p_status, waseet_no = coalesce(nullif(p_waseet, ''), waseet_no)
   where id = p_id and settlement_id is null;
  perform set_config('meem.sys', 'off', true);
end $$;

create or replace function public.page_balances()
returns table (page_id uuid, name text, page_name text, balance numeric, delivered int, returned int, open_orders int, last_settled timestamptz)
language sql stable security definer set search_path = public as $$
  select p.id, p.name, p.page_name,
    coalesce(sum(public.order_entry(o)) filter (where o.settlement_id is null), 0),
    (count(*) filter (where o.status = 'delivered' and o.settlement_id is null))::int,
    (count(*) filter (where o.status = 'returned' and o.settlement_id is null))::int,
    (count(*) filter (where o.status not in ('delivered','cancelled','returned')))::int,
    (select max(s.created_at) from public.settlements s where s.page_id = p.id)
  from public.profiles p
  left join public.orders o on o.page_id = p.id and o.source = 'page'
  where p.role = 'page' and public.my_role() = 'owner'
  group by p.id, p.name, p.page_name
  order by p.page_name nulls last, p.name
$$;

create or replace function public.page_balance(p uuid default auth.uid())
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(sum(public.order_entry(o)), 0)
  from public.orders o
  where o.page_id = p and o.source = 'page' and o.settlement_id is null
    and (public.my_role() = 'owner' or (public.my_role() = 'page' and p = auth.uid()))
$$;

create or replace function public.settle_page(p uuid, p_note text default null)
returns numeric language plpgsql security definer set search_path = public as $$
declare total numeric; n int; sid bigint;
begin
  if public.my_role() <> 'owner' then raise exception 'غير مسموح'; end if;
  select coalesce(sum(public.order_entry(o)), 0), count(*) into total, n
    from public.orders o
   where o.page_id = p and o.source = 'page' and o.settlement_id is null and o.status in ('delivered','returned');
  if n = 0 then raise exception 'لا توجد طلبات مُسلَّمة أو مرتجعة لتسويتها'; end if;
  insert into public.settlements(page_id, amount, orders_count, note) values (p, total, n, p_note) returning id into sid;
  perform set_config('meem.sys', 'on', true);
  update public.orders set settlement_id = sid
   where page_id = p and source = 'page' and settlement_id is null and status in ('delivered','returned');
  perform set_config('meem.sys', 'off', true);
  return total;
end $$;

alter table public.profiles enable row level security;
alter table public.products enable row level security;
alter table public.settings enable row level security;
alter table public.settlements enable row level security;
alter table public.orders enable row level security;

create policy profiles_read on public.profiles for select to authenticated
  using (id = (select auth.uid()) or (select public.my_role()) = 'owner');
create policy profiles_owner_update on public.profiles for update to authenticated
  using ((select public.my_role()) = 'owner') with check ((select public.my_role()) = 'owner');
create policy products_read on public.products for select to authenticated
  using ((select public.my_role()) in ('owner','page'));
create policy products_owner_insert on public.products for insert to authenticated
  with check ((select public.my_role()) = 'owner');
create policy products_owner_update on public.products for update to authenticated
  using ((select public.my_role()) = 'owner') with check ((select public.my_role()) = 'owner');
create policy products_owner_delete on public.products for delete to authenticated
  using ((select public.my_role()) = 'owner');
create policy settings_read on public.settings for select to authenticated
  using ((select public.my_role()) is not null);
create policy settings_owner_write on public.settings for update to authenticated
  using ((select public.my_role()) = 'owner') with check ((select public.my_role()) = 'owner');
create policy settlements_read on public.settlements for select to authenticated
  using ((select public.my_role()) = 'owner' or page_id = (select auth.uid()));
create policy orders_read on public.orders for select to authenticated
  using ((select public.my_role()) = 'owner'
         or ((select public.my_role()) = 'page' and page_id = (select auth.uid())));
create policy orders_insert on public.orders for insert to authenticated
  with check ((select public.my_role()) in ('owner','page'));
create policy orders_update on public.orders for update to authenticated
  using ((select public.my_role()) = 'owner'
         or ((select public.my_role()) = 'page' and page_id = (select auth.uid()) and status = 'new'))
  with check ((select public.my_role()) = 'owner'
         or ((select public.my_role()) = 'page' and page_id = (select auth.uid())));
create policy orders_owner_delete on public.orders for delete to authenticated
  using ((select public.my_role()) = 'owner');

revoke all on function public.order_entry(public.orders) from public;
revoke execute on function public.worker_orders(), public.set_status(bigint,text,text),
  public.page_balances(), public.page_balance(uuid), public.settle_page(uuid,text), public.my_role()
  from public, anon;
grant execute on function public.worker_orders(), public.set_status(bigint,text,text),
  public.page_balances(), public.page_balance(uuid), public.settle_page(uuid,text), public.my_role()
  to authenticated;
grant execute on function public.order_entry(public.orders) to authenticated;
grant execute on function public.has_owner() to anon, authenticated;
revoke execute on function public.orders_guard() from public, anon, authenticated;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('designs', 'designs', false, 10485760, array['image/jpeg','image/png','image/webp','image/heic','application/pdf']);
create policy designs_upload on storage.objects for insert to authenticated
  with check (bucket_id = 'designs' and (storage.foldername(name))[1] = (select auth.uid())::text
              and (select public.my_role()) is not null);
create policy designs_read on storage.objects for select to authenticated
  using (bucket_id = 'designs' and ((storage.foldername(name))[1] = (select auth.uid())::text
         or (select public.my_role()) in ('owner','worker')));
create policy designs_owner_delete on storage.objects for delete to authenticated
  using (bucket_id = 'designs' and ((select public.my_role()) = 'owner'
         or (storage.foldername(name))[1] = (select auth.uid())::text));

-- migration product_catalog_images: one product catalogue shared with the future customer app
alter table public.products
  add column description text,
  add column category text,
  add column image_path text,
  add column show_in_store boolean not null default true,
  add column sort_order int not null default 0;
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('products', 'products', true, 5242880, array['image/jpeg','image/png','image/webp']);
create policy products_img_owner_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'products' and (select public.my_role()) = 'owner');
create policy products_img_owner_update on storage.objects for update to authenticated
  using (bucket_id = 'products' and (select public.my_role()) = 'owner');
create policy products_img_owner_delete on storage.objects for delete to authenticated
  using (bucket_id = 'products' and (select public.my_role()) = 'owner');

-- migration test_report_fixes: checked settlement, shipment number, page owners see all pictures on their orders
create or replace function public.settle_page_checked(p uuid, p_expected numeric, p_note text default null)
returns numeric language plpgsql security definer set search_path = public as $$
declare total numeric; n int; sid bigint;
begin
  if public.my_role() is distinct from 'owner' then raise exception 'غير مسموح'; end if;
  select coalesce(sum(public.order_entry(o)), 0), count(*) into total, n
    from public.orders o
   where o.page_id = p and o.source = 'page' and o.settlement_id is null and o.status in ('delivered','returned');
  if n = 0 then raise exception 'لا توجد طلبات مُسلَّمة أو مرتجعة لتسويتها'; end if;
  if total <> p_expected then raise exception 'تغيّر الرصيد منذ فتحت الشاشة، فراجع المبلغ الجديد وأكّده'; end if;
  insert into public.settlements(page_id, amount, orders_count, note) values (p, total, n, p_note) returning id into sid;
  perform set_config('meem.sys', 'on', true);
  update public.orders set settlement_id = sid
   where page_id = p and source = 'page' and settlement_id is null and status in ('delivered','returned');
  perform set_config('meem.sys', 'off', true);
  return total;
end $$;
revoke execute on function public.settle_page_checked(uuid, numeric, text) from public, anon;
grant execute on function public.settle_page_checked(uuid, numeric, text) to authenticated;

create or replace function public.set_waseet(p_id bigint, p_waseet text)
returns void language plpgsql security definer set search_path = public as $$
declare r text := public.my_role();
begin
  if r = 'worker' then
    if not exists (select 1 from public.orders where id = p_id and worker_id = auth.uid()
                   and status not in ('delivered','cancelled','returned')) then
      raise exception 'الطلب ليس مسنداً إليك';
    end if;
  elsif r is distinct from 'owner' then
    raise exception 'غير مسموح';
  end if;
  perform set_config('meem.sys', 'on', true);
  update public.orders set waseet_no = nullif(trim(p_waseet), '') where id = p_id;
  perform set_config('meem.sys', 'off', true);
end $$;
revoke execute on function public.set_waseet(bigint, text) from public, anon;
grant execute on function public.set_waseet(bigint, text) to authenticated;

create policy designs_read_own_orders on storage.objects for select to authenticated
  using (bucket_id = 'designs' and exists (
    select 1 from public.orders o
    where o.page_id = (select auth.uid()) and storage.objects.name = any(o.design_paths)));
