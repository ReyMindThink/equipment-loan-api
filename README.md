# Equipment Loan API — AWS Serverless (Track C)

Tugas Individu **AWS Cloud Computing — Week 12: Design & AWS Setup**
Mahasiswa: Rasyid Rayhan Novandy · AWS Academy (Learner Lab / Sandbox) · Region `us-east-1`

REST API untuk mencatat **peminjaman alat laboratorium** (osiloskop, mikrokontroler, laptop, dsb.)
dengan **Lambda Function URL + DynamoDB**, diprovisikan penuh lewat CloudFormation.

> Catatan desain: rancangan awal memakai API Gateway, tetapi deploy di akun sandbox gagal dua kali dengan `AccessDenied apigateway:POST` (untuk role pengguna `voclabs` dan untuk `LabRole`). Titik masuk diganti Lambda Function URL, dan pengecekan API key dipindah ke dalam fungsi. Bukti kegagalan ada di `evidence/00_apigateway_denied.txt`.

![Architecture](docs/architecture.png)

## 1. Use case & keputusan desain

| Aspek | Keputusan | Alasan singkat |
|---|---|---|
| Use case | Peminjaman alat (equipment loans) | Satu entitas jelas, siklus hidup sederhana (BORROWED → RETURNED) |
| Track | **C — Serverless** | Biaya idle ≈ 0, aman untuk kredit lab yang tidak bisa di-reset |
| Data store | DynamoDB on-demand | Tanpa server database yang harus dimatikan; akses by-key |
| Entry point | Lambda Function URL | API Gateway ditolak di sandbox (`apigateway:POST`) |
| Auth | API key dicek di Lambda | Cukup untuk lingkup lab; Cognito/JWT = pengembangan lanjutan |
| IAM | `LabRole` (bawaan lab) | Sandbox melarang `iam:CreateRole`; policy target ada di `iam/` |
| IaC | CloudFormation (`template.yaml`) | Reproducible, bisa dihapus bersih dengan satu perintah |

Detail lengkap ada di `docs/design-brief.pdf`.

## 2. Entitas `Loan`

| Atribut | Tipe | Keterangan |
|---|---|---|
| `loan_id` | String (UUID v4) | Partition key, dibuat server |
| `equipment_name` | String 1–100 | Wajib |
| `borrower_name` | String 1–100 | Wajib |
| `due_date` | String `YYYY-MM-DD` | Wajib, tidak boleh di masa lalu saat dibuat |
| `status` | `BORROWED` \| `RETURNED` | Default `BORROWED` |
| `notes` | String ≤ 500 | Opsional |
| `borrowed_at`, `created_at`, `updated_at`, `returned_at` | ISO-8601 UTC | Diisi server |

## 3. Endpoint

| Operasi | Method & path | Sukses | Error |
|---|---|---|---|
| Create | `POST /loans` | `201` + item | `400` validasi |
| Read (satu) | `GET /loans/{loan_id}` | `200` | `400` id tidak valid, `404` |
| Read (daftar, tambahan) | `GET /loans?status=&limit=` | `200` | `400` |
| Update | `PUT /loans/{loan_id}` | `200` + item baru | `400`, `404` |
| Delete | `DELETE /loans/{loan_id}` | `200` | `400`, `404` |

Semua request wajib header `x-api-key`. Tanpa key atau key salah → `403 Forbidden` dari fungsi Lambda.

Contoh:

```bash
curl -X POST "$API_URL/loans" -H "x-api-key: $API_KEY" -H "Content-Type: application/json" \
  -d '{"equipment_name":"Oscilloscope Rigol DS1054Z","borrower_name":"Rasyid","due_date":"2026-12-10"}'
```

## 4. Prasyarat

- Akun **AWS Academy** dengan lab yang sudah *Start* (indikator hijau).
- **AWS CloudShell** (ikon `>_` di console) — sudah berisi AWS CLI, `jq`, `git`, `curl`. Tidak perlu install apa pun.
- Untuk uji lokal (opsional): Python 3.12, `pip install -r requirements-dev.txt`.

## 5. Deployment plan (urutan eksekusi)

```bash
# Di AWS CloudShell (region us-east-1)
git clone https://github.com/ReyMindThink/equipment-loan-api.git
cd equipment-loan-api

./scripts/deploy.sh              # package + deploy stack, simpan API_URL/API_KEY ke .env.deploy
./scripts/connectivity_check.sh  # bukti konektivitas AWS (identity, resource, 403 tanpa key, 200 dengan key)
./scripts/smoke_test.sh          # uji CRUD end-to-end (PASS/FAIL per langkah)
./scripts/teardown.sh            # SELESAI? hapus semua resource (hemat kredit)
```

Yang dilakukan `deploy.sh`: (1) cek kredensial, (2) buat bucket S3 artefak, (3) validasi & package template,
(4) `cloudformation deploy` dengan `LabRole` sebagai service role dan execution role Lambda (API key acak dibuat di sini),
(5) simpan URL + API key ke `.env.deploy` (di-`.gitignore`, **jangan commit**).

## 6. Pengujian

```bash
pip install -r requirements-dev.txt
pytest -q                                  # 27 unit test (DynamoDB dimock dengan moto)
cfn-lint --ignore-checks W3002 -- template.yaml   # lint template (W3002 normal: diselesaikan oleh `package`)
```

Smoke test terhadap AWS: `scripts/smoke_test.sh` (lihat bagian 5). Hasil nyata disimpan di `evidence/`.

## 7. Kontrol biaya (kredit Learner Lab tidak bisa di-reset)

- DynamoDB `PAY_PER_REQUEST` dan Lambda 128 MB → biaya idle nol; seluruh uji coba ≪ 1 USD.
- Tidak ada NAT Gateway, EC2, RDS, atau Load Balancer.
- Retensi CloudWatch Logs 7 hari. Tanpa API Gateway tidak ada throttling bawaan (lihat keterbatasan).
- `teardown.sh` menghapus stack + bucket setelah bukti dikumpulkan.

## 8. Catatan keamanan

- **In transit**: HTTPS (Function URL) dan TLS (boto3 → DynamoDB).
- **AuthN**: API key acak 128-bit dicek di dalam Lambda (constant-time, fail closed). API key bukan identitas pengguna dan tersimpan sebagai environment variable — untuk produksi gunakan Secrets Manager dan Cognito/JWT authorizer.
- **Input**: allow-list field, validasi tipe/panjang/tanggal, validasi UUID, penolakan field tak dikenal (mencegah mass assignment).
- **Integritas data**: `ConditionExpression` pada PUT/DELETE → tidak ada "item hantu" dan tidak ada race check-then-act.
- **IAM**: Lambda memakai `LabRole` (batasan lab). Policy least-privilege target: `iam/least-privilege-policy.json`.
- **Jaringan**: tanpa VPC by design (tidak ada server/port untuk dikelola, tanpa biaya NAT). Jika Lambda dipindah ke VPC, tambahkan *Gateway VPC Endpoint* untuk DynamoDB.
- **Rahasia**: API key tidak pernah di-commit; `.env.deploy` di-`.gitignore`.

## 9. Keterbatasan yang diketahui & pengembangan lanjutan

- `GET /loans` memakai `Scan` (cukup untuk ratusan item) → produksi: GSI pada `status` + `due_date`.
- Belum ada autentikasi per-pengguna dan belum ada aturan "satu alat tidak boleh dipinjam ganda" (perlu entitas `Equipment` kedua).
- Tanpa API Gateway, tidak ada usage plan/throttling bawaan; mitigasi di produksi: API Gateway + WAF atau batas concurrency.

## 10. Struktur repositori

```
├── template.yaml            # IaC: DynamoDB, Lambda, Function URL, log group
├── src/app.py               # Lambda handler (routing, validasi, CRUD)
├── tests/test_app.py        # 27 unit test (moto)
├── scripts/                 # deploy, connectivity_check, smoke_test, teardown
├── iam/                     # policy least-privilege (referensi)
├── docs/                    # diagram arsitektur + design brief
└── evidence/                # screenshot & output pengujian AWS
```
