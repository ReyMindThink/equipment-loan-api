# Equipment Loan API

Tugas individu AWS Cloud Computing, Week 12 (Design & AWS Setup), Track C (Serverless).
Rasyid Rayhan Novandy, Teknologi Informasi UGM.

API sederhana untuk mencatat peminjaman alat laboratorium. Dibuat dengan AWS Lambda, Lambda Function URL, dan DynamoDB di AWS Academy Learner Lab (us-east-1). Semua resource dibuat lewat satu template CloudFormation.

![Arsitektur](docs/architecture.png)

Awalnya saya merencanakan API Gateway di depan Lambda. Saat deploy ke sandbox, API Gateway ditolak (`AccessDenied apigateway:POST`) baik untuk role `voclabs` maupun `LabRole`. Karena itu saya memakai Lambda Function URL, dan pengecekan API key saya pindahkan ke dalam fungsi Lambda.

## Entitas dan endpoint

Satu entitas, `Loan`:

- `loan_id`: UUID, dibuat oleh server (partition key)
- `equipment_name`, `borrower_name`: teks 1-100 karakter, wajib
- `due_date`: tanggal `YYYY-MM-DD`, wajib
- `status`: `BORROWED` atau `RETURNED`
- `notes`: teks sampai 500 karakter, opsional
- `borrowed_at`, `created_at`, `updated_at`, `returned_at`: diisi server

| Operasi | Request | Hasil |
|---|---|---|
| Create | `POST /loans` | 201 |
| Read | `GET /loans/{loan_id}` dan `GET /loans` (opsi `?status=`, `?limit=`) | 200, 404 jika tidak ada |
| Update | `PUT /loans/{loan_id}` | 200, 404 jika tidak ada |
| Delete | `DELETE /loans/{loan_id}` | 200, 404 jika tidak ada |

Setiap request harus membawa header `x-api-key`. Tanpa key atau dengan key salah, API membalas 403. Input yang tidak valid dibalas 400.

## Layanan AWS yang dipakai

| Layanan | Fungsi |
|---|---|
| Lambda (Python 3.12, 128 MB, timeout 10 s) | menjalankan validasi dan logika CRUD |
| Lambda Function URL | endpoint HTTPS publik, `AuthType NONE` (API key dicek di dalam fungsi) |
| DynamoDB (on-demand, key `loan_id`) | penyimpanan data peminjaman |
| CloudWatch Logs (retensi 7 hari) | log request dan error |
| CloudFormation dan S3 | deploy lewat template, S3 hanya untuk paket kode |
| IAM `LabRole` | role eksekusi Lambda dan role layanan CloudFormation |

## Cara deploy

Dijalankan di AWS CloudShell (region us-east-1) setelah lab di-start:

```bash
git clone https://github.com/ReyMindThink/equipment-loan-api.git
cd equipment-loan-api
./scripts/deploy.sh
```

`deploy.sh` membuat bucket S3 untuk kode, mem-package template, lalu men-deploy stack `equipment-loan-stack` dengan `LabRole` sebagai role. API key dibuat acak dan disimpan di `.env.deploy` bersama URL API. File itu ada di `.gitignore`, jadi tidak ikut ter-commit.

## Cara uji

Uji lokal (DynamoDB dimock dengan moto):

```bash
pip install -r requirements-dev.txt
pytest -q
cfn-lint --ignore-checks W3002 -- template.yaml
```

Uji ke AWS, setelah deploy (semua dijalankan di CloudShell dari folder repo):

| Script | Yang diuji |
|---|---|
| `connectivity_check.sh` | identitas akun, stack, tabel, fungsi, Function URL, 403 tanpa key, 200 dengan key |
| `smoke_test.sh` | CRUD lengkap, tiap langkah PASS atau FAIL |
| `security_test.sh` | autentikasi, validasi input dan percobaan injeksi, HTTPS, rahasia tidak ada di repo |
| `persistence_test.sh` | data tetap ada di DynamoDB dan bisa dibaca setelah Lambda dibuat ulang (cold start) |
| `failure_recovery_test.sh` | Lambda diarahkan ke tabel yang tidak ada: API gagal dengan aman (500 umum, error tercatat di CloudWatch), lalu pulih setelah konfigurasi dikembalikan |
| `backup_restore_test.sh` | backup tabel ke S3, hapus satu data, restore dari backup lewat `aws lambda invoke`. Sandbox menolak `dynamodb:CreateBackup` dan semua penulisan langsung ke tabel dari CLI, jadi backup dibuat dari hasil Scan dan penulisan dilakukan oleh Lambda |
| `collect_evidence.sh` | menjalankan semua uji di atas berurutan dan menyimpan lognya di `evidence/` (API key, account id, dan email sesi disamarkan) |

Contoh pemanggilan:

```bash
source .env.deploy
curl -X POST "$API_URL/loans" -H "x-api-key: $API_KEY" -H "Content-Type: application/json" \
  -d '{"equipment_name":"Arduino Uno R3","borrower_name":"Rasyid","due_date":"2026-12-10"}'
```

## Cleanup

```bash
./scripts/teardown.sh
```

Script ini menghapus stack (Lambda, Function URL, tabel, log group), mengosongkan dan menghapus bucket S3, lalu menghapus `.env.deploy`. Untuk memastikan tidak ada yang tersisa:

```bash
aws cloudformation describe-stacks --stack-name equipment-loan-stack   # harus error "does not exist"
aws dynamodb list-tables                                               # tidak ada EquipmentLoans
aws s3 ls | grep equipment-loan                                        # kosong
```

Kalau `backup_restore_test.sh` dijalankan dengan `KEEP=1`, file backup di `s3://<bucket>/backups/` ikut terhapus saat bucket dihapus oleh `teardown.sh`.

## Keamanan dan keterbatasan

- Lambda memakai `LabRole` karena sandbox tidak mengizinkan membuat role baru. Izin `LabRole` lebih luas dari yang dibutuhkan. Policy yang seharusnya dipakai ada di `iam/least-privilege-policy.json`.
- Tidak ada VPC. Lambda dan DynamoDB adalah layanan terkelola, jadi tidak ada server atau port yang harus diamankan.
- API key disimpan sebagai environment variable Lambda dan bukan identitas pengguna. Untuk produksi, ini perlu diganti dengan Secrets Manager dan Cognito.
- Tanpa API Gateway tidak ada throttling bawaan.
- Fungsi punya jalur pemeliharaan `{"action": "restore"}` untuk mengembalikan data dari backup. Jalur ini hanya bisa dipanggil lewat `aws lambda invoke` (butuh kredensial IAM). Request dari Function URL selalu membawa `requestContext`, jadi tidak bisa mencapainya, dan ada unit test untuk itu.
- `GET /loans` memakai Scan. Ini cukup untuk data kecil, dan untuk data besar perlu index pada `status`.

## Struktur

- `template.yaml`: template CloudFormation (DynamoDB, Lambda, Function URL, log group)
- `src/app.py`: kode Lambda
- `tests/`: unit test
- `scripts/`: deploy, uji (konektivitas, CRUD, keamanan, persistensi, failure/recovery, backup), dan teardown
- `iam/`: policy least-privilege sebagai referensi
- `docs/`: diagram arsitektur dan design brief
