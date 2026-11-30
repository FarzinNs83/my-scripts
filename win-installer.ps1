# win-installer.ps1 - build an Inno Setup (.exe) or MSI installer from a Windows app's build folder.
# Run it inside the build folder, or pass the folder: win-installer.ps1 C:\path\to\Release
param([string]$Dir = (Get-Location).Path)
$ErrorActionPreference = 'Stop'

function Ask([string]$q, [string]$def) {
    $a = Read-Host ("{0} [{1}]" -f $q, $def)
    if ($a -and $a.Trim()) { return $a.Trim() }
    return $def
}

function Ask-Choice([string]$q, [string[]]$opts, [int]$def) {
    for ($i = 0; $i -lt $opts.Count; $i++) { Write-Host ("  {0}) {1}" -f ($i + 1), $opts[$i]) }
    while ($true) {
        $a = Ask $q "$def"
        if ($a -match '^\d+$' -and [int]$a -ge 1 -and [int]$a -le $opts.Count) { return [int]$a }
        Write-Host "Pick a number from 1 to $($opts.Count)." -ForegroundColor Yellow
    }
}

function Ask-Valid([string]$q, [string]$def, [scriptblock]$ok, [string]$why) {
    while ($true) {
        $a = Ask $q $def
        if (& $ok $a) { return $a }
        Write-Host $why -ForegroundColor Yellow
    }
}

# MSI limits: major and minor <= 255, build <= 65535. Inno accepts the same form.
function Test-Version([string]$v) {
    if ($v -notmatch '^(\d+)\.(\d+)\.(\d+)(\.\d+)?$') { return $false }
    return [int]$Matches[1] -le 255 -and [int]$Matches[2] -le 255 -and [int]$Matches[3] -le 65535
}

# Reads the PE header so a 64-bit app installs into the 64-bit Program Files.
function Get-PeArch([string]$path) {
    $buf = New-Object byte[] 4096
    $fs = [IO.File]::OpenRead($path)
    try { [void]$fs.Read($buf, 0, $buf.Length) } finally { $fs.Close() }
    $pe = [BitConverter]::ToInt32($buf, 0x3C)
    if ($pe -lt 0 -or $pe + 6 -gt $buf.Length) { return 'x64' }
    switch ([BitConverter]::ToUInt16($buf, $pe + 4)) {
        0x014C { return 'x86' }
        0xAA64 { return 'arm64' }
        default { return 'x64' }
    }
}

function Find-Tool([string]$cmd, [string[]]$globs) {
    $c = Get-Command $cmd -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    foreach ($g in $globs) {
        $f = Get-ChildItem $g -ErrorAction SilentlyContinue | Sort-Object FullName -Descending | Select-Object -First 1
        if ($f) { return $f.FullName }
    }
    return $null
}

function Get-Tool([string]$label, [string]$cmd, [string[]]$globs, [string[]]$wingetArgs) {
    $p = Find-Tool $cmd $globs
    if ($p) { return $p }
    Write-Host "$label is not installed." -ForegroundColor Yellow
    if ((Ask "Install it now with winget? (y/n)" 'y') -ne 'y') { exit 1 }
    winget install -e --id @wingetArgs
    $p = Find-Tool $cmd $globs
    if (-not $p) { throw "$label was installed but not found. Open a new terminal and run this again." }
    return $p
}

function Save-Utf8([string]$path, [string]$text) {
    [IO.File]::WriteAllText($path, $text, (New-Object Text.UTF8Encoding $true))
}

# --- build folder ---
while ($true) {
    if ($Dir -and (Test-Path -LiteralPath $Dir -PathType Container)) {
        $Dir = (Resolve-Path -LiteralPath $Dir).Path.TrimEnd('\')
        $exes = @(Get-ChildItem -LiteralPath $Dir -Filter *.exe -File)
        if ($exes.Count) { break }
        Write-Host "No .exe file in $Dir" -ForegroundColor Yellow
    } else {
        Write-Host "Not a folder: $Dir" -ForegroundColor Yellow
    }
    $Dir = Read-Host "Path of the app's build folder (you can drag the folder here)"
    if (-not $Dir) { exit 1 }
    $Dir = $Dir.Trim().Trim('"')
}

# installer.json and the output live outside the build folder, so a clean build
# keeps the app's GUID and the installer never packs itself.
# shortcut: one installer.json per git repo, so two Windows apps in one repo share it; key it by folder if that happens.
$base = Split-Path $Dir -Parent
if (-not $base) { throw "Move the build folder out of the drive root ($Dir)." }
for ($p = $base; $p; $p = Split-Path $p -Parent) {
    if (Test-Path -LiteralPath (Join-Path $p '.git')) { $base = $p; break }
}
$cfgPath = Join-Path $base 'installer.json'
$cfg = [pscustomobject]@{}
if (Test-Path -LiteralPath $cfgPath) { $cfg = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json }
function Cfg([string]$k, $def) {
    if ($cfg.PSObject.Properties[$k] -and "$($cfg.$k)") { return $cfg.$k }
    return $def
}

Write-Host "Build folder: $Dir"
Write-Host "Settings:     $cfgPath"
Write-Host ""

# --- answers ---
$kinds = @('Inno Setup (.exe)', 'MSI (WiX)')
$kind = Ask-Choice 'Installer type' $kinds ([int](Cfg 'type' 1))

$exeNames = @($exes | ForEach-Object { $_.Name })
if ($exeNames.Count -eq 1) {
    $exe = $exeNames[0]
} else {
    $d = [Array]::IndexOf($exeNames, [string](Cfg 'exe' '')) + 1
    if ($d -lt 1) { $d = 1 }
    $exe = $exeNames[(Ask-Choice 'Main program' $exeNames $d) - 1]
}
$exePath = Join-Path $Dir $exe
$vi = (Get-Item -LiteralPath $exePath).VersionInfo

$defName = Cfg 'name' $(if ($vi.ProductName) { $vi.ProductName.Trim() } else { [IO.Path]::GetFileNameWithoutExtension($exe) })
$name = Ask-Valid 'App name' $defName { param($v) $v -match '^[^\\/:*?"<>|{}]+$' -and $v -notmatch '[. ]$' } `
    'The name is also the install folder: no \ / : * ? " < > | { } and no dot or space at the end.'

# The exe's own version wins over the saved one: it changes with every build.
$defVer = Cfg 'version' '1.0.0'
foreach ($raw in @($vi.ProductVersion, $vi.FileVersion)) {
    if ($raw -match '^\d+(\.\d+){1,3}') {
        $parts = @($Matches[0].Split('.'))
        while ($parts.Count -lt 3) { $parts += '0' }
        $defVer = $parts -join '.'
        break
    }
}
$version = Ask-Valid 'Version' $defVer { param($v) Test-Version $v } `
    'Use x.y.z or x.y.z.w with numbers only (x and y up to 255, z up to 65535).'

$defPub = Cfg 'publisher' $(if ($vi.CompanyName) { $vi.CompanyName.Trim() } else { $env:USERNAME })
$publisher = Ask-Valid 'Publisher' $defPub { param($v) $v -and $v -notmatch '["\\]' } 'Publisher cannot be empty or contain " or \.'

$scope = Ask-Choice 'Install for' @('This user only (no admin needed)', 'All users (needs admin)') ([int](Cfg 'scope' 1))
$desktop = (Ask 'Desktop shortcut? (y/n)' (Cfg 'desktop' 'y')) -eq 'y'
$guid = Cfg 'guid' ([guid]::NewGuid().ToString().ToUpper())

# Saved before building, so the GUID stays the same even if this build fails.
Save-Utf8 $cfgPath (([ordered]@{
    type = $kind; exe = $exe; name = $name; version = $version; publisher = $publisher
    scope = $scope; desktop = $(if ($desktop) { 'y' } else { 'n' }); guid = $guid
} | ConvertTo-Json) + "`r`n")

$arch = Get-PeArch $exePath
$out = Join-Path $base 'installer-out'
New-Item -ItemType Directory -Force -Path $out | Out-Null
$outName = "$name-$version-setup"
Write-Host ""

if ($kind -eq 1) {
    # --- Inno Setup ---
    $iscc = Get-Tool 'Inno Setup' 'iscc' @(
        "${env:ProgramFiles(x86)}\Inno Setup *\ISCC.exe",
        "$env:ProgramFiles\Inno Setup *\ISCC.exe",
        "$env:LOCALAPPDATA\Programs\Inno Setup *\ISCC.exe") 'JRSoftware.InnoSetup'

    function I([string]$s) { $s.Replace('{', '{{') }           # literal text in Inno
    function Q([string]$s) { '"' + (I $s).Replace('"', '""') + '"' }  # quoted Inno parameter

    $iss = @(
        '[Setup]'
        "AppId={{$guid}"
        "AppName=$(I $name)"
        "AppVersion=$version"
        "AppPublisher=$(I $publisher)"
        "VersionInfoVersion=$version"
        "DefaultDirName={autopf}\$(I $name)"
        'DisableProgramGroupPage=yes'
        "PrivilegesRequired=$(if ($scope -eq 1) { 'lowest' } else { 'admin' })"
        "OutputDir=$(I $out)"
        "OutputBaseFilename=$(I $outName)"
        "UninstallDisplayIcon={app}\$(I $exe)"
        'Compression=lzma2'
        'SolidCompression=yes'
        'WizardStyle=modern'
    )
    if ($arch -eq 'x64') { $iss += 'ArchitecturesAllowed=x64compatible', 'ArchitecturesInstallIn64BitMode=x64compatible' }
    if ($arch -eq 'arm64') { $iss += 'ArchitecturesAllowed=arm64', 'ArchitecturesInstallIn64BitMode=arm64' }
    if ($desktop) {
        $iss += '', '[Tasks]', 'Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"'
    }
    $iss += @(
        ''
        '[Files]'
        "Source: $(Q "$Dir\*"); DestDir: ""{app}""; Excludes: ""win-installer.ps1,win-installer.bat""; Flags: ignoreversion recursesubdirs createallsubdirs"
        ''
        '[Icons]'
        "Name: ""{autoprograms}\$(I $name)""; Filename: ""{app}\$(I $exe)"""
    )
    if ($desktop) { $iss += "Name: ""{autodesktop}\$(I $name)""; Filename: ""{app}\$(I $exe)""; Tasks: desktopicon" }
    $iss += @(
        ''
        '[Run]'
        "Filename: ""{app}\$(I $exe)""; Description: $(Q "Launch $name"); Flags: nowait postinstall skipifsilent"
    )

    $script = Join-Path $out "$name.iss"
    Save-Utf8 $script (($iss -join "`r`n") + "`r`n")
    & $iscc /Qp $script
    if ($LASTEXITCODE) { throw "Inno Setup failed (exit $LASTEXITCODE). Script: $script" }
    $result = Join-Path $out "$outName.exe"
} else {
    # --- MSI with WiX v6 ---
    # WiX 7 refuses to build until you accept its OSMF EULA (wix eula accept wix7); WiX 6 does not ask.
    $wix = Get-Tool 'WiX Toolset' 'wix' @(
        "$env:ProgramFiles\WiX Toolset v6*\bin\wix.exe",
        "$env:ProgramFiles\WiX Toolset v*\bin\wix.exe",
        "$env:USERPROFILE\.dotnet\tools\wix.exe") @('WiXToolset.WiXCLI', '--version', '6.0.2.0')

    function X([string]$s) { [Security.SecurityElement]::Escape($s) }
    $target = "[INSTALLFOLDER]$(X $exe)"
    $desktopShortcut = ''
    if ($desktop) {
        $desktopShortcut = "      <Shortcut Id=""DesktopShortcut"" Directory=""DesktopFolder"" Name=""$(X $name)"" Target=""$target"" WorkingDirectory=""INSTALLFOLDER"" />`r`n"
    }
    # Per-user uses perUserOrMachine (ALLUSERS=2, MSIINSTALLPERUSER=1): only that mode moves
    # Program Files to %LocalAppData%\Programs. Plain perUser would still target C:\Program Files and fail.
    # HKMU is HKCU for a per-user install and HKLM for a per-machine one.
    $wxs = @"
<Wix xmlns="http://wixtoolset.org/schemas/v4/wxs">
  <Package Name="$(X $name)" Manufacturer="$(X $publisher)" Version="$version" UpgradeCode="$guid" Scope="$(if ($scope -eq 1) { 'perUserOrMachine' } else { 'perMachine' })">
    <MajorUpgrade AllowSameVersionUpgrades="yes" DowngradeErrorMessage="A newer version of [ProductName] is already installed." />
    <MediaTemplate EmbedCab="yes" />
    <Icon Id="AppIcon.exe" SourceFile="$(X $exePath)" />
    <Property Id="ARPPRODUCTICON" Value="AppIcon.exe" />
    <StandardDirectory Id="ProgramFiles6432Folder">
      <Directory Id="INSTALLFOLDER" Name="$(X $name)" />
    </StandardDirectory>
    <Files Directory="INSTALLFOLDER" Include="$(X $Dir)\**">
      <Exclude Files="$(X $Dir)\win-installer.*" />
    </Files>
    <Component Id="Shortcuts" Directory="ProgramMenuFolder">
      <Shortcut Id="StartMenuShortcut" Name="$(X $name)" Target="$target" WorkingDirectory="INSTALLFOLDER" />
$desktopShortcut      <RegistryValue Root="HKMU" Key="Software\$(X $publisher)\$(X $name)" Name="Shortcuts" Type="integer" Value="1" KeyPath="yes" />
    </Component>
  </Package>
</Wix>
"@
    $script = Join-Path $out "$name.wxs"
    Save-Utf8 $script $wxs
    $result = Join-Path $out "$outName.msi"
    & $wix build $script -arch $arch -o $result
    if ($LASTEXITCODE) { throw "WiX failed (exit $LASTEXITCODE). Source: $script" }
}

Write-Host ""
Write-Host "Installer: $result" -ForegroundColor Green
