# ساخت سریع نود Hetzner → Pasarguard

اسکریپت `create-node.sh` بدون نیاز به Cursor/AI یک سرور در Hetzner می‌سازد، `pg-node` + `pg-node-service` را نصب می‌کند و نود را به پنل Pasarguard وصل می‌کند.

## پیش‌نیاز

روی لپ‌تاپ/سیستمی که اسکریپت را اجرا می‌کنید:

- `bash`, `curl`, `jq`, `ssh`, `ssh-keygen`, `openssl`
- توکن Hetzner Cloud
- یوزر/پسورد پنل Pasarguard

## نصب اولیه (یک‌بار)

```bash
cd scripts/hetzner-pg-node
cp config.env.example config.env
chmod 600 config.env
nano config.env   # توکن هتزنر + آدرس/یوزر/پسورد پنل را پر کنید
chmod +x create-node.sh
```

`config.env` را commit نکنید (در `.gitignore` است).

## اجرا

```bash
# آلمان، ارزان‌ترین x86 (پیش‌فرض: fsn1 / cx23)
./create-node.sh --name de-new

# فنلاند ARM
./create-node.sh --name fi-arm --location hel1 --type cax11

# آمریکا + اگر نصب شکست خورد سرور پاک شود
./create-node.sh --name us-ash --location ash --type cx23 --delete-on-fail

# فقط نمایش پلن (سرور ساخته نمی‌شود)
./create-node.sh --name test --dry-run
```

## چه کارهایی انجام می‌دهد؟

1. سرور Ubuntu 24.04 در Hetzner می‌سازد (با SSH key موقت + پسورد root)
2. نصب غیرتعاملی:
   - `pg-node -y install --self-signed --install-service ...`
   - پورت‌ها: `62050` (gRPC) و `62051` (node-serviced)
3. سرتیفیکت و API key را از سرور می‌خواند
4. با API پنل (`POST /api/node`) نود را ثبت می‌کند
5. تا `status=connected` صبر می‌کند (مگر `--no-wait-connected`)

## نکات مهم

| موضوع | توضیح |
|--------|--------|
| Core | پیش‌فرض `PG_CORE_CONFIG_ID=12` (همان هسته X-ray پنل sun) |
| پورت تکراری | اگر روی پنل محمد/نود دیگر `62050` گیر است، با `--service-port` / `--api-port` عوض کنید |
| ARM | برای `cax*` اسکریپت خودکار image معماری `arm` می‌گیرد |
| هزینه | پیش‌فرض `cx23` حدود ماهانه ارزان‌ترین رده x86 است |
| خروجی | IP، Node ID، root password و API key چاپ می‌شود — پسورد را ذخیره کنید |

## مثال `config.env`

```bash
HETZNER_TOKEN="..."
PG_URL="https://sun.sonamii.com"
PG_USER="sonami"
PG_PASS="..."
PG_CORE_CONFIG_ID="12"
LOCATION="fsn1"
SERVER_TYPE="cx23"
```
