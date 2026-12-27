BeforeAll {
    $script:RepositoryRoot = Split-Path -Parent $PSScriptRoot
    $script:ReleaseScript = Join-Path $script:RepositoryRoot 'scripts/New-ReleaseArtifacts.ps1'
}

Describe 'Release artifact generation' {
    It 'produces byte-identical prerelease artifacts and an SPDX 2.3 SBOM' {
        $first = Join-Path $TestDrive 'first'
        $second = Join-Path $TestDrive 'second'
        & $script:ReleaseScript -Version 'v0.1.0-rc.1' -OutputDirectory $first
        & $script:ReleaseScript -Version 'v0.1.0-rc.1' -OutputDirectory $second

        $firstFiles = @(Get-ChildItem -LiteralPath $first -File | Sort-Object Name)
        $secondFiles = @(Get-ChildItem -LiteralPath $second -File | Sort-Object Name)
        $firstFiles.Name | Should -Be $secondFiles.Name
        foreach ($file in $firstFiles) {
            (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash |
                Should -Be (Get-FileHash -LiteralPath (Join-Path $second $file.Name) -Algorithm SHA256).Hash
        }

        $zip = [System.IO.Compression.ZipFile]::OpenRead(($firstFiles | Where-Object Extension -EQ '.zip').FullName)
        try {
            foreach ($entry in $zip.Entries) {
                # Unix regular file with mode 0644. The high word is stored in the ZIP central directory.
                (($entry.ExternalAttributes -shr 16) -band 0xffff) | Should -Be 0x81a4 -Because $entry.FullName
            }
        }
        finally { $zip.Dispose() }

        $sbom = Get-Content -LiteralPath ($firstFiles | Where-Object Name -Like '*.spdx.json').FullName -Raw |
            ConvertFrom-Json
        $sbom.spdxVersion | Should -Be 'SPDX-2.3'
        $sbom.packages.Count | Should -BeGreaterThan 1
        @($sbom.packages | Group-Object SPDXID | Where-Object Count -gt 1).Count | Should -Be 0
        $sbom.packages[0].licenseDeclared | Should -Be 'Unlicense'
        (Get-Content -LiteralPath (Join-Path $first 'SHA256SUMS')).Count | Should -Be 2
    }

    It 'produces a stable release after required live evidence is approved' {
        {
            & $script:ReleaseScript -Version 'v1.0.0' -OutputDirectory (Join-Path $TestDrive 'stable')
        } | Should -Not -Throw
        Get-Content -LiteralPath $script:ReleaseScript -Raw | Should -Match 'stableReleaseApproved -ne \$true'
    }

    It 'rejects a version that is not strict SemVer' -ForEach @(
        'v01.0.0-rc.1',
        'v1.00.0-rc.1',
        'v1.0.03-rc.1',
        'v1.0.0-01',
        'v1.0.0-rc..1',
        'v1.0.0-rc.',
        'v1.0.0-',
        'v1.0.0+build..1',
        '1.0.0-rc.1'
    ) {
        {
            & $script:ReleaseScript -Version $_ -OutputDirectory (Join-Path $TestDrive 'invalid')
        } | Should -Throw
    }
}

Describe 'Release publication workflow' {
    It 'publishes only on new protected tag pushes after verifying exact build assets' {
        $workflow = Get-Content -LiteralPath (Join-Path $script:RepositoryRoot '.github/workflows/release.yml') -Raw
        $verifySource = Get-Content -LiteralPath (Join-Path $script:RepositoryRoot 'scripts/Verify-ReleaseSource.sh') -Raw
        $workflow | Should -Match '(?s)on:\s+push:\s+tags:\s+- ''v\*''\s+workflow_dispatch:'
        $workflow | Should -Match 'github.ref_protected && github.event.created && !github.event.deleted'
        $workflow | Should -Match "!github.event.forced && github.ref_name != 'v1.0.0'"
        $workflow | Should -Not -Match 'inputs\.publish'
        $workflow | Should -Not -Match '(?m)^\s+environment:'
        $workflow | Should -Match "if: github\.event_name == 'push' && needs\.build\.outputs\.tag_sha != ''"
        $workflow | Should -Match 'EXPECTED_TAG_SHA: \$\{\{ needs\.build\.outputs\.tag_sha \}\}'
        $workflow | Should -Match 'artifact-ids: \$\{\{ steps\.require_artifact\.outputs\.artifact_id \}\}'
        $workflow | Should -Match 'bash scripts/Verify-ReleaseAssets\.sh\r?\n\s+bash scripts/Verify-ReleaseSource\.sh'
        $workflow | Should -Match '--verify-tag'
        $workflow | Should -Match 'release_args\+=\(--prerelease\)'
        $workflow | Should -Match 'release_args\+=\(--latest\)'
        $workflow | Should -Not -Match '--target|--method\s+POST'
        $verifySource | Should -Not -Match '\.verification\b|git verify-tag'
        $verifySource | Should -Match '\$GITHUB_REF_PROTECTED" != true'
        $verifySource | Should -Match '/git/ref/heads/\$encoded_branch'
        $verifySource | Should -Match '\.object\.type == "tag"'
        $verifySource | Should -Match '\.object\.type == "commit" and \.object\.sha == \$commit'
        $verifySource | Should -Match '\$\{EXPECTED_TAG_SHA-\$tag_sha\}" != "\$tag_sha"'
        $verifySource | Should -Not -Match '--method\s+POST'
    }

    It 'includes template notices in the existing attested and checksummed release set' {
        $workflow = Get-Content -LiteralPath (Join-Path $script:RepositoryRoot '.github/workflows/release.yml') -Raw
        $verifyAssets = Get-Content -LiteralPath (Join-Path $script:RepositoryRoot 'scripts/Verify-ReleaseAssets.sh') -Raw
        $noticeStep = $workflow.IndexOf('Include the solution update notice')
        $attestStep = $workflow.IndexOf('Attest release assets')
        $noticeStep | Should -BeGreaterThan 0
        $attestStep | Should -BeGreaterThan $noticeStep
        $workflow | Should -Match 'sha256sum azd-solution-update\.json >> SHA256SUMS'
        $verifyAssets | Should -Match '--template-notice'
        $verifyAssets | Should -Match 'cmp -- "\$notice_asset"'
        $verifyAssets | Should -Match 'expected\+=\("\$notice_asset"\)'
        $verifyAssets | Should -Match 'gh attestation verify "\$asset"'
    }
}
