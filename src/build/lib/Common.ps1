#Requires -Version 7.0
<#
.SYNOPSIS
    Shared helpers for the MICPE build: logging, assertions, temp directories.

.DESCRIPTION
    Every build library dot-sources this file. Functions here must stay free of
    external dependencies so they can run on any PowerShell 7 host.
#>

Set-StrictMode -Version Latest

function Write-Step {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [string] $Message
    )

    Write-Host "==> $Message"
}

function Write-SubStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [string] $Message
    )

    Write-Host "    - $Message"
}

function Write-Warn {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [string] $Message
    )

    Write-Host "!!! $Message" -ForegroundColor Yellow
}

function Assert-True {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [bool] $Condition,

        [Parameter(Mandatory = $true)]
        [string] $Message
    )

    if (-not $Condition) {
        throw [System.InvalidOperationException]::new($Message)
    }
}

function Assert-PathExists {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $Path,

        [string] $Label
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        $what = if ($Label) { $Label } else { 'Path' }
        throw [System.InvalidOperationException]::new("${what} not found: $Path")
    }
}

function Test-ScriptInvokesCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $Path,

        [Parameter(Mandatory = $true)]
        [string] $CommandName
    )

    # Parse the script and look for a real command invocation. A plain text
    # search would also match comments and strings that merely mention the
    # command name, which is documentation, not a call.
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref] $tokens, [ref] $errors)
    if ($errors.Count -gt 0) {
        throw [System.InvalidOperationException]::new("failed to parse ${Path}: $($errors[0].Message)")
    }

    $found = $ast.FindAll(
        {
            param($node)
            $node -is [System.Management.Automation.Language.CommandAst] -and
                $node.CommandElements.Count -gt 0 -and
                $node.CommandElements[0].Extent.Text -eq $CommandName
        },
        $true)
    return (@($found).Count -gt 0)
}

function Format-ByteSize {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [long] $Bytes
    )

    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N1} KB' -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

function Assert-FileSize {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $Path,

        [Parameter(Mandatory = $true)]
        [long] $MaxBytes,

        [Parameter(Mandatory = $true)]
        [string] $Label
    )

    Assert-PathExists -Path $Path -Label $Label

    $actual = (Get-Item -LiteralPath $Path).Length
    if ($actual -gt $MaxBytes) {
        throw [System.InvalidOperationException]::new(
            ("{0} is {1}, exceeding the {2} limit (by {3})" -f
                $Label,
                (Format-ByteSize -Bytes $actual),
                (Format-ByteSize -Bytes $MaxBytes),
                (Format-ByteSize -Bytes ($actual - $MaxBytes))))
    }

    Write-SubStep ("{0} = {1} (limit {2})" -f $Label, (Format-ByteSize -Bytes $actual), (Format-ByteSize -Bytes $MaxBytes))
}

function Get-MicpeTempDir {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $Root
    )

    $dir = Join-Path $Root 'micpe-tmp'
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    return $dir
}

function Split-FileIntoChunks {
    <#
    .SYNOPSIS
        Split a file into numbered byte chunks (name.001, name.002, ...)
        for Release upload under the 2 GiB per-asset cap.

    .DESCRIPTION
        Streaming copy with a 1 MB buffer: the source is read once and each
        chunk is hashed as it is written, so no whole-file buffering and no
        second read for the chunk hashes. A source that ends exactly on a
        chunk boundary leaves an empty trailing chunk, which is deleted
        instead of shipped. Returns one record per chunk (Name, Path,
        Bytes, Sha256).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $Path,

        [Parameter(Mandatory = $true)]
        [string] $OutDir,

        [Parameter(Mandatory = $true)]
        [string] $BaseName,

        [long] $ChunkSizeBytes = (1900MB)
    )

    Assert-PathExists -Path $Path -Label 'file to split'
    if (-not (Test-Path -LiteralPath $OutDir)) {
        New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
    }
    Assert-True -Condition ($ChunkSizeBytes -gt 0) -Message (
        "chunk size must be positive, got $ChunkSizeBytes bytes")

    $records = [System.Collections.Generic.List[object]]::new()
    $buffer = New-Object byte[] (1MB)
    $index = 0
    $source = [System.IO.File]::OpenRead($Path)
    try {
        while ($true) {
            $index++
            $chunkName = ('{0}.{1:D3}' -f $BaseName, $index)
            $chunkPath = Join-Path $OutDir $chunkName
            $sha = [System.Security.Cryptography.SHA256]::Create()
            try {
                $chunkStream = [System.IO.File]::Create($chunkPath)
                try {
                    $remaining = $ChunkSizeBytes
                    while ($remaining -gt 0) {
                        $toRead = [Math]::Min($buffer.Length, $remaining)
                        $read = $source.Read($buffer, 0, [int] $toRead)
                        if ($read -le 0) { break }
                        $chunkStream.Write($buffer, 0, $read)
                        $sha.TransformBlock($buffer, 0, $read, $buffer, 0) | Out-Null
                        $remaining -= $read
                    }
                }
                finally {
                    $chunkStream.Dispose()
                }
            }
            finally {
                $sha.TransformFinalBlock([byte[]]::new(0), 0, 0) | Out-Null
            }
            $chunkBytes = (Get-Item -LiteralPath $chunkPath).Length
            if ($chunkBytes -eq 0) {
                # The source ended exactly on a chunk boundary: drop the
                # empty trailing chunk instead of shipping it.
                Remove-Item -LiteralPath $chunkPath -Force
                break
            }
            $hash = (($sha.Hash | ForEach-Object { $_.ToString('x2') }) -join '')
            $records.Add([pscustomobject]@{
                Name   = $chunkName
                Path   = $chunkPath
                Bytes  = $chunkBytes
                Sha256 = $hash
            })
            if ($chunkBytes -lt $ChunkSizeBytes) { break }
        }
    }
    finally {
        $source.Dispose()
    }
    # Plain return: the caller wraps with @(...) so 0/1/many chunks all
    # come back as an array. (return ,$records would hand back the List
    # itself as a single element and break .Count at the call site.)
    return $records
}

function Join-FileChunks {
    <#
    .SYNOPSIS
        Join numbered byte chunks back into one file, streaming.

    .DESCRIPTION
        Concatenates the given chunks in order and returns the SHA256 of
        the joined file, so the caller can verify it against the
        whole-file hash recorded before the split.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string[]] $ChunkPaths,

        [Parameter(Mandatory = $true)]
        [string] $Destination
    )

    Assert-True -Condition ($ChunkPaths.Count -gt 0) -Message 'no chunks given to join'
    $buffer = New-Object byte[] (1MB)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $dest = [System.IO.File]::Create($Destination)
        try {
            foreach ($chunk in $ChunkPaths) {
                Assert-PathExists -Path $chunk -Label 'chunk to join'
                $stream = [System.IO.File]::OpenRead($chunk)
                try {
                    while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                        $dest.Write($buffer, 0, $read)
                        $sha.TransformBlock($buffer, 0, $read, $buffer, 0) | Out-Null
                    }
                }
                finally {
                    $stream.Dispose()
                }
            }
        }
        finally {
            $dest.Dispose()
        }
    }
    finally {
        $sha.TransformFinalBlock([byte[]]::new(0), 0, 0) | Out-Null
    }
    return (($sha.Hash | ForEach-Object { $_.ToString('x2') }) -join '')
}

function Assert-FreeSpace {
    <#
    .SYNOPSIS
        Fail loudly unless the drive holding a path has room for a
        planned large write plus a 1 GB safety margin.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $Path,

        [Parameter(Mandatory = $true)]
        [long] $NeededBytes,

        [string] $Label = 'free space'
    )

    $resolved = (Resolve-Path -LiteralPath $Path).Path
    $root = [System.IO.Path]::GetPathRoot($resolved)
    $free = ([System.IO.DriveInfo]::new($root)).AvailableFreeSpace
    Assert-True -Condition ($free -gt ($NeededBytes + 1GB)) -Message (
        "{0}: need {1} free on {2}, only {3} available" -f $Label,
        (Format-ByteSize -Bytes ($NeededBytes + 1GB)), $root,
        (Format-ByteSize -Bytes $free))
    Write-SubStep ("{0}: {1} free on {2}" -f $Label, (Format-ByteSize -Bytes $free), $root)
}
