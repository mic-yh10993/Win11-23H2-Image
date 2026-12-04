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

    It 'does not install the ADK or oscdimg (no ISO is built here)' {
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

    It 'never uploads the whole ISO or the unsplit install.wim' {
        $script:script | Should -Match 'removed source ISO'
        $script:script | Should -Match 'removed unsplit install\.wim'
        $script:script | Should -Match '23h2-image-manifest\.json'
    }
}
