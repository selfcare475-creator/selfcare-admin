-- Premium cards step 1 (T, 3/12/2026): every customer gets ONE gold "Premium card" on WhatsApp
-- together with the review message after their first delivered order.
-- * the card carries a one-time code PRM-XXXXXX (QR -> selfcare-en.com/?code=PRM-XXXXXX)
-- * 10% off products (same weight-loss exclusions as PREMIUM), valid 30 days from issue
-- * ANYONE can use it (not tied to the phone), but only ONCE: the first confirmed order closes it.
--   If that order is cancelled the card opens again.
-- * an order paid with a card is NEVER credited to a promoter (orders_zz_card_no_promoter, fires last)

create table if not exists public.premium_cards (
  code text primary key check (code ~ '^PRM-[A-Z0-9]{6}$'),
  phone text not null,               -- normalized WhatsApp number of the customer it was made for
  source_order bigint,               -- the delivered order that earned it
  pct int not null default 10 check (pct between 1 and 90),
  issued_at timestamptz not null default now(),
  expires_at timestamptz not null,
  sent_at timestamptz,               -- when WhatsApp delivered it
  send_note text
);
create index if not exists premium_cards_phone9 on public.premium_cards (sc_phone9(phone));
alter table public.premium_cards enable row level security;   -- no policies: functions only

insert into settings(key, value) values
  ('premium_card_enabled', 'false'),   -- T switches it on from the admin
  ('premium_card_pct', '10'),
  ('premium_card_days', '30')
on conflict (key) do nothing;

create or replace function public.sc_is_card_code(p text) returns boolean language sql immutable as $$
  select upper(btrim(coalesce(p, ''))) ~ '^PRM-[A-Z0-9]{6}$'
$$;

-- weight-loss exclusions are shared with the PREMIUM code (edit them once in the Codes tab)
create or replace function public.sc_card_excluded() returns text[] language sql stable security definer set search_path = public as $$
  select coalesce((select excluded from promo_codes where code = 'PREMIUM'), '{}'::text[])
$$;

-- pct + excluded for any code (normal promo code or Premium card)
create or replace function public.sc_promo_def(p_code text, out pct int, out excluded text[])
language plpgsql stable security definer set search_path = public as $$
declare v text := upper(btrim(coalesce(p_code, '')));
begin
  if sc_is_card_code(v) then
    select c.pct into pct from premium_cards c where c.code = v;
    excluded := sc_card_excluded();
  else
    select p.pct, p.excluded into pct, excluded from promo_codes p where p.code = v;
  end if;
end $$;

-- state of a code. Cards: one use for everybody (phone ignored).
create or replace function public.sc_promo_state(p_code text, p_phone text, p_exclude_order bigint default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare p promo_codes; c premium_cards; v_ph text := sc_phone9(p_phone); v text := upper(btrim(coalesce(p_code, '')));
begin
  if sc_is_card_code(v) then
    select * into c from premium_cards where code = v;
    if c.code is null then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
    if now() >= c.expires_at then return jsonb_build_object('ok', false, 'reason', 'expired', 'card', true); end if;
    if exists (select 1 from orders o where o.promo_code = c.code and o.promo_discount > 0
                 and coalesce(o.status, '') not in ('Draft', 'Cancelled')
                 and coalesce(o.status, '') not ilike '%cancel%'
                 and o.id is distinct from p_exclude_order) then
      return jsonb_build_object('ok', false, 'reason', 'card_used', 'card', true);
    end if;
    return jsonb_build_object('ok', true, 'code', c.code, 'pct', c.pct, 'ends_at', c.expires_at,
                              'excluded', to_jsonb(sc_card_excluded()), 'card', true);
  end if;

  select * into p from promo_codes where code = v;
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
revoke all on function public.sc_promo_state(text, text, bigint) from public, anon, authenticated;

-- order guard: same as before, but reads pct/excluded through sc_promo_def so cards work too
create or replace function public.orders_promo_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_sent numeric := coalesce(new.promo_discount, 0); v_d numeric := 0; s jsonb; d record;
        v_code text := nullif(upper(btrim(coalesce(new.promo_code, ''))), ''); v_tag text;
begin
  if tg_op = 'UPDATE' and coalesce(old.status, '') <> 'Draft' and old.promo_code is not null
     and v_code is not distinct from old.promo_code then
    if new.items is not distinct from old.items then
      new.promo_pct := old.promo_pct; new.promo_discount := old.promo_discount;
    else
      select * into d from sc_promo_def(old.promo_code);
      new.promo_pct := old.promo_pct;
      new.promo_discount := sc_promo_amount(new.items, old.promo_pct, coalesce(d.excluded, '{}'));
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
    select * into d from sc_promo_def(v_code);
    v_d := sc_promo_amount(new.items, d.pct, d.excluded);
    new.promo_code := v_code; new.promo_pct := d.pct; new.promo_discount := v_d;
    v_tag := case when sc_is_card_code(v_code) then 'كارت بريميم ' else 'كود خصم ' end || v_code || ' ' || d.pct || '% (-' || v_d || ' ج)';
    if position(v_code in coalesce(new.note, '')) = 0 then
      new.note := nullif(btrim(coalesce(new.note, '') || ' | ' || v_tag, ' |'), '');
    end if;
  else
    new.promo_code := null; new.promo_pct := null; new.promo_discount := 0;
  end if;
  new.total := coalesce(new.total, 0) + v_sent - new.promo_discount;
  return new;
end $$;

-- a card order is never a promoter's order. Named "zz" so it runs AFTER orders_promoter_guard.
create or replace function public.orders_card_no_promoter()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if sc_is_card_code(new.promo_code) and coalesce(new.promo_discount, 0) > 0 then
    new.promoter_code := null; new.promoter_set_at := null; new.promoter_duplicate := false;  -- column is NOT NULL
  end if;
  return new;
end $$;
drop trigger if exists orders_zz_card_no_promoter on public.orders;
create trigger orders_zz_card_no_promoter before insert or update on public.orders
for each row execute function public.orders_card_no_promoter();

-- ---------- issuing (called by the review-request function with the service key) ----------
create or replace function public.sc_new_card_code() returns text language plpgsql volatile as $$
declare a text := '23456789ABCDEFGHJKLMNPQRSTUVWXYZ'; v text; i int;
begin
  loop
    v := 'PRM-';
    for i in 1..6 loop v := v || substr(a, 1 + floor(random() * length(a))::int, 1); end loop;
    exit when not exists (select 1 from premium_cards where code = v);
  end loop;
  return v;
end $$;

-- returns the card to send for this order, or null when: switched off / customer already has a card
create or replace function public.premium_card_for_order(p_order bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare o orders; v_ph text; c premium_cards;
begin
  if coalesce((select value from settings where key = 'premium_card_enabled'), 'false') <> 'true' then return null; end if;
  select * into o from orders where id = p_order;
  if o.id is null then return null; end if;
  v_ph := normalize_phone(o.customer_phone, o.customer_lang);
  if length(sc_phone9(v_ph)) < 8 then return null; end if;
  select * into c from premium_cards where source_order = p_order;          -- re-run of the same order
  if c.code is null then
    if exists (select 1 from premium_cards where sc_phone9(phone) = sc_phone9(v_ph)) then return null; end if;
    insert into premium_cards(code, phone, source_order, pct, expires_at)
    values (sc_new_card_code(), v_ph, p_order,
            coalesce((select value::int from settings where key = 'premium_card_pct'), 10),
            now() + make_interval(days => coalesce((select value::int from settings where key = 'premium_card_days'), 30)))
    returning * into c;
  elsif c.sent_at is not null then
    return null;
  end if;
  return jsonb_build_object('code', c.code, 'phone', c.phone, 'pct', c.pct, 'expires_at', c.expires_at, 'lang', wa_lang(o.customer_lang));
end $$;
revoke all on function public.premium_card_for_order(bigint) from public, anon, authenticated;

create or replace function public.premium_card_mark_sent(p_code text, p_note text default null)
returns void language sql security definer set search_path = public as $$
  update premium_cards set sent_at = coalesce(sent_at, now()), send_note = p_note where code = upper(btrim(p_code))
$$;
revoke all on function public.premium_card_mark_sent(text, text) from public, anon, authenticated;

-- +447712345891 -> +44 77•• ••• 891
create or replace function public.sc_mask_phone(p text) returns text language sql immutable as $$
  select case when length(d) < 8 then '•••' else
    '+' || left(d, case when length(d) >= 11 then 2 else 1 end) || ' ' ||
    substr(d, case when length(d) >= 11 then 3 else 2 end, 2) || '•• ••• ' || right(d, 3) end
  from (select regexp_replace(coalesce(p, ''), '\D', '', 'g') d) x
$$;
-- card image data (public): only the masked number, never the full phone
create or replace function public.premium_card_public(p_code text)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('code', c.code, 'pct', c.pct, 'expires_at', c.expires_at,
           'masked', sc_mask_phone(c.phone))
  from premium_cards c where c.code = upper(btrim(coalesce(p_code, '')))
$$;

revoke all on function public.premium_card_public(text) from public;
grant execute on function public.premium_card_public(text) to anon, authenticated;

-- ---------- admin ----------
create or replace function public.premium_cards_admin(p_key text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not sc_is_admin(p_key) then raise exception 'not allowed'; end if;
  return jsonb_build_object(
    'enabled', coalesce((select value from settings where key = 'premium_card_enabled'), 'false') = 'true',
    'pct', coalesce((select value from settings where key = 'premium_card_pct'), '10'),
    'days', coalesce((select value from settings where key = 'premium_card_days'), '30'),
    'cards', coalesce((select jsonb_agg(row_to_json(x)::jsonb order by x.issued_at desc) from (
      select c.code, sc_mask_phone(c.phone) masked, c.phone, c.source_order, c.pct, c.issued_at, c.expires_at, c.sent_at, c.send_note,
        u.id used_order, u.created_at used_at, u.total used_total, u.promo_discount used_discount, u.customer_phone used_phone
      from premium_cards c
      left join lateral (select o.* from orders o where o.promo_code = c.code and o.promo_discount > 0
                           and coalesce(o.status,'') not in ('Draft','Cancelled') and coalesce(o.status,'') not ilike '%cancel%'
                         order by o.created_at limit 1) u on true
      limit 500) x), '[]'::jsonb));
end $$;

create or replace function public.premium_cards_switch_admin(p_key text, p_on boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not sc_is_admin(p_key) then raise exception 'not allowed'; end if;
  insert into settings(key, value) values ('premium_card_enabled', case when p_on then 'true' else 'false' end)
  on conflict (key) do update set value = excluded.value;
  return jsonb_build_object('ok', true, 'enabled', p_on);
end $$;
revoke all on function public.premium_cards_admin(text), public.premium_cards_switch_admin(text, boolean) from public;
grant execute on function public.premium_cards_admin(text), public.premium_cards_switch_admin(text, boolean) to anon, authenticated;
