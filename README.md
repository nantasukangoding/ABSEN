# ABSEN - Area Bebas Seni

Landing page konser + checkout tiket. Server kecil Node tanpa dependency, data tiket di Supabase, tautan tiket dikirim lewat Resend.

## Buat yang lanjutin (baca ini dulu)

Ringkasan cepat buat yang baru pegang repo: **[HANDOFF.md](HANDOFF.md)**.

Repo ini **tidak** membawa `.env` — semua kunci ada di luar git. Jadi setelah clone, situsnya langsung jalan dalam **mode demo** (tiket cuma tersimpan di browser). Supaya benar-benar jalan, urutannya begini:

1. `cp .env.example .env`, lalu isi (atau daftarkan lewat API keys di app):
   - `SUPABASE_URL` — Supabase → Project Settings → API Keys → Project URL
   - `SUPABASE_ANON_KEY` — key **publishable** (`sb_publishable_…`), aman di browser
   - `SUPABASE_SERVICE_ROLE_KEY` — key **secret** (`sb_secret_…`), **jangan** pernah ke browser
   - `RESEND_API_KEY` — opsional, tanpa ini tiket tetap tersimpan (dibuka lewat **Tiket saya**)
   - `XENDIT_CALLBACK_TOKEN` / `MIDTRANS_SERVER_KEY` — opsional, buat webhook
2. Jalankan SQL di Supabase SQL Editor, **berurutan dan semuanya**:
   1. `supabase/schema.sql` — tabel `orders` + fungsi reservasi/pembayaran
   2. `supabase/content.sql` — tabel konten, profil + role, policy RLS, bucket `media`, isi awal
   3. `supabase/grants.sql` — **jangan dilewat**. Tabel baru di proyek ini tidak otomatis dapat GRANT; tanpa file ini semua permintaan ditolak `permission denied for table …` walaupun policy-nya sudah benar.
3. Auth → URL Configuration: Site URL `http://localhost:8080`, dan tambahkan `http://localhost:8080/dashboard.html` di Redirect URLs (ganti dengan domain asli saat sudah publish). Confirm email biarkan **ON**.
4. Buka `/dashboard.html` → **Daftar akun** dengan email panitia → konfirmasi email → naikkan role:
   `update public.profiles set role = 'admin' where lower(email) = lower('emailkamu');`
   (atau isi `public.admins_allow` sebelum mereka daftar, supaya otomatis admin setelah emailnya diverifikasi)
5. `node server.js` → http://localhost:8080. Cek `http://localhost:8080/api/health`: `ok: true` berarti database siap; kalau `false`, SQL di langkah 2 belum lengkap (checkout otomatis jatuh ke mode demo, bukan error).

Sisa yang belum ada (biar tidak bingung): membuat permintaan pembayaran QR/VA ke Xendit/Midtrans saat langkah 2 — sekarang status lunas cuma berubah kalau webhook dipanggil; pembayaran masih simulasi. Galeri perlu foto yang diunggah dari dashboard.

## Jalankan

1. Salin `.env.example` jadi `.env`, isi `SUPABASE_URL`, `SUPABASE_SERVICE_ROLE_KEY`, `SUPABASE_ANON_KEY`, `RESEND_API_KEY`, `MAIL_FROM` (opsional `PUBLIC_ORIGIN`).
2. `node server.js` → http://localhost:8080 (Run di app juga memakai `.freemilk/launch.json`).
3. Tanpa kunci, situs tetap jalan tapi tiket cuma tersimpan di browser (mode demo) dan tombol email nonaktif.

Supabase: buat proyek, jalankan `supabase/schema.sql` di SQL Editor (tabel `orders` + kolom reservasi + fungsi `reserve_ticket` / `pay_ticket` / `release_ticket` / `expire_bookings`), lalu `supabase/content.sql`, lalu `supabase/grants.sql`. RLS aktif: `anon` tidak punya hak, staf admin cuma boleh **baca** orders (untuk tab Penjualan), dan semua tulis order lewat service role di server.

Kalau `schema.sql` / `content.sql` / `grants.sql` belum dijalankan (atau belum dijalankan ulang setelah ada reservasi), `/api/health` bilang `ok: false` dan checkout jatuh ke **mode demo** (tiket cuma di browser, ditandai jelas di layar). Gejala lain: semua tabel balik `permission denied for table …` berarti `grants.sql` belum jalan, dan `Could not find the table …` berarti `content.sql` belum jalan.

## Dashboard panitia

`/dashboard.html` — lineup artis (nama, genre, panggung, jam, deskripsi, foto), galeri, rundown, tiket (harga, benefit, habis), dan info acara. Landing page cuma baca baris yang `published`. Masuknya lewat tautan **Masuk panitia** di baris paling bawah footer landing page (atau langsung ke `/dashboard.html`).

1. Jalankan `supabase/content.sql` di SQL Editor (setelah `schema.sql`). Isinya tabel konten, profil + role, dan semua policy RLS.
2. Di Auth → Providers, pastikan **Confirm email ON** (biar email panitia tidak bisa diklaim orang lain) dan kalau perlu nyalakan **Captcha** biar signup spam tidak numpuk.
3. Daftar lewat `/dashboard.html` dengan email panitia, lalu jalankan satu baris `update public.profiles set role = 'admin' where lower(email) = lower('emailkamu');` — atau isi `admins_allow` dulu supaya otomatis jadi admin.
4. Foto masuk ke bucket Storage `media` (public, maks 2 MB, jpeg/png/webp), nama file acak.

Tab **Venue** — satu tempat buat judul venue (`venue_name`), alamat, tips datang, dan **foto venue** (diunggah ke `media/venue/`). Yang diisi di sini langsung mengisi bagian **Lokasi** di landing page: judul "Ketemu di …", alamat, tips, dan foto menggantikan peta gambar tangan. Nilainya disimpan sebagai baris `site_config`.

Tab **Penjualan** — ringkasan (lunas, pendapatan, ditahan, batal), filter **Semua / Lunas / Ditahan / Batal** berikut jumlahnya, kotak cari (nama, email, invoice, kode booking), dan pagination 25 baris per halaman. Semua pesanan diambil sekali lalu disaring di browser, jadi filter/pindah halaman tidak memanggil server lagi — kecuali tombol **Muat ulang**.

Keamanannya bukan di UI, tapi RLS:

- Konten (`artists`, `gallery`, `rundown`, `tickets`, `site_config`) cuma bisa ditulis `editor`/`admin` lewat `is_admin()`; publik cuma lihat baris `published` (`site_config` memang publik).
- Urusan akun/role pakai fungsi lain, `is_role_admin()` — **admin saja**. Jadi editor tidak bisa menaikkan dirinya sendiri jadi admin lewat REST API, dan tab Pengguna tetap admin-only.
- Akun baru = `pending`; tidak ada policy insert/delete dan tidak ada policy update untuk pemilik baris, jadi role tidak bisa dinaikkan sendiri. `admins_allow` cuma berlaku setelah email diverifikasi (`email_confirmed_at`), bukan saat signup sebelum konfirmasi.
- Tabel `orders` (data pembeli) tidak punya policy sama sekali dan hak `anon`/`authenticated` dicabut: hanya service role di server yang bisa baca/tulis. `service_role` tidak pernah keluar dari server; `anon` key publik memang dipakai browser.
- Token tiket (32 hex) dikirim lewat header `X-Ticket`, bukan query, supaya tidak nyangkut di log akses; tautannya sendiri ada di hash (`#pesanan/...`) yang tidak dikirim ke server.
- Admin terakhir tidak bisa menurunkan dirinya sendiri (trigger `guard_profiles`).

Sisa yang bukan tugas SQL: nyalakan **Confirm email** di Auth (kalau tidak, email panitia bisa diklaim), dan ingat pembayaran masih simulasi — siapa pun bisa memanggil `/api/orders`. Kalau nanti pakai gateway nyata, order harus dibuat dari webhook.

Server cuma menambah `GET /api/config` (url + anon key), dan `/api/orders` sekarang ambil harga dari tabel `tickets` — harga tetap ditentukan server, bukan browser.

Resend (boleh menyusul): buat akun + API key. **Tanpa `RESEND_API_KEY`, tiket tetap tersimpan di Supabase** dan bisa dibuka lagi lewat **Tiket saya → email + kode booking** (tombol "Buka tiket"), jadi alur tiket tidak tergantung email. Begitu kuncinya diisi, tombol "Kirim tautan ke email" ikut hidup. Untuk mengirim ke alamat orang lain, domain pengirim harus diverifikasi; `onboarding@resend.dev` hanya bisa ke email pemilik akun Resend.

Publish: repo punya `Dockerfile`, jadi Publish membangunnya jadi server app. Kunci dibaca dari environment (daftarkan lewat API keys di app), bukan dari file.

## Isi

- `index.html` — landing page + checkout + halaman tiket + halaman "Tiket saya". Semua CSS/JS di sini, scene 3D di blok script paling bawah. Konten diambil dari Supabase kalau `/api/config` terisi, kalau tidak pakai data bawaan.
- `dashboard.html` — panel panitia (Supabase Auth + RLS), tanpa build step.
- `server.js` — file statis + API: `GET /api/config`, `POST /api/reserve` (tahan 15 menit), `POST /api/contact` (simpan data pembeli), `POST /api/release`, `GET /api/orders/:invoice` (header `X-Ticket`; 200 = lunas, 409 = masih ditahan/belum dibayar), `POST /api/lookup` (email, atau email + `code` untuk tautan langsung), `POST /api/webhook/xendit`, `POST /api/webhook/midtrans`, `GET /api/health`.

Webhook: isi `XENDIT_CALLBACK_TOKEN` / `MIDTRANS_SERVER_KEY` di `.env` (atau daftarkan lewat API keys). URL yang dipasang di dashboard penyedia: `https://<domain>/api/webhook/xendit` dan `https://<domain>/api/webhook/midtrans`, dengan `external_id`/`order_id` = no. invoice. Yang belum ada: membuat permintaan pembayaran (QR/VA) ke Xendit/Midtrans saat langkah 2 — jadi untuk sekarang status "menunggu" hanya berubah kalau webhook dipanggil (atau tiket batal/kedaluwarsa).
- `supabase/schema.sql` (orders), `supabase/content.sql` (konten + role + RLS), `Dockerfile`, `.env.example`.
- `assets/` — wordmark (`absen-wordmark.png/webp`, dipakai sebagai mask CSS) dan `qrcode.js` (qrcode-generator, MIT) untuk QR.

## Alur tiket

Pilih tiket → sobekan tiket → **Lanjut bayar**. Begitu checkout terbuka, tiketnya **langsung ditahan 15 menit**: di database `is_booked = true`, stok berkurang, dan hitung mundur jalan di **langkah 1** — di bar atas ("Sisa 14:57") dan di baris "Tiket ditahan 14:57 — isi data sebelum waktunya habis" di bawah ringkasan.

Di langkah 1 isi nama, email, WhatsApp, dan metode (QRIS/transfer/e-wallet), lalu **Lanjut ke pembayaran** → langkah 2: hitung mundur besar + di bar atas ("Bayar 14:54"), menunggu pembayaran, tombol **Cek status sekarang** dan **Batalkan**.

**Tidak ada tombol "Saya sudah bayar".** Pembayaran diverifikasi pihak ketiga (Xendit/Midtrans) lewat webhook, bukan dari browser. Halaman cek status sendiri tiap 5 detik; begitu `is_paid = true` dari webhook, kode booking, QR, dan invoice muncul. Selama belum ada instruksi/QR dari panitia, pembeli menunggu (atau membatalkan) — tiket tetap ditahan sampai 15 menit.

Stok dicek di database, bukan di browser: `reserve_ticket()` mengunci baris tiket dengan `for update`, melepas reservasi yang sudah lewat 15 menit, cek stok, lalu insert — satu transaksi, jadi dua orang tidak bisa menahan tiket terakhir bersamaan. Nama/email/WA/metode ditulis ke reservasi saat **Lanjut ke pembayaran** (`POST /api/contact`, server mem-PATCH reservasi yang belum lunas). Yang mengubah `is_paid = true` cuma webhook: `POST /api/webhook/xendit` (cek header `x-callback-token`) atau `POST /api/webhook/midtrans` (cek `signature_key` SHA512), lalu `mark_paid()` di database. **Batalkan** atau lewat 15 menit melepas tahanannya (`is_booked = false`), jadi tiket kembali ke kuota.

Reload saat masih menahan tiket tidak menghilangkan hitungan: checkout terbuka lagi di langkah yang sama (langkah 2 kalau datanya sudah diisi) dengan sisa waktunya.

**Kode booking, QR, dan invoice baru keluar setelah `is_paid = true`.** Sebelum lunas, sobekan tiket cuma bilang "Setelah dibayar", dan halaman tiket menolak tautan yang belum dibayar. Sesudah lunas, tiket dan PDF A5 (QR digambar vektor) bisa diunduh, dan tautan `#pesanan/<invoice>/<token>` dikirim ke email (kalau Resend aktif).

Tiket dibuka lagi dari perangkat mana pun lewat menu **Tiket saya**: isi email + kode booking → tombol **Buka tiket** langsung membuka tautannya (tanpa email). Kode booking baru ada setelah lunas, jadi tiket yang masih ditahan tidak bisa dibuka dari menu ini. Kalau Resend aktif, tombol **Kirim tautan ke email** mengirim semua tautan tiket email itu ke inbox. Tautan tidak kedaluwarsa; PDF yang sudah diunduh tetap bisa dipindai.

Di dashboard panitia ada tab **Penjualan** (admin saja): jumlah lunas, pendapatan, tiket yang sedang ditahan, dan yang batal/kedaluwarsa. Tiap baris yang ditahan punya hitung mundur `mm:ss` yang jalan tiap detik; kalau waktunya habis, badge-nya berubah jadi "Kedaluwarsa" dan daftarnya memuat ulang sendiri. Kode booking cuma ditampilkan untuk yang sudah lunas. Tab **Tiket** juga punya kolom **kuota** (0 = tanpa batas); reservasi 15 menit dihitung ke kuota.

Catatan: selama pembayaran masih simulasi, endpoint tiket belum memverifikasi uang masuk. Kalau nanti pakai gateway nyata, order harus dibuat dari webhook gateway, bukan dari browser.
