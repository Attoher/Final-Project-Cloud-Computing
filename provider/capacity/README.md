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

**Isi:** [1 Cek](#1-cek-cluster-hidup) · [2 Siapkan](#2-siapkan-aplikasi-demo) ·
[3 Placement](#3-placement-30-detik-di-segmen-provider) · [4 Elasticity](#4-elasticity-5-menit) ·
[5 Laptop pull](#5-laptop-pull-5-menit) · [6 Beres-beres](#6-setelah-demo) ·
[7 Tes dan evidence](#7-tes-dan-evidence) · [8 Pertanyaan](#8-pertanyaan-yang-mungkin-muncul) ·
[9 Masalah](#9-masalah-yang-mungkin-muncul)

---

## 1. Cek cluster hidup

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

## 2. Siapkan aplikasi demo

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
   diteruskan untuk perangkat lain), jadi jangan dikira rusak: pakai alamat di baris `router`. Siapkan juga folder repo di PC itu untuk `loadgen.py` (cukup Python 3).

Siapkan tiga jendela: **terminal 1** autoscaler, **terminal 2** perintah lain (ulangi nomor 2 di sana),
dan portal sebagai `admin`.

---

## 3. Placement (30 detik, di segmen provider)

```sh
sudo vdc-cluster/cluster.sh sched list        # policy spread, mode active
sudo vdc-cluster/cluster.sh hubctl vms        # kolom NODE: container host tersebar
sudo vdc-cluster/cluster.sh hubctl place --mem 1024 --explain    # node mana yang dipilih, dan kenapa
```

> "Saya memegang capacity and placement. Kami memakai policy `spread`: container host baru ditaruh di
> laptop dengan RAM kosong terbanyak, supaya satu laptop mati tidak mematikan semuanya. Batasnya dua
> host per tenant, pas dengan kuota default."

---

## 4. Elasticity (5 menit)

**Terminal 1**, autoscaler:

```sh
python3 $P autoscale demo --min 1 --max 8 --target 20 --interval 5 --down-after 2 \
  --keep-hosts 0 --allow-new-hosts
```

*(PC kampus)* load test, 20 detik pelan, 2 menit ramai, 20 detik pelan:

```sh
python3 paas/router/loadgen.py http://<lab-pc>:47101/ --phases 20:10,120:150,20:10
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

---

## 5. Laptop pull (5 menit)

Yang harus tetap hidup adalah **SaaS**, jadi jalankan penjaganya untuk CloudNotes dengan login tenant
CloudNotes. Mulai **setelah** pipeline selesai deploy (segmen PaaS), karena dua-duanya mengubah replica:

```sh
export VDC_USER=<user tenant CloudNotes>
read -rsp "password: " VDC_PASS; export VDC_PASS; echo
python3 $P status cloudnotes                  # catat host tiap replica; harus di 2 host berbeda
python3 $P autoscale cloudnotes --min 2 --max 6 --target 20 --allow-new-hosts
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

**Yang tidak dilindungi:** database. Kalau MariaDB CloudNotes ada di laptop yang dicabut, replica pulih
tapi datanya tidak bisa dibuka. Cek sebelum demo: container database ada di host apa, dan host itu di
node mana (`hubctl vms`). Tempat paling aman: node `hub`, karena hub tidak pernah dicabut.

**Laptop kembali** (bersama Role 1):

```sh
sudo vdc-cluster/cluster.sh hubctl nodes      # tunggu Ready
sudo provider/fix-tunnel-offload.sh
sudo provider/capacity/orphans.sh             # lihat dulu daftarnya
sudo provider/capacity/orphans.sh --apply     # hapus sisa VM di laptop itu
```

---

## 6. Setelah demo

```sh
python3 $P delete demo                        # dengan login tenant demo
provider/capacity/scale-down.sh               # host kosong: lihat dulu
provider/capacity/scale-down.sh --apply       # lalu hapus
```

---

## 7. Tes dan evidence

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

## 8. Pertanyaan yang mungkin muncul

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

## 9. Masalah yang mungkin muncul

| Gejala | Solusi |
|---|---|
| `Run 'docker run --help'` saat membuat replica | container lama masih memakai nama atau port itu, karena dihapus saat host-nya mati. Pindahkan isi host itu, lalu hapus host-nya di portal |
| `ssh: ... No route to host` | container host mati: **Start** di portal, tunggu 30 detik |
| `pass --allow-new-hosts` | host yang ada sudah penuh: tambahkan `--allow-new-hosts` |
| `most hosts allowed (2)` | hapus host kosong: `scale-down.sh --apply` |
| `guest ctr-... already exists` | sisa VM di laptop yang pernah dicabut: `sudo provider/capacity/orphans.sh --apply` |
| Jumlah host tidak bertambah saat load test | tenantnya sudah punya 2 host; pakai tenant kosong (langkah 2) |
| `demo exists` | sisa percobaan: `python3 $P delete demo`, lalu ulangi |
| Image tidak selesai di-download di spoke | `sudo provider/fix-tunnel-offload.sh` |
| `login ... failed` | `VDC_USER` atau `VDC_PASS` salah, atau belum di-`export` di terminal itu |
