-- Picos: rode tudo isto no Supabase > SQL Editor > New query > Run

-- 1) Perfis (1 por usuário, criado automaticamente no cadastro)
create table if not exists public.profiles (
  id uuid primary key references auth.users on delete cascade,
  username text not null,
  created_at timestamptz not null default now()
);

create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, username)
  values (new.id, coalesce(nullif(new.raw_user_meta_data->>'username',''), split_part(new.email,'@',1)));
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- 2) Picos
create table if not exists public.spots (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references public.profiles on delete cascade,
  name text not null,
  type text not null default 'Pico',
  notes text,
  photo_url text,
  lat double precision not null,
  lng double precision not null,
  created_at timestamptz not null default now()
);

-- 3) Permissões: qualquer usuário logado vê tudo; cada um só mexe no que é seu
alter table public.profiles enable row level security;
alter table public.spots enable row level security;

drop policy if exists "profiles leitura" on public.profiles;
create policy "profiles leitura" on public.profiles for select to authenticated using (true);
drop policy if exists "profiles editar o seu" on public.profiles;
create policy "profiles editar o seu" on public.profiles for update to authenticated using (id = auth.uid());

drop policy if exists "spots leitura" on public.spots;
create policy "spots leitura" on public.spots for select to authenticated using (true);
drop policy if exists "spots criar" on public.spots;
create policy "spots criar" on public.spots for insert to authenticated with check (user_id = auth.uid());
drop policy if exists "spots editar o seu" on public.spots;
create policy "spots editar o seu" on public.spots for update to authenticated using (user_id = auth.uid());
drop policy if exists "spots apagar o seu" on public.spots;
create policy "spots apagar o seu" on public.spots for delete to authenticated using (user_id = auth.uid());

-- 4) Fotos (bucket público para leitura; cada usuário grava só na própria pasta)
insert into storage.buckets (id, name, public) values ('spot-photos','spot-photos', true)
  on conflict (id) do nothing;

drop policy if exists "fotos enviar" on storage.objects;
create policy "fotos enviar" on storage.objects for insert to authenticated
  with check (bucket_id = 'spot-photos' and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists "fotos trocar" on storage.objects;
create policy "fotos trocar" on storage.objects for update to authenticated
  using (bucket_id = 'spot-photos' and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists "fotos apagar" on storage.objects;
create policy "fotos apagar" on storage.objects for delete to authenticated
  using (bucket_id = 'spot-photos' and (storage.foldername(name))[1] = auth.uid()::text);

-- 5) Tempo real: o mapa atualiza sozinho quando alguém cria/edita um pico
do $$ begin
  alter publication supabase_realtime add table public.spots;
exception when duplicate_object then null; end $$;

-- 6) Avaliações (1 a 5 estrelas, 1 voto por pessoa por pico; dono não vota no próprio)
create table if not exists public.ratings (
  spot_id uuid not null references public.spots on delete cascade,
  user_id uuid not null default auth.uid() references public.profiles on delete cascade,
  stars smallint not null check (stars between 1 and 5),
  created_at timestamptz not null default now(),
  primary key (spot_id, user_id)
);
create index if not exists ratings_user_id_idx on public.ratings(user_id);
alter table public.ratings enable row level security;
create policy "ratings leitura" on public.ratings for select to authenticated using (true);
create policy "ratings votar" on public.ratings for insert to authenticated
  with check (user_id = (select auth.uid()) and not exists (select 1 from public.spots s where s.id = spot_id and s.user_id = (select auth.uid())));
create policy "ratings mudar voto" on public.ratings for update to authenticated using (user_id = (select auth.uid()));
create policy "ratings tirar voto" on public.ratings for delete to authenticated using (user_id = (select auth.uid()));
do $$ begin
  alter publication supabase_realtime add table public.ratings;
exception when duplicate_object then null; end $$;

-- 7) Visitantes sem login podem ver picos, perfis (apelido) e notas
drop policy if exists "profiles leitura" on public.profiles;
create policy "profiles leitura" on public.profiles for select to anon, authenticated using (true);
drop policy if exists "spots leitura" on public.spots;
create policy "spots leitura" on public.spots for select to anon, authenticated using (true);
drop policy if exists "ratings leitura" on public.ratings;
create policy "ratings leitura" on public.ratings for select to anon, authenticated using (true);

-- 8) Endereço escrito do pico (preenchido pelo app via geocodificação reversa)
alter table public.spots add column if not exists address text;

-- 9) Endurecimento de segurança (limites, anti-spam, voto, fotos)
alter table public.spots
  add constraint spots_name_len check (length(btrim(name)) between 1 and 80),
  add constraint spots_notes_len check (notes is null or length(notes) <= 1000),
  add constraint spots_address_len check (address is null or length(address) <= 300),
  add constraint spots_type_valid check (type in ('Pico','Escada','Corrimão','Borda','Gap','Banco','Praça','Bowl','Pista','Transição','Manual pad')),
  add constraint spots_lat_valid check (lat between -90 and 90),
  add constraint spots_lng_valid check (lng between -180 and 180),
  add constraint spots_photo_url_valid check (photo_url is null or photo_url like 'https://wbllelkvntfdlabuiefr.supabase.co/storage/v1/object/public/spot-photos/%');
alter table public.profiles
  add constraint profiles_username_len check (length(btrim(username)) between 1 and 30);

create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, username)
  values (new.id, left(coalesce(nullif(btrim(new.raw_user_meta_data->>'username'),''), split_part(new.email,'@',1)), 30));
  return new;
end $$;
revoke execute on function public.handle_new_user() from public, anon, authenticated;

drop policy if exists "ratings mudar voto" on public.ratings;
create policy "ratings mudar voto" on public.ratings for update to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()) and not exists (select 1 from public.spots s where s.id = spot_id and s.user_id = (select auth.uid())));

create or replace function public.spots_rate_limit() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if (select count(*) from public.spots where user_id = new.user_id and created_at > now() - interval '1 hour') >= 30 then
    raise exception 'Limite de picos por hora atingido';
  end if;
  return new;
end $$;
revoke execute on function public.spots_rate_limit() from public, anon, authenticated;
drop trigger if exists spots_rate_limit on public.spots;
create trigger spots_rate_limit before insert on public.spots for each row execute function public.spots_rate_limit();

create or replace function public.spots_lock_fields() returns trigger
language plpgsql set search_path = public as $$
begin
  new.user_id := old.user_id; new.created_at := old.created_at; new.id := old.id;
  return new;
end $$;
revoke execute on function public.spots_lock_fields() from public, anon, authenticated;
drop trigger if exists spots_lock_fields on public.spots;
create trigger spots_lock_fields before update on public.spots for each row execute function public.spots_lock_fields();

update storage.buckets set allowed_mime_types = array['image/jpeg','image/png','image/webp'], file_size_limit = 2097152 where id = 'spot-photos';

-- 10) Login com Google: usa o nome da conta Google como apelido
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, username)
  values (new.id, left(coalesce(
    nullif(btrim(new.raw_user_meta_data->>'username'),''),
    nullif(btrim(new.raw_user_meta_data->>'full_name'),''),
    nullif(btrim(new.raw_user_meta_data->>'name'),''),
    split_part(new.email,'@',1)), 30));
  return new;
end $$;
revoke execute on function public.handle_new_user() from public, anon, authenticated;

-- 11) Avaliação por 5 perguntas (1 ruim · 2 ok · 3 bom); a nota 1–5 é calculada pelo banco
alter table public.ratings
  add column q_local smallint, add column q_chao smallint, add column q_kickout smallint,
  add column q_dificuldade smallint, add column q_obstaculo smallint;
update public.ratings set q_local = v, q_chao = v, q_kickout = v, q_dificuldade = v, q_obstaculo = v
  from (select spot_id sid, user_id uid, case when stars <= 2 then 1 when stars = 3 then 2 else 3 end v from public.ratings) x
  where spot_id = x.sid and user_id = x.uid;
alter table public.ratings
  alter column q_local set not null, alter column q_chao set not null, alter column q_kickout set not null,
  alter column q_dificuldade set not null, alter column q_obstaculo set not null,
  add constraint ratings_q_range check (q_local between 1 and 3 and q_chao between 1 and 3 and q_kickout between 1 and 3 and q_dificuldade between 1 and 3 and q_obstaculo between 1 and 3),
  drop column stars;
alter table public.ratings add column stars numeric(3,2) generated always as
  (1 + ((q_local + q_chao + q_kickout + q_dificuldade + q_obstaculo) / 5.0 - 1) * 2) stored;

-- 12) Remove o tipo "Banco" (vira "Borda")
update public.spots set type = 'Borda' where type = 'Banco';
alter table public.spots drop constraint spots_type_valid;
alter table public.spots add constraint spots_type_valid check (type in ('Pico','Escada','Corrimão','Borda','Gap','Praça','Bowl','Pista','Transição','Manual pad'));

-- 13) Quem cria o pico pode dar a avaliação inicial (1 avaliação por pessoa por pico)
drop policy if exists "ratings votar" on public.ratings;
create policy "ratings votar" on public.ratings for insert to authenticated with check (user_id = (select auth.uid()));
drop policy if exists "ratings mudar voto" on public.ratings;
create policy "ratings mudar voto" on public.ratings for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

-- 14) Endurecimento pré-lançamento (dez/2026)
alter table public.spots drop constraint if exists spots_photo_url_valid;
alter table public.spots add constraint spots_photo_url_valid check (photo_url is null or (photo_url like 'https://wbllelkvntfdlabuiefr.supabase.co/storage/v1/object/public/spot-photos/' || user_id::text || '/%' and position('..' in photo_url) = 0));

drop policy if exists "profiles editar o seu" on public.profiles;
create policy "profiles editar o seu" on public.profiles for update to authenticated
  using (id = (select auth.uid())) with check (id = (select auth.uid()));
create or replace function public.profiles_lock_fields() returns trigger language plpgsql set search_path = public as $$
begin new.id := old.id; new.created_at := old.created_at; return new; end $$;
drop trigger if exists profiles_lock_fields on public.profiles;
create trigger profiles_lock_fields before update on public.profiles for each row execute function public.profiles_lock_fields();

create or replace function public.ratings_lock_fields() returns trigger language plpgsql set search_path = public as $$
begin new.spot_id := old.spot_id; new.user_id := old.user_id; new.created_at := old.created_at; return new; end $$;
drop trigger if exists ratings_lock_fields on public.ratings;
create trigger ratings_lock_fields before update on public.ratings for each row execute function public.ratings_lock_fields();
revoke execute on function public.profiles_lock_fields(), public.ratings_lock_fields() from public, anon, authenticated;

-- máximo de 100 fotos por usuário
create schema if not exists private;
revoke all on schema private from public, anon;
grant usage on schema private to authenticated;
create or replace function private.photo_quota_ok() returns boolean language sql stable security definer set search_path = '' as $$
  select count(*) < 100 from storage.objects where bucket_id = 'spot-photos' and (storage.foldername(name))[1] = (select auth.uid())::text
$$;
revoke execute on function private.photo_quota_ok() from public, anon;
grant execute on function private.photo_quota_ok() to authenticated;
drop policy if exists "fotos enviar" on storage.objects;
create policy "fotos enviar" on storage.objects for insert to authenticated
  with check (bucket_id = 'spot-photos' and (storage.foldername(name))[1] = (select auth.uid())::text and private.photo_quota_ok());

revoke truncate, references, trigger on public.profiles, public.spots, public.ratings from anon, authenticated;
revoke insert, update, delete on public.profiles, public.spots, public.ratings from anon;

-- 15) Perfil: bio, modalidade, base e pico favorito
alter table public.profiles
  add column if not exists bio text,
  add column if not exists modalidade text,
  add column if not exists base text,
  add column if not exists fav_spot_id uuid references public.spots(id) on delete set null;
alter table public.profiles add constraint profiles_bio_len check (bio is null or length(bio) <= 200);
alter table public.profiles add constraint profiles_modalidade_valid check (modalidade is null or modalidade = any (array['Street','Park','Bowl','Vert','Mini ramp','Downhill','Longboard','Freestyle']));
alter table public.profiles add constraint profiles_base_valid check (base is null or base in ('Regular','Goofy'));
create index if not exists profiles_fav_spot_idx on public.profiles(fav_spot_id);

-- 16) Admins: editam/apagam qualquer pico e promovem outros usuários
alter table public.profiles add column if not exists is_admin boolean not null default false;
create or replace function private.is_admin() returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce((select is_admin from public.profiles where id = (select auth.uid())), false)
$$;
revoke execute on function private.is_admin() from public, anon;
grant execute on function private.is_admin() to authenticated;
create or replace function public.profiles_lock_fields() returns trigger language plpgsql set search_path = public as $$
begin
  new.id := old.id; new.created_at := old.created_at;
  if current_user not in ('authenticated','anon') then return new; end if; -- painel / service role
  if old.id = (select auth.uid()) then
    new.is_admin := old.is_admin;                 -- ninguém muda o próprio admin
  elsif private.is_admin() then                   -- admin em perfil alheio: só is_admin
    new.username := old.username; new.bio := old.bio; new.modalidade := old.modalidade;
    new.base := old.base; new.fav_spot_id := old.fav_spot_id;
  else
    return null;
  end if;
  return new;
end $$;
drop policy if exists "profiles admin" on public.profiles;
create policy "profiles admin" on public.profiles for update to authenticated using (private.is_admin()) with check (private.is_admin());
drop policy if exists "spots admin editar" on public.spots;
create policy "spots admin editar" on public.spots for update to authenticated using (private.is_admin()) with check (private.is_admin());
drop policy if exists "spots admin apagar" on public.spots;
create policy "spots admin apagar" on public.spots for delete to authenticated using (private.is_admin());
drop policy if exists "fotos admin enviar" on storage.objects;
create policy "fotos admin enviar" on storage.objects for insert to authenticated with check (bucket_id = 'spot-photos' and private.is_admin());
drop policy if exists "fotos admin apagar" on storage.objects;
create policy "fotos admin apagar" on storage.objects for delete to authenticated using (bucket_id = 'spot-photos' and private.is_admin());
-- primeiro admin (rodar no painel): update public.profiles set is_admin = true where username = 'andre';
