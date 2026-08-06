# Port Forward Manager

اسکریپت مدیریت فورواردینگ پورت روی لینوکس با `iptables` (DNAT + MASQUERADE)، با منوی تعاملی، پشتیبانی از رنج/لیست/ترکیبی پورت، و پایداری کامل بعد از ریبوت (systemd + cron + netfilter-persistent).

## ویژگی‌ها

- منوی تعاملی ساده: اضافه کردن، حذف، نمایش، ری‌اپلای، وضعیت، ست‌آپ کرون
- پشتیبانی از پورت به‌صورت تکی (`443`)، لیست (`443,8443,4029`)، رنج (`100-200`) و ترکیبی (`100-200,443,2096`)
- انتخاب پروتکل: `tcp` / `udp` / هر دو
- نصب خودکار پیش‌نیازها (`iptables`, `iptables-persistent`, `netfilter-persistent`, `cron`) بدون هیچ پرامپت تعاملی
- ذخیره‌سازی قوانین با `iptables-save` + سرویس systemd اختصاصی برای بازگردانی بعد از بوت
- گزینه‌ی Reapply برای بازسازی سریع قوانین در صورت پریدن بعد ریبوت
- گزینه‌ی نصب خودکار cron job (`@reboot`) برای اطمینان مضاعف از پایداری
- تشخیص وضعیت (`ip_forward`, بک‌اند iptables-nft/legacy, وضعیت ufw, وضعیت سرویس‌ها)

## نصب و اجرا (یک خطی)



```bash
bash <(curl -Ls https://raw.githubusercontent.com/terminatoooor/easy-forward/main/port-forward.sh)
```

با اجرای این دستور:
1. پیش‌نیازها (iptables, iptables-persistent, netfilter-persistent, cron) خودکار نصب می‌شن.
2. سرویس systemd برای بازگردانی قوانین بعد از ریبوت نصب و فعال می‌شه.
3. منوی تعاملی باز می‌شه.

## نصب دستی (اگه نمی‌خوای پایپ به bash بدی)

## منوی تعاملی

```
1) Add forward                          افزودن فورواردر جدید
2) Delete forward                       حذف فورواردر
3) List existing forwards               نمایش فورواردرهای موجود
4) Reapply all forwards                 اعمال دوباره‌ی همه قوانین (رفع مشکل بعد ریبوت)
5) Show status / diagnostics            نمایش وضعیت و عیب‌یابی
6) Setup auto-reapply on boot (cron)    نصب خودکار کرون‌جاب برای اطمینان بعد از بوت
0) Exit                                 خروج
```

### افزودن فورواردر
آی‌پی مقصد، پورت‌ها (تکی/رنج/ترکیبی) و پروتکل (tcp/udp/both) رو به‌صورت مرحله‌به‌مرحله می‌پرسه.

### حذف فورواردر
لیست فورواردهای موجود رو به این شکل نشون می‌ده و با شماره حذف می‌کنه:

```
1) 10.1.1.1        -> 1020,2020,400-600           [tcp]
2) 10.2.2.2        -> 3040-5600                   [tcp+udp]
```

## استفاده‌ی غیرتعاملی (اسکریپتی)

```bash
sudo ./port-forward.sh add 10.0.0.5 100-200,443,2096 both
sudo ./port-forward.sh del 2
sudo ./port-forward.sh list
sudo ./port-forward.sh reapply
sudo ./port-forward.sh status
sudo ./port-forward.sh setup-cron
```

## پایداری بعد از ریبوت

سه لایه برای اینکه قوانین بعد از ریبوت نپرن:

1. `iptables-save` بعد از هر تغییر در `/etc/iptables/rules.v4` ذخیره می‌شه.
2. سرویس systemd اختصاصی (`port-forward-restore.service`) که بعد از `network-pre.target`, `ufw.service` و `netfilter-persistent.service` اجرا می‌شه و فایل بالا رو ری‌استور می‌کنه.
3. یه cron job اختیاری (`@reboot`) که با گزینه‌ی ۶ منو یا دستور `setup-cron` نصب می‌شه و دستور `reapply` رو مستقیم از روی دیتابیس داخلی دوباره اجرا می‌کنه — این لایه مستقل از فایل سیوشده عمل می‌کنه، پس حتی اگه ری‌استور systemd به هر دلیلی کار نکنه بازم قوانین برمی‌گردن.

اگه بعد ریبوت باز مشکلی دیدی:

```bash
sudo ./port-forward.sh status     # تشخیص علت (ufw، بک‌اند nft/legacy، وضعیت سرویس‌ها)
sudo ./port-forward.sh reapply    # بازسازی فوری قوانین
```

## دیتابیس داخلی

فورواردهای ثبت‌شده در `/etc/port-forward/forwards.db` نگه‌داری می‌شن (هر خط: `IP|PORTS|PROTO`). این فایل مرجع گزینه‌های List/Delete/Reapply هست.

## حذف کامل

```bash
sudo systemctl disable --now port-forward-restore.service
sudo rm -f /etc/systemd/system/port-forward-restore.service
sudo rm -f /etc/cron.d/port-forward-reapply
sudo rm -rf /etc/port-forward
sudo rm -f /etc/iptables/rules.v4
```

قوانین زنده‌ی iptables رو هم قبلش با گزینه‌ی Delete توی خود اسکریپت پاک کن، یا دستی با `iptables -t nat -F` و `iptables -F FORWARD` (با احتیاط، این کل جدول رو پاک می‌کنه).

## نیازمندی‌ها

- لینوکس مبتنی بر Debian/Ubuntu (apt) یا RHEL/CentOS/Fedora (dnf/yum)
- دسترسی root
- systemd (برای سرویس ری‌استور)

تست‌شده روی Ubuntu 22.04 (با بک‌اند `iptables-nft`).
