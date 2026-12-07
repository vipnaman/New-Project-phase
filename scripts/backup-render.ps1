param(
    [ValidateSet("Configure", "Schedule", "Backup", "Verify")]
    [string] $Action = "Backup",
    [string] $BackupFile
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

if ($env:OS -ne "Windows_NT") {
    throw "This backup script uses Windows user-bound encryption and must run on Windows."
}

$backupDirectory = Join-Path $env:LOCALAPPDATA "RAKTA\backups"
$connectionFile = Join-Path $backupDirectory "database-url.dpapi"
$taskName = "RAKTA encrypted PostgreSQL backup"
$entropy = [System.Text.Encoding]::UTF8.GetBytes("RAKTA encrypted PostgreSQL backup v1")
$utf8 = New-Object System.Text.UTF8Encoding($false)

Add-Type -AssemblyName System.Security

function Set-CurrentUserOnlyAcl([string] $Path, [bool] $IsDirectory) {
    $acl = if ($IsDirectory) {
        New-Object System.Security.AccessControl.DirectorySecurity
    } else {
        New-Object System.Security.AccessControl.FileSecurity
    }

    $acl.SetAccessRuleProtection($true, $false)
    $currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
        $currentUser,
        [System.Security.AccessControl.FileSystemRights]::FullControl,
        [System.Security.AccessControl.AccessControlType]::Allow
    )
    $acl.AddAccessRule($rule)

    if ($IsDirectory) {
        [System.IO.Directory]::SetAccessControl($Path, $acl)
    } else {
        [System.IO.File]::SetAccessControl($Path, $acl)
    }
}

function Get-BackupKeyPath([string] $Path) {
    return "$Path.key"
}

function Get-PostgresTool([string] $Name) {
    $tool = Get-ChildItem `
        -Path (Join-Path $env:ProgramFiles "PostgreSQL\*\bin\$Name.exe") `
        -File `
        -ErrorAction SilentlyContinue |
        Sort-Object { [Version]("$($_.Directory.Parent.Name).0") } -Descending |
        Select-Object -First 1
    if ($tool) {
        return $tool.FullName
    }

    $command = Get-Command $Name -ErrorAction SilentlyContinue
    if ($command -and $command.Source) {
        return $command.Source
    }
    return $null
}

function Get-DatabaseUrlFromDotEnv {
    $envFile = Join-Path $PSScriptRoot "..\.env"
    if (-not (Test-Path -LiteralPath $envFile -PathType Leaf)) {
        throw "No DATABASE_URL was found in the PowerShell environment or local .env file."
    }

    foreach ($line in [System.IO.File]::ReadAllLines($envFile)) {
        if ($line -match '^\s*DATABASE_URL\s*=\s*(.*?)\s*$') {
            $value = $Matches[1]
            if ($value.Length -ge 2 -and
                (($value[0] -eq '"' -and $value[$value.Length - 1] -eq '"') -or
                 ($value[0] -eq "'" -and $value[$value.Length - 1] -eq "'"))) {
                $value = $value.Substring(1, $value.Length - 2)
            }
            if ($value) {
                return $value
            }
        }
    }

    throw "No DATABASE_URL was found in the PowerShell environment or local .env file."
}

function Get-ConfiguredDatabaseUrl {
    if ($env:DATABASE_URL) {
        return $env:DATABASE_URL
    }
    if (Test-Path -LiteralPath $connectionFile -PathType Leaf) {
        $protectedUrl = [System.IO.File]::ReadAllBytes($connectionFile)
        $urlBytes = [System.Security.Cryptography.ProtectedData]::Unprotect(
            $protectedUrl,
            $entropy,
            [System.Security.Cryptography.DataProtectionScope]::CurrentUser
        )
        return [System.Text.Encoding]::UTF8.GetString($urlBytes)
    }
    return Get-DatabaseUrlFromDotEnv
}

function Read-BackupKey([string] $Path) {
    $keyPath = Get-BackupKeyPath $Path
    if (-not (Test-Path -LiteralPath $keyPath -PathType Leaf)) {
        throw "The encrypted key file is missing: $keyPath"
    }

    $protectedKey = [System.IO.File]::ReadAllBytes($keyPath)
    return [System.Security.Cryptography.ProtectedData]::Unprotect(
        $protectedKey,
        $entropy,
        [System.Security.Cryptography.DataProtectionScope]::CurrentUser
    )
}

function Invoke-Verify([string] $Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Backup file not found: $Path"
    }

    $plainPath = Join-Path $backupDirectory ([Guid]::NewGuid().ToString() + ".verify.dump")
    Set-CurrentUserOnlyAcl $backupDirectory $true
    $inputStream = $null
    $outputStream = $null
    $cryptoStream = $null
    $aes = $null
    try {
        $inputStream = [System.IO.File]::OpenRead($Path)
        $header = New-Object byte[] 22
        $headerRead = $inputStream.Read($header, 0, $header.Length)
        if ($headerRead -ne $header.Length -or
            [System.Text.Encoding]::ASCII.GetString($header, 0, 6) -ne "RAKTA1") {
            throw "The backup header is invalid or incomplete."
        }

        $key = Read-BackupKey $Path
        $iv = New-Object byte[] 16
        [Array]::Copy($header, 6, $iv, 0, $iv.Length)
        $aes = [System.Security.Cryptography.Aes]::Create()
        $aes.Key = $key
        $aes.IV = $iv
        $outputStream = [System.IO.File]::Create($plainPath)
        Set-CurrentUserOnlyAcl $plainPath $false
        $cryptoStream = New-Object System.Security.Cryptography.CryptoStream(
            $inputStream,
            $aes.CreateDecryptor(),
            [System.Security.Cryptography.CryptoStreamMode]::Read
        )
        $cryptoStream.CopyTo($outputStream)
        $outputStream.Flush()
        $outputStream.Dispose()
        $outputStream = $null
        $cryptoStream.Dispose()
        $cryptoStream = $null
        $inputStream.Dispose()
        $inputStream = $null

        $pgRestore = Get-PostgresTool "pg_restore"
        if (-not $pgRestore) {
            throw "pg_restore was not found. Install PostgreSQL client tools, then run Verify again."
        }
        & $pgRestore --list $plainPath *> $null
        if ($LASTEXITCODE -ne 0) {
            throw "PostgreSQL could not read the decrypted backup archive."
        }

        Write-Output "Backup encryption and PostgreSQL archive validation succeeded."
    } finally {
        if ($cryptoStream) { $cryptoStream.Dispose() }
        if ($outputStream) { $outputStream.Dispose() }
        if ($inputStream) { $inputStream.Dispose() }
        if ($aes) { $aes.Dispose() }
        if (Test-Path -LiteralPath $plainPath) {
            Remove-Item -LiteralPath $plainPath -Force
        }
    }
}

if (-not (Test-Path -LiteralPath $backupDirectory -PathType Container)) {
    New-Item -ItemType Directory -Path $backupDirectory -Force | Out-Null
}
Set-CurrentUserOnlyAcl $backupDirectory $true

if ($Action -eq "Configure") {
    $databaseUrl = Get-ConfiguredDatabaseUrl
    $protectedUrl = [System.Security.Cryptography.ProtectedData]::Protect(
        [System.Text.Encoding]::UTF8.GetBytes($databaseUrl),
        $entropy,
        [System.Security.Cryptography.DataProtectionScope]::CurrentUser
    )
    [System.IO.File]::WriteAllBytes($connectionFile, $protectedUrl)
    Set-CurrentUserOnlyAcl $connectionFile $false
    $databaseUrl = $null
    Write-Output "Database connection settings were encrypted for this Windows user. No database rows were exported."
    exit 0
}

if ($Action -eq "Schedule") {
    if (-not (Test-Path -LiteralPath $connectionFile -PathType Leaf)) {
        throw "Run -Action Configure first to save the database connection using Windows user-bound encryption."
    }
    if (-not (Get-PostgresTool "pg_dump")) {
        throw "pg_dump was not found. Install PostgreSQL client tools before scheduling backups."
    }

    $installedScript = Join-Path $backupDirectory "backup-render.ps1"
    if ([System.IO.Path]::GetFullPath($PSCommandPath) -ne
        [System.IO.Path]::GetFullPath($installedScript)) {
        Copy-Item -LiteralPath $PSCommandPath -Destination $installedScript -Force
        Set-CurrentUserOnlyAcl $installedScript $false
    }
    $powerShell = Join-Path $PSHOME "powershell.exe"
    $arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$installedScript`" -Action Backup"
    $taskAction = New-ScheduledTaskAction -Execute $powerShell -Argument $arguments -WorkingDirectory $backupDirectory
    $taskTrigger = New-ScheduledTaskTrigger -Daily -At "2:30 AM"
    $taskSettings = New-ScheduledTaskSettingsSet `
        -StartWhenAvailable `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit (New-TimeSpan -Hours 2) `
        -MultipleInstances IgnoreNew
    $taskPrincipal = New-ScheduledTaskPrincipal `
        -UserId ([System.Security.Principal.WindowsIdentity]::GetCurrent().Name) `
        -LogonType Interactive `
        -RunLevel Limited
    Register-ScheduledTask `
        -TaskName $taskName `
        -Action $taskAction `
        -Trigger $taskTrigger `
        -Settings $taskSettings `
        -Principal $taskPrincipal `
        -Description "Creates an encrypted PostgreSQL backup under the current Windows user's LocalAppData." `
        -Force | Out-Null
    Write-Output "A daily 2:30 AM backup task was registered for the current Windows user."
    Write-Output "The computer must be on and that user must be signed in; run the task manually once to test it."
    exit 0
}

if ($Action -eq "Verify") {
    if (-not $BackupFile) {
        throw "Pass -BackupFile with the path to the encrypted .rakta file."
    }
    Invoke-Verify ([System.IO.Path]::GetFullPath($BackupFile))
    exit 0
}

$databaseUrl = Get-ConfiguredDatabaseUrl

$pgDump = Get-PostgresTool "pg_dump"
if (-not $pgDump) {
    throw "pg_dump was not found. Install PostgreSQL client tools, then run this script again."
}

$databaseUri = $null
try {
    $databaseUri = [System.Uri]$databaseUrl
} catch {
    throw "DATABASE_URL is not a valid PostgreSQL connection URL."
}
if ($databaseUri.Scheme -notin @("postgres", "postgresql")) {
    throw "DATABASE_URL must use the postgres:// or postgresql:// scheme."
}

$escapedUserInfo = $databaseUri.GetComponents(
    [System.UriComponents]::UserInfo,
    [System.UriFormat]::UriEscaped
)
$separator = $escapedUserInfo.IndexOf(":")
if ($separator -lt 1) {
    throw "DATABASE_URL must include a database username and password."
}
$dbUser = [System.Uri]::UnescapeDataString($escapedUserInfo.Substring(0, $separator))
$dbPassword = [System.Uri]::UnescapeDataString($escapedUserInfo.Substring($separator + 1))
$dbName = [System.Uri]::UnescapeDataString($databaseUri.AbsolutePath.TrimStart("/"))
if (-not $dbName -or -not $databaseUri.Host) {
    throw "DATABASE_URL must include a database name and host."
}
$dbPort = if ($databaseUri.IsDefaultPort) { 5432 } else { $databaseUri.Port }

$timestamp = Get-Date -Format "yyyyMMdd-HHmmss"
$backupPath = Join-Path $backupDirectory "rakta-$timestamp.rakta"
$pgPassPath = Join-Path $backupDirectory ([Guid]::NewGuid().ToString() + ".pgpass")
$inputStream = $null
$outputStream = $null
$cryptoStream = $null
$aes = $null
$keyPath = $null
$pgProcess = $null
$backupCreated = $false

try {
    $pgPassFields = @($databaseUri.Host, "$dbPort", $dbName, $dbUser, $dbPassword) |
        ForEach-Object { ([string]$_).Replace("\", "\\").Replace(":", "\:") }
    [System.IO.File]::WriteAllText($pgPassPath, ($pgPassFields -join ":") + "`n", $utf8)
    Set-CurrentUserOnlyAcl $pgPassPath $false
    $env:PGPASSFILE = $pgPassPath
    $env:PGSSLMODE = "require"

    $aes = [System.Security.Cryptography.Aes]::Create()
    $aes.KeySize = 256
    $aes.GenerateKey()
    $aes.GenerateIV()
    $protectedKey = [System.Security.Cryptography.ProtectedData]::Protect(
        $aes.Key,
        $entropy,
        [System.Security.Cryptography.DataProtectionScope]::CurrentUser
    )
    $keyPath = Get-BackupKeyPath $backupPath
    [System.IO.File]::WriteAllBytes($keyPath, $protectedKey)
    Set-CurrentUserOnlyAcl $keyPath $false

    $outputStream = [System.IO.File]::Create($backupPath)
    Set-CurrentUserOnlyAcl $backupPath $false
    $header = [System.Text.Encoding]::ASCII.GetBytes("RAKTA1")
    $outputStream.Write($header, 0, $header.Length)
    $outputStream.Write($aes.IV, 0, $aes.IV.Length)
    $cryptoStream = New-Object System.Security.Cryptography.CryptoStream(
        $outputStream,
        $aes.CreateEncryptor(),
        [System.Security.Cryptography.CryptoStreamMode]::Write
    )

    $processArguments = @(
        "--no-password"
        "--host=$($databaseUri.Host)"
        "--port=$dbPort"
        "--username=$dbUser"
        "--dbname=$dbName"
        "--format=custom"
    )
    $quotedArguments = foreach ($argument in $processArguments) {
        $escapedArgument = [System.Text.RegularExpressions.Regex]::Replace($argument, '(\\*)"', '$1$1\"')
        $escapedArgument = [System.Text.RegularExpressions.Regex]::Replace($escapedArgument, '(\\+)$', '$1$1')
        '"' + $escapedArgument + '"'
    }

    $pgProcess = New-Object System.Diagnostics.Process
    $pgProcess.StartInfo.FileName = $pgDump
    $pgProcess.StartInfo.Arguments = $quotedArguments -join " "
    $pgProcess.StartInfo.UseShellExecute = $false
    $pgProcess.StartInfo.CreateNoWindow = $true
    $pgProcess.StartInfo.RedirectStandardOutput = $true
    $pgProcess.StartInfo.RedirectStandardError = $true
    if (-not $pgProcess.Start()) {
        throw "Could not start pg_dump."
    }
    $stderrTask = $pgProcess.StandardError.ReadToEndAsync()
    $pgProcess.StandardOutput.BaseStream.CopyTo($cryptoStream)
    $pgProcess.WaitForExit()
    $stderrText = $stderrTask.GetAwaiter().GetResult()
    if ($pgProcess.ExitCode -ne 0) {
        foreach ($sensitiveValue in @(
            $databaseUrl,
            $dbPassword,
            $dbUser,
            $databaseUri.Host,
            $dbName
        )) {
            if ($sensitiveValue) {
                $stderrText = $stderrText.Replace([string]$sensitiveValue, "[redacted]")
            }
        }
        throw "pg_dump failed: $($stderrText.Trim())"
    }
    $cryptoStream.FlushFinalBlock()
    $cryptoStream.Dispose()
    $cryptoStream = $null
    $outputStream.Dispose()
    $outputStream = $null
    $aes.Dispose()
    $aes = $null

    $backupCreated = $true
    Write-Output "Encrypted backup created outside the project: $backupPath"
    Write-Output "Its key is protected for this Windows user account. Keep both files together; do not commit or sync them."
    Write-Output "To validate it later, run: .\scripts\backup-render.ps1 -Action Verify -BackupFile `"$backupPath`""
} finally {
    if ($cryptoStream) { $cryptoStream.Dispose() }
    if ($inputStream) { $inputStream.Dispose() }
    if ($outputStream) { $outputStream.Dispose() }
    if ($aes) { $aes.Dispose() }
    if ($pgProcess) { $pgProcess.Dispose() }
    if (-not $backupCreated) {
        Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
        if ($keyPath) {
            Remove-Item -LiteralPath $keyPath -Force -ErrorAction SilentlyContinue
        }
    }
    if (Test-Path -LiteralPath $pgPassPath) {
        Remove-Item -LiteralPath $pgPassPath -Force
    }
    Remove-Item Env:PGPASSFILE -ErrorAction SilentlyContinue
    Remove-Item Env:PGSSLMODE -ErrorAction SilentlyContinue
    $databaseUrl = $null
    $dbPassword = $null
}
