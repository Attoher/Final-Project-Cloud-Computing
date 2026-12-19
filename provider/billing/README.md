# Role 4: langkah lengkap metering, billing, audit log (+ metering PaaS/SaaS)

Checklist untuk dijalankan bersama pemilik laptop hub. Ikuti dari atas ke bawah; total sekitar
30–40 menit, kebanyakan menunggu meter. Penjelasan teknis lengkap ada di
[`provider/runbook-billing.md`](../runbook-billing.md).

**Aturan penting:** semua perintah di bawah dijalankan **di laptop hub**, dari folder repo
(`~/Final-Project-Cloud-Computing`), kecuali yang ditandai *(laptop pelanggan)*.

| Siapa | Tugasnya di sesi ini |
|---|---|
| Kamu (Role 4) | menjalankan perintah, mengecek hasil, mengumpulkan bukti |
| Pemilik hub (Role 1) | memberi akses ke laptop hub (`sudo`), setuju cluster di-restart |
| Teman sebagai pelanggan | login sebagai tenant di portal, menjalankan kontainer, mengambil invoice |
| Role 5 / pemilik PaaS/SaaS | memastikan CloudNotes berjalan di belakang router `paasrouter.py` |

---

## 0. Sebelum ketemu (di laptopmu)

```sh
git add -A provider/ vdc-portal/metrics.json
git commit -m "Role 4: PaaS/SaaS metering, three-level report, README"
git push origin master
```

Lalu isi `provider/billing/owners.json` kalau sudah tahu siapa pemilik tiap laptop (bisa juga di
langkah 8).

---

## 1. Cek cluster hidup

```sh
cd ~/Final-Project-Cloud-Computing
git pull
sudo ./vdc.sh status
```

Harus terlihat: hub dan spoke jalan, cloud API jalan, `vdc-containers` dan `vdc-portal` active.
Kalau belum: `sudo ./vdc.sh start` (Role 1 memastikan spoke `Ready`: `sudo ./cluster.sh hubctl nodes`).

---

## 2. Nyalakan meter (sekali, setelah pull)

Sepakati dulu dengan tim: restart menghentikan VM sebentar.

```sh
sudo ./vdc.sh restart
```

Yang harus muncul di output:

```
  auditor account  auditor created (password in .../vdc-portal/state/auditor-password)
  provider account  meter created (password in .../vdc-portal/state/meter-password)
  vdc-meter  started
```

Cek:

```sh
sudo ./vdc.sh status                 # vdc-meter  active   +   auditor: auditor / <password>  -> CATAT
journalctl -u vdc-meter -n 5         # "vdc-meter: API ... metrics: vm-hours, disk, ..."
```

Kalau muncul `... exists but its password is unknown here` → lihat [Masalah](#masalah-yang-mungkin-muncul).

Opsional, ganti password auditor yang acak dengan yang mudah diingat (min. 8 karakter). **Hanya
setelah** akun dibuat oleh `restart` di atas, dan file harus ikut diperbarui:

```sh
sudo vdc-portal/vdc-passwd.sh -k vdc-cluster auditor        # ketik password baru dua kali
echo 'PASSWORD-BARU' | sudo tee vdc-portal/state/auditor-password >/dev/null
sudo chmod 600 vdc-portal/state/auditor-password
sudo ./vdc.sh status                                         # auditor: auditor / PASSWORD-BARU
```

---

## 3. Pelanggan memakai layanan (Part 1)

1. Kalau belum ada tenant untuk pelanggan: login portal sebagai `admin` → **Tenants → Onboard**
   (ini bagian Role 3). Nyalakan **internet** tenant itu.
2. *(laptop pelanggan)* Login portal sebagai user tenant → **Containers → Run a container**:
   nama `web`, image `nginx:alpine`, port `80`, **Campus ports** → **Run**. Tunggu status `running`.
3. Opsional, supaya metrik `tunnels` terisi: buka satu tunnel pada VM tenant (VM instances → Tunnels).

Catat **nama tenant** pelanggan. Di bawah ditulis `tenant-a`; ganti kalau berbeda.

---

## 4. Uji meter sekali (`--check`, tidak disimpan)

```sh
cd vdc-portal
sudo python3 vdc_meter.py --check --user meter --password-file state/meter-password
cd ..
```

Yang harus ada untuk tenant pelanggan:

| Baris | Artinya |
|---|---|
| `vm-hours`, `disk`, `node-hours` | tiap VM (termasuk host kontainer `ctr-tenant-a-1`) |
| `internet` | tenant dengan internet menyala |
| `container-vcpu`, `container-hours` | `ctr:web` (kontainer pelanggan) |
| `tunnels` | hanya kalau ada tunnel terbuka |

Kalau `container-vcpu` tidak ada dan journal menulis `command exited 1`: `vdc-containers` tidak jalan
(`systemctl status vdc-containers`).

---

## 5. Metering PaaS dan SaaS (Part 2)

PaaS dianggap berjalan di tenant `tenant-a` (lihat `--tenants` di `vdc-portal/metrics.json`;
kalau berbeda, ganti di 4 baris `paas_meter.py`, lalu `sudo systemctl restart vdc-meter`).

**5a. Alamat CloudNotes** *(laptop hub)*:

```sh
export VDC_USER=<user tenant PaaS> VDC_PASS='<password>'
python3 paas/router/paasrouter.py status cloudnotes      # router dan replica "ok"; catat baris "url"
```

Kalau CloudNotes belum jalan, minta pemilik PaaS/SaaS men-deploy-nya dulu.

**5b. Pelanggan sungguhan memakai CloudNotes lewat browser** *(laptop pelanggan)*:

Buka `url` tadi (mis. `http://<lab-pc>:47100/`) di browser.

| Pelanggan | Yang dilakukan |
|---|---|
| Pelanggan 1 (mis. `budi`) | **Sign Up** dengan username + password baru → buat **2–3 catatan** → buka/refresh halaman beberapa kali |
| Pelanggan 2 (mis. `sari`) | teman lain, atau **jendela incognito** di laptop yang sama → **Sign Up** → buat **1 catatan** → pakai sebentar saja |

Pakai dengan **intensitas berbeda** (satu aktif, satu sedikit), supaya di meter terlihat jelas bahwa
pemakaian tiap pelanggan tercatat terpisah. Pakai username baru; `alice` dan `bob` sudah dipakai tim.

Catat dua username itu: nanti dicari di hasil meter dan dipakai lagi saat demo.

**5c. Cek meter** *(laptop hub)*:

```sh
cd vdc-portal
sudo python3 vdc_meter.py --check --user meter --password-file state/meter-password | grep -E 'paas|saas'
cd ..
```

Yang harus muncul:

| Baris | Artinya |
|---|---|
| `paas-app-hours  tenant-a  app:cloudnotes` | replica CloudNotes yang berjalan |
| `paas-requests   tenant-a  app:cloudnotes` | request yang lewat router (semua pemakaian, login atau tidak) |
| `saas-requests   tenant-a  saas:cloudnotes:budi` (dan `:sari`) | request per pelanggan; `budi` lebih besar dari `sari` |
| `saas-notes      tenant-a  saas:cloudnotes:budi` (dan `:sari`) | jumlah catatan per pelanggan (VALUE = 2–3 dan 1) |

Angka request per pelanggan adalah perkiraan, bukan bulat: tiap buka/refresh halaman dihitung 1,
membuat catatan bisa dihitung 2 (ada redirect ke halaman utama). Yang dibuktikan: tiap pelanggan
tercatat terpisah, dan yang lebih aktif angkanya lebih besar.

Catatan: `--check` ikut menggeser penghitung request; round berikutnya menghitung dari situ. Normal.

---

## 6. Tunggu minimal 10 menit (2 putaran meter)

Sambil menunggu:

```sh
journalctl -u vdc-meter -f           # tiap 5 menit: "sampled N value(s), ..."   (Ctrl+C untuk keluar)
sudo ./cluster.sh hubctl nodes       # nama node, untuk owners.json (langkah 8)
```

Lalu cek di portal:

- *(laptop pelanggan)* **Billing → Overview**: biaya bulan ini sudah ada, termasuk baris tambahan.
- Login `auditor` (password dari langkah 2) → **Audit log**: aktivitas tenant pelanggan tercatat.

Portal ada di `http://localhost:8080` di laptop hub. Dari laptop lain:
`ssh -L 8080:127.0.0.1:8080 <user>@<laptop-hub>`, lalu buka `http://localhost:8080`.

---

## 7. Kumpulkan bukti

```sh
sudo provider/billing/collect-evidence.sh tenant-a
sudo chown -R "$USER" evidence/billing        # skrip jalan sebagai root; ini supaya file bisa kamu ubah/tambah
ls evidence/billing/
```

| File | Cek cepat |
|---|---|
| `01-meter-running.txt` | `active (running)`, ada baris `sampled ...` |
| `02-meter-check.txt` | semua metrik dari langkah 4 dan 5 |
| `05-tenant-tenant-a-total.txt` | kolom `kit` dan `meter` VM-hours hampir sama |
| `07-audit-events.txt` | ada event tenant pelanggan |
| `10-auditor-read-only.txt` | `/audit` → 200, `/provider` → 403 |
| `11-contribution-ledger.md` | tabel per laptop (isi `owners.json` dulu supaya ada nama) |
| `13-three-levels-tenant-a.md` | baris terakhir: `All levels add up.` |

Invoice *(laptop pelanggan)*: **Billing → Invoices** → bulan ini → Print → **Save as PDF** →
kirim ke kamu → simpan sebagai `evidence/billing/12-invoice-tenant-a.pdf`.

---

## 8. Owners dan ledger

Perintah di bawah **menimpa** `11-contribution-ledger.md` dari langkah 7 dengan versi yang sudah
berisi nama pemilik. (Kalau `owners.json` sudah diisi sebelum langkah 7, langkah ini tidak perlu.)

Edit `provider/billing/owners.json` (nama, **bukan IP**), contoh:

```json
{
  "nodes":   {"hv101": "Nama pemilik laptop 1", "hv102": "Nama kamu"},
  "tenants": {"tenant-a": "Nama pemilik PaaS/SaaS"}
}
```

```sh
python3 provider/billing/ledger.py --since 2026-12-01 > evidence/billing/11-contribution-ledger.md
cat evidence/billing/11-contribution-ledger.md     # kolom Owner sekarang berisi nama, bukan "?"
```

---

## 9. Team log dan commit

Tambahkan ke `provider/team-log.md` (ganti tanggal dan nama):

```
| 2026-12-XX | <nama> (Role 4, Metering and billing) | `sudo ./vdc.sh restart` (vdc-meter, accounts meter + auditor, portal --meter-config) | Turn on the add-on meter: VM-hours, disk, tunnels, internet, containers, PaaS/SaaS. Evidence: `evidence/billing/01` |
| 2026-12-XX | <nama> | `provider/billing/collect-evidence.sh tenant-a` | Metering, billing, audit and three-level evidence. Evidence: `evidence/billing/02`–`13` |
```

```sh
git add evidence/billing provider/team-log.md provider/billing/owners.json
git commit -m "Role 4: metering, billing and audit evidence"
git push origin master
```

Jangan commit `vdc-portal/state/` (password dan database meter); sudah di `.gitignore`.

---

## 10. Hari demo (21/22 Des)

Sehari sebelum: `sudo ./vdc.sh status` → `vdc-meter active`. Di awal sesi: tenant baru dibuat live dan
menjalankan kontainer **paling lambat 10 menit sebelum giliranmu** (supaya tagihannya sudah ada).
Minta Role 2 memastikan portal dan URL CloudNotes bisa dibuka dari PC kampus.

Untuk bagian SaaS: dua pelanggan memakai CloudNotes di browser (Sign Up, buat catatan) **paling lambat
10 menit sebelum giliranmu**. Saat demo SaaS (langkah 3 di dokumen tugas) dua pelanggan memang
memakai aplikasinya bersamaan; pemakaian itu yang kamu tunjukkan.

Urutan presentasi (±3 menit):

1. `journalctl -u vdc-meter -n 5` → meter berjalan tiap 5 menit, apa saja yang diukur.
2. Portal sebagai tenant baru → **Billing → Overview** (biaya, forecast) → **Invoices** (baris per baris).
3. Portal sebagai `auditor` → **Audit log** difilter tenant baru → tunjukkan auditor tidak bisa mengubah apa pun.
4. (Bagian PaaS/SaaS) `python3 provider/billing/three_levels.py --tenant tenant-a` → tiga level:
   VM-hours, container-hours/app-hours, requests; lalu tabel per pelanggan SaaS (nama dua pelanggan
   tadi, request dan catatannya) dan baris terakhir `All levels add up.`

---

## 11. Screenshot yang harus diambil

Simpan di `evidence/billing/screenshots/` dengan nama di kolom pertama. Ambil saat langkah 2–7 (data
sudah ada), dan **ambil lagi sehari sebelum demo** supaya angkanya lebih panjang.

**Aturan 6 dokumen tugas: tidak boleh ada IP asli di laporan.** Sebelum dipakai, potong atau tutup
address bar browser dan alamat IP di terminal (`10.x`, `192.168.x`), ganti dengan `<lab-pc>`, `<hub>`.

| File | Ambil di mana | Isi yang harus terlihat | Membuktikan |
|---|---|---|---|
| `s01-vdc-status.png` | terminal hub: `sudo ./vdc.sh status` | `vdc-meter active` (password auditor **ditutup**) | meter berjalan sebagai layanan |
| `s02-meter-journal.png` | terminal hub: `journalctl -u vdc-meter -n 15` | baris `sampled N value(s)` tiap 5 menit, daftar metrik | pengukuran otomatis dan terus-menerus |
| `s03-meter-check.png` | terminal hub: `vdc_meter.py --check ...` | semua metrik: VM, disk, tunnel, internet, container, PaaS, SaaS | apa saja yang diukur, per resource |
| `s04-pricing.png` | portal (admin) → **Billing → Pricing** | harga flavor dan harga metrik tambahan | harga ditetapkan dan terlihat pelanggan |
| `s05-billing-overview.png` | portal (**tenant pelanggan**) → **Billing → Overview** | biaya bulan ini, forecast, biaya per VM/kontainer | pelanggan melihat pemakaiannya sendiri |
| `s06-billing-reports.png` | portal (tenant) → **Billing → Reports**, group by VM | baris per VM dan per metrik | usage report |
| `s07-invoice.png` | portal (tenant) → **Billing → Invoices** → bulan ini | invoice baris per baris + total (PDF-nya `12-invoice-*.pdf`) | invoice |
| `s08-provider-billing.png` | portal (admin) → **Billing → Overview** / dashboard | pendapatan semua tenant | provider melihat semua tenant |
| `s09-audit-log.png` | portal (**auditor**) → **Audit log**, filter tenant pelanggan | aksi pelanggan: login, buat kontainer, dll. + hasil ok/denied | audit log |
| `s10-auditor-readonly.png` | terminal: `cat evidence/billing/10-auditor-read-only.txt` | `/audit` 200, `/provider` 403 | auditor hanya bisa membaca |
| `s11-saas-two-customers.png` | browser: CloudNotes, dua jendela (pelanggan 1 dan 2 login) | dua akun berbeda, catatan masing-masing | pelanggan SaaS sungguhan |
| `s12-three-levels.png` | terminal: `python3 provider/billing/three_levels.py --tenant tenant-a` | tabel tiga level + `All levels add up.` | D4: usage report tiga level |
| `s13-ledger.png` | terminal: `cat evidence/billing/11-contribution-ledger.md` | VM-hours per laptop dan per pemilik | §6 contribution ledger |

Screenshot juga berguna sebagai **cadangan saat demo**: kalau sesuatu gagal live, kamu masih bisa
menunjukkan hasilnya.

---

## 12. Apa yang ditaruh di laporan, dan penjelasannya

Laporan maks. 15 halaman + lampiran. Tabel panjang dan output mentah masuk **lampiran**; di isi
laporan cukup ringkasan + rujukan file (mis. "lihat `evidence/billing/05-...`").

### §1 Arsitektur (sumbangan Role 4 ke diagram tim)

Tambahkan ke diagram: **`vdc-meter` berjalan di hub**, login sebagai akun provider `meter`, membaca
cloud API (VM, tenant, tunnel), container service (kontainer), router PaaS (`/__router/status`) dan
`/metrics` replica SaaS; hasilnya ke `meter.db`, ditampilkan portal (Billing). Meter bawaan kit
menghitung VM-hours di cloud API sendiri.

### §2 Tabel 5 karakteristik × layer: baris *Measured service*

| | IaaS/CaaS (provider) | PaaS | SaaS |
|---|---|---|---|
| **Measured service** | VM-hours (harga flavor), disk, tunnel, internet, container vCPU-hours; laporan, invoice, audit log. Bukti: `evidence/billing/02`–`10`, `12`, `s04`–`s10` | app-hours per app, requests per app di router. Bukti: `13-three-levels-*.md`, `s12` | request dan catatan per pelanggan dari `/metrics` tiap replica. Bukti: `13-three-levels-*.md`, `s11`, `s12` |

### §3 Service catalog and pricing (bersama Role 3)

Tabel harga dari `provider/service-catalog.md`, lalu **alasannya**:

- **Flavor** tiny $0.005, small $0.010, medium $0.020 per jam: tiap tingkat 2× resource, 2× harga.
  Linear supaya mudah dipahami pelanggan.
- **Container vCPU $0.01/vCPU-jam**: sama dengan harga per vCPU flavor `medium` ($0.02 / 2 vCPU),
  jadi kontainer dan VM konsisten.
- **Disk $0.10/GB-bulan, juga saat VM mati**: disk tetap dipakai walau VM berhenti.
- **Tunnel $0.01/jam, internet $0.002/jam**: resource bersama yang terbatas, ditagih selama dipakai.
- **PaaS $0.005/app-jam + $0.01 per 1.000 request**: biaya platform (router, scaling) di atas
  biaya kontainernya, seperti biaya cluster di cloud publik.
- **Metrik $0** (`vm-hours`, `container-hours`, `node-hours`, `saas-*`): diukur untuk transparansi,
  cek silang dan laporan, tidak ditagih dua kali.

### §6 Contribution ledger

Tempel tabel dari `11-contribution-ledger.md` (cukup tabel "Owner / Hosted / Used"), lalu jawab
**"apakah pembagiannya adil?"**. Poin untuk dibahas:

- Laptop siapa yang meng-host paling banyak VM-hours, dan pekerjaan siapa yang paling banyak memakai.
- Kalau hosted − used positif besar: laptop itu "menyumbang" ke tim; negatif: memakai laptop orang lain.
- Keterbatasan: hanya menghitung selama `vdc-meter` hidup; VM-hours tidak dibobot ukuran VM
  (VM `medium` dihitung sama dengan `tiny`).
- Usul agar adil: bobot per vCPU/RAM, atau kuota per pemilik laptop sebanding dengan yang ia sumbang.

### §7 Trust model (sumbangan Role 4)

- Akun `meter` adalah **provider** (API tidak punya peran read-only yang melihat semua VM), jadi
  kalau passwordnya bocor, akun itu bisa mengubah apa saja. Disimpan di `vdc-portal/state/` (mode 600,
  tidak di git).
- Akun `auditor` hanya bisa membaca (`10-auditor-read-only.txt`): pemisahan tugas antara yang
  mengoperasikan dan yang memeriksa.
- Provider sungguhan: service account read-only khusus metering, log audit yang tidak bisa diubah
  (append-only, di tempat terpisah), dan tagihan yang bisa dicek pelanggan.

### Hal yang perlu dijelaskan jujur (masuk halaman individu atau §2)

- Meter **tidak menghitung mundur**: kalau `vdc-meter` atau cluster mati, waktu itu tidak tertagih.
- Request di router ikut menghitung panggilan status `paasrouter.py autoscale` (sedikit lebih besar).
- Request SaaS per pelanggan disimpan di memori tiap replica; meter membaca **semua replica** lalu
  menjumlahkannya (lewat router saja hanya mengenai satu replica). Replica restart mulai dari nol;
  meter menanganinya tanpa menghitung dua kali.
- App yang di-deploy dengan `paas.py` tanpa router punya app-hours tapi tidak punya hitungan request.

### Halaman individu (1 halaman)

- **Yang dibangun**: meter berjalan otomatis (`vdc-meter` di `vdc.sh`), akun meter + auditor,
  metrik tambahan (container vCPU, PaaS, SaaS, VM-hours per laptop), skrip bukti, ledger, laporan
  tiga level, runbook.
- **Yang bermasalah**: contoh nyata yang kamu alami (mis. password akun yang tidak diketahui, meter
  hanya di hub, penghitung SaaS per replica, angka router termasuk panggilan status).
- **Yang dipelajari**: measured service bukan cuma "menghitung", tapi harus bisa dicek (dua meter
  saling cocok, tiga level "add up", auditor terpisah).

### Lampiran

- Team log (`provider/team-log.md`), wajib.
- Output lengkap: `evidence/billing/02`, `05`, `07`, `13`.
- Invoice: `12-invoice-*.pdf`.
- `vdc-portal/metrics.json` (konfigurasi meter dan harga).

---

## Masalah yang mungkin muncul

| Gejala | Solusi |
|---|---|
| `meter exists but its password is unknown here` (atau `auditor`) | `sudo vdc-portal/vdc-passwd.sh -k vdc-cluster -r meter` → salin password yang dicetak → `echo '<password>' \| sudo tee vdc-portal/state/meter-password >/dev/null` → `sudo chmod 600 vdc-portal/state/meter-password` → `sudo ./vdc.sh restart` |
| `vdc-meter NOT started` | API belum jalan: `sudo ./cluster.sh cloud status`; lalu `sudo ./vdc.sh restart` |
| `API not reachable` di journal | `sudo ./cluster.sh cloud stop && sudo ./cluster.sh cloud start` |
| Billing tidak menampilkan baris tambahan | belum ada putaran (tunggu 5 menit), atau portal lama: `sudo ./vdc.sh restart` |
| `container-vcpu` / `container-hours` hilang | `systemctl status vdc-containers` |
| `paas-*` / `saas-*` kosong | `--tenants` di `metrics.json` bukan tenant PaaS; atau app tidak `running`; `journalctl -u vdc-meter \| grep paas_meter` |
| `paas-requests` kosong, app-hours ada | app tidak di belakang router `paasrouter.py` (mis. dari `paas.py`): normal |
| `ledger: no node-hours samples` | meter belum jalan di periode itu |
| `three_levels: no samples` | nama tenant salah, atau meter belum 2 putaran |
| Laptop spoke mati/sleep | VM di sana berhenti dan tidak dihitung: jangan tutup laptop selama sesi |
