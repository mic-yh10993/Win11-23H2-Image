#Requires -Version 7.0
<#
.SYNOPSIS
    Build the Windows 11 23H2 (22631.2428) zh-CN Professional base image
    for WimBuilder2 and stage it for Release upload.

.DESCRIPTION
    Task 1 (user decision 2026-12-03): publish a 23H2 base image the user
    downloads and feeds to WimBuilder2 as a PE base. This script only
    produces the base image — it does NOT build a PE, run QEMU, or install
    Office/Chrome.

    Pipeline (reuses the clean rebuild's UUP flow, see
    src/build/Build-CleanPe.ps1 Invoke-CleanBaseStep):
      1. pin the exact UUP build by uuid (Assert-UupBuildUuid): the
         cumulative-update entry shares build number 22631.2428 under a
         different uuid and must never be downloaded by mistake.
      2. download the conversion package (zh-cn, professional) and apply
         the same ConvertConfig overrides as the clean rebuild.
      3. pre-seed and verify aria2c against the pinned hash, patch the
         bundled get_aria2.ps1, run the converter (retry 3x).
      4. take the largest produced ISO, extract install.wim + boot.wim.
      5. resolve the real Professional image index with wimlib-imagex
         (never assume index 1) and verify both WIMs are non-empty.
      6. split install.wim into < 2 GiB parts (wimlib-imagex split,
         1900 MB per part, --check) — a whole install.wim (~5-6 GB)
         cannot ride a Release asset (2 GiB cap).
      7. byte-split the unsplit install.wim AND the whole converter ISO
         into 1900 MB chunks (install.wim.001..., <iso>.001...) so the
         user can also download a single install.wim and the full
         bootable ISO from the same Release; the ISO structure is
         verified with 7z first (bootmgr, efi/boot/bootx64.efi,
         sources/install.wim, sources/boot.wim) and both originals are
         deleted only after their chunks are written and hashed.
      8. hash every asset, write checksums.sha256 (chunk hashes plus the
         whole-file hashes of the merged install.wim and ISO, as comment
         lines) and README-WimBuilder2-23H2.md (merge instructions with
         the measured Professional index), and a manifest JSON the
         workflow's Release step consumes.

    The whole ISO and the unsplit install.wim are deleted only after
    their byte-split chunks are written and hashed: the chunked copies
    are the release assets, and the runner disk is better spent
    elsewhere. Chunking order keeps peak disk low — .swm split, then
    install.wim chunks, then ISO chunks — and every chunking step first
    asserts enough free space for the file it is about to copy.
#>

[CmdletBinding()]
param(
    # Workspace root. Defaults to the runner workspace, else the repo root.
    [string] $Workspace = $(if ($env:GITHUB_WORKSPACE) { $env:GITHUB_WORKSPACE } else { Split-Path -Parent (Split-Path -Parent $PSScriptRoot) }),

    # Exact UUP identity of the full 23H2 image (verified 2026-12-03
    # against api.uupdump.net/listid.php?search=22631.2428). Do NOT use
    # the CU uuid f3bbc9fb-3d60-465b-93ea-2ef7a040ec11: that entry is only
    # the cumulative update package for the same build number.
    [string] $Uuid = '2871d66d-99c8-4ca9-932a-b1e007bea7ea',

    [string] $Build = '22631.2428',

    [string] $Title = 'Windows 11, version 23H2 (22631.2428)',

    [string] $Lang = 'zh-cn',

    [string] $Edition = 'professional',

    # MB per split part. 1900 leaves headroom under GitHub's 2 GiB
    # per-asset cap; a 5-6 GB install.wim becomes 3-4 parts.
    [int] $SplitSizeMb = 1900
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
. (Join-Path $repoRoot 'src/build/lib/Common.ps1')
. (Join-Path $repoRoot 'src/build/lib/BaseImage.ps1')
. (Join-Path $repoRoot 'src/build/lib/Wim.ps1')

$workDir = Join-Path $Workspace 'image-23h2'
$baseDir = Join-Path $workDir 'base'
$outDir = Join-Path $workDir 'out'
foreach ($dir in $workDir, $baseDir, $outDir) {
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
}

Write-Step ("resolving Windows 11 build $Build from UUP dump (uuid pinned)")
$uup = Assert-UupBuildUuid -Uuid $Uuid -Build $Build -Title $Title -Arch 'amd64'

Write-Step 'downloading UUP conversion package'
$packageDir = New-UupDownloadPackage -Uuid $uup.Uuid -OutDir $baseDir -Lang $Lang -Edition $Edition

$iniPath = Join-Path $packageDir 'ConvertConfig.ini'
# Same overrides as the clean rebuild's base step (Build-CleanPe.ps1):
# AddUpdates=1 so the serviced image matches the 22631.2428 catalogs,
# wim2swm=0 because the split is done by wimlib below, not by the
# converter.
$config = Set-ConvertConfig -IniPath $iniPath -Overrides @{
    AddUpdates   = '1'
    Cleanup      = '1'
    ResetBase    = '0'
    SkipApps     = '0'
    SkipEdge     = '1'
    NetFx3       = '0'
    wim2esd      = '0'
    wim2swm      = '0'
    StartVirtual = '0'
}
Set-Content -LiteralPath $iniPath -Value $config -Encoding UTF8

Write-Step 'ensuring aria2c is present'
$filesDir = Join-Path $packageDir 'files'
if (-not (Test-Path -LiteralPath $filesDir)) {
    New-Item -ItemType Directory -Path $filesDir -Force | Out-Null
}
$aria2 = Join-Path $filesDir 'aria2c.exe'
$ariaExpectHash = 'b9cd71b275af11b63c33457b0f43f2f2675937070c563e195f223efd7fa4c74b'
$needDownload = $true
if (Test-Path -LiteralPath $aria2) {
    $existing = (Get-FileHash -LiteralPath $aria2 -Algorithm SHA256).Hash.ToLower()
    $needDownload = ($existing -ne $ariaExpectHash)
}
if ($needDownload) {
    Invoke-WebRequest -Uri 'https://uupdump.net/misc/aria2c.exe' -OutFile $aria2 -TimeoutSec 300
    $actual = (Get-FileHash -LiteralPath $aria2 -Algorithm SHA256).Hash.ToLower()
    Assert-True -Condition ($actual -eq $ariaExpectHash) -Message (
        "aria2c.exe hash mismatch: expected $ariaExpectHash, got $actual")
    Write-SubStep 'aria2c.exe downloaded and verified'
}
else {
    Write-SubStep 'aria2c.exe already verified'
}

$null = Repair-UupAria2Script -PackageDir $packageDir

Write-Step 'converting UUP files into an ISO (this takes 40-90 minutes)'
$null = Invoke-NetworkWithRetry -Action {
    Push-Location $packageDir
    try {
        $downloader = Join-Path $packageDir 'uup_download_windows.cmd'
        # The downloader ends with `pause`, which blocks an unattended run.
        # Feed it newlines on stdin so it drains and exits.
        $output = & cmd.exe /c "echo. | `"$downloader`"" 2>&1
        $output | Out-Host
        Assert-True -Condition ($LASTEXITCODE -eq 0) -Message "uup_download_windows.cmd failed with exit code $LASTEXITCODE"
    }
    finally {
        Pop-Location
    }
} -MaxAttempts 3 -Label 'uup converter'

$producedIso = Get-ChildItem -LiteralPath $packageDir -Filter '*.iso' -File |
    Sort-Object Length -Descending | Select-Object -First 1
Assert-True -Condition ($null -ne $producedIso) -Message "UUP conversion produced no ISO in $packageDir"

Write-Step 'extracting install.wim and boot.wim'
$wims = Get-BaseWims -IsoPath $producedIso.FullName -OutDir $baseDir
$installWim = $wims.InstallWim
$bootWim = $wims.BootWim

# Keep the ISO: it is chunked and uploaded below (the full bootable ISO
# is a release asset). Move it out of the UUP package dir first, then
# delete the package dir — its downloads are consumed and the disk is
# needed for the split + chunked copies.
$isoPath = Join-Path $workDir $producedIso.Name
Move-Item -LiteralPath $producedIso.FullName -Destination $isoPath -Force
Remove-Item -LiteralPath $packageDir -Recurse -Force
Write-SubStep ("moved source ISO to {0}; removed UUP package dir" -f $isoPath)

Write-Step 'verifying the full ISO is bootable-complete'
$isoListing = & 7z l $isoPath | Out-String
Assert-True -Condition ($LASTEXITCODE -eq 0) -Message "7z could not list the ISO $isoPath"
$isoRequired = @('bootmgr', 'efi/boot/bootx64.efi', 'sources/install.wim', 'sources/boot.wim')
foreach ($entry in $isoRequired) {
    $escaped = [regex]::Escape($entry.Replace('/', '\'))
    Assert-True -Condition ($isoListing -match $escaped) -Message "ISO is missing required entry: $entry"
}
Write-SubStep ("ISO structure verified: {0}" -f ($isoRequired -join ', '))

$installWimBytes = (Get-Item -LiteralPath $installWim).Length
$bootWimBytes = (Get-Item -LiteralPath $bootWim).Length
Assert-True -Condition ($installWimBytes -gt 0) -Message 'install.wim is empty'
Assert-True -Condition ($bootWimBytes -gt 0) -Message 'boot.wim is empty'
Write-SubStep ("install.wim: {0:N0} bytes; boot.wim: {1:N0} bytes" -f $installWimBytes, $bootWimBytes)

Write-Step 'resolving the Professional image index'
$proIndex = Get-WimImageIndexByEdition -WimPath $installWim -Edition 'Professional'
Write-Step ("official install.wim: edition 'Professional' is image index {0}" -f $proIndex)

Write-Step ("splitting install.wim into {0} MB parts" -f $SplitSizeMb)
$swmFirst = Join-Path $outDir 'install.swm'
& wimlib-imagex split $installWim $swmFirst $SplitSizeMb --check | Out-Host
Assert-True -Condition ($LASTEXITCODE -eq 0) -Message "wimlib-imagex split failed with exit code $LASTEXITCODE"
$parts = @(Get-ChildItem -LiteralPath $outDir -Filter 'install*.swm' -File | Sort-Object Name)
Assert-True -Condition ($parts.Count -ge 2) -Message (
    "expected at least 2 split parts in $outDir, found $($parts.Count)")

# Hash every part, then drop the unsplit install.wim: it must never be
# uploaded (over the 2 GiB Release asset cap) and the disk is needed.
$partRecords = [System.Collections.Generic.List[object]]::new()
foreach ($part in $parts) {
    $hash = (Get-FileHash -LiteralPath $part.FullName -Algorithm SHA256).Hash.ToLower()
    $partRecords.Add([pscustomobject]@{
        Name   = $part.Name
        Path   = $part.FullName
        Bytes  = $part.Length
        Sha256 = $hash
    })
    Write-SubStep ("{0}: {1:N0} bytes, SHA256 {2}" -f $part.Name, $part.Length, $hash)
}
# The unsplit install.wim itself is a release asset too, as byte-split
# chunks under the 2 GiB cap. Hash the whole file first (its hash is the
# post-merge verification value), then chunk it, then delete it.
$installWimHash = (Get-FileHash -LiteralPath $installWim -Algorithm SHA256).Hash.ToLower()
Write-SubStep ("install.wim whole-file SHA256 {0}" -f $installWimHash)
Assert-FreeSpace -Path $outDir -NeededBytes $installWimBytes -Label 'space for install.wim byte chunks'
$wimChunks = @(Split-FileIntoChunks -Path $installWim -OutDir $outDir -BaseName 'install.wim' -ChunkSizeBytes ($SplitSizeMb * 1MB))
Assert-True -Condition ($wimChunks.Count -ge 2) -Message (
    "expected at least 2 install.wim byte chunks in $outDir, found $($wimChunks.Count)")
foreach ($chunk in $wimChunks) {
    Write-SubStep ("{0}: {1:N0} bytes, SHA256 {2}" -f $chunk.Name, $chunk.Bytes, $chunk.Sha256)
}
Remove-Item -LiteralPath $installWim -Force
Write-SubStep 'removed unsplit install.wim (split parts and byte chunks are the release assets)'

# Same treatment for the whole converter ISO: hash the file, chunk it
# into < 2 GiB parts, then delete the original. The ISO is the
# converter's own unmodified output — no files added, no boot changed.
$isoBytes = (Get-Item -LiteralPath $isoPath).Length
$isoHash = (Get-FileHash -LiteralPath $isoPath -Algorithm SHA256).Hash.ToLower()
Write-SubStep ("full ISO whole-file SHA256 {0}" -f $isoHash)
Assert-FreeSpace -Path $outDir -NeededBytes $isoBytes -Label 'space for ISO byte chunks'
$isoBaseName = 'win11-23h2-22631.2428-zh-cn-professional.iso'
$isoChunks = @(Split-FileIntoChunks -Path $isoPath -OutDir $outDir -BaseName $isoBaseName -ChunkSizeBytes ($SplitSizeMb * 1MB))
Assert-True -Condition ($isoChunks.Count -ge 2) -Message (
    "expected at least 2 ISO byte chunks in $outDir, found $($isoChunks.Count)")
foreach ($chunk in $isoChunks) {
    Write-SubStep ("{0}: {1:N0} bytes, SHA256 {2}" -f $chunk.Name, $chunk.Bytes, $chunk.Sha256)
}
Remove-Item -LiteralPath $isoPath -Force
Write-SubStep ("removed source ISO {0} (byte chunks are the release assets)" -f (Split-Path -Leaf $isoPath))

$bootCopy = Join-Path $outDir 'boot.wim'
Copy-Item -LiteralPath $bootWim -Destination $bootCopy -Force
$bootHash = (Get-FileHash -LiteralPath $bootCopy -Algorithm SHA256).Hash.ToLower()
Write-SubStep ("boot.wim: {0:N0} bytes, SHA256 {1}" -f $bootWimBytes, $bootHash)

# README first (it carries the measured per-part sizes and hashes), so
# its own hash can then join checksums.sha256.
$wimChunkLines = @($wimChunks | ForEach-Object { "- ``$($_.Name)`` — $($_.Bytes) bytes, SHA256 ``$($_.Sha256)``" }) -join "`n"
$isoChunkLines = @($isoChunks | ForEach-Object { "- ``$($_.Name)`` — $($_.Bytes) bytes, SHA256 ``$($_.Sha256)``" }) -join "`n"
$wimChunkJoin = ($wimChunks.Name -join '+')
$isoChunkJoin = ($isoChunks.Name -join '+')
$readmePath = Join-Path $outDir 'README-WimBuilder2-23H2.md'
$partLines = @($partRecords | ForEach-Object { "- ``$($_.Name)`` — $($_.Bytes) bytes, SHA256 ``$($_.Sha256)``" }) -join "`n"
$readme = @"
# Windows 11 23H2 (22631.2428) zh-CN Professional — WimBuilder2 base image

Source: UUP dump, full image "Windows 11, version 23H2 (22631.2428)",
build 22631.2428, amd64, language zh-CN, edition Professional.
Professional image index in install.wim: $proIndex (measured at build time).

install.wim as built: $installWimBytes bytes. boot.wim: $bootWimBytes bytes,
SHA256 ``$bootHash``.

## Split parts

$partLines

## WimBuilder2 cannot use the split files directly

WimBuilder2 mounts a single .wim (DismX /mount-wim or wimlib extract),
and DISM cannot mount a split .wim for servicing. Merge the parts back
into one install.wim first — all ``install*.swm`` files must be in the
same folder:

DISM (built into Windows, run as administrator):

```
Dism /Export-Image /SourceImageFile:install.swm /SWMFile:install*.swm /SourceIndex:$proIndex /DestinationImageFile:install.wim
```

or wimlib:

```
wimlib-imagex join install.wim install*.swm
```

Then verify the merged file before pointing WimBuilder2 at it:

```
Dism /Get-WimInfo /WimFile:install.wim
```

It must list Windows 11 Pro, version 10.0.22631.2428, amd64. Check the
part hashes against checksums.sha256 first
(``certutil -hashfile <file> SHA256`` or ``Get-FileHash``).

## Single install.wim as byte-split parts

Prefer a single install.wim over the .swm split above? Merge the byte
chunks back first — all ``install.wim.00*`` files must be in the same
folder:

$wimChunkLines

Windows:

```
copy /b $wimChunkJoin install.wim
```

Linux:

```
cat install.wim.00* > install.wim
```

Then verify the merged file before using it:

```
certutil -hashfile install.wim SHA256
```

It must equal ``$installWimHash``. Then check the image:

```
Dism /Get-WimInfo /WimFile:install.wim
```

It must list Windows 11 Pro, version 10.0.22631.2428, amd64, image
index $proIndex. Check the chunk hashes against checksums.sha256 first
(``certutil -hashfile <file> SHA256`` or ``Get-FileHash``).

## Full bootable ISO as byte-split parts

The complete ISO the UUP converter produced — unmodified, no files
added, boot untouched. Merge the byte chunks back first — all
``win11-23h2-22631.2428-zh-cn-professional.iso.00*`` files must be in
the same folder:

$isoChunkLines

Windows:

```
copy /b $isoChunkJoin win11-23h2-22631.2428-zh-cn-professional.iso
```

Linux:

```
cat win11-23h2-22631.2428-zh-cn-professional.iso.00* > win11-23h2-22631.2428-zh-cn-professional.iso
```

Then verify the merged file:

```
certutil -hashfile win11-23h2-22631.2428-zh-cn-professional.iso SHA256
```

It must equal ``$isoHash``. Then list the ISO top level (7-Zip):

```
7z l win11-23h2-22631.2428-zh-cn-professional.iso
```

It must contain bootmgr, efi/boot/bootx64.efi, sources/install.wim and
sources/boot.wim. Check the chunk hashes against checksums.sha256 first.

In WimBuilder2, select the merged install.wim as the source. The
boot.wim attached here is the native sources\boot.wim from the UUP ISO;
use it as the WimBuilder2 project requires.
"@
Set-Content -LiteralPath $readmePath -Value $readme -Encoding UTF8
$readmeBytes = (Get-Item -LiteralPath $readmePath).Length
$readmeHash = (Get-FileHash -LiteralPath $readmePath -Algorithm SHA256).Hash.ToLower()

$checksumsPath = Join-Path $outDir 'checksums.sha256'
$checksumLines = @()
foreach ($record in $partRecords) {
    $checksumLines += ("{0}  {1}" -f $record.Sha256, $record.Name)
}
$checksumLines += ("{0}  boot.wim" -f $bootHash)
$checksumLines += ("{0}  README-WimBuilder2-23H2.md" -f $readmeHash)
foreach ($chunk in $wimChunks) {
    $checksumLines += ("{0}  {1}" -f $chunk.Sha256, $chunk.Name)
}
foreach ($chunk in $isoChunks) {
    $checksumLines += ("{0}  {1}" -f $chunk.Sha256, $chunk.Name)
}
# Whole-file hashes of the merged files, as comment lines: they verify
# the result of the merge, not a file shipped in this folder.
$checksumLines += ("# install.wim (merged from {0}): {1}" -f ($wimChunks.Name -join ', '), $installWimHash)
$checksumLines += ("# win11-23h2-22631.2428-zh-cn-professional.iso (merged from {0}): {1}" -f ($isoChunks.Name -join ', '), $isoHash)
$checksumLines | Set-Content -LiteralPath $checksumsPath -Encoding ASCII

# Release asset gate: every asset must be non-empty and under GitHub's
# 2 GiB per-asset cap. Over the cap fails the build here — never silently
# skip an asset (the user would download an incomplete image).
$assetPaths = @($parts.FullName) + @($wimChunks.Path) + @($isoChunks.Path) + @($bootCopy, $checksumsPath, $readmePath)
foreach ($asset in $assetPaths) {
    $size = (Get-Item -LiteralPath $asset).Length
    Assert-True -Condition ($size -gt 0) -Message "release asset is empty: $asset"
    Assert-True -Condition ($size -lt 2GB) -Message (
        "release asset over the 2 GiB cap: $asset is $size bytes")
}
Write-Step ("release assets: {0} files, all non-empty and under 2 GiB" -f $assetPaths.Count)

$runNumber = if ($env:GITHUB_RUN_NUMBER) { $env:GITHUB_RUN_NUMBER } else { 'local' }
$tag = "win11-23h2-22631.2428-zh-cn-professional-20261204-r$runNumber"
$title = 'Windows 11 23H2 (22631.2428) zh-CN Professional — WimBuilder2 base image'
$assetLines = @($partRecords | ForEach-Object { "$($_.Name): $($_.Bytes) bytes, SHA256 $($_.Sha256)" }) -join "`n"
$wimChunkNoteLines = @($wimChunks | ForEach-Object { "$($_.Name): $($_.Bytes) bytes, SHA256 $($_.Sha256)" }) -join "`n"
$isoChunkNoteLines = @($isoChunks | ForEach-Object { "$($_.Name): $($_.Bytes) bytes, SHA256 $($_.Sha256)" }) -join "`n"
$notes = @"
Windows 11 23H2 (22631.2428) zh-CN Professional base image for WimBuilder2, run $runNumber.
UUP uuid 2871d66d-99c8-4ca9-932a-b1e007bea7ea; Professional image index $proIndex.
install.wim as built: $installWimBytes bytes (split into $($parts.Count) parts).
boot.wim: $bootWimBytes bytes, SHA256 $bootHash.

$assetLines

Single install.wim as byte-split chunks (merge with copy /b or cat, verify
against SHA256 $installWimHash, then Dism /Get-WimInfo):

$wimChunkNoteLines

Full bootable ISO as byte-split chunks (merge with copy /b or cat, verify
against SHA256 $isoHash, then 7z l must list bootmgr, efi/boot/bootx64.efi,
sources/install.wim, sources/boot.wim):

$isoChunkNoteLines

WimBuilder2 cannot use the split files directly: merge them back into a
single install.wim first — see README-WimBuilder2-23H2.md for the DISM /
wimlib merge commands (use SourceIndex $proIndex) and the post-merge
verification (Dism /Get-WimInfo must list Windows 11 Pro, 10.0.22631.2428,
amd64).
"@

$manifestPath = Join-Path $outDir '23h2-image-manifest.json'
[pscustomobject]@{
    Tag             = $tag
    Title           = $title
    Notes           = $notes
    ProIndex        = $proIndex
    InstallWimBytes = $installWimBytes
    BootWimBytes    = $bootWimBytes
    BootWimSha256   = $bootHash
    PartCount       = $parts.Count
    InstallWimSha256 = $installWimHash
    IsoBytes        = $isoBytes
    IsoSha256       = $isoHash
    IsoTopLevel     = @($isoRequired)
    WimChunkCount   = $wimChunks.Count
    IsoChunkCount   = $isoChunks.Count
    Assets          = @($assetPaths)
} | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $manifestPath -Encoding UTF8

if ($env:GITHUB_ENV) {
    @(
        "IMAGE23H2_TAG=$tag"
        "IMAGE23H2_MANIFEST=$manifestPath"
        "IMAGE23H2_PRO_INDEX=$proIndex"
        "IMAGE23H2_INSTALL_WIM_BYTES=$installWimBytes"
        "IMAGE23H2_INSTALL_WIM_SHA256=$installWimHash"
        "IMAGE23H2_ISO_BYTES=$isoBytes"
        "IMAGE23H2_ISO_SHA256=$isoHash"
    ) | Add-Content -LiteralPath $env:GITHUB_ENV
}

Write-Step ("23H2 image ready: tag $tag, $($parts.Count) split parts, $($wimChunks.Count) install.wim chunks, $($isoChunks.Count) ISO chunks, Professional index $proIndex")
return [pscustomobject]@{
    Tag             = $tag
    ManifestPath    = $manifestPath
    ProIndex        = $proIndex
    InstallWimBytes = $installWimBytes
    InstallWimSha256 = $installWimHash
    IsoBytes        = $isoBytes
    IsoSha256       = $isoHash
    PartCount       = $parts.Count
    WimChunkCount   = $wimChunks.Count
    IsoChunkCount   = $isoChunks.Count
    Assets          = @($assetPaths)
}
