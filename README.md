# Instalasi Windows Server 2022 + Active Directory Domain Controller

## Persiapan perangkat & lisensi
1. Persyaratan hardware: minimal 64-bit CPU 1.4 GHz+, 2 cores, 4 GB RAM
(direkomendasikan ≥16 GB untuk AD), disk ≥32 GB (server AD sebaiknya RAID/SSD).
2. Siapkan file ISO Windows Server 2022 dan lisensi/activation key.
3. Pastikan jaringan: IP statis untuk server, subnet/gateway/DNS yang valid.
4. Backup data penting dan siapkan snapshot/restore jika virtual machine.

### — Instalasi Windows Server 2022
1. Boot dari ISO/USB, pilih bahasa, klik Install Now.
2. Masukkan product key atau pilih evaluation.
3. Pilih edition (mis. Standard/Datacenter) dan pilih “Desktop Experience” jika butuh GUI.
4. Pilih "Custom: Install Windows only" untuk instalasi bersih.
5. Partisi dan lanjutkan instalasi; atur password Administrator setelah reboot.
6. Setelah login, atur tanggal/waktu, nama komputer (mis. DC01), dan set IP statis:

• Control Panel → Network and Sharing → Adapter → Properties → IPv4 → Use the
following IP address.

• IP contoh: 192.168.1.2, subnet 255.255.255.0, gateway 192.168.1.1,
Preferred DNS: 127.0.0.1 (sementara setelah AD terpasang) atau server DNS
lain jika sudah tersedia.

### — Konfigurasi dasar server
1. Rename komputer (jika belum) dan restart.
2. Update Windows via Windows Update.
3. Install roles/features prerequisite: buka Server Manager → Add Roles and Features →
pilih “Role-based or feature-based installation” pada server lokal.

### — Install Active Directory Domain Services (AD DS) dan menjadi Domain Controller
1. Di Server Manager → Add Roles and Features:
   
• Centang “Active Directory Domain Services”.

• Saat diminta, juga tambahkan fitur yang terkait.

3. Selesaikan wizard dan biarkan instalasi selesai (tanpa mempromote).
4. Setelah terinstall, di Server Manager akan muncul notifikasi untuk "Promote this server
to a domain controller" — klik.
5. Pilih:
   
• “Add a new forest” (jika membuat domain baru) → masukkan Root domain
name, contoh: contoso.local.

• Pilih Forest/Domain functional level (Windows Server 2022 default).

• Masukkan Directory Services Restore Mode (DSRM) password.

7. DNS server biasanya diinstal otomatis sebagai bagian dari promotion. Jika ada
peringatan delegation, bisa diabaikan untuk setup sederhana.
8. Review dan lanjutkan → server akan restart setelah promotion.

### — Verifikasi AD & DNS
1. Login sebagai domain\Administrator (contoh: CONTOSO\Administrator).
2. Buka Server Manager → Tools → Active Directory Users and Computers — pastikan
domain dan OU tersedia.
3. Buka DNS Manager: pastikan zona forward lookup untuk contoso.local dibuat dan SRV
record ada.
4. Jalankan command prompt:
   
• nslookup <server_name> — pastikan DNS resolves.

• dcdiag untuk memeriksa kesehatan DC.

• repadmin /replsummary (jika ada lebih dari 1 DC).

### — Membuat struktur OU, user, dan grup
1. Di Active Directory Users and Computers:
   
• Buat OU: Users, Computers, Groups, ServiceAccounts, dsb.

• Buat Group Policy OU jika perlu (mis. OU bernama “Workstations” untuk PC
user).

3. Buat user accounts (New → User) dan atur password/opsi “User must change
password at next logon” sesuai kebijakan.
4. Buat grup keamanan (Security Groups) untuk manajemen hak akses.

### — Konfigurasi Group Policy (GPO) dasar untuk client
1. Buka Group Policy Management Console (GPMC).
2. Buat GPO baru (contoh: Default-Workstation-Settings) dan link ke OU Workstations.
3. Pengaturan umum:
   
• Password policy & account lockout (Computer Configuration atau domain level
via Default Domain Policy).

• Windows Update via GPO atau Intune jika ada.

• Redirect folder / Desktop/Drive mappings (User Configuration → Preferences →
Drive Maps).

• Domain login scripts (jika diperlukan) di User Configuration → Policies →
Windows Settings → Scripts.

5. Jalankan gpupdate /force di client untuk menguji.

### — Menambahkan komputer (PC/Laptop) ke domain
Asumsi: client memakai Windows 10/11 Pro/Enterprise (editions Home tidak bisa join domain
tanpa tweak).
1. Pastikan client menggunakan DNS server yang mengarah ke IP server AD (penting).
2. Di client: Settings → System → About → Join a domain (or System Properties →
Computer Name → Change → Domain).
3. Masukkan domain (contoso.local) dan saat diminta, masukkan kredensial domain user
yang punya izin (biasanya Administrator).
4. Restart client.
5. Login menggunakan akun domain: CONTOSO\username
atau username@contoso.local.

### — Verifikasi pada client
1. Jalankan whoami, ipconfig /all untuk memastikan DNS menunjuk ke DC.
2. gpresult /r untuk melihat GPO yang diterapkan.
3. Cek Event Viewer untuk error terkait GroupPolicy, DNS, Kerberos, atau Netlogon.

### — Penambahan layanan tambahan (opsional)
• DHCP: jika ingin server mengelola IP, install role DHCP, authorize di AD, buat scope,
atur options (DNS, gateway). Jika router tetap DHCP, pastikan DHCP mengatur DNS ke
DC.

• Certificate Authority (AD CS) untuk certificate-based auth.

• File server / Printer sharing: buat folder shares, atur NTFS & share permissions
berdasarkan grup AD.

• Backup: aktifkan Windows Server Backup dan rencanakan backup sistem negeri
(system state backup) untuk AD.

### — Best practices singkat
• Gunakan 2+ DC untuk redundansi (satu di lokasi lain jika mungkin).

• DC harus memiliki IP statis dan tidak berubah.

• Jangan gunakan DHCP untuk DC kecuali reservasi statis.

• Lakukan regular system state backup.

• Secure DSRM password, batasi akses Administrator, gunakan admin tiering jika perlu.

• Patch & update rutin, monitor health (dcdiag, repadmin).
