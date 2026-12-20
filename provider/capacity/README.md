# Role 5 + PaaS router: deliverables dan demo (Part 1 dan Part 2)

Ikuti dari atas ke bawah: **D1–D4 dijalankan sebelum hari demo** (sekitar 30 menit), lalu **D5**, yang
berisi demo dan laporan. Di demo, bagianku **segmen 1, 4, dan 5**. Penjelasan lengkap:
[`runbook-capacity.md`](../runbook-capacity.md), [`placement.md`](../placement.md) (Part 1) dan
[`paas/router/README.md`](../../paas/router/README.md) (Part 2).

**Semua perintah dijalankan di laptop hub**, dari folder repo, kecuali yang ditandai
*(PC kampus)*.

| Siapa | Tugasnya |
|---|---|
| Kamu (Role 5, PaaS router) | menjalankan perintah, menjelaskan elasticity dan laptop pull |
| Pemilik hub (Role 1) | memberi akses ke laptop hub, mengurus node yang hilang dan kembali |
| Pemilik PaaS/SaaS | memastikan CloudNotes berjalan di belakang router |

**Isi:** [Cek cluster](#cek-cluster-hidup) · [Status](#status-deliverables) · [D1](#d1-infrastruktur) ·
[D2](#d2-capacity-and-placement-5-menit) · [D3](#d3-router-8-menit) · [D4](#d4-grafik-elasticity-14-menit) ·
[**D5**](#d5-demo-dan-laporan): [tes laptop pull](#tes-laptop-pull-10-menit) ·
[siapkan `demo`](#siapkan-aplikasi-demo) · [**Segmen 1**](#segmen-1-placement-30-detik) ·
[**Segmen 4**](#segmen-4-elasticity-5-menit) · [**Segmen 5**](#segmen-5-laptop-pull-5-menit) ·
[setelah demo](#setelah-demo) · [laporan](#laporan)

Lainnya: [**screenshot**](#screenshot) · [bawa hasil](#bawa-hasil-ke-laptopku) · [pertanyaan](#pertanyaan-yang-mungkin-muncul) ·
[masalah](#masalah-yang-mungkin-muncul)

---

## Cek cluster hidup

```sh
git pull
sudo ./vdc.sh status
sudo vdc-cluster/cluster.sh hubctl nodes      # semua spoke harus Ready
sudo vdc-cluster/cluster.sh hubctl vms        # semua ctr-... harus running
sudo provider/fix-tunnel-offload.sh           # supaya VM di spoke bisa download
```

**Kalau ada `ctr-...` yang `shut off`** (biasa setelah laptop hub dinyalakan ulang): nyalakan dulu di
portal, login user tenant → **VM instances** → **Start**, tunggu 30 detik. Jangan deploy atau
menghapus container sebelum semua host `running`.

**Sebelum menjalankan skrip D2–D5**, satu per satu dan sesuai urutan; lanjut hanya kalau akhirnya `OK`:

- Semua spoke `Ready`, dan tidak ada yang sedang latihan.
- Buat tenant baru dulu, **sekali saja**:

  ```sh
  sudo provider/tests/new-tenant.sh             # cek cluster, lalu buat tenant kosong dengan nama baru
  ```

  Skrip ini mengecek RAM, image, scheduler, dan portal. Kalau ada `FAIL`, tidak ada yang diubah. Kalau `OK`, semua
  skrip D2–D5 otomatis memakai tenant itu tanpa menanyakan password. Login portalnya tampil di akhir.
- Skrip hanya membersihkan sisa VM milik tenant itu. Sisa VM milik yang lain hanya ditampilkan
  (`sudo provider/capacity/orphans.sh`).
- Setelah semua selesai dan screenshot sudah diambil: `sudo provider/tests/new-tenant.sh --delete`.
- Hasilnya menimpa file lama di `evidence/`. Versi satu laptop tetap ada di riwayat git.
- Kalau folder kit hub bukan `vdc-cluster/` di repo ini: `sudo VDC_KIT=<folder kit> <skrip>`.

---

## Status deliverables

Yang paling bergantung pada bagian ini: **D4** dan **D5**.

| # | Yang diminta PDF dari bagianku | Buktinya | Status |
|---|---|---|---|
| D1 | spoke laptopku `Ready` (deliverable ini dipimpin Role 1 dan 2) | `hubctl nodes` | [x] hv501 `Ready`, 20 Des |
| D2 | pilihan scheduler, batas container host, tambah dan hapus host, bagian kapasitas di runbook | [`placement.md`](../placement.md), [`runbook-capacity.md`](../runbook-capacity.md), `evidence/placement/`, `evidence/capacity/` | [x] satu laptop · [ ] cluster tim |
| D3 | router di depan tiap aplikasi, replica disebar ke host berbeda, rolling update | [`paas/router/README.md`](../../paas/router/README.md), `evidence/router/01`, `02`, `04` | [x] satu laptop · [ ] cluster tim |
| D4 | grafik load test naik dan turun: request, replica, dan container host | `evidence/router/03-autoscale-graph.svg`, `03-*.csv` | [x] satu laptop · [ ] cluster tim, beban dari PC kampus |
| D5 | demo segmen 1, 4, 5, dan bagian laporan di bawah | `evidence/demo/`, `evidence/router/05-*` | [ ] demo · [ ] laporan |

---

## D1: infrastruktur

```sh
mkdir -p evidence/demo
sudo vdc-cluster/cluster.sh hubctl nodes | tee evidence/demo/D1-nodes.txt
```

---

## D2: capacity and placement (5 menit)

```sh
sudo provider/tests/placement/04-active-after.sh   # spread yang menempatkan VM
sudo provider/tests/capacity/01-scale-up-second-host.sh   # host kedua dibuat otomatis
sudo provider/tests/capacity/02-limit-max-hosts.sh   # host ketiga ditolak
sudo provider/tests/capacity/03-scale-down.sh   # host kosong dihapus, yang terisi tidak
```

Ambil screenshot `s02` **sebelum** menjalankan `capacity/03`, karena skrip itu menghapus host kedua.

Container `web` dari D2 dihapus otomatis oleh skrip D3 dan D4.

---

## D3: router (8 menit)

```sh
sudo paas/router/tests/01-create-and-route.sh   # router membagi request
sudo paas/router/tests/02-rate-and-scale.sh   # scaling manual tanpa error
sudo paas/router/tests/04-rolling-update.sh   # update tanpa error, image rusak ditolak
```

---

## D4: grafik elasticity (14 menit)

Layar diam sekitar 11 menit; itu normal.

```sh
sudo paas/router/tests/03-autoscale.sh   # grafik naik dan turun
```

Skrip ini mengirim beban dari laptop hub. Bukti dengan beban dari PC kampus diambil di
[Segmen 4](#segmen-4-elasticity-5-menit).

---

## D5: demo dan laporan

Urutannya: tes laptop pull dan siapkan aplikasi sebelum hari demo, lalu tiga segmen, lalu laporan.

### Tes laptop pull (10 menit)

Perlu satu orang untuk mencabut kabel.

```sh
sudo paas/router/tests/05-laptop-pull.sh                    # aplikasi pulih setelah laptop hilang
sudo provider/tests/capacity/04-lost-laptop.sh              # kapasitas pulih setelah laptop hilang
```

Skrip menyebut laptop mana yang dicabut, lalu menunggu Enter. Tekan Enter **tepat saat** kabel dicabut.

### Siapkan aplikasi demo

Pakai **tenant sendiri yang masih kosong** (contoh `tenant-demo`), bukan tenant CloudNotes: batasnya 2
container host per tenant, jadi jumlah host hanya terlihat naik dari 1 ke 2 kalau tenantnya kosong.

1. Portal sebagai `admin` → **Tenants → Onboard tenant**. Pastikan internet tenant menyala.
2. Login di terminal (password tidak tampil dan tidak masuk history):

```sh
export VDC_USER=<user tenant demo>
read -rsp "password: " VDC_PASS; export VDC_PASS; echo
P=paas/router/paasrouter.py
```

3. Buat aplikasinya, paling lambat 10 menit sebelum giliranmu (host pertama butuh 1–2 menit):

```sh
python3 $P create demo traefik/whoami --port 80 --replicas 1 --campus-port 47101 --allow-new-hosts
python3 $P status demo
```

Yang harus terlihat: `router` dan `replica` `ok`, `1 replica(s) on 1 host(s)`, dan baris `url`.
Pakai port lain kalau 47101 sudah dipakai.

4. *(PC kampus)* Buka `url` itu. Di laptop hub sendiri URL ini **tidak bisa dibuka** (port kampus hanya
   diteruskan untuk perangkat lain), jadi jangan dikira rusak: pakai alamat di baris `router`.
   Siapkan juga folder repo di PC kampus untuk `loadgen.py` (cukup Python 3).

5. Tentukan folder bukti, **sama di setiap terminal**. Ganti nama foldernya tiap percobaan
   (`latihan-1`, `latihan-2`, `demo`), supaya hasil lama tidak tercampur:

```sh
B=evidence/demo/latihan-1; mkdir -p $B
```

Siapkan tiga jendela: **terminal 1** autoscaler, **terminal 2** perintah lain (ulangi nomor 2 dan 5 di atas di sana),
dan portal sebagai `admin`.

### Segmen 1: Placement (30 detik)

*Part 1, di dalam segmen Provider.*

```sh
sudo vdc-cluster/cluster.sh sched list        # policy spread, mode active
sudo vdc-cluster/cluster.sh hubctl vms        # kolom NODE: container host tersebar
sudo vdc-cluster/cluster.sh hubctl place --mem 1024 --explain    # node mana yang dipilih, dan kenapa
```

> "Saya memegang capacity and placement. Kami memakai policy `spread`: container host baru ditaruh di
> laptop dengan RAM kosong terbanyak, supaya satu laptop mati tidak mematikan semuanya. Batasnya dua
> host per tenant, pas dengan kuota default."

**Bukti** (jalankan sebelum giliranmu, hasilnya juga tampil di layar):

```sh
{ date; sudo vdc-cluster/cluster.sh sched list
  sudo vdc-cluster/cluster.sh hubctl nodes
  sudo vdc-cluster/cluster.sh hubctl vms
  sudo vdc-cluster/cluster.sh hubctl place --mem 1024 --explain; } 2>&1 | tee $B/01-placement.txt
```

| Simpan | Membuktikan |
|---|---|
| `01-placement.txt` | policy `spread` aktif, dan alasan node itu dipilih |
| `s02` ([Screenshot](#screenshot)) | container host ada di laptop yang berbeda |

### Segmen 4: Elasticity (5 menit)

*Part 2, host barunya ditempatkan oleh Part 1.*

**Terminal 1**, autoscaler (`tee` dan `--csv` menyimpan buktinya):

```sh
python3 $P autoscale demo --min 1 --max 8 --target 20 --interval 5 --down-after 2 \
  --keep-hosts 0 --allow-new-hosts --csv $B/04-autoscale.csv | tee -i $B/04-autoscale-log.txt
```

*(PC kampus)* load test, 20 detik pelan, 2 menit ramai, 20 detik pelan:

```sh
python3 paas/router/loadgen.py http://<lab-pc>:47101/ --phases 20:10,120:150,20:10 --csv 04-load.csv
```

| Yang terlihat | Yang dijelaskan |
|---|---|
| `150 req/s > 1 x 20: scale up to 8` | 150 dibagi 20 request/detik per replica = 8 replica |
| terminal diam sekitar 70 detik | host baru sedang dibuat; aplikasi tetap menjawab dari replica pertama |
| portal → **Container hosts**: host kedua muncul | replica baru disebar ke host lain; `spread` memilih laptopnya |
| setelah beban berhenti: `scale down to 7`, `6`, ... | turun satu per satu, supaya aman kalau ramai lagi |
| `container host ... is empty: deleting it` | host kosong dihapus, supaya tidak terus ditagih |

> "Naiknya langsung, turunnya pelan: kekurangan replica membuat error, kelebihan sebentar hanya
> sedikit boros. Yang membatasi: host baru butuh lebih dari satu menit, RAM spoke, dan batas dua host."

Grafik lengkapnya (cadangan kalau waktu habis): `evidence/router/03-autoscale-graph.svg`.
Hentikan autoscaler dengan `Ctrl+C` setelah kembali ke 1 replica.

**Bukti:** salin `04-load.csv` dari PC kampus ke folder `$B`, lalu buat grafiknya:

```sh
python3 paas/router/graph.py $B/04-autoscale.csv $B/04-load.csv -o $B/04-grafik.svg
```

| Simpan | Membuktikan |
|---|---|
| `04-autoscale-log.txt` | kapan dan kenapa naik atau turun (`scale up to`, `scale down to`) |
| `04-load.csv` | request yang terjawab dan error per detik |
| `04-grafik.svg` | beban, replica, dan container host naik lalu turun (grafik D4) |
| `s04`, `s05`, `s06` ([Screenshot](#screenshot)) | host ikut bertambah dan berkurang |

Jam di PC kampus dan laptop hub harus sama, kalau tidak garis beban di grafik bergeser.

### Segmen 5: Laptop pull (5 menit)

*Part 1 dan Part 2. Laptop dicabut **saat segmen 3 atau 4**, jadi autoscaler dan
perekam bukti di bawah harus sudah jalan sebelum segmen 3.*

Yang harus tetap hidup adalah **SaaS**, jadi jalankan penjaganya untuk CloudNotes dengan login tenant
CloudNotes. Mulai **setelah** pipeline selesai deploy (segmen PaaS), karena dua-duanya mengubah replica:

```sh
export VDC_USER=<user tenant CloudNotes>
read -rsp "password: " VDC_PASS; export VDC_PASS; echo
python3 $P status cloudnotes | tee $B/05-sebelum.txt     # replica harus di 2 host berbeda
python3 $P autoscale cloudnotes --min 2 --max 6 --target 20 --allow-new-hosts \
  --csv $B/05-autoscale.csv | tee -i $B/05-autoscale-log.txt
```

*(PC kampus)* perekam: 5 request per detik selama 15 menit, mencatat apakah CloudNotes menjawab:

```sh
python3 paas/router/loadgen.py <url CloudNotes> --phases 900:5 --csv 05-load.csv
```

Nama aplikasinya bisa berbeda: lihat `python3 $P list`.

**Laptop dicabut:**

| Waktu | Yang terlihat | Di mana |
|---|---|---|
| langsung | halaman CloudNotes tetap terbuka; router melewati replica yang mati | browser PC kampus |
| ± 20 detik | spoke jadi `NotReady` | portal `admin` → **Nodes** |
| ± 30 detik | `replicas lost: ...`, lalu `replicas: adding ...` | terminal autoscaler |
| ± 2 menit | semua replica `ok` lagi, host baru di laptop lain | `python3 $P status cloudnotes` |

Kalau autoscaler tidak jalan, pulihkan dengan satu perintah:

```sh
python3 $P heal cloudnotes
```

> "Router langsung melewati replica yang mati, jadi aplikasi tetap menjawab. Setelah dua kali
> pengecekan gagal, replica yang hilang dihapus, host-nya dihapus, lalu dibuat ulang di laptop lain.
> Di latihan selesai dalam sekitar dua menit."

**Bukti:** di terminal 2, yang pertama **tepat saat kabel dicabut**, yang kedua setelah semua `ok`:

```sh
date | tee $B/05-waktu-dicabut.txt
```

```sh
{ date; python3 $P status cloudnotes
  sudo vdc-cluster/cluster.sh hubctl nodes
  sudo vdc-cluster/cluster.sh hubctl vms; } 2>&1 | tee $B/05-sesudah.txt
```

Salin juga `05-load.csv` dari PC kampus ke folder `$B`.

| Simpan | Membuktikan |
|---|---|
| `05-sebelum.txt`, `05-sesudah.txt` | replica pindah dari laptop yang dicabut ke laptop lain |
| `05-waktu-dicabut.txt`, `05-autoscale-log.txt` | kapan terdeteksi, kapan pulih, jadi lama pemulihannya (batas di PDF: 5 menit) |
| `05-load.csv` | CloudNotes tetap menjawab, dan berapa detik yang error (jamnya UTC, WIB dikurangi 7) |
| `s08`, `s09`, `s10` ([Screenshot](#screenshot)) | laptopnya benar hilang, aplikasinya tidak |

**Yang tidak dilindungi:** database. Kalau MariaDB CloudNotes ada di laptop yang dicabut, replica pulih
tapi datanya tidak bisa dibuka. Cek sebelum demo: container database ada di host apa, dan host itu di
node mana (`hubctl vms`). Tempat paling aman: node `hub`, karena hub tidak pernah dicabut.

**Laptop kembali** (bersama Role 1):

```sh
sudo vdc-cluster/cluster.sh hubctl nodes      # tunggu Ready
sudo provider/fix-tunnel-offload.sh
sudo provider/capacity/orphans.sh             # lihat dulu daftarnya
sudo provider/capacity/orphans.sh --apply | tee $B/05-kembali.txt    # hapus sisa VM di laptop itu
```

### Setelah demo

```sh
python3 $P delete demo                        # dengan login tenant demo
provider/capacity/scale-down.sh               # host kosong: lihat dulu
provider/capacity/scale-down.sh --apply       # lalu hapus
```

### Laporan

| Bagian laporan | Isi | Sumber |
|---|---|---|
| [ ] 2. Tabel karakteristik, baris *Rapid elasticity* | cara mencapainya di tiap layer, dan file buktinya | `evidence/capacity/`, `evidence/router/03-*` |
| [ ] 4. Elasticity | aturan scaling, grafik, apa yang membatasi | `paas/router/README.md`, bagian *Scaling rule* |
| [ ] 5. Laptop pull (bersama Role 1) | apa yang rusak, bagaimana ketahuan, cara pulih, berapa lama, apa yang akan diubah | `evidence/router/05-*`, `evidence/demo/` |
| [ ] 9. Halaman individu (1 halaman) | yang dibuat, yang salah, yang dipelajari | `provider/team-log.md` |

Tandai `[x]` setelah selesai. Tutup semua alamat IP sebelum masuk laporan (aturan 6).

---

## Screenshot

Output terminal **sudah tersimpan** oleh skrip dan `tee`, jadi tidak perlu di-screenshot. Yang perlu hanya
yang tampil di browser. Simpan di `evidence/demo/screenshots/` dengan nama di kolom pertama:

```sh
mkdir -p evidence/demo/screenshots
```

| File | Kapan | Ambil di mana | Yang harus terlihat | Membuktikan |
|---|---|---|---|---|
| `s01-nodes-ready.png` | D1 | portal `admin` → **Nodes** | semua spoke `Ready` | D1: semua laptop tergabung |
| `s02-dua-host-beda-laptop.png` | D2, setelah `capacity/01`, sebelum `03` | portal `admin` → **VM instances** | dua `ctr-...` dengan **Node** berbeda | `spread` memisahkan host |
| `s03-aplikasi-dari-kampus.png` | Siapkan aplikasi demo | browser PC kampus atau HP | halaman `demo` terbuka | D3: URL bisa dibuka dari luar cluster |
| `s04-sebelum-beban.png` | Segmen 4, sebelum load test | portal → **Container hosts** | 1 host | titik awal |
| `s05-saat-beban.png` | Segmen 4, sekitar 1,5 menit setelah beban naik | portal → **Container hosts** | 2 host `ready`, replica `demo-...` di keduanya | host bertambah |
| `s06-setelah-beban.png` | Segmen 4, setelah kembali 1 replica | portal → **Container hosts** | kembali 1 host | host kosong dihapus |
| `s07-grafik.png` | setelah `graph.py` | buka `04-grafik.svg` di browser | garis request, replica, dan host naik lalu turun | D4 |
| `s08-node-notready.png` | Segmen 5, sekitar 30 detik setelah dicabut | portal `admin` → **Nodes** | satu spoke `NotReady` | laptopnya benar hilang |
| `s09-saas-tetap-hidup.png` | Segmen 5, **saat spoke masih `NotReady`** | browser PC kampus atau HP | CloudNotes terbuka | D5: SaaS tetap menjawab |
| `s10-host-pindah.png` | Segmen 5, setelah pulih | portal `admin` → **VM instances** | `ctr-...` sekarang di **Node** lain | pulih di laptop lain |

- **Jam harus kelihatan** (jam di taskbar), terutama `s08`–`s10`, supaya cocok dengan `05-waktu-dicabut.txt`.
- **Paling mudah terlewat:** `s05`, `s08`, dan `s09`, karena hanya terlihat sebentar. Minta satu teman khusus
  mengambil screenshot.
- **Sebelum masuk laporan:** tutup alamat IP (`10.x`, `192.168.x`), termasuk di address bar, kolom IP, dan
  isi halaman `demo`. Ganti dengan `<lab-pc>` atau `<hub>`. Jangan sampai password terlihat.
- `s04`–`s07` bisa jadi cadangan kalau load test gagal saat demo.

**Untuk laporan:** Elasticity memakai `s05` dan `s07`; laptop pull memakai `s08`, `s09`, `s10`; baris *Rapid
elasticity* memakai `s07`.

---

## Bawa hasil ke laptopku

Di laptop hub, supaya bisa di-commit dari laptopku:

```sh
tar czf ~/bukti-role5.tgz evidence/placement evidence/capacity evidence/router evidence/demo
```

Di laptopku, dari folder repo: `tar xzf <lokasi>/bukti-role5.tgz`, lalu cek dengan `git status`.

---

## Pertanyaan yang mungkin muncul

| Pertanyaan | Jawaban singkat |
|---|---|
| Kenapa `spread`, bukan `binpack`? | Satu laptop mati hanya menghilangkan sebagian. Kekurangannya: RAM kosong terpecah, jadi VM besar lebih sulit masuk |
| Kenapa maksimal 2 host? | Kuota default tenant 2048 MB, pas untuk dua host 1024 MB. Untuk menambah, kuota juga harus dinaikkan |
| Bagaimana aturan scaling-nya? | replica = request per detik ÷ 20, dibulatkan ke atas, di antara `--min` dan `--max` |
| Replica selalu di laptop berbeda? | Disebar dulu ke host berbeda; kalau jumlah host sudah maksimal, berbagi host |
| Bagaimana tahu laptopnya mati, bukan cuma lambat? | VM host tidak `running` atau port tidak menjawab, dicek dua putaran dan diulang 3 detik kemudian |
| Kalau router yang mati? | Aplikasi berhenti sampai `heal` membuat router baru di port yang sama, jadi URL tidak berubah |
| Kalau hub mati? | Seluruh cluster terganggu. Itu titik lemah utama kami, dan karena itu hub tidak pernah dicabut |

---

## Masalah yang mungkin muncul

| Gejala | Solusi |
|---|---|
| `Run 'docker run --help'` saat membuat replica | container lama masih memakai nama atau port itu, karena dihapus saat host-nya mati. Pindahkan isi host itu, lalu hapus host-nya di portal |
| `ssh: ... No route to host` | container host mati: **Start** di portal, tunggu 30 detik |
| `pass --allow-new-hosts` | host yang ada sudah penuh: tambahkan `--allow-new-hosts` |
| `most hosts allowed (2)` | hapus host kosong: `scale-down.sh --apply` |
| `guest ctr-... already exists` | sisa VM di laptop yang pernah dicabut: `sudo provider/capacity/orphans.sh --apply` |
| Jumlah host tidak bertambah saat load test | tenantnya sudah punya 2 host; pakai tenant kosong (lihat [Siapkan aplikasi demo](#siapkan-aplikasi-demo)) |
| `demo exists` | sisa percobaan: `python3 $P delete demo`, lalu ulangi |
| Image tidak selesai di-download di spoke | `sudo provider/fix-tunnel-offload.sh` |
| `login ... failed` | `VDC_USER` atau `VDC_PASS` salah, atau belum di-`export` di terminal itu |
