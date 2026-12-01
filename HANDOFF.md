# HANDOFF — buat yang lanjutin ABSEN

Versi singkat dari README, buat dikirim/diikuti orang yang baru pegang repo ini.
Repo: `https://github.com/nantasukangoding/ABSEN` (public, bisa di-clone tanpa akses).

Isi repo: `index.html` (landing + checkout), `dashboard.html` (panel panitia),
`server.js` (server statis + API tiket), `supabase/*.sql` (database), `assets/`.

`.env` **tidak** ikut di repo — semua kunci ada di luar git.

---

## Jalur A — pakai proyek Supabase yang sama (paling cepat)

Yang dikirim pemilik proyek (lewat password manager, **bukan** chat/grup/git):

1. `SUPABASE_URL`
2. `SUPABASE_ANON_KEY` (publishable — aman di browser)
3. `SUPABASE_SERVICE_ROLE_KEY` (secret — rahasia, cuma untuk server)

Yang dikerjakan di komputer yang lain:

```
git clone https://github.com/nantasukangoding/ABSEN.git
cd ABSEN
cp .env.example .env
# tempel 3 nilai di atas ke .env
node server.js
```

Buka `http://localhost:8080` dan `http://localhost:8080/dashboard.html`.
Cek `http://localhost:8080/api/health` → harus `"ok": true`.

Setelah daftar akun di `/dashboard.html`, admin menaikkan role-nya di tab **Pengguna**,
atau lewat SQL:

```sql
update public.profiles set role = 'admin' where lower(email) = lower('email-kamu');
```

Tidak perlu: akses akun Supabase pemilik proyek, tidak perlu menjalankan SQL apa pun.

---

## Jalur B — bikin proyek Supabase sendiri

1. Buat proyek di https://supabase.com/dashboard
2. Project Settings → API Keys: salin `SUPABASE_URL`, publishable key, secret key ke `.env`
3. Jalankan SQL di SQL Editor, **berurutan, semuanya**:
   1. `supabase/schema.sql` — tabel `orders` + fungsi reservasi/pembayaran
   2. `supabase/content.sql` — tabel konten, profil + role, policy RLS, bucket `media`, isi awal
   3. `supabase/grants.sql` — **jangan dilewat**. Tanpa ini semua permintaan ditolak
      `permission denied for table …` walaupun policy-nya sudah benar.
4. Auth → URL Configuration: Site URL `http://localhost:8080`, Redirect URLs tambahkan
   `http://localhost:8080/dashboard.html` (ganti dengan domain asli saat sudah publish)
5. Auth → Providers → **Confirm email** biarkan ON
6. `node server.js` → daftar akun di `/dashboard.html` → naikkan admin (SQL di atas)

Gejala kalau SQL belum lengkap:
- `permission denied for table …` → `grants.sql` belum jalan
- `Could not find the table …` → `content.sql` belum jalan
- `/api/health` `"ok": false` → salah satu di atas; checkout otomatis mode demo

---

## Syarat di komputernya

- Node.js 18 ke atas. Tidak ada dependency, tidak perlu `npm install`.
- Internet: font Google, three.js, Supabase, dan `supabase-js` (CDN).

## Opsional

- `RESEND_API_KEY` + `MAIL_FROM` → tombol kirim tautan tiket lewat email.
  Tanpa ini tiket tetap tersimpan dan bisa dibuka lewat **Tiket saya → email + kode booking**.
- `XENDIT_CALLBACK_TOKEN` / `MIDTRANS_SERVER_KEY` → webhook pembayaran.
  Catatan: membuat permintaan QR/VA ke gateway saat langkah 2 belum dibuat.

## Jangan

- Jangan commit `.env` (sudah masuk `.gitignore`).
- Jangan taruh `SUPABASE_SERVICE_ROLE_KEY` di HTML/JS/browser — cuma server yang pakai.
- Jangan bagikan kunci lewat chat/grup. Pakai password manager; ganti (rotate) kalau bocor.
