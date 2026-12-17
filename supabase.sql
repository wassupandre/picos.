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
