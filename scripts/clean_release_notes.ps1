$ErrorActionPreference = 'Stop'

function Clean-ZigReleaseNotes([string]$htmlPath, [string]$outMdPath, [string]$version) {
    Write-Host "Processing $($version) from $htmlPath..."
    $html = Get-Content -Path $htmlPath -Raw -Encoding utf8

    # Strip the section anchor links in headings
    $html = [System.Text.RegularExpressions.Regex]::Replace($html, '(?s)<a class="hdr"[^>]*>§</a>', '')

    # Convert code blocks with proper triple backticks
    $codeBlockZig = "`n" + '```zig' + "`n`$1`n" + '```'
    $codeBlockText = "`n" + '```text' + "`n`$1`n" + '```'
    $html = [System.Text.RegularExpressions.Regex]::Replace($html, '(?s)<pre[^>]*><code[^>]*>(.*?)</code></pre>', $codeBlockZig)
    $html = [System.Text.RegularExpressions.Regex]::Replace($html, '(?s)<pre[^>]*>(.*?)</pre>', $codeBlockText)
    $html = [System.Text.RegularExpressions.Regex]::Replace($html, '(?s)<code[^>]*>(.*?)</code>', '`$1`')

    # Clean headers
    $html = [System.Text.RegularExpressions.Regex]::Replace($html, '(?s)<h1[^>]*>(.*?)</h1>', "`n# `$1`n`n")
    $html = [System.Text.RegularExpressions.Regex]::Replace($html, '(?s)<h2[^>]*>(.*?)</h2>', "`n## `$1`n`n")
    $html = [System.Text.RegularExpressions.Regex]::Replace($html, '(?s)<h3[^>]*>(.*?)</h3>', "`n### `$1`n`n")
    $html = [System.Text.RegularExpressions.Regex]::Replace($html, '(?s)<h4[^>]*>(.*?)</h4>', "`n#### `$1`n`n")
    $html = [System.Text.RegularExpressions.Regex]::Replace($html, '(?s)<h5[^>]*>(.*?)</h5>', "`n##### `$1`n`n")

    # Clean links: keep link text
    $html = [System.Text.RegularExpressions.Regex]::Replace($html, '(?s)<a[^>]*>(.*?)</a>', '$1')

    # Lists
    $html = [System.Text.RegularExpressions.Regex]::Replace($html, '(?s)<li[^>]*>(.*?)</li>', "`n* `$1")

    # Paragraphs and breaks
    $html = [System.Text.RegularExpressions.Regex]::Replace($html, '(?s)<p[^>]*>(.*?)</p>', "`n`n`$1`n`n")
    $html = [System.Text.RegularExpressions.Regex]::Replace($html, '(?s)<br\s*/?>', "`n")

    # Strip script and style
    $html = [System.Text.RegularExpressions.Regex]::Replace($html, '(?s)<script.*?</script>', '')
    $html = [System.Text.RegularExpressions.Regex]::Replace($html, '(?s)<style.*?</style>', '')

    # Strip all other HTML tags
    $html = [System.Text.RegularExpressions.Regex]::Replace($html, '<[^>]+>', '')

    # Decode HTML entities
    $html = [System.Net.WebUtility]::HtmlDecode($html)

    # Split lines and filter boilerplate
    $lines = $html -split "\r?\n"
    $filtered = New-Object System.Collections.Generic.List[string]

    $skip = $false
    $inTOC = $false
    $started = $false

    $filtered.Add("# Zig $version Release Notes (Clean Technical Reference)")
    $filtered.Add("")

    for ($i = 0; $i -lt $lines.Length; $i++) {
        $line = $lines[$i].Trim()

        if ($line -match '^##\s*Table of Contents') {
            $inTOC = $true
            continue
        }

        if ($inTOC) {
            if ($line -match '^##\s*(Target Support|Language Changes|Language Highlights)') {
                $inTOC = $false
                $started = $true
            } else {
                continue
            }
        }

        if (-not $started) {
            if ($line -match '^##\s*(Target Support|Language Changes|Language Highlights)') {
                $started = $true
            } else {
                continue
            }
        }

        if ($line -match '^###\s*Support Table') {
            $filtered.Add("### Support Table")
            $filtered.Add("")
            $filtered.Add("*(Exhaustive cross-target table omitted. Official Tier 1 CI targets: x86_64-linux, x86_64-windows, x86_64-macos, aarch64-linux, aarch64-macos)*")
            $filtered.Add("")
            $skip = $true
            continue
        }
        if ($skip -and ($line -match '^###\s*(OS Version Requirements|Additional Platforms|Tier System)' -or $line -match '^##\s*Language Changes')) {
            $skip = $false
        }
        if ($skip) {
            continue
        }

        if ($line -match '^##\s*Thank You Contributors' -or $line -match '^##\s*Thank You Sponsors') {
            break
        }

        if ($line -eq '*' -or $line -eq '* ') {
            continue
        }

        $filtered.Add($lines[$i].TrimEnd())
    }

    $cleanText = ($filtered -join "`n")
    $cleanText = [System.Text.RegularExpressions.Regex]::Replace($cleanText, '\n{3,}', "`n`n")

    Set-Content -Path $outMdPath -Value $cleanText.Trim() -Encoding utf8
    Write-Host "Finished $($version): output $( (Get-Item $outMdPath).Length ) bytes."
}

$docsDir = Join-Path $PSScriptRoot "..\docs"
Clean-ZigReleaseNotes -htmlPath (Join-Path $docsDir 'zig_0_17_0_release_notes.html') -outMdPath (Join-Path $docsDir 'zig_0_17_0_release_notes.md') -version '0.17.0'
Clean-ZigReleaseNotes -htmlPath (Join-Path $docsDir 'zig_0_16_0_release_notes.html') -outMdPath (Join-Path $docsDir 'zig_0_16_0_release_notes.md') -version '0.16.0'
