BeforeAll {
    . "$PSScriptRoot/../src/build/lib/Common.ps1"
    . "$PSScriptRoot/../src/build/lib/BaseImage.ps1"
    $script:TempRoot = [System.IO.Path]::GetTempPath()
}

Describe 'Assert-UupBuildUuid' {
    BeforeAll {
        # Shape of api.uupdump.net/listid.php?search=22631.2428 as verified
        # 2026-12-03: the full image and the cumulative update share the
        # build number under different uuids (plus arm64 entries).
        $script:ListIdFake = {
            param($url)
            @{
                response = @{
                    builds = [ordered]@{
                        '1' = [pscustomobject]@{ uuid = '2871d66d-99c8-4ca9-932a-b1e007bea7ea'; build = '22631.2428'; arch = 'amd64'; title = 'Windows 11, version 23H2 (22631.2428)' }
                        '2' = [pscustomobject]@{ uuid = 'f3bbc9fb-3d60-465b-93ea-2ef7a040ec11'; build = '22631.2428'; arch = 'amd64'; title = 'Cumulative Update for Windows 11 Version 23H2 (22631.2428)' }
                        '3' = [pscustomobject]@{ uuid = 'arm64-full-uuid'; build = '22631.2428'; arch = 'arm64'; title = 'Windows 11, version 23H2 (22631.2428)' }
                        '4' = [pscustomobject]@{ uuid = 'arm64-cu-uuid'; build = '22631.2428'; arch = 'arm64'; title = 'Cumulative Update for Windows 11 Version 23H2 (22631.2428)' }
                    }
                }
            }
        }
        $script:FullUuid = '2871d66d-99c8-4ca9-932a-b1e007bea7ea'
        $script:FullTitle = 'Windows 11, version 23H2 (22631.2428)'
    }

    It 'accepts the exact full-image uuid' {
        $result = Assert-UupBuildUuid -Uuid $script:FullUuid -Build '22631.2428' -Title $script:FullTitle -Invoke $script:ListIdFake
        $result.Uuid | Should -Be $script:FullUuid
        $result.Build | Should -Be '22631.2428'
        $result.Arch | Should -Be 'amd64'
    }

    It 'rejects the cumulative-update uuid even with the right build number' {
        # The CU entry is only an update package, not a full image. Asking
        # for it with the full-image title must fail on the title, not
        # silently return the CU.
        { Assert-UupBuildUuid -Uuid 'f3bbc9fb-3d60-465b-93ea-2ef7a040ec11' -Build '22631.2428' -Title $script:FullTitle -Invoke $script:ListIdFake } |
            Should -Throw "*title*"
    }

    It 'rejects a wrong title for the right uuid' {
        { Assert-UupBuildUuid -Uuid $script:FullUuid -Build '22631.2428' -Title 'Windows 11, version 22H2 (22621.1105)' -Invoke $script:ListIdFake } |
            Should -Throw "*title*"
    }

    It 'rejects a wrong build for the right uuid' {
        { Assert-UupBuildUuid -Uuid $script:FullUuid -Build '22631.1' -Title $script:FullTitle -Invoke $script:ListIdFake } |
            Should -Throw "*build*"
    }

    It 'rejects an arm64 uuid for the amd64 request' {
        { Assert-UupBuildUuid -Uuid 'arm64-full-uuid' -Build '22631.2428' -Title $script:FullTitle -Invoke $script:ListIdFake } |
            Should -Throw "*arch*"
    }

    It 'throws when the uuid is absent from the listing' {
        { Assert-UupBuildUuid -Uuid '00000000-0000-0000-0000-000000000000' -Build '22631.2428' -Title $script:FullTitle -Invoke $script:ListIdFake } |
            Should -Throw "*no entry with uuid*"
    }

    It 'throws when listid.php returns no builds' {
        $empty = { param($url) @{ response = @{ builds = @{} } } }
        { Assert-UupBuildUuid -Uuid $script:FullUuid -Build '22631.2428' -Title $script:FullTitle -Invoke $empty } |
            Should -Throw '*uupdump*'
    }
}
