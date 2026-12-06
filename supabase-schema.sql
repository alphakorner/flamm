-- =====================================================================
-- Flamm — schéma Supabase (PostgreSQL) avec sécurité au niveau des lignes
-- À exécuter dans Supabase › SQL Editor (une seule fois, projet vierge).
-- Principe : le navigateur n'a QUE la clé publique « anon ». Toute écriture
-- sensible (achats, droits, suppression de compte) passe par le Worker
-- avec la clé service_role, qui n'est jamais exposée côté client.
-- =====================================================================

create extension if not exists "pgcrypto";

-- ---------------------------------------------------------------------
-- Profils (1 par compte)
-- ---------------------------------------------------------------------
create table if not exists public.profiles (
  id            uuid primary key references auth.users(id) on delete cascade,
  display_name  text not null check (char_length(display_name) between 1 and 40),
  birth_date    date not null check (birth_date <= (current_date - interval '18 years')),
  gender        text check (gender in ('f','m','nb')),
  seeking       text check (seeking in ('f','m','all')),
  bio           text check (char_length(bio) <= 500),
  job           text check (char_length(job) <= 80),
  district      text check (char_length(district) <= 60),
  interests     text[] not null default '{}',
  goal          text,
  prompts       jsonb not null default '[]',
  photos        jsonb not null default '[]',   -- chemins Storage (bucket privé « photos »)
  is_visible    boolean not null default true,
  onboarded     boolean not null default false,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

-- ---------------------------------------------------------------------
-- Catalogue (source de vérité des offres) — modifiable sans toucher au code
-- ---------------------------------------------------------------------
create table if not exists public.products (
  id                      text primary key,
  label                   text not null,
  amount_cents            integer not null check (amount_cents > 0),
  currency                text not null default 'EUR',
  grants                  text[] not null default '{}',   -- ex. {premium}
  duration_days           integer,                         -- null = sans expiration
  mode                    text not null default 'payment' check (mode in ('payment','subscription')),
  stripe_price_id         text,                            -- price_…
  stripe_payment_link_id  text,                            -- plink_… (Stripe › Liens de paiement)
  active                  boolean not null default true
);
insert into public.products (id, label, amount_cents, grants) values
  ('ref_1490',  'Offre à 14,90 €',  1490,  '{premium}'),
  ('ref_3990',  'Offre à 39,90 €',  3990,  '{}'),
  ('ref_25490', 'Offre à 254,90 €', 25490, '{}')
on conflict (id) do nothing;
-- Après création du lien de paiement Stripe du 1er palier :
-- update public.products set stripe_payment_link_id = 'plink_XXXX' where id = 'ref_1490';

-- ---------------------------------------------------------------------
-- Achats et droits — écrits UNIQUEMENT par le Worker (webhook Stripe)
-- ---------------------------------------------------------------------
create table if not exists public.purchases (
  id                     uuid primary key default gen_random_uuid(),
  user_id                uuid references auth.users(id) on delete set null,
  email                  text,
  product_id             text not null references public.products(id),
  stripe_session_id      text not null unique,
  stripe_payment_intent  text,
  stripe_subscription    text,
  amount_cents           integer not null,
  currency               text not null,
  status                 text not null check (status in ('paid','refunded','canceled')),
  order_ref              text,
  created_at             timestamptz not null default now()
);
create index if not exists purchases_user on public.purchases(user_id);
create index if not exists purchases_unclaimed on public.purchases(lower(email)) where user_id is null;

create table if not exists public.entitlements (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null references auth.users(id) on delete cascade,
  product_id  text not null references public.products(id),
  purchase_id uuid unique references public.purchases(id) on delete cascade,
  grants      text[] not null default '{}',
  status      text not null default 'active' check (status in ('active','revoked')),
  starts_at   timestamptz not null default now(),
  expires_at  timestamptz
);
create index if not exists entitlements_user on public.entitlements(user_id);

-- Droit actif ? (utilisé par les politiques et les quotas)
create or replace function public.has_grant(g text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from entitlements e
    where e.user_id = auth.uid() and e.status = 'active' and g = any(e.grants)
      and (e.expires_at is null or e.expires_at > now())
  );
$$;

-- Achat payé AVANT d'être connecté : rattaché au compte dont l'e-mail VÉRIFIÉ correspond.
create or replace function public.claim_pending_purchases()
returns integer language plpgsql security definer set search_path = public as $$
declare n integer := 0; r record; mail text; confirmed timestamptz;
begin
  select u.email, u.email_confirmed_at into mail, confirmed from auth.users u where u.id = auth.uid();
  if mail is null or confirmed is null then return 0; end if;
  for r in
    update purchases set user_id = auth.uid()
    where user_id is null and status = 'paid' and lower(email) = lower(mail)
    returning id, product_id
  loop
    insert into entitlements (user_id, product_id, purchase_id, grants, expires_at)
    select auth.uid(), p.id, r.id, p.grants,
           case when p.duration_days is null then null else now() + make_interval(days => p.duration_days) end
    from products p where p.id = r.product_id
    on conflict (purchase_id) do nothing;
    n := n + 1;
  end loop;
  return n;
end $$;
revoke all on function public.claim_pending_purchases() from public;
grant execute on function public.claim_pending_purchases() to authenticated;

-- ---------------------------------------------------------------------
-- Codes promo : débloquent l'accès du forfait le plus haut (ref_25490)
-- Seule l'empreinte SHA-256 du code est stockée ; aucune lecture possible
-- depuis l'app. Vérification et retrait passent par des fonctions serveur.
-- ---------------------------------------------------------------------
alter table public.entitlements add column if not exists source text not null default 'stripe' check (source in ('stripe','promo','admin'));
alter table public.entitlements add column if not exists promo_mask text;
create unique index if not exists entitlements_one_promo on public.entitlements(user_id) where source = 'promo' and status = 'active';

create table if not exists public.promo_codes (
  code_sha256 text primary key,                 -- encode(digest('MONCODE','sha256'),'hex')
  product_id  text not null references public.products(id),
  max_uses    integer,                          -- null = illimité
  uses        integer not null default 0,
  active      boolean not null default true,
  expires_at  timestamptz,
  created_at  timestamptz not null default now()
);
alter table public.promo_codes enable row level security;   -- aucune politique : invisible pour l'app

update public.products set grants = '{premium,pro}' where id = 'ref_25490';
-- Créer un code (à exécuter dans le SQL Editor, en MAJUSCULES, sans espaces) :
-- insert into public.promo_codes (code_sha256, product_id) values (encode(digest('FLAMMPRO2026','sha256'),'hex'), 'ref_25490');
-- Désactiver un code : update public.promo_codes set active = false where code_sha256 = encode(digest('FLAMMPRO2026','sha256'),'hex');

create or replace function public.redeem_promo(p_code text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare c promo_codes; p products; norm text := upper(regexp_replace(coalesce(p_code,''), '\s', '', 'g'));
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if exists (select 1 from entitlements where user_id = auth.uid() and source = 'promo' and status = 'active') then raise exception 'promo_already'; end if;
  select * into c from promo_codes where code_sha256 = encode(digest(norm, 'sha256'), 'hex') for update;
  if not found or not c.active or (c.expires_at is not null and c.expires_at < now()) or (c.max_uses is not null and c.uses >= c.max_uses) then
    perform pg_sleep(0.4);                       -- freine les essais en rafale
    raise exception 'promo_invalid';
  end if;
  select * into p from products where id = c.product_id;
  insert into entitlements (user_id, product_id, grants, source, promo_mask)
  values (auth.uid(), p.id, p.grants, 'promo', left(norm, 3) || repeat('•', greatest(3, length(norm) - 6)) || right(norm, 3));
  update promo_codes set uses = uses + 1 where code_sha256 = c.code_sha256;
  return json_build_object('product_id', p.id, 'grants', p.grants);
end $$;

-- Retirer son code : suppression immédiate du droit → retour à la version gratuite
create or replace function public.remove_promo()
returns integer language plpgsql security definer set search_path = public as $$
declare n integer;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  delete from entitlements where user_id = auth.uid() and source = 'promo';
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.redeem_promo(text) from public;
revoke all on function public.remove_promo() from public;
grant execute on function public.redeem_promo(text) to authenticated;
grant execute on function public.remove_promo() to authenticated;

-- ---------------------------------------------------------------------
-- Social : likes, matchs, messages, blocages, signalements
-- ---------------------------------------------------------------------
create table if not exists public.likes (
  liker      uuid not null references auth.users(id) on delete cascade,
  likee      uuid not null references auth.users(id) on delete cascade,
  kind       text not null check (kind in ('like','super','pass')),
  created_at timestamptz not null default now(),
  primary key (liker, likee),
  check (liker <> likee)
);
create table if not exists public.matches (
  id         uuid primary key default gen_random_uuid(),
  user_a     uuid not null references auth.users(id) on delete cascade,
  user_b     uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  check (user_a < user_b),
  unique (user_a, user_b)                       -- anti-doublon
);
create table if not exists public.messages (
  id         uuid primary key default gen_random_uuid(),
  match_id   uuid not null references public.matches(id) on delete cascade,
  sender     uuid not null references auth.users(id) on delete cascade,
  body       text not null check (char_length(body) between 1 and 1000),
  created_at timestamptz not null default now(),
  deleted_at timestamptz
);
create index if not exists messages_match on public.messages(match_id, created_at);
create table if not exists public.blocks (
  blocker uuid not null references auth.users(id) on delete cascade,
  blocked uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker, blocked)
);
create table if not exists public.reports (
  id         uuid primary key default gen_random_uuid(),
  reporter   uuid not null references auth.users(id) on delete cascade,
  reported   uuid not null references auth.users(id) on delete cascade,
  reason     text not null,
  details    text check (char_length(details) <= 1000),
  created_at timestamptz not null default now()
);

create or replace function public.is_blocked(a uuid, b uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from blocks where (blocker = a and blocked = b) or (blocker = b and blocked = a));
$$;

-- Quota quotidien de likes vérifié CÔTÉ SERVEUR (pas seulement dans l'app)
create or replace function public.enforce_like_quota()
returns trigger language plpgsql security definer set search_path = public as $$
declare n integer;
begin
  if new.kind = 'pass' or public.has_grant('premium') then return new; end if;
  select count(*) into n from likes where liker = new.liker and kind <> 'pass' and created_at > date_trunc('day', now());
  if n >= 25 then raise exception 'like_quota_reached'; end if;
  if new.kind = 'super' then
    select count(*) into n from likes where liker = new.liker and kind = 'super' and created_at > date_trunc('day', now());
    if n >= 1 then raise exception 'superlike_quota_reached'; end if;
  end if;
  return new;
end $$;
drop trigger if exists likes_quota on public.likes;
create trigger likes_quota before insert on public.likes for each row execute function public.enforce_like_quota();

-- Match créé automatiquement quand le like est réciproque (jamais par le client)
create or replace function public.create_match()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.kind <> 'pass' and exists (select 1 from likes where liker = new.likee and likee = new.liker and kind <> 'pass')
     and not public.is_blocked(new.liker, new.likee) then
    insert into matches (user_a, user_b) values (least(new.liker, new.likee), greatest(new.liker, new.likee))
    on conflict do nothing;
  end if;
  return new;
end $$;
drop trigger if exists likes_match on public.likes;
create trigger likes_match after insert on public.likes for each row execute function public.create_match();

-- ---------------------------------------------------------------------
-- RLS : chaque table est fermée par défaut, puis ouverte au strict nécessaire
-- ---------------------------------------------------------------------
alter table public.profiles     enable row level security;
alter table public.products     enable row level security;
alter table public.purchases    enable row level security;
alter table public.entitlements enable row level security;
alter table public.likes        enable row level security;
alter table public.matches      enable row level security;
alter table public.messages     enable row level security;
alter table public.blocks       enable row level security;
alter table public.reports      enable row level security;

-- Profils : je lis les profils visibles et non bloqués ; je n'écris que le mien
create policy "profils visibles" on public.profiles for select to authenticated
  using (id = auth.uid() or (is_visible and onboarded and not public.is_blocked(auth.uid(), id)));
create policy "mon profil insert" on public.profiles for insert to authenticated with check (id = auth.uid());
create policy "mon profil update" on public.profiles for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

-- Catalogue : lecture publique des offres actives
create policy "offres actives" on public.products for select using (active);

-- Achats / droits : lecture de MES lignes uniquement, aucune écriture client
create policy "mes achats" on public.purchases for select to authenticated using (user_id = auth.uid());
create policy "mes droits" on public.entitlements for select to authenticated using (user_id = auth.uid());

-- Likes : j'insère les miens ; voir QUI m'a liké = fonctionnalité Premium
create policy "liker" on public.likes for insert to authenticated
  with check (liker = auth.uid() and not public.is_blocked(liker, likee));
create policy "voir likes" on public.likes for select to authenticated
  using (liker = auth.uid() or (likee = auth.uid() and kind <> 'pass' and public.has_grant('premium')));

-- Matchs : visibles par les deux personnes ; suppression = « unmatch »
create policy "mes matchs" on public.matches for select to authenticated using (auth.uid() in (user_a, user_b));
create policy "unmatch" on public.matches for delete to authenticated using (auth.uid() in (user_a, user_b));

-- Messages : seulement entre les deux personnes du match, sans blocage
create policy "lire messages" on public.messages for select to authenticated
  using (exists (select 1 from matches m where m.id = match_id and auth.uid() in (m.user_a, m.user_b)));
create policy "envoyer message" on public.messages for insert to authenticated
  with check (sender = auth.uid() and exists (
    select 1 from matches m where m.id = match_id and auth.uid() in (m.user_a, m.user_b)
      and not public.is_blocked(m.user_a, m.user_b)));
create policy "effacer mon message" on public.messages for update to authenticated
  using (sender = auth.uid() and created_at > now() - interval '15 minutes') with check (sender = auth.uid());

-- Blocages et signalements
create policy "mes blocages" on public.blocks for all to authenticated using (blocker = auth.uid()) with check (blocker = auth.uid());
create policy "signaler" on public.reports for insert to authenticated with check (reporter = auth.uid());

-- ---------------------------------------------------------------------
-- Photos : bucket Storage PRIVÉ « photos », dossier = id du compte
-- (créer le bucket dans Storage, puis exécuter ces politiques)
-- ---------------------------------------------------------------------
-- create policy "mes photos write" on storage.objects for insert to authenticated
--   with check (bucket_id = 'photos' and (storage.foldername(name))[1] = auth.uid()::text);
-- create policy "mes photos delete" on storage.objects for delete to authenticated
--   using (bucket_id = 'photos' and (storage.foldername(name))[1] = auth.uid()::text);
-- create policy "photos lecture" on storage.objects for select to authenticated using (bucket_id = 'photos');
