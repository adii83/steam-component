@echo off
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Build-Package.ps1"
if errorlevel 1 (
    echo.
    echo Build gagal. Periksa pesan di atas. File release lama dipertahankan jika memungkinkan.
    pause
    exit /b 1
)
echo.
echo Selesai. Unggah kedua file dari folder release ke GitHub Releases.
pause
