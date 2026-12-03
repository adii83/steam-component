PAKET KOMPONEN STEAM UNTUK NEXAPLAY UTAMA

files\       : bahan sumber yang boleh Anda ganti sebelum membuat paket.
release\     : hasil ZIP dan JSON untuk diunggah ke GitHub Releases.
version.txt  : nomor versi paket, misalnya 1.0.0 lalu 1.0.1 untuk release baru.

Cara menggunakan:
1. Ganti file yang perlu diperbarui di dalam files, pertahankan nama/lokasinya.
2. Untuk release baru, ubah version.txt.
3. Klik dua kali Build-Package.cmd. Tidak memerlukan Administrator.
4. Unggah KEDUA file ini ke GitHub Release yang sama:
   release\steam-components.zip
   release\components-manifest.json

Alternatif melalui PowerShell:
  & '.\Build-Package.ps1'
  & '.\Build-Package.ps1' -Version '1.0.1'
Parameter -Version hanya berlaku untuk build tersebut; tidak mengubah version.txt.

Nama hasil selalu sama. Build berikutnya mengganti dua hasil sebelumnya.
Sumber file tidak dihapus. Bahan NexaPlay Tools asli juga tidak diubah.
Script ini hanya mengemas file, tidak menjalankan initialize.ps1/Deploy-Local.ps1,
tidak memasang DLL, tidak mengubah Defender/Steam, dan tidak mengunggah ke GitHub.

Cakupan:
- Sepuluh file komponen root masuk managed_files untuk pembaruan rutin.
- initialize.ps1, Deploy-Local.ps1 dan kedua file di dll masuk bootstrap_files.
- UnRAR sengaja tidak disalin dan tidak boleh masuk paket.
- File tambahan/tidak dikenal, file wajib hilang, file kosong, junction/symlink,
  dan checksum CloudRedirect yang tidak cocok akan menggagalkan build.
- Jika Anda mengganti dll\cloud_redirect.dll, perbarui pendamping .sha256-nya juga.

JSON dan ZIP harus berasal dari build yang sama. Buat draft release, unggah keduanya,
lalu publish. Naikkan versi untuk setiap publikasi paket baru.
SHA-256 pada manifest memeriksa integritas; paket ini belum diberi tanda tangan digital.
Pembaca/updater komponen pada NexaPlay utama masih merupakan fitur yang akan dibuat.
