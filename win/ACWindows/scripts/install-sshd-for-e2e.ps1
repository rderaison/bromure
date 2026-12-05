# Sets up OpenSSH Server on this Windows box so the macOS E2E harness
# (Tests/ac-fatclient-e2e.mjs, run from a Mac) can tunnel to the Windows
# bromure-ac daemon's control API (through win/ACWindows' control-relay on
# 127.0.0.1:47011).
#
# Run from an ELEVATED PowerShell:
#   powershell -ExecutionPolicy Bypass -File .\install-sshd-for-e2e.ps1
#
# Safe to run again: each step checks what's already there.

$ErrorActionPreference = 'Stop'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw "Run this from an elevated (Administrator) PowerShell." }

# The Mac's key (macdev2) that the harness connects with.
$harnessKey = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPQAwPS7/ymvE9JQC6FitMlKZL9EIe3kh3GqX2i5gPk5 renaud@macdev2.local'

# 1. OpenSSH Server.
$cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
if ($cap.State -ne 'Installed') {
    Write-Host "Installing $($cap.Name)..."
    Add-WindowsCapability -Online -Name $cap.Name | Out-Null
} else {
    Write-Host "OpenSSH Server already installed."
}

# 2. The service, started now and at boot.
Set-Service -Name sshd -StartupType Automatic
Start-Service sshd
Write-Host "sshd: $((Get-Service sshd).Status)"

# 3. Port 22 open inbound (the installer usually adds this rule).
if (-not (Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -DisplayName 'OpenSSH Server (sshd)' `
        -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 | Out-Null
    Write-Host "Firewall rule added for TCP 22."
}

# 4. The harness's key. An Administrator's keys are read only from
#    administrators_authorized_keys, whose ACL must be SYSTEM + Administrators.
$keys = 'C:\ProgramData\ssh\administrators_authorized_keys'
if (-not (Test-Path $keys)) { New-Item -ItemType File -Path $keys -Force | Out-Null }
if (-not (Select-String -Path $keys -SimpleMatch $harnessKey -Quiet)) {
    Add-Content -Path $keys -Value $harnessKey
    Write-Host "Harness key added to $keys."
} else {
    Write-Host "Harness key already in $keys."
}
icacls $keys /inheritance:r /grant 'Administrators:F' 'SYSTEM:F' | Out-Null

# 5. Check.
$listening = Get-NetTCPConnection -LocalPort 22 -State Listen -ErrorAction SilentlyContinue
if ($listening) { Write-Host "OK: sshd is listening on port 22." } else { Write-Warning "sshd isn't listening on port 22 yet." }
