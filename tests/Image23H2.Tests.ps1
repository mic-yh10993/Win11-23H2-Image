BeforeAll {
    $repoRoot = Split-Path -Parent $PSScriptRoot
}

Describe '23H2 image workflow' {
    BeforeAll {
        $script:workflow = Get-Content -LiteralPath (Join-Path $repoRoot '.github/workflows/image-23h2.yml') -Raw
        $script:script = Get-Content -LiteralPath (Join-Path $repoRoot 'src/build/Build-23H2Image.ps1') -Raw
    }

    It 'runs on windows-2025 with the 6 hour ceiling' {
        $script:workflow | Should -Match 'windows-2025'
        $script:workflow | Should -Match 'timeout-minutes:\s*360'
    }

    It 'is manual dispatch only (no push or pull trigger)' {
        $script:workflow | Should -Match 'workflow_dispatch'
        $script:workflow | Should -Not -Match '(?m)^\s+push:'
        $script:workflow | Should -Not -Match '(?m)^\s+pull_request:'
    }

    It 'does not touch build.yml or the MIC-PE mainline' {
        $script:workflow | Should -Not -Match 'Build-Micpe\.ps1'
        $script:workflow | Should -Not -Match 'Build-CleanPe\.ps1'
    }

    It 'installs 7zip and wimlib and verifies both on PATH' {
        $script:workflow | Should -Match 'choco install 7zip'
        $script:workflow | Should -Match 'choco install wimlib'
        $script:workflow | Should -Match '7z not found on PATH after installing 7zip'
        $script:workflow | Should -Match 'wimlib-imagex not found on PATH after installing wimlib'
    }

    It 'does not install the ADK or oscdimg (the ISO comes from the converter, not oscdimg)' {
        # The workflow's own comment names the tools it deliberately
        # skips, so assert on the install commands, not the bare words.
        $script:workflow | Should -Not -Match 'choco install windows-adk'
        $script:workflow | Should -Not -Match 'Get-Command oscdimg'
        $script:workflow | Should -Not -Match 'oscdimg\.exe'
    }

    It 'does no QEMU verification and installs no Office or Chrome' {
        $script:workflow | Should -Not -Match 'qemu'
        $script:workflow | Should -Not -Match 'QEMU'
        $script:script | Should -Not -Match 'qemu-system'
        $script:script | Should -Not -Match 'Install-Chrome'
        $script:script | Should -Not -Match 'Install-Office'
    }

    It 'runs the 23H2 image script and publishes through Publish-CleanRelease' {
        $script:workflow | Should -Match 'Build-23H2Image\.ps1'
        $script:workflow | Should -Match 'Publish-CleanRelease'
    }

    It 'uploads the Release only on a manual dispatch with a manifest' {
        $script:workflow | Should -Match "github\.event_name == 'workflow_dispatch'"
        $script:workflow | Should -Match 'IMAGE23H2_MANIFEST'
    }

    It 'does not silence the Release upload (the primary channel must still fail loudly)' {
        $pattern = "(?s)- name: Upload 23H2 image to Release\n(?:.*?\n)*?.*?Publish-CleanRelease"
        $m = [regex]::Match($script:workflow, $pattern)
        $m.Success | Should -BeTrue -Because 'the Release upload step must exist'
        $m.Value | Should -Not -Match 'continue-on-error' -Because 'a failed Release upload must fail the run'
    }
}

Describe '23H2 image script' {
    BeforeAll {
        $script:script = Get-Content -LiteralPath (Join-Path $repoRoot 'src/build/Build-23H2Image.ps1') -Raw
    }

    It 'pins the exact 23H2 full-image uuid and rejects the CU uuid in a comment' {
        $script:script | Should -Match '2871d66d-99c8-4ca9-932a-b1e007bea7ea'
        $script:script | Should -Match 'f3bbc9fb-3d60-465b-93ea-2ef7a040ec11'
        $script:script | Should -Match 'Assert-UupBuildUuid'
    }

    It 'downloads zh-cn professional and applies the clean-rebuild ConvertConfig overrides' {
        $script:script | Should -Match "New-UupDownloadPackage"
        $script:script | Should -Match "AddUpdates\s*=\s*'1'"
        $script:script | Should -Match "Cleanup\s*=\s*'1'"
        $script:script | Should -Match "ResetBase\s*=\s*'0'"
        $script:script | Should -Match "SkipApps\s*=\s*'0'"
        $script:script | Should -Match "SkipEdge\s*=\s*'1'"
        $script:script | Should -Match "NetFx3\s*=\s*'0'"
        $script:script | Should -Match "wim2esd\s*=\s*'0'"
        $script:script | Should -Match "wim2swm\s*=\s*'0'"
        $script:script | Should -Match "StartVirtual\s*=\s*'0'"
    }

    It 'pre-seeds aria2c against the pinned hash and patches the bundled verifier' {
        $script:script | Should -Match 'b9cd71b275af11b63c33457b0f43f2f2675937070c563e195f223efd7fa4c74b'
        $script:script | Should -Match 'Repair-UupAria2Script'
    }

    It 'retries the converter up to 3 times' {
        $script:script | Should -Match 'Invoke-NetworkWithRetry'
        $script:script | Should -Match '-MaxAttempts 3'
        $script:script | Should -Match 'uup_download_windows\.cmd'
    }

    It 'resolves the Professional index from the built install.wim instead of assuming it' {
        $script:script | Should -Match 'Get-WimImageIndexByEdition'
        $script:script | Should -Match "Edition 'Professional'"
    }

    It 'ships the aria2 verifier replacement Repair-UupAria2Script defaults to' {
        # run 47287969853 died here: the file was missing from the new repo,
        # so Assert-PathExists threw before the converter ever ran.
        $replacement = Join-Path $repoRoot 'src/build/uup/get_aria2.ps1'
        Test-Path -LiteralPath $replacement | Should -BeTrue
        $replacementContent = Get-Content -LiteralPath $replacement -Raw
        $replacementContent | Should -Match 'b9cd71b275af11b63c33457b0f43f2f2675937070c563e195f223efd7fa4c74b'
        $replacementContent | Should -Match '\[System\.Security\.Cryptography\.SHA256\]::Create\(\)'
    }

    It 'splits install.wim with wimlib at 1900 MB per part and requires at least 2 parts' {
        $script:script | Should -Match 'wimlib-imagex split'
        $script:script | Should -Match '\$SplitSizeMb = 1900'
        $script:script | Should -Match '--check'
        $script:script | Should -Match '\$parts\.Count -ge 2'
    }

    It 'fails the build when any release asset is empty or over the 2 GiB cap' {
        $script:script | Should -Match 'release asset is empty'
        $script:script | Should -Match 'release asset over the 2 GiB cap'
        $script:script | Should -Match '\$size -lt 2GB'
    }

    It 'writes checksums.sha256 and the WimBuilder2 README with the measured index' {
        $script:script | Should -Match 'checksums\.sha256'
        $script:script | Should -Match 'README-WimBuilder2-23H2\.md'
        $script:script | Should -Match 'wimlib-imagex join install\.wim install\*\.swm'
        $script:script | Should -Match 'Dism /Export-Image'
        $script:script | Should -Match 'Dism /Get-WimInfo'
    }

    It 'never hardcodes SourceIndex 1 in the merge instructions' {
        $script:script | Should -Not -Match 'SourceIndex:1'
        $script:script | Should -Match 'SourceIndex:\$proIndex'
    }

    It 'uses the win11-23h2 tag scheme and the WimBuilder2 base image title' {
        $script:script | Should -Match 'win11-23h2-22631\.2428-zh-cn-professional-'
        $script:script | Should -Match 'WimBuilder2 base image'
    }

    It 'deletes the whole ISO and the unsplit install.wim after chunking them' {
        $script:script | Should -Match 'removed source ISO'
        $script:script | Should -Match 'removed unsplit install\.wim'
        $script:script | Should -Match '23h2-image-manifest\.json'
    }
}

Describe 'byte-split chunk helpers' {
    BeforeAll {
        . (Join-Path $repoRoot 'src/build/lib/Common.ps1')
    }

    It 'splits a file into numbered chunks and joins them back byte-identical' {
        $source = Join-Path $TestDrive 'sample.bin'
        $bytes = New-Object byte[] 3072
        (New-Object System.Random 42).NextBytes($bytes)
        [System.IO.File]::WriteAllBytes($source, $bytes)
        $originalHash = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash.ToLower()

        $outDir = Join-Path $TestDrive 'chunks'
        $chunks = @(Split-FileIntoChunks -Path $source -OutDir $outDir -BaseName 'sample.bin' -ChunkSizeBytes 1024)
        $chunks.Count | Should -Be 3
        $chunks.Name | Should -Be @('sample.bin.001', 'sample.bin.002', 'sample.bin.003')
        $chunks.Bytes | Should -Be @(1024, 1024, 1024)
        foreach ($chunk in $chunks) {
            $chunk.Sha256 | Should -Match '^[0-9a-f]{64}$'
        }

        $joined = Join-Path $TestDrive 'joined.bin'
        $joinedHash = Join-FileChunks -ChunkPaths @($chunks.Path) -Destination $joined
        $joinedHash | Should -Be $originalHash
        (Get-FileHash -LiteralPath $joined -Algorithm SHA256).Hash.ToLower() | Should -Be $originalHash
    }

    It 'drops the empty trailing chunk when the source ends on a chunk boundary' {
        $source = Join-Path $TestDrive 'exact.bin'
        $bytes = New-Object byte[] 2048
        (New-Object System.Random 7).NextBytes($bytes)
        [System.IO.File]::WriteAllBytes($source, $bytes)
        $outDir = Join-Path $TestDrive 'exact-chunks'
        $chunks = @(Split-FileIntoChunks -Path $source -OutDir $outDir -BaseName 'exact.bin' -ChunkSizeBytes 1024)
        $chunks.Count | Should -Be 2
        $chunks.Name | Should -Be @('exact.bin.001', 'exact.bin.002')
    }

    It 'fails free-space checks loudly instead of starting a copy that cannot fit' {
        Assert-FreeSpace -Path $TestDrive -NeededBytes 1024 -Label 'test space'
        { Assert-FreeSpace -Path $TestDrive -NeededBytes ([long]::MaxValue - 1GB) -Label 'absurd need' } |
            Should -Throw '*need*'
    }
}

Describe '23H2 byte-split chunks in the build script' {
    BeforeAll {
        $script:script = Get-Content -LiteralPath (Join-Path $repoRoot 'src/build/Build-23H2Image.ps1') -Raw
    }

    It 'byte-splits the unsplit install.wim and the whole ISO at 1900 MB per chunk' {
        $script:script | Should -Match 'Split-FileIntoChunks'
        $script:script | Should -Match "BaseName 'install\.wim'"
        $script:script | Should -Match 'win11-23h2-22631\.2428-zh-cn-professional\.iso'
        $script:script | Should -Match 'ChunkSizeBytes \(\$SplitSizeMb \* 1MB\)'
    }

    It 'requires at least 2 chunks for both the install.wim and the ISO' {
        $script:script | Should -Match '\$wimChunks\.Count -ge 2'
        $script:script | Should -Match '\$isoChunks\.Count -ge 2'
    }

    It 'hashes the whole install.wim and ISO before chunking and deletes the originals after' {
        $script:script | Should -Match '\$installWimHash'
        $script:script | Should -Match '\$isoHash'
        $script:script | Should -Match 'removed unsplit install\.wim'
        $script:script | Should -Match 'removed source ISO'
    }

    It 'checks free space before each chunking step' {
        $matches = [regex]::Matches($script:script, 'Assert-FreeSpace')
        $matches.Count | Should -BeGreaterOrEqual 2
    }

    It 'verifies the ISO top-level structure with 7z before chunking' {
        $script:script | Should -Match '7z l'
        $script:script | Should -Match 'bootmgr'
        $script:script | Should -Match 'bootx64\.efi'
        $script:script | Should -Match 'sources/install\.wim'
        $script:script | Should -Match 'sources/boot\.wim'
    }

    It 'README carries the copy /b and cat merge commands and both whole-file hashes' {
        $script:script | Should -Match 'copy /b'
        $script:script | Should -Match 'cat install\.wim\.00\*'
        $script:script | Should -Match 'cat win11-23h2-22631\.2428-zh-cn-professional\.iso\.00\*'
        $script:script | Should -Match 'It must equal ``\$installWimHash``'
        $script:script | Should -Match 'It must equal ``\$isoHash``'
    }

    It 'checksums.sha256 lists chunk hashes and the whole-file hashes as comments' {
        $script:script | Should -Match 'install\.wim \(merged from'
        $script:script | Should -Match 'iso \(merged from'
    }

    It 'release asset gate covers the new chunks' {
        $script:script | Should -Match '\$wimChunks\.Path'
        $script:script | Should -Match '\$isoChunks\.Path'
    }

    It 'manifest records both whole-file hashes and both chunk counts' {
        $script:script | Should -Match 'InstallWimSha256'
        $script:script | Should -Match 'IsoSha256'
        $script:script | Should -Match 'WimChunkCount'
        $script:script | Should -Match 'IsoChunkCount'
    }
}
