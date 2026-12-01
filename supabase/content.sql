-- ============================================================
-- ABSEN — konten landing page + akun panitia (dashboard)
-- Jalankan sekali di Supabase: SQL Editor → New query → tempel → Run.
-- (supabase/schema.sql itu buat tabel orders; file ini buat dashboard.)
--
-- Aturan mainnya: signup boleh siapa saja, tapi yang bisa ubah data
-- cuma akun yang role-nya 'editor' atau 'admin'. Yang menolak bukan
-- tampilan dashboard, tapi RLS di bawah ini.
-- ============================================================

-- ---------- 1. Profil + role ----------
create table if not exists public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  email text not null default '',
  name text not null default '',
  role text not null default 'pending' check (role in ('pending', 'editor', 'admin')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists profiles_email_idx on public.profiles (lower(email));
alter table public.profiles enable row level security;

-- Opsional: email yang otomatis jadi admin waktu daftar.
-- Isi barisnya di sini (atau lewat SQL editor) sebelum panitia signup.
create table if not exists public.admins_allow (email text primary key);
alter table public.admins_allow enable row level security;
revoke all on public.admins_allow from anon, authenticated;
-- tanpa policy: hanya service role key / SQL editor yang bisa baca.

-- Satu-satunya penentu siapa boleh menulis. security definer supaya
-- cek role-nya tidak kena RLS tabel profiles sendiri (anti rekursi).
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $fn$
  select exists (
    select 1 from public.profiles p
    where p.id = auth.uid() and p.role in ('editor', 'admin')
  );
$fn$;
revoke all on function public.is_admin() from public;
grant execute on function public.is_admin() to authenticated;

-- Khusus urusan akun/role: admin saja, editor tidak termasuk. Tanpa ini,
-- editor bisa menaikkan dirinya sendiri jadi admin lewat REST API.
create or replace function public.is_role_admin() returns boolean
language sql stable security definer set search_path = public as $fn$
  select exists (
    select 1 from public.profiles p
    where p.id = auth.uid() and p.role = 'admin'
  );
$fn$;
revoke all on function public.is_role_admin() from public;
grant execute on function public.is_role_admin() to authenticated;

drop policy if exists profiles_self_read on public.profiles;
create policy profiles_self_read on public.profiles
  for select to authenticated using (id = auth.uid());

drop policy if exists profiles_admin_read on public.profiles;
create policy profiles_admin_read on public.profiles
  for select to authenticated using (public.is_role_admin());

drop policy if exists profiles_admin_write on public.profiles;
create policy profiles_admin_write on public.profiles
  for update to authenticated using (public.is_role_admin()) with check (public.is_role_admin());

-- Rincian penjualan di dashboard: admin saja yang boleh baca orders.
-- (Hak select-nya diberikan di schema.sql; policy ini yang membatasi baris.)
-- Ditaruh di blok supaya file ini tetap jalan walau schema.sql belum dijalankan.
do $block$
begin
  if to_regclass('public.orders') is null then
    raise notice 'public.orders belum ada: jalankan schema.sql dulu, bagian rincian penjualan dilewati.';
    return;
  end if;
  drop policy if exists orders_read_staff on public.orders;
  create policy orders_read_staff on public.orders
    for select to authenticated using (public.is_role_admin());
end;
$block$;

-- Sengaja tidak ada policy insert/delete, dan tidak ada policy update untuk
-- pemilik baris. Jadi akun 'pending' tidak bisa menaikkan role-nya sendiri:
-- percobaannya cuma kena 0 baris, bukan sukses.
revoke insert, update, delete on public.profiles from anon;

-- Akun baru otomatis dapat profil 'pending'. Jadi 'admin' kalau emailnya ada
-- di admins_allow DAN emailnya sudah terverifikasi (email_confirmed_at).
-- Syarat: Confirm email ON di Auth, biar email panitia tidak bisa diklaim.
create or replace function public.on_new_user() returns trigger
language plpgsql security definer set search_path = public as $fn$
declare r text := 'pending';
begin
  -- Hanya email yang SUDAH terverifikasi yang bisa otomatis jadi admin.
  -- Kalau Confirm email OFF, jangan andalkan admins_allow: naikkan manual.
  if new.email_confirmed_at is not null and exists (
    select 1 from public.admins_allow a
    where lower(a.email) = lower(coalesce(new.email, ''))
  ) then
    r := 'admin';
  end if;
  insert into public.profiles (id, email, name, role)
  values (
    new.id,
    coalesce(new.email, ''),
    coalesce(new.raw_user_meta_data->>'name', split_part(coalesce(new.email, ''), '@', 1)),
    r
  )
  on conflict (id) do update set email = excluded.email;
  return new;
end;
$fn$;
revoke all on function public.on_new_user() from public;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.on_new_user();

-- Kalau email baru diverifikasi setelah daftar: di titik itu baru cek admins_allow.
create or replace function public.on_user_confirmed() returns trigger
language plpgsql security definer set search_path = public as $fn$
begin
  if new.email_confirmed_at is not null and old.email_confirmed_at is null then
    update public.profiles p
       set role = 'admin'
     where p.id = new.id and p.role = 'pending'
       and exists (
         select 1 from public.admins_allow a
         where lower(a.email) = lower(coalesce(new.email, ''))
       );
  end if;
  return new;
end;
$fn$;
revoke all on function public.on_user_confirmed() from public;
drop trigger if exists on_auth_user_confirmed on auth.users;
create trigger on_auth_user_confirmed after update on auth.users
  for each row execute function public.on_user_confirmed();

-- Akun yang sudah ada sebelum skrip ini dijalankan
insert into public.profiles (id, email, name, role)
select u.id, coalesce(u.email, ''), split_part(coalesce(u.email, ''), '@', 1), 'pending'
from auth.users u
on conflict (id) do nothing;

-- Admin terakhir tidak bisa menurunkan dirinya sendiri
create or replace function public.guard_profiles() returns trigger
language plpgsql security definer set search_path = public as $fn$
begin
  if old.role = 'admin' and new.role <> 'admin' then
    if (select count(*) from public.profiles where role = 'admin') <= 1 then
      raise exception 'Admin terakhir tidak bisa diturunkan';
    end if;
  end if;
  new.updated_at := now();
  return new;
end;
$fn$;
revoke all on function public.guard_profiles() from public;
drop trigger if exists profiles_guard on public.profiles;
create trigger profiles_guard before update on public.profiles
  for each row execute function public.guard_profiles();

-- ---------- 2. Konten yang diatur dashboard ----------
create table if not exists public.artists (
  id bigint generated by default as identity primary key,
  name text not null check (char_length(name) between 1 and 80),
  genre text not null default '' check (char_length(genre) <= 40),
  stage text not null default 'Panggung utama' check (char_length(stage) <= 40),
  slot text not null default '' check (char_length(slot) <= 12),
  description text not null default '' check (char_length(description) <= 800),
  photo_url text,
  sort integer not null default 0,
  published boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.gallery (
  id bigint generated by default as identity primary key,
  title text not null default '' check (char_length(title) <= 80),
  image_url text,
  sort integer not null default 0,
  published boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.rundown (
  id bigint generated by default as identity primary key,
  time text not null default '' check (char_length(time) <= 12),
  title text not null check (char_length(title) between 1 and 80),
  note text not null default '' check (char_length(note) <= 200),
  sort integer not null default 0,
  published boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.tickets (
  id bigint generated by default as identity primary key,
  slug text not null unique check (char_length(slug) between 1 and 20),
  label text not null check (char_length(label) between 1 and 40),
  amount integer not null default 0 check (amount >= 0),
  perks text[] not null default '{}',
  stock integer not null default 0 check (stock >= 0),
  sold_out boolean not null default false,
  sort integer not null default 0,
  published boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
-- Kuota per tiket (0 = tanpa batas). Reservasi 15 menit dihitung ke kuota.
alter table public.tickets add column if not exists stock integer not null default 0 check (stock >= 0);
update public.tickets set stock = case slug
  when 'early' then 40 when 'regular' then 500 when 'vip' then 80 else stock end
 where stock = 0;

create table if not exists public.site_config (
  key text primary key check (char_length(key) between 1 and 40),
  value text not null default '' check (char_length(value) <= 600),
  updated_at timestamptz not null default now()
);

-- ---------- 3. RLS: publik cuma lihat yang published ----------
alter table public.artists enable row level security;
alter table public.gallery enable row level security;
alter table public.rundown enable row level security;
alter table public.tickets enable row level security;
alter table public.site_config enable row level security;

drop policy if exists artists_read on public.artists;
create policy artists_read on public.artists for select to anon, authenticated using (published);
drop policy if exists artists_read_admin on public.artists;
create policy artists_read_admin on public.artists for select to authenticated using (public.is_admin());
drop policy if exists artists_insert on public.artists;
create policy artists_insert on public.artists for insert to authenticated with check (public.is_admin());
drop policy if exists artists_update on public.artists;
create policy artists_update on public.artists for update to authenticated using (public.is_admin()) with check (public.is_admin());
drop policy if exists artists_delete on public.artists;
create policy artists_delete on public.artists for delete to authenticated using (public.is_admin());
revoke insert, update, delete on public.artists from anon;

drop policy if exists gallery_read on public.gallery;
create policy gallery_read on public.gallery for select to anon, authenticated using (published);
drop policy if exists gallery_read_admin on public.gallery;
create policy gallery_read_admin on public.gallery for select to authenticated using (public.is_admin());
drop policy if exists gallery_insert on public.gallery;
create policy gallery_insert on public.gallery for insert to authenticated with check (public.is_admin());
drop policy if exists gallery_update on public.gallery;
create policy gallery_update on public.gallery for update to authenticated using (public.is_admin()) with check (public.is_admin());
drop policy if exists gallery_delete on public.gallery;
create policy gallery_delete on public.gallery for delete to authenticated using (public.is_admin());
revoke insert, update, delete on public.gallery from anon;

drop policy if exists rundown_read on public.rundown;
create policy rundown_read on public.rundown for select to anon, authenticated using (published);
drop policy if exists rundown_read_admin on public.rundown;
create policy rundown_read_admin on public.rundown for select to authenticated using (public.is_admin());
drop policy if exists rundown_insert on public.rundown;
create policy rundown_insert on public.rundown for insert to authenticated with check (public.is_admin());
drop policy if exists rundown_update on public.rundown;
create policy rundown_update on public.rundown for update to authenticated using (public.is_admin()) with check (public.is_admin());
drop policy if exists rundown_delete on public.rundown;
create policy rundown_delete on public.rundown for delete to authenticated using (public.is_admin());
revoke insert, update, delete on public.rundown from anon;

drop policy if exists tickets_read on public.tickets;
create policy tickets_read on public.tickets for select to anon, authenticated using (published);
drop policy if exists tickets_read_admin on public.tickets;
create policy tickets_read_admin on public.tickets for select to authenticated using (public.is_admin());
drop policy if exists tickets_insert on public.tickets;
create policy tickets_insert on public.tickets for insert to authenticated with check (public.is_admin());
drop policy if exists tickets_update on public.tickets;
create policy tickets_update on public.tickets for update to authenticated using (public.is_admin()) with check (public.is_admin());
drop policy if exists tickets_delete on public.tickets;
create policy tickets_delete on public.tickets for delete to authenticated using (public.is_admin());
revoke insert, update, delete on public.tickets from anon;

-- Info acara memang publik (tanggal, lokasi, teks). Tidak ada rahasia di sini.
drop policy if exists site_config_read on public.site_config;
create policy site_config_read on public.site_config for select to anon, authenticated using (true);
drop policy if exists site_config_insert on public.site_config;
create policy site_config_insert on public.site_config for insert to authenticated with check (public.is_admin());
drop policy if exists site_config_update on public.site_config;
create policy site_config_update on public.site_config for update to authenticated using (public.is_admin()) with check (public.is_admin());
drop policy if exists site_config_delete on public.site_config;
create policy site_config_delete on public.site_config for delete to authenticated using (public.is_admin());
revoke insert, update, delete on public.site_config from anon;

-- ---------- 4. Foto: bucket media ----------
-- Ditaruh di blok: kalau Storage menolak (misal kebijakan proyek berbeda),
-- tabel dan policy di atas tetap tersimpan dan cuma bagian ini dilewati.
do $block$
begin
  insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
  values ('media', 'media', true, 2097152, array['image/jpeg', 'image/png', 'image/webp'])
  on conflict (id) do update
    set public = true, file_size_limit = 2097152,
        allowed_mime_types = array['image/jpeg', 'image/png', 'image/webp'];

  drop policy if exists media_read on storage.objects;
  create policy media_read on storage.objects
    for select to anon, authenticated using (bucket_id = 'media');
  drop policy if exists media_insert on storage.objects;
  create policy media_insert on storage.objects
    for insert to authenticated with check (bucket_id = 'media' and public.is_admin());
  drop policy if exists media_update on storage.objects;
  create policy media_update on storage.objects
    for update to authenticated using (bucket_id = 'media' and public.is_admin());
  drop policy if exists media_delete on storage.objects;
  create policy media_delete on storage.objects
    for delete to authenticated using (bucket_id = 'media' and public.is_admin());
exception when others then
  raise notice 'Bagian Storage dilewati: % (buat bucket media manual: Storage -> New bucket -> nama media, public).', sqlerrm;
end;
$block$;

-- ---------- 5. Isi awal (sama seperti landing page sekarang, sebagai draft) ----------
insert into public.artists (name, genre, stage, slot, description, sort, published)
select * from (values
  ('Pagi Terlambat', 'Indie pop', 'Panggung utama', '15.20', 'Sesi pembuka, masih sambil berselimut.', 10, true),
  ('Kelas Kosong', 'Pop punk', 'Panggung utama', '16.10', '', 20, true),
  ('Sepatu Basah', 'Garage rock', 'Panggung utama', '17.00', 'Maaf kalau lantai jadi basah.', 30, true),
  ('Buku Catatan', 'Akustik', 'Panggung kecil', '18.00', '', 40, true),
  ('Tim Piket', 'Dangdut punk', 'Panggung utama', '19.00', 'Sesi paling ramai, siapkan suara.', 50, true),
  ('Absen Kolektif', 'Noise jam', 'Panggung utama', '20.30', 'Semua penampil naik, jam bareng.', 60, true)
) as v (name, genre, stage, slot, description, sort, published)
where not exists (select 1 from public.artists);

insert into public.rundown (time, title, note, sort, published)
select * from (values
  ('13.00', 'Gerbang dibuka', 'Barisan depan buat yang datang pagi', 10, true),
  ('14.00', 'Zine Corner', 'Bikin zine bareng, kertas disediakan', 20, true),
  ('15.20', 'Pagi Terlambat', 'Sesi pembuka, masih sambil berselimut', 30, true),
  ('17.00', 'Sepatu Basah', 'Maaf kalau lantai jadi basah', 40, true),
  ('19.00', 'Tim Piket', 'Sesi paling ramai, siapkan suara', 50, true),
  ('20.30', 'Absen Kolektif', 'Semua penampil naik, jam bareng', 60, true)
) as v (time, title, note, sort, published)
where not exists (select 1 from public.rundown);

insert into public.tickets (slug, label, amount, perks, stock, sold_out, sort, published)
select * from (values
  ('early', 'Early Bird', 65000, array['Masuk area konser', 'Stiker ABSEN'], 40, true, 10, true),
  ('regular', 'Regular', 95000, array['Masuk area konser', 'Stiker dan tote bag', 'Akses zine corner'], 500, false, 20, true),
  ('vip', 'VIP', 175000, array['Barisan depan', 'Zine signature', 'Meet and greet band', 'Merch eksklusif'], 80, false, 30, true)
) as v (slug, label, amount, perks, stock, sold_out, sort, published)
where not exists (select 1 from public.tickets);

insert into public.site_config (key, value)
select * from (values
  ('event_claim', 'Sabtu, 14 Juni 2026 — masuk gratis buat yang bawa karya'),
  ('event_date', '14 JUNI 2026'),
  ('event_place', 'Hall B, GOR Seni Kampus'),
  ('event_hours', 'Gerbang 13.00, tiga panggung, satu warung kopi'),
  ('hero_text', 'Area Bebas Seni: satu sekolah, satu panggung, tanpa lembar absensi. Bawa gitar, bawa puisi, bawa teman yang lagi bolos.'),
  ('venue_name', 'Hall B, GOR Seni Kampus'),
  ('venue_address', 'GOR Seni Kampus, Jl. Cempaka Putih No. 27, lantai 1 Hall B, sebelah kantin fakultas.'),
  ('venue_hint', 'Naik angkot jurusan Terminal, turun di gerbang belakang.
Parkir motor di halaman perpustakaan, gratis.
Bawa botol minum, isi ulang gratis di stan komunitas.')
) as v (key, value)
on conflict (key) do nothing;

-- ---------- 6. Kalau belum ada admin sama sekali ----------
-- Daftar dulu lewat dashboard (atau Auth → Users), lalu jalankan satu baris ini
-- dengan email panitia yang asli:
--
--   update public.profiles set role = 'admin' where lower(email) = lower('panitia@kampus.ac.id');
--
-- Atau isi admins_allow sebelum mereka daftar, supaya otomatis jadi admin:
--
--   insert into public.admins_allow (email) values ('panitia@kampus.ac.id')
--   on conflict do nothing;


-- ---------- 7. Hak akses tabel (grant) ----------
-- Dua lapis yang berbeda: GRANT menentukan tabelnya boleh disentuh sama sekali,
-- RLS menentukan baris mana yang lolos. Tanpa grant, semua permintaan ditolak
-- "permission denied for table ..." walaupun policy-nya sudah benar.
-- Di proyek ini tabel baru tidak otomatis dapat grant, jadi ditulis eksplisit.
grant usage on schema public to anon, authenticated, service_role;

grant select on public.artists, public.gallery, public.rundown, public.tickets, public.site_config
  to anon, authenticated;
grant insert, update, delete on public.artists, public.gallery, public.rundown, public.tickets, public.site_config
  to authenticated;
grant all on public.artists, public.gallery, public.rundown, public.tickets, public.site_config
  to service_role;

-- profiles: baca sendiri / admin, ubah cuma admin (dibatasi policy-nya).
grant select, update on public.profiles to authenticated;
grant all on public.profiles to service_role;
grant all on public.admins_allow to service_role;

-- orders: staf admin boleh baca (policy orders_read_staff), tulis cuma server.
grant select on public.orders to authenticated;
grant all on public.orders to service_role;

grant execute on function public.is_admin() to service_role;
grant execute on function public.is_role_admin() to service_role;

-- Kolom id/pk pakai identity: butuh akses ke sequence-nya.
grant usage, select on all sequences in schema public to anon, authenticated, service_role;

-- Supaya tabel yang dibuat nanti ikut dapat grant yang sama.
alter default privileges in schema public grant select on tables to anon, authenticated;
alter default privileges in schema public grant insert, update, delete on tables to authenticated;
alter default privileges in schema public grant all on tables to service_role;
alter default privileges in schema public grant usage, select on sequences to anon, authenticated, service_role;


