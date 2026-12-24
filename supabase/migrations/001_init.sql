-- COREX // DROP & TRADE database bootstrap
create extension if not exists pgcrypto;

create table if not exists public.wallets (
  user_id uuid primary key references auth.users(id) on delete cascade,
  username text unique not null,
  coins bigint not null default 1000 check (coins >= 0),
  crates_opened int not null default 0 check (crates_opened >= 0),
  xp bigint not null default 0 check (xp >= 0),
  level int not null default 1 check (level >= 1),
  role text not null default 'USER' check (role in ('USER','VIP','MOD','ADMIN')),
  is_admin boolean not null default false,
  is_banned boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists public.items (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references public.wallets(user_id) on delete cascade,
  name text not null,
  rarity text check (rarity in ('Common','Rare','Epic','Mythic','Glitch')),
  serial_num int not null,
  lore text not null default '',
  base_value int not null default 35 check (base_value >= 0),
  item_type text not null default 'collectible' check (item_type in ('collectible','coin_pack')),
  power_val int not null default 0 check (power_val >= 0),
  is_listed boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists public.market_listings (
  id uuid primary key default gen_random_uuid(),
  item_id uuid unique not null references public.items(id) on delete cascade,
  seller_id uuid not null references public.wallets(user_id) on delete cascade,
  price bigint not null check (price > 0),
  listed_at timestamptz not null default now()
);

create table if not exists public.live_feed (
  id bigint generated always as identity primary key,
  message text not null,
  highlight boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists public.limited_drops (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  rarity text not null,
  lore text not null default '',
  base_value int not null default 5000 check (base_value >= 0),
  item_type text not null default 'collectible',
  power_val int not null default 0,
  max_supply int check (max_supply > 0),
  minted_count int not null default 0 check (minted_count >= 0),
  active boolean not null default true,
  created_at timestamptz not null default now(),
  constraint minted_le_max check (minted_count <= max_supply)
);

create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public
as $$
declare
  requested text;
begin
  requested := coalesce(nullif(trim(new.raw_user_meta_data->>'username'), ''), split_part(new.email, '@', 1));
  requested := left(regexp_replace(requested, '[^a-Za-z0-9_-]', '', 'g'), 24);
  if requested = '' then
    requested := 'Operator';
  end if;
  if exists (select 1 from public.wallets where lower(username)=lower(requested)) then
    requested := requested || '_' || substr(replace(new.id::text,'-',''),1,6);
  end if;
  insert into public.wallets(user_id, username)
  values (new.id, requested)
  on conflict (user_id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
after insert on auth.users for each row execute function public.handle_new_user();

alter table public.wallets enable row level security;
alter table public.items enable row level security;
alter table public.market_listings enable row level security;
alter table public.live_feed enable row level security;
alter table public.limited_drops enable row level security;

do $$ begin
  drop policy if exists "public_select_wallets" on public.wallets;
  create policy "public_select_wallets" on public.wallets for select using (true);
  drop policy if exists "public_select_items" on public.items;
  create policy "public_select_items" on public.items for select using (true);
  drop policy if exists "public_select_listings" on public.market_listings;
  create policy "public_select_listings" on public.market_listings for select using (true);
  drop policy if exists "public_select_feed" on public.live_feed;
  create policy "public_select_feed" on public.live_feed for select using (true);
  drop policy if exists "public_select_drops" on public.limited_drops;
  create policy "public_select_drops" on public.limited_drops for select using (true);
end $$;

-- Realtime safely
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_publication_tables WHERE pubname='supabase_realtime' AND schemaname='public' AND tablename='live_feed') THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.live_feed;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_publication_tables WHERE pubname='supabase_realtime' AND schemaname='public' AND tablename='market_listings') THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.market_listings;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_publication_tables WHERE pubname='supabase_realtime' AND schemaname='public' AND tablename='wallets') THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.wallets;
  END IF;
END $$;

-- Drop existing RPC signatures before recreating them so reruns can change return types safely.
drop function if exists public.award_crate_xp(uuid,int,int);
drop function if exists public.claim_limited_item(uuid);
drop function if exists public.use_consumable_item(uuid);
drop function if exists public.quick_sell_item(uuid,bigint);
drop function if exists public.list_item_for_sale(uuid,bigint);
drop function if exists public.buy_market_listing(uuid);
drop function if exists public.admin_create_limited_drop(text,text,text,int,text,int,int);
drop function if exists public.admin_give_item(uuid,text,text,text,int,text,int);
drop function if exists public.admin_delete_item(uuid);
drop function if exists public.admin_set_coins(uuid,bigint);
drop function if exists public.admin_set_role(uuid,text);
drop function if exists public.admin_toggle_ban(uuid,boolean);
drop function if exists public.admin_delete_account(uuid);
drop function if exists public.assert_admin();

create or replace function public.assert_admin()
returns void language plpgsql security definer set search_path=public as $$
begin
  if auth.uid() is null then raise exception 'Authentication required'; end if;
  if not exists (select 1 from public.wallets where user_id=auth.uid() and is_admin=true and is_banned=false) then
    raise exception 'Administrator privileges required';
  end if;
end;
$$;

create or replace function public.award_crate_xp(p_user_id uuid, p_xp_gain int, p_bonus_coins_per_lvl int default 100)
returns table(new_xp bigint,new_level int,levels_gained int,new_coins bigint)
language plpgsql security definer set search_path=public as $$
declare w public.wallets%rowtype; x bigint; lvl int; gained int := 0; bonus bigint;
begin
  if auth.uid() is null or auth.uid() <> p_user_id then raise exception 'Authentication required'; end if;
  select * into w from public.wallets where user_id=p_user_id for update;
  if w.user_id is null then
    raise exception 'Wallet not found';
  end if;
  if w.is_banned then
    raise exception 'Account banned';
  end if;
  x := w.xp + p_xp_gain; lvl := w.level;
  while x >= lvl * 100 loop
    x := x - (lvl * 100); lvl := lvl + 1; gained := gained + 1;
  end loop;
  bonus := gained::bigint * p_bonus_coins_per_lvl;
  update public.wallets set xp=x, level=lvl, coins=coins+bonus where user_id=p_user_id
  returning xp,level,coins into x,lvl,new_coins;
  if gained > 0 then
    insert into public.live_feed(message,highlight) values ('LEVEL UP // ' || w.username || ' reached Level ' || lvl || ' (+$' || bonus || ')', (lvl % 5 = 0));
  end if;
  new_xp:=x; new_level:=lvl; levels_gained:=gained;
  return next;
end;
$$;

create or replace function public.claim_limited_item(p_drop_id uuid)
returns jsonb language plpgsql security definer set search_path=public as $$
declare d public.limited_drops%rowtype; serial int; out_item public.items%rowtype; w public.wallets%rowtype;
begin
  if auth.uid() is null then raise exception 'Authentication required'; end if;
  select * into w from public.wallets where user_id=auth.uid() for update;
  if w.is_banned then
    raise exception 'Account banned';
  end if;
  select * into d from public.limited_drops where id=p_drop_id for update;
  if d.id is null or d.active=false then raise exception 'Drop unavailable'; end if;
  if d.minted_count >= d.max_supply then
    update public.limited_drops set active=false where id=p_drop_id;
    raise exception 'Drop sold out';
  end if;
  serial := d.minted_count + 1;
  insert into public.items(owner_id,name,rarity,serial_num,lore,base_value,item_type,power_val)
  values(auth.uid(),d.name,d.rarity,serial,d.lore,d.base_value,d.item_type,d.power_val)
  returning * into out_item;
  update public.limited_drops set minted_count=serial, active=(serial < d.max_supply) where id=p_drop_id;
  insert into public.live_feed(message,highlight) values (w.username || ' claimed #' || serial || ' of ' || d.name, true);
  return to_jsonb(out_item);
end;
$$;

create or replace function public.use_consumable_item(p_item_id uuid)
returns jsonb language plpgsql security definer set search_path=public as $$
declare i public.items%rowtype; w public.wallets%rowtype;
begin
  if auth.uid() is null then raise exception 'Authentication required'; end if;
  select * into w from public.wallets where user_id=auth.uid() for update;
  if w.is_banned then
    raise exception 'Account banned';
  end if;
  select * into i from public.items where id=p_item_id for update;
  if i.id is null or i.owner_id<>auth.uid() or i.is_listed or i.item_type<>'coin_pack' then raise exception 'Consumable unavailable'; end if;
  delete from public.items where id=p_item_id;
  update public.wallets set coins=coins+i.power_val where user_id=auth.uid();
  insert into public.live_feed(message,highlight) values (w.username || ' used ' || i.name || ' for +' || i.power_val || ' coins', false);
  return jsonb_build_object('coinsGained',i.power_val);
end;
$$;

create or replace function public.quick_sell_item(p_item_id uuid,p_coins bigint)
returns jsonb language plpgsql security definer set search_path=public as $$
declare i public.items%rowtype; w public.wallets%rowtype; payout bigint;
begin
  if auth.uid() is null then raise exception 'Authentication required'; end if;
  select * into w from public.wallets where user_id=auth.uid() for update;
  if w.is_banned then
    raise exception 'Account banned';
  end if;
  select * into i from public.items where id=p_item_id for update;
  if i.id is null or i.owner_id<>auth.uid() or i.is_listed then raise exception 'Item unavailable'; end if;
  payout := floor(i.base_value * 0.70)::bigint;
  delete from public.items where id=p_item_id;
  update public.wallets set coins=coins+payout where user_id=auth.uid();
  return jsonb_build_object('coinsGained',payout);
end;
$$;

create or replace function public.list_item_for_sale(p_item_id uuid,p_price bigint)
returns jsonb language plpgsql security definer set search_path=public as $$
declare i public.items%rowtype; w public.wallets%rowtype; lid uuid;
begin
  if auth.uid() is null then raise exception 'Authentication required'; end if;
  select * into w from public.wallets where user_id=auth.uid() for update;
  if w.is_banned then
    raise exception 'Account banned';
  end if;
  if p_price is null or p_price<=0 then raise exception 'Invalid price'; end if;
  select * into i from public.items where id=p_item_id for update;
  if i.id is null or i.owner_id<>auth.uid() or i.is_listed then raise exception 'Item unavailable'; end if;
  update public.items set is_listed=true where id=p_item_id;
  insert into public.market_listings(item_id,seller_id,price) values(p_item_id,auth.uid(),p_price) returning id into lid;
  return jsonb_build_object('listingId',lid);
end;
$$;

create or replace function public.buy_market_listing(p_listing_id uuid)
returns jsonb language plpgsql security definer set search_path=public as $$
declare l public.market_listings%rowtype; buyer public.wallets%rowtype; seller public.wallets%rowtype; itemname text;
begin
  if auth.uid() is null then raise exception 'Authentication required'; end if;
  select * into l from public.market_listings where id=p_listing_id for update;
  if l.id is null then raise exception 'Listing unavailable'; end if;
  if l.seller_id=auth.uid() then raise exception 'Cannot buy your own listing'; end if;
  select * into buyer from public.wallets where user_id=auth.uid() for update;
  if buyer.is_banned then
    raise exception 'Account banned';
  end if;
  select * into seller from public.wallets where user_id=l.seller_id for update;
  if buyer.coins<l.price then raise exception 'Insufficient coins'; end if;
  update public.wallets set coins=coins-l.price where user_id=buyer.user_id;
  update public.wallets set coins=coins+l.price where user_id=seller.user_id;
  update public.items set owner_id=buyer.user_id,is_listed=false where id=l.item_id;
  select name into itemname from public.items where id=l.item_id;
  delete from public.market_listings where id=l.id;
  insert into public.live_feed(message,highlight) values (buyer.username || ' bought ' || itemname || ' from ' || seller.username || ' for ' || l.price || ' coins',false);
  return jsonb_build_object('coinsSpent',l.price,'itemName',itemname);
end;
$$;

create or replace function public.admin_create_limited_drop(p_name text,p_rarity text,p_lore text,p_base_value int,p_item_type text,p_power_val int,p_max_supply int)
returns uuid language plpgsql security definer set search_path=public as $$
declare out_id uuid;
begin
  perform public.assert_admin();
  if p_name is null or btrim(p_name)='' or p_max_supply<=0 then raise exception 'Invalid drop'; end if;
  insert into public.limited_drops(name,rarity,lore,base_value,item_type,power_val,max_supply)
  values(btrim(p_name),coalesce(p_rarity,'Common'),coalesce(p_lore,''),greatest(p_base_value,0),coalesce(p_item_type,'collectible'),greatest(p_power_val,0),p_max_supply)
  returning id into out_id;
  insert into public.live_feed(message,highlight) values('LIMITED DROP // '||btrim(p_name)||' ('||p_max_supply||' units)',true);
  return out_id;
end;
$$;

create or replace function public.admin_give_item(p_owner uuid,p_name text,p_rarity text,p_lore text,p_base_value int,p_item_type text,p_power_val int)
returns uuid language plpgsql security definer set search_path=public as $$
declare serial int; out_id uuid;
begin
  perform public.assert_admin();
  if not exists(select 1 from public.wallets where user_id=p_owner) then raise exception 'User not found'; end if;
  select coalesce(max(serial_num),0)+1 into serial from public.items where owner_id=p_owner;
  insert into public.items(owner_id,name,rarity,serial_num,lore,base_value,item_type,power_val)
  values(p_owner,btrim(p_name),coalesce(p_rarity,'Common'),serial,coalesce(p_lore,''),greatest(p_base_value,0),coalesce(p_item_type,'collectible'),greatest(p_power_val,0)) returning id into out_id;
  return out_id;
end;
$$;

create or replace function public.admin_delete_item(p_item_id uuid)
returns void language plpgsql security definer set search_path=public as $$
begin
  perform public.assert_admin();
  delete from public.items where id=p_item_id;
end;
$$;

create or replace function public.admin_set_coins(p_user_id uuid,p_coins bigint)
returns void language plpgsql security definer set search_path=public as $$
begin
  perform public.assert_admin();
  if p_coins<0 then raise exception 'Invalid coins'; end if;
  update public.wallets set coins=p_coins where user_id=p_user_id;
  if not found then raise exception 'User not found'; end if;
end;
$$;

create or replace function public.admin_set_role(p_user_id uuid,p_role text)
returns void language plpgsql security definer set search_path=public as $$
begin
  perform public.assert_admin();
  if p_role not in ('USER','VIP','MOD','ADMIN') then raise exception 'Invalid role'; end if;
  update public.wallets set role=p_role,is_admin=(p_role='ADMIN') where user_id=p_user_id;
end;
$$;

create or replace function public.admin_toggle_ban(p_user_id uuid,p_banned boolean)
returns void language plpgsql security definer set search_path=public as $$
begin
  perform public.assert_admin();
  if p_user_id=auth.uid() then raise exception 'Cannot ban yourself'; end if;
  update public.items set is_listed=false where owner_id=p_user_id;
  delete from public.market_listings where seller_id=p_user_id;
  update public.wallets set is_banned=p_banned where user_id=p_user_id;
end;
$$;

create or replace function public.admin_delete_account(p_user_id uuid)
returns void language plpgsql security definer set search_path=public as $$
begin
  perform public.assert_admin();
  if p_user_id=auth.uid() then raise exception 'Cannot delete yourself'; end if;
  delete from auth.users where id=p_user_id;
end;
$$;
