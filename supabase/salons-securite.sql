-- =====================================================================
-- Baston Arcade : verrouillage de la table des salons (Supabase)
-- À coller dans Supabase > SQL Editor > New query, puis « Run ».
-- Le script peut être relancé sans danger.
-- =====================================================================

-- ---------- ÉTAPE 1 (facultative) : état actuel, pour vérifier ----------
-- Lancez d'abord ces deux requêtes seules si vous voulez voir l'existant.
-- select policyname, cmd, roles, qual, with_check from pg_policies where schemaname = 'public' and tablename = 'salons';
-- select column_name, data_type, is_nullable from information_schema.columns where table_schema = 'public' and table_name = 'salons';

-- ---------- ÉTAPE 2 : verrouillage ----------
begin;

-- un secret par salon : seul le créateur (qui le connaît) peut mettre à jour ou supprimer son salon
alter table public.salons add column if not exists secret text;

-- on repart propre : les anciennes lignes sans secret disparaissent
delete from public.salons where secret is null;

-- formats acceptés
alter table public.salons drop constraint if exists salons_code_fmt;
alter table public.salons add constraint salons_code_fmt check (code ~ '^[A-Z0-9]{4}$');
alter table public.salons drop constraint if exists salons_host_fmt;
alter table public.salons add constraint salons_host_fmt check (char_length(host) between 1 and 14 and host !~* '(https?|www|//|@)');
alter table public.salons drop constraint if exists salons_game_fmt;
alter table public.salons add constraint salons_game_fmt check (game ~ '^[a-z]{2,12}$');
alter table public.salons drop constraint if exists salons_players_rng;
alter table public.salons add constraint salons_players_rng check (players between 0 and 5);
alter table public.salons drop constraint if exists salons_secret_fmt;
alter table public.salons add constraint salons_secret_fmt check (secret ~ '^[0-9a-f]{32}$');

-- règles d'accès : lecture seule des salons récents, plus aucune écriture directe
alter table public.salons enable row level security;
do $$ declare p record; begin
  for p in select policyname from pg_policies where schemaname = 'public' and tablename = 'salons' loop
    execute format('drop policy %I on public.salons', p.policyname);
  end loop;
end $$;
create policy salons_lecture on public.salons for select to anon, authenticated
  using (updated_at > now() - interval '10 minutes');
revoke all on public.salons from anon, authenticated;
grant select (code, host, game, players, updated_at) on public.salons to anon, authenticated;   -- le secret n'est jamais lisible

-- une même adresse ne peut pas inonder la liste : on garde une empreinte (sel secret + date + adresse IP), jamais lisible du public
create schema if not exists prive;
revoke all on schema prive from public, anon, authenticated;
create table if not exists prive.sel (id boolean primary key default true check (id), v bytea not null default extensions.gen_random_bytes(32));
alter table prive.sel enable row level security;
insert into prive.sel default values on conflict do nothing;
alter table public.salons add column if not exists ip_h text;

create or replace function prive.empreinte_ip() returns text language plpgsql stable set search_path = '' as $$
declare h json; ip text;
begin
  h := nullif(current_setting('request.headers', true), '')::json;
  ip := coalesce(h->>'cf-connecting-ip', h->>'x-real-ip', split_part(h->>'x-forwarded-for', ',', 1), 'inconnue');
  return encode(extensions.digest((select v from prive.sel) || convert_to(current_date::text || '|' || ip, 'UTF8'), 'sha256'), 'hex');
end $$;
revoke all on function prive.empreinte_ip() from public, anon, authenticated;

-- annoncer / rafraîchir son salon
create or replace function public.salon_upsert(p_code text, p_host text, p_game text, p_players int, p_secret text)
returns void language plpgsql security definer set search_path = '' as $$
declare cur text; c text := upper(p_code); e text;
begin
  if p_secret is null or p_secret !~ '^[0-9a-f]{32}$' then raise exception 'secret invalide'; end if;
  delete from public.salons where updated_at < now() - interval '1 hour';                         -- ménage
  if (select count(*) from public.salons where updated_at > now() - interval '2 minutes' and code <> c) >= 150
    then raise exception 'trop de salons'; end if;                                                -- anti-inondation, tout le site
  e := prive.empreinte_ip();
  if (select count(*) from public.salons where updated_at > now() - interval '2 minutes' and code <> c and ip_h = e) >= 4
    then raise exception 'trop de salons depuis cette adresse'; end if;                           -- anti-inondation, par adresse
  select secret into cur from public.salons where code = c;
  if found and cur is distinct from p_secret then raise exception 'salon d''un autre'; end if;
  insert into public.salons (code, host, game, players, updated_at, secret, ip_h)
  values (c, p_host, p_game, p_players, now(), p_secret, e)
  on conflict (code) do update set host = excluded.host, game = excluded.game, players = excluded.players, updated_at = now(), ip_h = excluded.ip_h
  where salons.secret = excluded.secret;
end $$;

-- retirer son salon
create or replace function public.salon_delete(p_code text, p_secret text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  delete from public.salons where code = upper(p_code) and secret = p_secret;
end $$;

revoke all on function public.salon_upsert(text, text, text, int, text) from public;
revoke all on function public.salon_delete(text, text) from public;
grant execute on function public.salon_upsert(text, text, text, int, text) to anon, authenticated;
grant execute on function public.salon_delete(text, text) to anon, authenticated;

-- toute nouvelle table ou fonction est fermée au public tant qu'on ne l'ouvre pas exprès
alter default privileges for role postgres in schema public revoke all on tables from anon, authenticated;
alter default privileges for role postgres in schema public revoke all on sequences from anon, authenticated;
alter default privileges for role postgres in schema public revoke execute on functions from anon, authenticated;
alter default privileges for role postgres revoke execute on functions from public;

commit;

-- ménage automatique tous les quarts d'heure
create extension if not exists pg_cron;
select cron.schedule('menage-salons', '*/15 * * * *', $$delete from public.salons where updated_at < now() - interval '1 hour'$$);

-- ---------- ÉTAPE 3 : contrôle ----------
-- Doit afficher une seule règle, « salons_lecture », de type SELECT :
select policyname, cmd from pg_policies where schemaname = 'public' and tablename = 'salons';
