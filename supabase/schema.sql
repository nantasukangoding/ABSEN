-- ============================================================
-- ABSEN — pesanan + reservasi 15 menit (is_booked) + pembayaran (is_paid)
-- Jalankan di Supabase: SQL Editor → New query → tempel → Run.
-- File ini aman dijalankan ulang (pakai if not exists / or replace).
--
-- Alur: reserve_ticket() menahan 1 tiket 15 menit (is_booked = true),
-- pay_ticket() membuatnya lunas (is_paid = true), dan reservasi yang tidak
-- dibayar dilepas oleh expire_bookings() (dipanggil sebelum tiap reservasi).
-- Semua cek stok terjadi di database, dalam satu transaksi, dengan
-- "for update" di baris tiket — bukan di browser.
-- ============================================================

create table if not exists public.orders (
  invoice text primary key,
  code text not null,
  token text not null,
  ticket_slug text not null default '',
  type text not null,
  amount integer not null check (amount >= 0),
  qty integer not null default 1 check (qty between 1 and 4),
  name text not null,
  email text not null,
  wa text not null default '',
  method text not null,
  status text not null default 'menunggu',
  is_booked boolean not null default false,
  is_paid boolean not null default false,
  booked_at timestamptz,
  expires_at timestamptz,
  paid_at timestamptz,
  created_at timestamptz not null default now()
);

-- Tabel versi lama: tambah kolom yang belum ada.
alter table public.orders add column if not exists ticket_slug text not null default '';
alter table public.orders add column if not exists is_booked boolean not null default false;
alter table public.orders add column if not exists is_paid boolean not null default false;
alter table public.orders add column if not exists booked_at timestamptz;
alter table public.orders add column if not exists expires_at timestamptz;
alter table public.orders add column if not exists paid_at timestamptz;

-- Pesanan versi lama (sebelum reservasi) dianggap sudah lunas, slug diisi.
update public.orders
   set is_paid = true, status = 'lunas', paid_at = coalesce(paid_at, created_at)
 where status = 'lunas' and not is_paid;
update public.orders
   set ticket_slug = case lower(type)
     when 'vip' then 'vip' when 'regular' then 'regular' when 'early bird' then 'early'
     else ticket_slug end
 where ticket_slug = '';

create index if not exists orders_email_idx on public.orders (lower(email));
create index if not exists orders_created_idx on public.orders (created_at desc);
create index if not exists orders_active_idx on public.orders (ticket_slug, is_paid, expires_at);

alter table public.orders enable row level security;
-- anon tidak punya hak apa pun. Staf (admin) boleh baca untuk rincian
-- penjualan; policy-nya ada di content.sql karena memakai is_role_admin().
revoke all on public.orders from anon;
revoke insert, update, delete on public.orders from authenticated;
grant usage on schema public to anon, authenticated, service_role;
grant select on public.orders to authenticated;
grant all on public.orders to service_role;

-- ---------- Fungsi atomik ----------

-- Lepas reservasi yang lewat 15 menit dan belum dibayar.
create or replace function public.expire_bookings() returns integer
language plpgsql security definer set search_path = public as $fn$
declare n integer;
begin
  update public.orders
     set is_booked = false, status = 'kedaluwarsa'
   where is_booked and not is_paid
     and expires_at is not null and expires_at < now();
  get diagnostics n = row_count;
  return n;
end;
$fn$;

-- Tahan 1 tiket selama 15 menit.
create or replace function public.reserve_ticket(
  p_ticket text, p_name text, p_email text, p_wa text, p_method text
) returns json
language plpgsql security definer set search_path = public as $fn$
declare
  t_label text; t_amount integer; t_stock integer; t_sold boolean;
  taken integer;
  r public.orders%rowtype;
  inv text; cd text; tk text; i integer;
begin
  -- Baris tiket dikunci: dua permintaan bersamaan antre di sini.
  select label, amount, stock, sold_out
    into t_label, t_amount, t_stock, t_sold
    from public.tickets
   where slug = btrim(p_ticket) and published
   limit 1
   for update;
  if not found then
    return json_build_object('ok', false, 'error', 'Tiket tidak dikenal');
  end if;
  if t_sold then
    return json_build_object('ok', false, 'error', 'Tiket ' || t_label || ' sudah habis');
  end if;

  perform public.expire_bookings();

  select count(*) into taken
    from public.orders
   where ticket_slug = btrim(p_ticket)
     and (is_paid or (is_booked and expires_at > now()));

  if coalesce(t_stock, 0) > 0 and taken >= t_stock then
    return json_build_object('ok', false, 'error', 'Tiket ' || t_label || ' sudah habis');
  end if;

  tk := replace(gen_random_uuid()::text, '-', '');
  for i in 1..5 loop
    inv := 'INV-' || to_char(now(), 'YYMM') || '-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 4));
    cd := 'AB26-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 4));
    begin
      insert into public.orders
        (invoice, code, token, ticket_slug, type, amount, qty, name, email, wa,
         method, status, is_booked, is_paid, booked_at, expires_at)
      values
        (inv, cd, tk, btrim(p_ticket), t_label, t_amount, 1,
         left(btrim(p_name), 60), lower(btrim(p_email)),
         left(btrim(coalesce(p_wa, '')), 24),
         left(btrim(coalesce(p_method, 'QRIS')), 20),
         'menunggu', true, false, now(), now() + interval '15 minutes')
      returning * into r;
      return json_build_object(
        'ok', true, 'invoice', r.invoice, 'token', r.token,
        'expires_at', r.expires_at, 'booked_at', r.booked_at,
        'type', r.type, 'amount', r.amount, 'qty', r.qty,
        'name', r.name, 'email', r.email, 'method', r.method);
    exception when unique_violation then
      -- invoice/kode bentrok, ulangi dengan kode baru
    end;
  end loop;
  return json_build_object('ok', false, 'error', 'Gagal menyimpan tiket');
end;
$fn$;

-- Bayar: hanya reservasi yang masih hidup. Kode booking baru ikut
-- dikembalikan di sini, sesudah lunas (sebelum itu tidak ditampilkan).
create or replace function public.pay_ticket(p_invoice text, p_token text)
returns json
language plpgsql security definer set search_path = public as $fn$
declare r public.orders%rowtype;
begin
  select * into r
    from public.orders
   where invoice = btrim(p_invoice) and token = btrim(p_token)
   limit 1
   for update;
  if not found then
    return json_build_object('ok', false, 'error', 'Tautan tidak valid');
  end if;
  if r.is_paid then
    return json_build_object('ok', true, 'invoice', r.invoice, 'code', r.code,
      'token', r.token, 'type', r.type, 'amount', r.amount, 'qty', r.qty,
      'name', r.name, 'email', r.email, 'wa', r.wa, 'method', r.method, 'at', r.paid_at);
  end if;
  if not r.is_booked or r.expires_at is null or r.expires_at < now() then
    return json_build_object('ok', false, 'expired', true, 'error', 'Waktu bayar sudah habis');
  end if;
  update public.orders
     set is_booked = false, is_paid = true, paid_at = now(), status = 'lunas'
   where invoice = r.invoice
   returning * into r;
  return json_build_object('ok', true, 'invoice', r.invoice, 'code', r.code,
    'token', r.token, 'type', r.type, 'amount', r.amount, 'qty', r.qty,
    'name', r.name, 'email', r.email, 'wa', r.wa, 'method', r.method, 'at', r.paid_at);
end;
$fn$;

-- Batalkan reservasi sebelum dibayar (tombol Batalkan atau waktu habis).
create or replace function public.release_ticket(p_invoice text, p_token text)
returns json
language plpgsql security definer set search_path = public as $fn$
begin
  update public.orders
     set is_booked = false, status = 'batal'
   where invoice = btrim(p_invoice)
     and token = btrim(p_token)
     and not is_paid
     and is_booked;
  return json_build_object('ok', true);
end;
$fn$;

-- Tandai lunas dari webhook Xendit/Midtrans (server memanggil yang ini).
create or replace function public.mark_paid(p_invoice text)
returns json
language plpgsql security definer set search_path = public as $fn$
declare r public.orders%rowtype;
begin
  select * into r from public.orders where invoice = btrim(p_invoice) limit 1 for update;
  if not found then
    return json_build_object('ok', false, 'error', 'Invoice tidak ada');
  end if;
  if r.is_paid then
    return json_build_object('ok', true, 'already', true, 'invoice', r.invoice, 'token', r.token);
  end if;
  if not r.is_booked or r.expires_at is null or r.expires_at < now() then
    return json_build_object('ok', false, 'expired', true, 'error', 'Reservasi sudah lepas');
  end if;
  update public.orders
     set is_booked = false, is_paid = true, paid_at = now(), status = 'lunas'
   where invoice = r.invoice
   returning * into r;
  return json_build_object('ok', true, 'invoice', r.invoice, 'code', r.code,
    'token', r.token, 'type', r.type, 'amount', r.amount, 'qty', r.qty,
    'name', r.name, 'email', r.email, 'wa', r.wa, 'method', r.method, 'at', r.paid_at);
end;
$fn$;

-- Fungsi ini hanya dipanggil server (service role), bukan browser.
revoke all on function public.expire_bookings() from public;
revoke all on function public.reserve_ticket(text, text, text, text, text) from public;
revoke all on function public.pay_ticket(text, text) from public;
revoke all on function public.release_ticket(text, text) from public;
revoke all on function public.mark_paid(text) from public;
grant execute on function public.expire_bookings() to service_role;
grant execute on function public.reserve_ticket(text, text, text, text, text) to service_role;
grant execute on function public.pay_ticket(text, text) to service_role;
grant execute on function public.release_ticket(text, text) to service_role;
grant execute on function public.mark_paid(text) to service_role;

-- Opsional (kalau pg_cron aktif): buang reservasi kedaluwarsa tiap 2 menit,
-- supaya tidak perlu menunggu ada orang reservasi.
-- select cron.schedule('absen-expire', '*/2 * * * *', $$ select public.expire_bookings(); $$);
