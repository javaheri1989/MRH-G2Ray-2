# ساخت سریع نود Hetzner → Pasarguard

اسکریپت‌های این پوشه بدون نیاز به Cursor/AI نود Pasarguard را نصب و به پنل وصل می‌کنند.

## نصب روی سرور نود آماده (پیشنهادی)

اگر سرور را خودت ساخته‌ای و با SSH داخل همان سرور (root) هستی، فقط این را بزن:

```bash
curl -fsSL http://65.109.211.114:9876/join.sh | bash -s -- --name de-new
```

این دستور:
- `pg-node` را با `-y` نصب می‌کند
- `pg-node-service` را هم نصب می‌کند
- نود را خودکار به پنل `sun` ثبت می‌کند

اسم نود را عوض کن، مثلاً `--name germany2`.

## ساخت کامل از صفر (از سرور پنل)

روی سرور مرکزی پنل:

```bash
pg-new-node --name de-new --location fsn1 --type cx23
```

## اجرای دستی از ریپو

```bash
cd scripts/hetzner-pg-node
cp config.env.example config.env
chmod 600 config.env
nano config.env
chmod +x create-node.sh install-and-join.sh

./create-node.sh --name de-new
./create-node.sh --name fi-arm --location hel1 --type cax11
./create-node.sh --name test --dry-run
```

`config.env` را commit نکنید (در `.gitignore` است).

## نکات

| موضوع | توضیح |
|--------|--------|
| Core | پیش‌فرض `12` (هسته X-ray پنل sun) |
| پورت‌ها | `62050` گرادیانت نود، `62051` سرویس آپدیت |
| ARM | برای `cax*` ایمیج arm خودکار انتخاب می‌شود |
| خروجی | IP / Node ID / وضعیت connected چاپ می‌شود |
