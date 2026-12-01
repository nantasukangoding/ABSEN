-- ABSEN — hak akses tabel (grant)
-- Tempel seluruh isi file ini di Supabase: SQL Editor -> New query -> Run.
-- Ini bagian "7" di supabase/content.sql; aman dijalankan berkali-kali.
--
-- Kenapa perlu: GRANT menentukan tabelnya boleh disentuh sama sekali, RLS
-- menentukan baris mana yang lolos. Tanpa grant, semuanya ditolak
-- "permission denied for table ..." walaupun policy-nya sudah benar.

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

-- Kolom id pakai identity: butuh akses ke sequence-nya.
grant usage, select on all sequences in schema public to anon, authenticated, service_role;

-- Supaya tabel yang dibuat nanti ikut dapat grant yang sama.
alter default privileges in schema public grant select on tables to anon, authenticated;
alter default privileges in schema public grant insert, update, delete on tables to authenticated;
alter default privileges in schema public grant all on tables to service_role;
alter default privileges in schema public grant usage, select on sequences to anon, authenticated, service_role;
