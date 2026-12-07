# ⚡ ANDHARA UPS MONITORING

**Universal Edition — V2.0 RC6** | Monitoring kelistrikan untuk ISP, NOC, server dan berbagai lokasi.

ANDHARA UPS MONITORING adalah aplikasi self-hosted berbasis Python, SQLite dan Network UPS Tools (NUT). Dashboard berbasis web dirancang untuk memantau UPS lokal maupun remote tanpa biaya langganan aplikasi.

> **Status: Release Candidate (RC6).** PROLINK PRO851SFCU telah digunakan pada STB Armbian. Kompatibilitas merek lain bergantung pada model, driver dan protokol. Full installer masih perlu diuji pada setiap platform target sebelum penggunaan produksi.

## Tampilan aplikasi

### Dashboard
![Dashboard RC6](screenshots/dashboard.png)

### Manajemen perangkat UPS
![Perangkat UPS](screenshots/perangkat-ups.png)

### Riwayat kelistrikan
![Riwayat](screenshots/riwayat.png)

Screenshot berasal dari instalasi RC6 yang berjalan, bukan simulasi data.

## Fitur

- Dashboard dark/light, sidebar, fullscreen dan jam WIB.
- Monitoring tegangan input/output, baterai, beban, frekuensi dan sensor lain jika dilaporkan UPS.
- Diagram aliran daya dan grafik historis UPS utama.
- Manajemen perangkat multi-UPS, USB, Serial/RS232, SNMP v1/v2c, Remote NUT.
- Wizard penambahan perangkat, uji koneksi dan penyimpanan terpisah.
- Riwayat perubahan status, filter perangkat/tanggal, ekspor CSV.
- Laporan, Telegram dan monitoring resource server. Telegram dan grafik historis lengkap masih berfokus pada UPS utama.
- Monitoring read-only; tidak mengirim perintah shutdown UPS.
- Username dan password administrator ditentukan saat instalasi; password disimpan sebagai hash PBKDF2.

## Persyaratan

| Platform | Mode instalasi |
|---|---|
| Ubuntu Server 24.04 LTS | Center + UPS lokal, atau Remote NUT |
| Ubuntu Server 22.04 LTS | Remote NUT saja |
| Debian 12/13, Armbian berbasis Debian/Ubuntu | Sesuai versi NUT dan dukungan layanan lokal |
| Proxmox VM | Sesuai OS guest; USB passthrough bila diperlukan |
| Proxmox LXC | Perlu pengaturan akses perangkat dan systemd; belum teruji lengkap |

- CPU AMD64 (x86_64) atau ARM64 (aarch64), systemd aktif.
- Rekomendasi awal 2 core, RAM 1–2 GB, ruang kosong 4 GB atau lebih. Kebutuhan aktual bergantung jumlah UPS dan riwayat.
- Akses root/sudo, terminal interaktif, koneksi ke repositori APT.
- Server baru tanpa instalasi ANDHARA UPS atau layanan NUT aktif/terkonfigurasi.
- Wizard lokal memerlukan NUT 2.8+ dan dukungan reload/driver enumerator yang sesuai; installer dapat beralih ke mode Remote NUT jika tidak tersedia.

## Cara Instalasi

Instalasi dapat dilakukan langsung melalui terminal SSH tanpa perlu mengunduh file secara manual atau menggunakan WinSCP.

### 1. Clone repository dan jalankan installer

```bash
sudo apt update
sudo apt install -y git
git clone https://github.com/anwar-BK/andhara-ups-monitoring.git
cd andhara-ups-monitoring
sudo bash install-andhara-ups-universal.sh
```

Jika sudah login sebagai root, perintah `sudo` tidak diperlukan.

### 2. Konfigurasi instalasi

Ikuti petunjuk installer untuk mengatur:

- Mode instalasi (Center + UPS lokal atau Remote NUT).
- Port dashboard (default: 8090).
- Username administrator.
- Password administrator (minimal 8 karakter).
- Konfirmasi password.
- Nama lokasi server.

Seluruh dependency akan dipasang secara otomatis oleh installer.

### 3. Akses dashboard

Setelah instalasi berhasil, buka browser dan akses:

```text
http://IP-SERVER:8090/dashboard
```

Ganti IP-SERVER dengan alamat IP server Anda. Jika port diubah saat instalasi, gunakan port yang dipilih.

Login menggunakan username dan password yang telah dibuat.

> **Penting:** Installer ini ditujukan untuk instalasi baru, bukan upgrade aplikasi yang sudah berjalan. Tidak memerlukan HDD tambahan atau direktori `/data`. Gunakan jaringan LAN, VPN, atau HTTPS untuk keamanan akses.


## Tambahkan UPS

1. Buka **Perangkat UPS → Tambah UPS**.
2. Isi nama perangkat, lokasi dan merek/model.
3. Pilih metode yang tersedia: USB langsung, Serial/RS232, LAN/SNMP, atau Remote NUT.
4. Pilih perangkat/driver yang sesuai atau masukkan alamat host. Gunakan **Uji koneksi** terlebih dahulu, lalu **Simpan UPS** setelah berhasil.

Untuk UPS remote yang hanya memiliki USB, gunakan host lokal kompatibel NUT (misalnya STB Armbian, Linux atau router OpenWrt yang mendukung driver). Pastikan server pusat dapat menjangkau NUT melalui LAN/VPN pada TCP 3493. UPS dengan network card SNMP yang kompatibel dapat diakses langsung pada mode lokal yang mendukung SNMP. Remote agent khusus belum disertakan. Deteksi otomatis tidak menjamin semua model UPS didukung; perangkat USB yang identitasnya tidak dapat dibedakan dapat ditolak untuk melindungi UPS aktif.

Daftar kompatibilitas model: [NUT Hardware Compatibility List](https://networkupstools.org/stable-hcl.html).

## Pengaturan Telegram

Buka **Pengaturan**, aktifkan Telegram, masukkan token bot dan Chat ID Anda sendiri, lalu simpan. Jangan membagikan token atau konfigurasi produksi di GitHub. Notifikasi multi-UPS lengkap masih merupakan pengembangan lanjutan.

## Operasional & troubleshooting

```bash
systemctl is-active andhara-ups-monitoring
systemctl status andhara-ups-monitoring --no-pager
journalctl -u andhara-ups-monitoring -n 50 --no-pager
```

Untuk instalasi dengan NUT lokal:

```bash
upsc -l localhost
```

Jika instalasi gagal, baca pesan installer dan log sebelum mencoba kembali. Installer melindungi instalasi yang sudah ada; jangan menghapus database atau konfigurasi NUT untuk memaksa instalasi ulang. Simpan backup terlebih dahulu.

| Komponen | Lokasi |
|---|---|
| Aplikasi | `/opt/andhara-ups/` |
| Database dan pengaturan | `/var/lib/andhara-ups/db/` |
| NUT (mode lokal) | `/etc/nut/` |
| Service | `andhara-ups-monitoring` |

## Keamanan

Gunakan LAN/VPN tepercaya atau reverse proxy HTTPS. HTTP Basic melalui HTTP biasa tidak terenkripsi. Jangan membuka port dashboard atau NUT ke internet publik. Backup database secara aman; jangan upload file konfigurasi, token, password, log maupun database produksi. Instalasi driver lokal menggunakan helper terbatas dengan hak akses root; gunakan hanya administrator tepercaya. Jangan gunakan installer pada server yang memiliki konfigurasi NUT produksi.

## Pengembangan

Dukungan lebih banyak UPS, riwayat sensor dan Telegram per perangkat, backup terjadwal serta agent remote khusus masih menjadi target pengembangan. Tidak ada jaminan kompatibilitas semua UPS atau estimasi runtime jika sensor tidak tersedia.

## Identitas proyek

**ANDHARA NET — ANDHARA UPS MONITORING**

Versi: V2.0 RC6 Universal Full Installer. Ketentuan lisensi/distribusi belum ditetapkan oleh pemilik proyek; repository publik tidak otomatis memberikan izin penggunaan ulang atau distribusi ulang kode.
