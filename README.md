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

## Cara instalasi

1. Unduh `install-andhara-ups-universal.sh` dari repository ini (tombol **Raw** atau **Download raw file**), atau unduh seluruh repository melalui **Code → Download ZIP**.
2. Salin file `.sh` ke server Linux melalui SCP/WinSCP, misalnya ke `/root/` bila menggunakan root.
3. Buka SSH, masuk ke direktori file tersebut, lalu jalankan:

```bash
bash -n install-andhara-ups-universal.sh
sudo bash install-andhara-ups-universal.sh
```

Jika sudah login sebagai root, perintah `sudo` tidak diperlukan.

4. Pilih mode instalasi (`1` untuk Center + UPS lokal, `2` untuk Center Remote NUT), port web (default `8090`), username, password minimal 8 karakter, konfirmasi password, dan nama lokasi. Password tidak ditampilkan saat diketik. Installer memasang dependency melalui APT sebelum pengisian akun.
5. Setelah muncul `INSTALASI BERHASIL`, buka browser:

```text
http://IP-SERVER:8090/dashboard
```

Ganti `IP-SERVER` dan port sesuai alamat serta pilihan saat instalasi. Masuk menggunakan akun yang baru dibuat (dialog HTTP Basic Authentication).

**Penting:** ini adalah full installer untuk server baru, bukan upgrade RC6 yang telah berjalan. Jangan menjalankannya pada STB produksi yang sudah memiliki aplikasi ini. Installer tidak membutuhkan direktori `/data` atau HDD tambahan.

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
