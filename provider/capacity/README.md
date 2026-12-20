# Role 5 + PaaS router: langkah cepat demo (Part 1 dan Part 2)

Checklist untuk dijalankan di hari demo dan saat latihan. Ikuti dari atas ke bawah. Persiapan
sekitar 10 menit, bagian demo sekitar 10 menit. Penjelasan lengkap:
[`runbook-capacity.md`](../runbook-capacity.md), [`placement.md`](../placement.md) (Part 1) dan
[`paas/router/README.md`](../../paas/router/README.md) (Part 2).

**Semua perintah dijalankan di laptop hub**, dari folder repo, kecuali yang ditandai
*(PC kampus)*.

| Siapa | Tugasnya |
|---|---|
| Kamu (Role 5, PaaS router) | menjalankan perintah, menjelaskan elasticity dan laptop pull |
| Pemilik hub (Role 1) | memberi akses ke laptop hub, mengurus node yang hilang dan kembali |
| Pemilik PaaS/SaaS | memastikan CloudNotes berjalan di belakang router |

**Bagianmu di demo: segmen 1, 4, dan 5** (nomornya sama dengan PDF). Huruf A–F bukan segmen, hanya
persiapan dan catatan.

**Isi:** [A Cek](#a-cek-cluster-hidup) · [B Siapkan](#b-siapkan-aplikasi-demo) ·
[**Segmen 1** Placement](#segmen-1-placement-30-detik) · [**Segmen 4** Elasticity](#segmen-4-elasticity-5-menit) ·
[**Segmen 5** Laptop pull](#segmen-5-laptop-pull-5-menit) · [C Beres-beres](#c-setelah-demo) ·
[D Tes dan evidence](#d-tes-dan-evidence) · [E Pertanyaan](#e-pertanyaan-yang-mungkin-muncul) ·
[F Masalah](#f-masalah-yang-mungkin-muncul)

---

## A. Cek cluster hidup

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

---

## B. Siapkan aplikasi demo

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

---

## Segmen 1: Placement (30 detik)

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
| screenshot portal `admin`: daftar VM dengan kolom **Node** | container host ada di laptop yang berbeda |

---

## Segmen 4: Elasticity (5 menit)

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
| screenshot **Container hosts** saat ada 2 host, lalu saat kembali 1 | host ikut bertambah dan berkurang |

Jam di PC kampus dan laptop hub harus sama, kalau tidak garis beban di grafik bergeser.

---

## Segmen 5: Laptop pull (5 menit)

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
| screenshot **Nodes** saat `NotReady`, dan CloudNotes masih terbuka | laptopnya benar hilang, aplikasinya tidak |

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

---

## C. Setelah demo

```sh
python3 $P delete demo                        # dengan login tenant demo
provider/capacity/scale-down.sh               # host kosong: lihat dulu
provider/capacity/scale-down.sh --apply       # lalu hapus
```

---

## D. Tes dan evidence

Tiap file di `evidence/` dibuat oleh skrip dengan nama yang sama. Jalankan satu per satu; lanjut hanya
kalau akhirnya `OK`. Skrip memakai tenant `tenant-a` dan **menghapus semua sisa VM (orphan) di semua
spoke**, jadi cek dulu daftar `orphans.sh` bersama tim.

| Skrip | Lama | Membuktikan |
|---|---|---|
| `sudo provider/tests/placement/04-active-after.sh` | < 1 menit | `spread` yang menempatkan VM |
| `sudo provider/tests/capacity/01-scale-up-second-host.sh` | 2 menit | host kedua dibuat otomatis |
| `sudo provider/tests/capacity/02-limit-max-hosts.sh` | < 1 menit | host ketiga ditolak |
| `sudo provider/tests/capacity/03-scale-down.sh` | 1 menit | host kosong dihapus, yang terisi tidak |
| `sudo provider/tests/capacity/04-lost-laptop.sh` | 4 menit | kapasitas pulih setelah laptop hilang |
| `sudo paas/router/tests/01-create-and-route.sh` | 2 menit | router membagi request |
| `sudo paas/router/tests/02-rate-and-scale.sh` | 2 menit | scaling manual tanpa error |
| `sudo paas/router/tests/03-autoscale.sh` | 12 menit | grafik naik dan turun (D4) |
| `sudo paas/router/tests/04-rolling-update.sh` | 4 menit | update tanpa error; image rusak ditolak |
| `sudo paas/router/tests/05-laptop-pull.sh` | 5 menit | aplikasi pulih setelah laptop hilang |

Di cluster beberapa laptop, `04-lost-laptop.sh` dan `05-laptop-pull.sh` meminta seseorang mencabut kabel
laptop tertentu, lalu menekan Enter. Kalau folder kit hub bukan `vdc-cluster/` di repo ini, tulis
`sudo VDC_KIT=<folder kit> ...`.

Screenshot untuk laporan: kolom **Node** di portal (host di laptop berbeda), **Container hosts** saat
jumlahnya 2, `status` setelah pulih, dan grafik 03. Tutup semua alamat IP (aturan 6).

---

## E. Pertanyaan yang mungkin muncul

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

## F. Masalah yang mungkin muncul

| Gejala | Solusi |
|---|---|
| `Run 'docker run --help'` saat membuat replica | container lama masih memakai nama atau port itu, karena dihapus saat host-nya mati. Pindahkan isi host itu, lalu hapus host-nya di portal |
| `ssh: ... No route to host` | container host mati: **Start** di portal, tunggu 30 detik |
| `pass --allow-new-hosts` | host yang ada sudah penuh: tambahkan `--allow-new-hosts` |
| `most hosts allowed (2)` | hapus host kosong: `scale-down.sh --apply` |
| `guest ctr-... already exists` | sisa VM di laptop yang pernah dicabut: `sudo provider/capacity/orphans.sh --apply` |
| Jumlah host tidak bertambah saat load test | tenantnya sudah punya 2 host; pakai tenant kosong (bagian B) |
| `demo exists` | sisa percobaan: `python3 $P delete demo`, lalu ulangi |
| Image tidak selesai di-download di spoke | `sudo provider/fix-tunnel-offload.sh` |
| `login ... failed` | `VDC_USER` atau `VDC_PASS` salah, atau belum di-`export` di terminal itu |
