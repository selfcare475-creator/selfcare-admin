-- Promo codes step 1 (T, 2/12/2026): discount codes like PREMIUM — X% off products, from/until dates,
-- once per phone, optional excluded products. The website asks promo_check() to show the discount;
-- the database re-checks every order (orders_promo_guard), so a faked discount is removed.

create table if not exists public.promo_codes (
  id bigint generated always as identity primary key,
  code text not null unique check (code = upper(btrim(code)) and length(code) between 3 and 30),
  pct int not null check (pct between 1 and 90),
  starts_at timestamptz not null,
  ends_at timestamptz not null,
  active boolean not null default true,
  once_per_phone boolean not null default true,
  excluded text[] not null default '{}',
  note text,
  created_at timestamptz not null default now(),
  check (ends_at > starts_at)
);
alter table public.promo_codes enable row level security;  -- no policies: only the functions below can read/write it

alter table public.orders add column if not exists promo_code text;
alter table public.orders add column if not exists promo_pct int;
alter table public.orders add column if not exists promo_discount numeric not null default 0;

create or replace function public.sc_phone9(p text) returns text language sql immutable as $$
  select right(regexp_replace(coalesce(p, ''), '\D', '', 'g'), 9)
$$;

-- is this code usable right now by this phone? (exclude_order = the order being checked, so it doesn't count itself)
create or replace function public.sc_promo_state(p_code text, p_phone text, p_exclude_order bigint default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare p promo_codes; v_ph text := sc_phone9(p_phone);
begin
  select * into p from promo_codes where code = upper(btrim(coalesce(p_code, '')));
  if p.id is null then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  if not p.active then return jsonb_build_object('ok', false, 'reason', 'inactive'); end if;
  if now() < p.starts_at then return jsonb_build_object('ok', false, 'reason', 'not_started'); end if;
  if now() >= p.ends_at then return jsonb_build_object('ok', false, 'reason', 'expired'); end if;
  if p.once_per_phone and length(v_ph) >= 8 and exists (
      select 1 from orders o where o.promo_code = p.code and o.promo_discount > 0
        and coalesce(o.status, '') not in ('Draft', 'Cancelled')
        and o.id is distinct from p_exclude_order
        and sc_phone9(o.customer_phone) = v_ph) then
    return jsonb_build_object('ok', false, 'reason', 'used');
  end if;
  return jsonb_build_object('ok', true, 'code', p.code, 'pct', p.pct, 'ends_at', p.ends_at, 'excluded', to_jsonb(p.excluded));
end $$;

-- website: check a code typed in the basket
create or replace function public.promo_check(p_code text, p_phone text default null)
returns jsonb language sql stable security definer set search_path = public as $$
  select sc_promo_state(p_code, p_phone, null)
$$;
revoke all on function public.promo_check(text, text) from public;
grant execute on function public.promo_check(text, text) to anon, authenticated;
revoke all on function public.sc_promo_state(text, text, bigint) from public, anon, authenticated;

-- discount on the order's items (products only, never delivery); excluded products don't count
create or replace function public.sc_promo_amount(p_items jsonb, p_pct int, p_excluded text[])
returns numeric language sql immutable as $$
  select coalesce(round(sum(coalesce((x->>'total')::numeric, (x->>'price')::numeric * coalesce((x->>'qty')::numeric, 1), 0))
                        * p_pct / 100.0), 0)
  from jsonb_array_elements(case when jsonb_typeof(p_items) = 'array' then p_items else '[]'::jsonb end) x
  where not (lower(btrim(coalesce(x->>'name', ''))) = any (select lower(btrim(e)) from unnest(coalesce(p_excluded, '{}'::text[])) e))
$$;

-- every order is re-checked here. "total" is adjusted relative to what the website already subtracted
-- (promo_discount sent by the website), so the other total logic (delivery, Visa fee) is untouched.
create or replace function public.orders_promo_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_sent numeric := coalesce(new.promo_discount, 0); v_d numeric := 0; s jsonb; p promo_codes;
        v_code text := nullif(upper(btrim(coalesce(new.promo_code, ''))), ''); v_tag text;
begin
  -- already-confirmed order keeps the discount it got (even after the code ends), unless the basket changed
  if tg_op = 'UPDATE' and coalesce(old.status, '') <> 'Draft' and old.promo_code is not null
     and v_code is not distinct from old.promo_code then
    if new.items is not distinct from old.items then
      new.promo_pct := old.promo_pct; new.promo_discount := old.promo_discount;
    else
      select * into p from promo_codes where code = old.promo_code;
      new.promo_pct := old.promo_pct;
      new.promo_discount := sc_promo_amount(new.items, old.promo_pct, coalesce(p.excluded, '{}'));
    end if;
    new.total := coalesce(new.total, 0) + v_sent - new.promo_discount;
    return new;
  end if;

  if v_code is null then
    new.promo_code := null; new.promo_pct := null; new.promo_discount := 0;
    new.total := coalesce(new.total, 0) + v_sent;
    return new;
  end if;

  s := sc_promo_state(v_code, new.customer_phone, case when tg_op = 'UPDATE' then new.id end);
  if coalesce((s->>'ok')::boolean, false) then
    select * into p from promo_codes where code = v_code;
    v_d := sc_promo_amount(new.items, p.pct, p.excluded);
    new.promo_code := p.code; new.promo_pct := p.pct; new.promo_discount := v_d;
    v_tag := 'كود خصم ' || p.code || ' ' || p.pct || '% (-' || v_d || ' ج)';
    if position(('كود خصم ' || p.code) in coalesce(new.note, '')) = 0 then
      new.note := nullif(btrim(coalesce(new.note, '') || ' | ' || v_tag, ' |'), '');
    end if;
  else
    new.promo_code := null; new.promo_pct := null; new.promo_discount := 0;
  end if;
  new.total := coalesce(new.total, 0) + v_sent - new.promo_discount;
  return new;
end $$;

drop trigger if exists orders_promo_guard on public.orders;
create trigger orders_promo_guard before insert or update on public.orders
for each row execute function public.orders_promo_guard();

-- ---------- admin ----------
create or replace function public.promo_codes_admin(p_key text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not sc_is_admin(p_key) then raise exception 'not allowed'; end if;
  return coalesce((select jsonb_agg(row_to_json(x)::jsonb order by x.ends_at desc) from (
    select c.*,
      (select count(*) from orders o where o.promo_code = c.code and coalesce(o.status,'') not in ('Draft','Cancelled')) orders,
      (select coalesce(sum(o.total), 0) from orders o where o.promo_code = c.code and coalesce(o.status,'') not in ('Draft','Cancelled')) sales,
      (select coalesce(sum(o.promo_discount), 0) from orders o where o.promo_code = c.code and coalesce(o.status,'') not in ('Draft','Cancelled')) discount,
      (select count(*) from orders o where o.promo_code = c.code and o.status = 'Cancelled') cancelled
    from promo_codes c) x), '[]'::jsonb);
end $$;

create or replace function public.promo_code_save_admin(p_key text, p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_id bigint := nullif(p->>'id', '')::bigint; v_ex text[];
begin
  if not sc_is_admin(p_key) then raise exception 'not allowed'; end if;
  select coalesce(array_agg(btrim(e)) filter (where btrim(e) <> ''), '{}') into v_ex
    from jsonb_array_elements_text(coalesce(p->'excluded', '[]'::jsonb)) e;
  if v_id is null then
    insert into promo_codes(code, pct, starts_at, ends_at, active, once_per_phone, excluded, note)
    values (upper(btrim(p->>'code')), (p->>'pct')::int, (p->>'starts_at')::timestamptz, (p->>'ends_at')::timestamptz,
            coalesce((p->>'active')::boolean, true), coalesce((p->>'once_per_phone')::boolean, true), v_ex, nullif(btrim(p->>'note'), ''))
    returning id into v_id;
  else
    update promo_codes set code = upper(btrim(p->>'code')), pct = (p->>'pct')::int,
      starts_at = (p->>'starts_at')::timestamptz, ends_at = (p->>'ends_at')::timestamptz,
      active = coalesce((p->>'active')::boolean, true), once_per_phone = coalesce((p->>'once_per_phone')::boolean, true),
      excluded = v_ex, note = nullif(btrim(p->>'note'), '')
    where id = v_id;
  end if;
  return jsonb_build_object('ok', true, 'id', v_id);
end $$;

-- delete only a code nobody used; a used code can just be switched off
create or replace function public.promo_code_delete_admin(p_key text, p_id bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_code text;
begin
  if not sc_is_admin(p_key) then raise exception 'not allowed'; end if;
  select code into v_code from promo_codes where id = p_id;
  if v_code is null then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  if exists (select 1 from orders where promo_code = v_code and coalesce(status,'') <> 'Draft') then
    return jsonb_build_object('ok', false, 'reason', 'has_orders');
  end if;
  delete from promo_codes where id = p_id;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.promo_code_orders_admin(p_key text, p_code text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not sc_is_admin(p_key) then raise exception 'not allowed'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', o.id, 'at', o.created_at, 'hotel', o.hotel, 'total', o.total,
            'discount', o.promo_discount, 'status', o.status) order by o.created_at desc)
    from orders o where o.promo_code = upper(btrim(p_code)) and coalesce(o.status,'') <> 'Draft'), '[]'::jsonb);
end $$;

revoke all on function public.promo_codes_admin(text), public.promo_code_save_admin(text, jsonb),
  public.promo_code_delete_admin(text, bigint), public.promo_code_orders_admin(text, text) from public;
grant execute on function public.promo_codes_admin(text), public.promo_code_save_admin(text, jsonb),
  public.promo_code_delete_admin(text, bigint), public.promo_code_orders_admin(text, text) to anon, authenticated;

-- the first code: PREMIUM 10% for one week (Cairo time), switched OFF until T approves
insert into promo_codes(code, pct, starts_at, ends_at, active, once_per_phone, note)
values ('PREMIUM', 10, '2026-12-03 00:00 Africa/Cairo', '2026-12-10 00:00 Africa/Cairo', false, true,
        'عرض صفحة Self Care Pharmacy Premium')
on conflict (code) do nothing;

-- step 2 (applied as promo_codes_step2_field_visibility): promo_settings.field_hidden + promo_field_visible() for the site
-- and promo_field_admin(p_key, p_hidden) for the admin switch. PREMIUM excludes the 19 "Weight loss" products.
